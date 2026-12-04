`timescale 1ns / 1ps

// In-order executor of the cache: reorder buffer (ROB) + beat sequencer + data array + R/B return FIFOs.
//   ROB (N_ROB entries, LUTRAM, registered head) is written by cache_filter at S3. The head request is walked beat
//   by beat (one beat per cycle):
//     t   decision (go): operand availability, credits, collision stall
//     t+1 read address to port B, write request registered (q1)
//     t+2 write request to port A (written at the end of t+2), q2
//     t+3 doutb valid: R FIFO push (array data or fill bypass) / write-back data push
//     t+4 R FIFO head on s_axi_r
//   Per beat: b = b_start + boff, last = (boff == nb), inr = (lo <= b <= hi)
//     rd = hit ? read : dirty victim;  wr = write || miss;  uw = write && inr (consumes a W beat);  mr = read && inr
//   The B response of a write is queued at the decision of its last beat (the array write is decided then).
module cache_exec #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned INDEX_BITS  = 9,
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_ROB       = 64,
    parameter int unsigned R_DEPTH     = 8,
    parameter int unsigned B_DEPTH     = 4,
    parameter int unsigned WBD_CREDITS = 32,
    localparam int unsigned L_SIZE_BITS = $clog2(DATA_WIDTH / 8),
    localparam int unsigned L_BEAT_BITS = OFFSET_BITS - L_SIZE_BITS,                  // beat index bits in a line (may be 0)
    localparam int unsigned L_BB        = (L_BEAT_BITS < 1) ? 1 : L_BEAT_BITS,
    localparam int unsigned L_BPL       = 1 << L_BEAT_BITS,
    localparam int unsigned L_TB        = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
    localparam int unsigned L_LINE_W    = ADDR_WIDTH - OFFSET_BITS,
    localparam int unsigned L_WB        = $clog2(WAYS),
    localparam int unsigned L_WAYW      = (L_WB < 1) ? 1 : L_WB,
    localparam int unsigned L_AW        = L_WB + INDEX_BITS + L_BEAT_BITS              // data array word address {way, set, beat}
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------- ROB push (cache_filter, S3) ----------------
    input  logic                    rob_push_valid,
    input  logic                    rob_is_wr,
    input  logic [ID_WIDTH-1:0]     rob_id,
    input  logic [INDEX_BITS-1:0]   rob_idx,
    input  logic [L_WAYW-1:0]       rob_way,
    input  logic [L_BB-1:0]         rob_lo,
    input  logic [L_BB-1:0]         rob_hi,
    input  logic [L_BB-1:0]         rob_b_start,
    input  logic [L_BB-1:0]         rob_nb,
    input  logic                    rob_hit,
    input  logic                    rob_fill,
    input  logic                    rob_vdirty,
    input  logic [L_TB-1:0]         rob_vtag,
    output logic                    rob_retire,         // pulse: ROB entry done (credit back)
    output logic                    fill_retire,        // pulse: fill entry consumed (credit back)

    // ---------------- W buffer ----------------
    input  logic                    w_valid,
    input  logic [DATA_WIDTH-1:0]   w_data,
    input  logic [DATA_WIDTH/8-1:0] w_strb,
    output logic                    w_pop,

    // ---------------- fill buffer ----------------
    input  logic                    fb_valid,
    input  logic [DATA_WIDTH-1:0]   fb_data,
    output logic                    fb_pop,

    // ---------------- write-back path (cache_mem_if) ----------------
    output logic                    wba_push_valid,
    output logic [L_LINE_W-1:0]     wba_line,
    output logic                    wbd_push_valid,
    output logic [DATA_WIDTH-1:0]   wbd_data,
    output logic                    wbd_last,
    input  logic                    wbd_give,           // pulse: one write-back beat left on m_axi_mem W

    // ---------------- client R / B ----------------
    output logic [ID_WIDTH-1:0]     s_axi_rid,
    output logic [DATA_WIDTH-1:0]   s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    output logic [ID_WIDTH-1:0]     s_axi_bid,
    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready
);

    localparam int unsigned L_RCW = $clog2(R_DEPTH + 1);
    localparam int unsigned L_WCW = $clog2(WBD_CREDITS + 1);

    typedef struct packed {
        logic                is_wr;
        logic [ID_WIDTH-1:0] id;
        logic [INDEX_BITS-1:0] idx;
        logic [L_WAYW-1:0]   way;
        logic [L_BB-1:0]     lo;
        logic [L_BB-1:0]     hi;
        logic [L_BB-1:0]     b_start;
        logic [L_BB-1:0]     nb;
        logic                hit;
        logic                fill;
        logic                vdirty;
        logic [L_TB-1:0]     vtag;
    } rob_t;

    // ---------------------------------------------------------
    // ROB
    // ---------------------------------------------------------
    rob_t                rob_in, rob_h;
    logic                rob_full, rob_hv, go, last;
    logic [$bits(rob_t)-1:0] rob_head_raw;

    assign rob_in = '{is_wr: rob_is_wr, id: rob_id, idx: rob_idx, way: rob_way, lo: rob_lo, hi: rob_hi, b_start: rob_b_start,
                      nb: rob_nb, hit: rob_hit, fill: rob_fill, vdirty: rob_vdirty, vtag: rob_vtag};

    cache_fifo #(.WIDTH($bits(rob_t)), .DEPTH(N_ROB)) rob_fifo_inst (
        .aclk, .aresetn,
        .push_valid(rob_push_valid), .push_data(rob_in), .full(rob_full),
        .head_valid(rob_hv), .head_data(rob_head_raw), .pop(go && last),
        .count(), .count_next()
    );

    assign rob_h = rob_t'(rob_head_raw);

    // ---------------------------------------------------------
    // Beat decision
    // ---------------------------------------------------------
    logic [L_BB-1:0] boff_q, b;
    logic            inr, rd, wr, uw, mr, coll, bfifo_full;
    logic [L_AW-1:0] waddr;
    logic            r_cred_nz_q, wbd_cred_nz_q;
    logic [DATA_WIDTH-1:0]   merged, wdata_sel;
    logic [DATA_WIDTH/8-1:0] wstrb_sel;

    // stage 1 (t+1) registers
    logic                    rd1_q, wr1_q, rpush1_q, rarr1_q, vpush1_q, vlast1_q, rlast1_q;
    logic [L_AW-1:0]         addr1_q;
    logic [DATA_WIDTH-1:0]   wdata1_q, byp1_q;
    logic [DATA_WIDTH/8-1:0] wstrb1_q;
    logic [ID_WIDTH-1:0]     rid1_q;
    // stage 2 (t+2) registers
    logic                    wr2_q, rpush2_q, rarr2_q, vpush2_q, vlast2_q, rlast2_q;
    logic [L_AW-1:0]         addr2_q;
    logic [DATA_WIDTH-1:0]   wdata2_q, byp2_q;
    logic [DATA_WIDTH/8-1:0] wstrb2_q;
    logic [ID_WIDTH-1:0]     rid2_q;
    // stage 3 (t+3) registers
    logic                    rpush3_q, rarr3_q, vpush3_q, vlast3_q, rlast3_q;
    logic [DATA_WIDTH-1:0]   byp3_q, doutb;
    logic [ID_WIDTH-1:0]     rid3_q;

    assign b     = rob_h.b_start + boff_q;
    assign last  = (boff_q == rob_h.nb);
    assign inr   = (b >= rob_h.lo) && (b <= rob_h.hi);
    assign rd    = rob_h.hit ? !rob_h.is_wr : rob_h.vdirty;
    assign wr    = rob_h.is_wr || !rob_h.hit;
    assign uw    = rob_h.is_wr && inr;
    assign mr    = !rob_h.is_wr && inr;
    assign waddr = (L_AW'(rob_h.way) << (INDEX_BITS + L_BEAT_BITS)) | (L_AW'(rob_h.idx) << L_BEAT_BITS) | L_AW'(b);   // way term drops at WAYS=1
    assign coll  = rd && wr1_q && (addr1_q == waddr);

    assign go = rob_hv && (!rob_h.fill || fb_valid) && (!uw || w_valid) && (!mr || r_cred_nz_q)
                && (!rob_h.vdirty || wbd_cred_nz_q) && !(last && rob_h.is_wr && bfifo_full) && !coll;

    assign fb_pop = go && rob_h.fill;
    assign w_pop  = go && uw;

    always_comb begin : merge_data
        for (int i = 0; i < DATA_WIDTH / 8; i++) begin
            merged[8*i +: 8] = w_strb[i] ? w_data[8*i +: 8] : fb_data[8*i +: 8];
        end
        if (rob_h.fill) begin
            wdata_sel = uw ? merged : fb_data;
            wstrb_sel = '1;
        end else begin
            wdata_sel = w_data;
            wstrb_sel = rob_h.hit ? w_strb : '1;
        end
    end

    always_ff @(posedge aclk) begin : boff_reg
        if (!aresetn)  boff_q <= '0;
        else if (go)   boff_q <= last ? '0 : boff_q + L_BB'(1);
    end

    // control (valid) bits of the pipeline
    always_ff @(posedge aclk) begin : pipe_ctrl
        if (!aresetn) begin
            rd1_q <= 1'b0; wr1_q <= 1'b0; rpush1_q <= 1'b0; vpush1_q <= 1'b0;
            wr2_q <= 1'b0; rpush2_q <= 1'b0; vpush2_q <= 1'b0;
            rpush3_q <= 1'b0; vpush3_q <= 1'b0;
            rob_retire     <= 1'b0;
            fill_retire    <= 1'b0;
            wba_push_valid <= 1'b0;
        end else begin
            rd1_q    <= go && rd;
            wr1_q    <= go && wr;
            rpush1_q <= go && mr;
            vpush1_q <= go && rob_h.vdirty;
            wr2_q    <= wr1_q;
            rpush2_q <= rpush1_q;
            vpush2_q <= vpush1_q;
            rpush3_q <= rpush2_q;
            vpush3_q <= vpush2_q;
            rob_retire     <= go && last;
            fill_retire    <= go && last && rob_h.fill;
            wba_push_valid <= go && last && rob_h.vdirty;
        end
    end

    // data / attribute pipeline (no reset)
    always_ff @(posedge aclk) begin : pipe_data
        rarr1_q  <= rob_h.hit;
        vlast1_q <= last;
        rlast1_q <= (b == rob_h.hi);
        rid1_q   <= rob_h.id;
        addr1_q  <= waddr;
        wdata1_q <= wdata_sel;
        wstrb1_q <= wstrb_sel;
        byp1_q   <= fb_data;

        rarr2_q  <= rarr1_q;  vlast2_q <= vlast1_q;  rlast2_q <= rlast1_q;  rid2_q <= rid1_q;
        addr2_q  <= addr1_q;  wdata2_q <= wdata1_q;  wstrb2_q <= wstrb1_q;  byp2_q <= byp1_q;

        rarr3_q  <= rarr2_q;  vlast3_q <= vlast2_q;  rlast3_q <= rlast2_q;  rid3_q <= rid2_q;
        byp3_q   <= byp2_q;
    end

    always_ff @(posedge aclk) begin : wba_data
        // line address of the victim = {vtag, set ^ fold(vtag)} (rob_h.idx is the hashed set)
        wba_line <= {rob_h.vtag, INDEX_BITS'(cache_ss_pkg::cache_idx_unhash(32'(rob_h.vtag), 16'(rob_h.idx), INDEX_BITS))};
    end

    // ---------------------------------------------------------
    // Data array
    // ---------------------------------------------------------
    cache_data_ram #(.DATA_WIDTH(DATA_WIDTH), .DEPTH(1 << L_AW)) data_ram_inst (
        .aclk,
        .wea  (wr2_q ? wstrb2_q : '0),
        .addra(addr2_q),
        .dina (wdata2_q),
        .addrb(addr1_q),
        .doutb(doutb)
    );

    // ---------------------------------------------------------
    // Write-back data push (t+3)
    // ---------------------------------------------------------
    assign wbd_push_valid = vpush3_q;
    assign wbd_data       = doutb;
    assign wbd_last       = vlast3_q;

    // ---------------------------------------------------------
    // R FIFO + credit
    // ---------------------------------------------------------
    logic                    rfifo_full, rfifo_hv, r_take, r_give;
    logic [DATA_WIDTH+ID_WIDTH:0] rfifo_head;
    logic [L_RCW-1:0]        r_cred_q, r_plus;
    logic [DATA_WIDTH-1:0]   r_data_in;

    assign r_data_in = rarr3_q ? doutb : byp3_q;

    cache_fifo #(.WIDTH(DATA_WIDTH + ID_WIDTH + 1), .DEPTH(R_DEPTH)) r_fifo_inst (
        .aclk, .aresetn,
        .push_valid(rpush3_q), .push_data({rlast3_q, rid3_q, r_data_in}), .full(rfifo_full),
        .head_valid(rfifo_hv), .head_data(rfifo_head), .pop(s_axi_rvalid && s_axi_rready),
        .count(), .count_next()
    );

    assign s_axi_rvalid = rfifo_hv;
    assign s_axi_rdata  = rfifo_head[DATA_WIDTH-1:0];
    assign s_axi_rid    = rfifo_head[DATA_WIDTH +: ID_WIDTH];
    assign s_axi_rlast  = rfifo_head[DATA_WIDTH+ID_WIDTH];
    assign s_axi_rresp  = 2'b00;

    assign r_take = go && mr;
    assign r_give = s_axi_rvalid && s_axi_rready;
    assign r_plus = r_cred_q + L_RCW'(r_give);

    always_ff @(posedge aclk) begin : r_credit
        if (!aresetn) begin
            r_cred_q    <= L_RCW'(R_DEPTH);
            r_cred_nz_q <= 1'b1;
        end else begin
            r_cred_q    <= r_plus - L_RCW'(r_take);
            r_cred_nz_q <= r_take ? (r_plus >= L_RCW'(2)) : (r_plus >= L_RCW'(1));
        end
    end

    // ---------------------------------------------------------
    // B FIFO
    // ---------------------------------------------------------
    logic                bfifo_hv;
    logic [ID_WIDTH-1:0] bfifo_head;

    cache_fifo #(.WIDTH(ID_WIDTH), .DEPTH(B_DEPTH)) b_fifo_inst (
        .aclk, .aresetn,
        .push_valid(go && last && rob_h.is_wr), .push_data(rob_h.id), .full(bfifo_full),
        .head_valid(bfifo_hv), .head_data(bfifo_head), .pop(s_axi_bvalid && s_axi_bready),
        .count(), .count_next()
    );

    assign s_axi_bvalid = bfifo_hv;
    assign s_axi_bid    = bfifo_head;
    assign s_axi_bresp  = 2'b00;

    // ---------------------------------------------------------
    // Write-back data credit
    // ---------------------------------------------------------
    logic [L_WCW-1:0] wbd_cred_q, wbd_plus;
    logic             wbd_take;

    assign wbd_take = go && rob_h.vdirty;
    assign wbd_plus = wbd_cred_q + L_WCW'(wbd_give);

    always_ff @(posedge aclk) begin : wbd_credit
        if (!aresetn) begin
            wbd_cred_q    <= L_WCW'(WBD_CREDITS);
            wbd_cred_nz_q <= 1'b1;
        end else begin
            wbd_cred_q    <= wbd_plus - L_WCW'(wbd_take);
            wbd_cred_nz_q <= wbd_take ? (wbd_plus >= L_WCW'(2)) : (wbd_plus >= L_WCW'(1));
        end
    end

`ifndef SYNTHESIS
    initial begin
        assert (INDEX_BITS <= cache_ss_pkg::CACHE_MAX_IB)
            else $fatal(1, "cache_exec: INDEX_BITS=%0d > cache_ss_pkg::CACHE_MAX_IB=%0d (hash functions)", INDEX_BITS, cache_ss_pkg::CACHE_MAX_IB);
        assert (L_TB <= 32)
            else $fatal(1, "cache_exec: tag width %0d > 32 (hash functions take a 32-bit tag)", L_TB);
    end
    // port A write and port B read never address the same word in the same cycle
    a_no_rw_collision: assert property (@(posedge aclk) disable iff (!aresetn)
        !(rd1_q && wr2_q && addr1_q == addr2_q));
    a_r_cred_bound:    assert property (@(posedge aclk) disable iff (!aresetn) r_cred_q <= L_RCW'(R_DEPTH));
    a_wbd_cred_bound:  assert property (@(posedge aclk) disable iff (!aresetn) wbd_cred_q <= L_WCW'(WBD_CREDITS));
    // a write request consumes exactly hi - lo + 1 W beats
    logic [L_BB:0] uw_cnt_q;
    always @(posedge aclk) begin : uw_count
        if (!aresetn)                  uw_cnt_q <= '0;
        else if (go && last)           uw_cnt_q <= '0;
        else if (go && uw)             uw_cnt_q <= uw_cnt_q + 1'b1;
    end
    a_w_beats: assert property (@(posedge aclk) disable iff (!aresetn)
        (go && last && rob_h.is_wr) |-> ((uw_cnt_q + (L_BB+1)'(uw)) == (L_BB+1)'(rob_h.hi - rob_h.lo) + (L_BB+1)'(1)));
    a_wbd_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) rfifo_full |-> !rpush3_q);
`endif

endmodule

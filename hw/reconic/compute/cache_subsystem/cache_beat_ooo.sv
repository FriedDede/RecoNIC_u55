`timescale 1ns / 1ps

// Beat module of the lane cache out-of-order mode (doc/uarch_cache_v3.md §8): cur_q, the v2 beat pipeline,
// data array, R / B FIFOs, write-back push. Credits (R, B, wbd, wbc, fill) are taken and returned by the
// scheduler (cache_arscan_credits), so this module has no credit gates; the FIFO sizes are the credit limits.
//   t    decision (go) on cur_q: rd / wr / uw / mr, W index (b - lo), W slot, victim address
//   t+1  W data read from the per-slot buffer (wbuf), fill merge with byp1_q, data array read address
//   t+2  data array write (port A) from wdata2_q
//   t+3  doutb valid: R FIFO push (array or fill bypass) / write-back data push
// W data: the per-slot buffer is read at t+1 with {wslot1_q, wix1_q}; the W slot is freed at t+1 of the last
// W read (slot_free). A write's AW is only accepted once its whole child is buffered, so w_valid is not needed.
module cache_beat_ooo
    import cache_ss_pkg::*;
#(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 7,
    parameter int unsigned INDEX_BITS  = 6,
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_MSHR      = 16,
    parameter int unsigned N_MQ        = 64,
    parameter int unsigned N_WR        = 16,
    parameter int unsigned R_DEPTH     = 16,
    parameter int unsigned B_DEPTH     = 8,
    // derived port widths (cache_ooo_pkg; same expressions as cache_sched_ooo)
    parameter int unsigned BBW  = cache_ooo_pkg::f_bb(OFFSET_BITS, DATA_WIDTH),
    parameter int unsigned TBW  = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
    parameter int unsigned WAYW = cache_ooo_pkg::f_wayw(WAYS),
    parameter int unsigned SEQW = cache_ooo_pkg::f_seqw(N_MQ, N_MSHR),
    parameter int unsigned WSW  = cache_ooo_pkg::f_wsw(N_WR),
    parameter int unsigned QW   = cache_ooo_pkg::f_qw(ID_WIDTH, INDEX_BITS, TBW, BBW, WAYW, SEQW, WSW)
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------- scheduler (cache_arb) ----------------
    input  logic                    iss_valid,
    input  logic [QW-1:0]           iss_data,
    output logic                    iss_take,
    output logic                    fill_retire,        // pulse: last FB beat of a fill consumed (registered)
    output logic                    cur_v_o,            // cur_q holds an entry (probe / drain)

    // ---------------- W buffer (cache_wbuf, per-slot read) ----------------
    output logic [WSW-1:0]          wr_rd_slot,
    output logic [BBW-1:0]          wr_rd_beat,
    input  logic [DATA_WIDTH-1:0]   wr_rd_data,
    input  logic [DATA_WIDTH/8-1:0] wr_rd_strb,
    output logic                    slot_free,
    output logic [WSW-1:0]          slot_free_id,

    // ---------------- fill buffer ----------------
    input  logic                    fb_valid,
    input  logic [DATA_WIDTH-1:0]   fb_data,
    output logic                    fb_pop,

    // ---------------- write-back path (cache_mem_if) ----------------
    output logic                    wba_push_valid,
    output logic [ADDR_WIDTH-OFFSET_BITS-1:0] wba_line,
    output logic                    wbd_push_valid,
    output logic [DATA_WIDTH-1:0]   wbd_data,
    output logic                    wbd_last,

    // ---------------- client R / B (ruser / buser = plast) ----------------
    output logic [ID_WIDTH-1:0]     s_axi_rid,
    output logic [DATA_WIDTH-1:0]   s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_ruser,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    output logic [ID_WIDTH-1:0]     s_axi_bid,
    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_buser,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready
);

`include "cache_ooo_qt.svh"

    localparam int unsigned L_AW        = L_WB + INDEX_BITS + L_BEAT_BITS;     // data array word address {way, set, beat}
    localparam int unsigned L_RW        = DATA_WIDTH + ID_WIDTH + 2;           // R entry: {plast, rlast, rid, rdata}
    localparam int unsigned L_BW        = ID_WIDTH + 1;                        // B entry: {plast, id}

    // ---------------------------------------------------------
    // cur_q: payload of the entry being executed
    // ---------------------------------------------------------
    ooo_q_t              iss_x, cur;
    logic                cur_v_q;
    logic [BBW-1:0]      boff_q, b, wix;
    logic                last, inr, rd, wr, uw, mr, coll, go;
    logic [L_AW-1:0]     waddr;
    logic                wr1_q;                                                // stage 1 (declared early for coll)
    logic [L_AW-1:0]     addr1_q;

    assign iss_x = ooo_q_t'(iss_data);

    always_ff @(posedge aclk) begin : cur_reg
        if (iss_valid && iss_take) cur <= iss_x;
    end

    always_ff @(posedge aclk) begin : cur_valid
        if (!aresetn)          cur_v_q <= 1'b0;
        else if (iss_take)     cur_v_q <= iss_valid;
    end

    assign iss_take = !cur_v_q || (go && last);
    assign cur_v_o  = cur_v_q;

    // ---------------------------------------------------------
    // Beat decision (t)
    // ---------------------------------------------------------
    assign b     = cur.b_start + boff_q;
    assign last  = (boff_q == cur.nb);
    assign inr   = (b >= cur.lo) && (b <= cur.hi);
    assign rd    = cur.hit ? !cur.is_wr : cur.vd;
    assign wr    = cur.is_wr || !cur.hit;
    assign uw    = cur.is_wr && inr;
    assign mr    = !cur.is_wr && inr;
    assign wix   = b - cur.lo;                                                 // W beat index inside the child
    assign waddr = (L_AW'(cur.way) << (INDEX_BITS + L_BEAT_BITS)) | (L_AW'(cur.set) << L_BEAT_BITS) | L_AW'(b);
    assign coll  = rd && wr1_q && (addr1_q == waddr);

    assign go = cur_v_q && (!cur.fill || fb_valid) && !coll;

    assign fb_pop = go && cur.fill;

    always_ff @(posedge aclk) begin : boff_reg
        if (!aresetn)  boff_q <= '0;
        else if (go)   boff_q <= last ? '0 : boff_q + BBW'(1);
    end

    // ---------------------------------------------------------
    // Stage 1 (t+1) registers
    // ---------------------------------------------------------
    logic                    rd1_q, rpush1_q, vpush1_q, uw1_q, fill1_q, hit1_q, wfree1_q;
    logic [BBW-1:0]          wix1_q;
    logic [WSW-1:0]          wslot1_q;
    logic [DATA_WIDTH-1:0]   byp1_q;
    logic                    vlast1_q, rlast1_q, plast1_q, rarr1_q;
    logic [ID_WIDTH-1:0]     rid1_q;
    // stage 2 (t+2)
    logic                    wr2_q, rpush2_q, rarr2_q, vpush2_q, vlast2_q, rlast2_q, plast2_q;
    logic [L_AW-1:0]         addr2_q;
    logic [DATA_WIDTH-1:0]   wdata2_q, byp2_q;
    logic [DATA_WIDTH/8-1:0] wstrb2_q;
    logic [ID_WIDTH-1:0]     rid2_q;
    // stage 3 (t+3)
    logic                    rpush3_q, rarr3_q, vpush3_q, vlast3_q, rlast3_q, plast3_q;
    logic [DATA_WIDTH-1:0]   byp3_q, doutb;
    logic [ID_WIDTH-1:0]     rid3_q;

    always_ff @(posedge aclk) begin : pipe_ctrl
        if (!aresetn) begin
            rd1_q <= 1'b0; wr1_q <= 1'b0; rpush1_q <= 1'b0; vpush1_q <= 1'b0; wfree1_q <= 1'b0;
            wr2_q <= 1'b0; rpush2_q <= 1'b0; vpush2_q <= 1'b0;
            rpush3_q <= 1'b0; vpush3_q <= 1'b0;
            fill_retire    <= 1'b0;
            wba_push_valid <= 1'b0;
        end else begin
            rd1_q    <= go && rd;
            wr1_q    <= go && wr;
            rpush1_q <= go && mr;
            vpush1_q <= go && cur.vd;
            wfree1_q <= go && uw && (b == cur.hi);
            wr2_q    <= wr1_q;
            rpush2_q <= rpush1_q;
            vpush2_q <= vpush1_q;
            rpush3_q <= rpush2_q;
            vpush3_q <= vpush2_q;
            fill_retire    <= go && last && cur.fill;
            wba_push_valid <= go && last && cur.vd;
        end
    end

    always_ff @(posedge aclk) begin : pipe_data
        rarr1_q  <= cur.hit;
        vlast1_q <= last;
        rlast1_q <= (b == cur.hi);
        plast1_q <= cur.plast;
        rid1_q   <= cur.id;
        addr1_q  <= waddr;
        wix1_q   <= wix;
        wslot1_q <= cur.wslot;
        uw1_q    <= uw;
        fill1_q  <= cur.fill;
        hit1_q   <= cur.hit;
        byp1_q   <= fb_data;

        rarr2_q  <= rarr1_q;  vlast2_q <= vlast1_q;  rlast2_q <= rlast1_q;  rid2_q <= rid1_q;  plast2_q <= plast1_q;
        addr2_q  <= addr1_q;  byp2_q <= byp1_q;

        rarr3_q  <= rarr2_q;  vlast3_q <= vlast2_q;  rlast3_q <= rlast2_q;  rid3_q <= rid2_q;  plast3_q <= plast2_q;
        byp3_q   <= byp2_q;
    end

    // stage 1 data select: W data from the per-slot buffer (read at t+1), fill merge
    assign wr_rd_slot = wslot1_q;
    assign wr_rd_beat = wix1_q;
    assign slot_free    = wfree1_q;
    assign slot_free_id = wslot1_q;

    logic [DATA_WIDTH-1:0]   merged, wdata_sel;
    logic [DATA_WIDTH/8-1:0] wstrb_sel;

    always_comb begin : merge_data
        for (int i = 0; i < DATA_WIDTH / 8; i++) begin
            merged[8*i +: 8] = wr_rd_strb[i] ? wr_rd_data[8*i +: 8] : byp1_q[8*i +: 8];
        end
        if (fill1_q) begin
            wdata_sel = uw1_q ? merged : byp1_q;
            wstrb_sel = '1;
        end else begin
            wdata_sel = wr_rd_data;
            wstrb_sel = hit1_q ? wr_rd_strb : '1;
        end
    end

    always_ff @(posedge aclk) begin : wdata_stage
        wdata2_q <= wdata_sel;
        wstrb2_q <= wstrb_sel;
    end

    always_ff @(posedge aclk) begin : wba_data
        // victim line address = {vtag, set ^ fold(vtag)} (cur.set is the hashed set)
        wba_line <= {cur.vtag, INDEX_BITS'(cache_ss_pkg::cache_idx_unhash(32'(cur.vtag), 16'(cur.set), INDEX_BITS))};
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
    // R FIFO: {plast, rlast, rid, rdata}; the credit of the scheduler bounds it
    // ---------------------------------------------------------
    logic                 rfifo_full, rfifo_hv;
    logic [L_RW-1:0]      rfifo_head;
    logic [DATA_WIDTH-1:0] r_data_in;

    assign r_data_in = rarr3_q ? doutb : byp3_q;

    cache_fifo #(.WIDTH(L_RW + 1), .DEPTH(R_DEPTH)) r_fifo_inst (
        .aclk, .aresetn,
        .push_valid(rpush3_q), .push_data({plast3_q, rlast3_q, rid3_q, r_data_in}), .full(rfifo_full),
        .head_valid(rfifo_hv), .head_data(rfifo_head), .pop(s_axi_rvalid && s_axi_rready),
        .count(), .count_next()
    );

    assign s_axi_rvalid = rfifo_hv;
    assign s_axi_rdata  = rfifo_head[DATA_WIDTH-1:0];
    assign s_axi_rid    = rfifo_head[DATA_WIDTH +: ID_WIDTH];
    assign s_axi_rlast  = rfifo_head[DATA_WIDTH+ID_WIDTH];
    assign s_axi_ruser  = rfifo_head[DATA_WIDTH+ID_WIDTH+1];
    assign s_axi_rresp  = 2'b00;

    // ---------------------------------------------------------
    // B FIFO: {plast, id}; the scheduler's B credit bounds it
    // ---------------------------------------------------------
    logic                bfifo_hv;
    logic [L_BW-1:0]     bfifo_head;

    cache_fifo #(.WIDTH(L_BW), .DEPTH(B_DEPTH)) b_fifo_inst (
        .aclk, .aresetn,
        .push_valid(go && last && cur.is_wr), .push_data({cur.plast, cur.id}), .full(),
        .head_valid(bfifo_hv), .head_data(bfifo_head), .pop(s_axi_bvalid && s_axi_bready),
        .count(), .count_next()
    );

    assign s_axi_bvalid = bfifo_hv;
    assign s_axi_bid    = bfifo_head[ID_WIDTH-1:0];
    assign s_axi_buser  = bfifo_head[ID_WIDTH];
    assign s_axi_bresp  = 2'b00;

`ifndef SYNTHESIS
    a_r_fifo_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) rpush3_q |-> !rfifo_full || s_axi_rvalid);
    a_fb_pop_valid:       assert property (@(posedge aclk) disable iff (!aresetn) fb_pop |-> fb_valid);
    a_no_rw_collision:    assert property (@(posedge aclk) disable iff (!aresetn) !(rd1_q && wr2_q && addr1_q == addr2_q));
`endif

endmodule

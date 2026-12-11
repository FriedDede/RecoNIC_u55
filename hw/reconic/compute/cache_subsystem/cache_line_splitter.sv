`timescale 1ns / 1ps

// Splits every AXI burst into children that each stay inside one cache line (replaces axi_burst_splitter).
//   - full-size (size == log2(DATA_WIDTH/8)) INCR bursts are cut at line boundaries: child length <= beats per line - 1
//   - every other burst (narrow, FIXED, WRAP) becomes single-beat children (WRAP addresses per AXI A3.4.1)
//   - the child keeps the parent id; responses are merged back into one R stream (rlast from the parent length)
//     and one B per parent (bresp OR-ed over the children)
//   - W beats are re-marked with wlast per child; W only flows after the child AW has been generated
// Up to MAX_PARENTS reads outstanding; write children are limited by the W-length FIFO (8) and the child-B FIFO (128).
module cache_line_splitter #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned LINE_BYTES  = 64,
    parameter int unsigned MAX_PARENTS = 64,
    parameter bit          OOO_EN      = 1'b0,            // 1: plast on aruser/awuser, pass-through R, per-ID B merge (doc §3)
    parameter type         axi_req_t   = logic,
    parameter type         axi_resp_t  = logic
)(
    input  logic      clk_i,
    input  logic      rst_ni,

    input  axi_req_t  slv_req_i,
    output axi_resp_t slv_resp_o,

    output axi_req_t  mst_req_o,
    input  axi_resp_t mst_resp_i
);

    localparam int unsigned L_BEAT_BYTES = DATA_WIDTH / 8;
    localparam int unsigned L_SIZE_FULL  = $clog2(L_BEAT_BYTES);
    localparam int unsigned L_BPL        = LINE_BYTES / L_BEAT_BYTES;
    localparam int unsigned L_WLEN_DEPTH = 8;
    localparam int unsigned L_CB_DEPTH   = 128;
    localparam int unsigned L_WRAP_W     = 12;      // wrap mask: ((len+1) << size) - 1 <= 16 * 128 - 1

    localparam logic [1:0] L_BURST_FIXED = 2'b00;
    localparam logic [1:0] L_BURST_INCR  = 2'b01;
    localparam logic [1:0] L_BURST_WRAP  = 2'b10;

    // ---------------------------------------------------------
    // Types
    // ---------------------------------------------------------
    typedef struct packed {                         // parent state while its children are generated
        logic [ID_WIDTH-1:0]   id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [7:0]            rem;                 // beats left minus one
        logic [2:0]            size;
        logic [1:0]            burst;
        logic [L_WRAP_W-1:0]   wmask;
    } par_t;

    typedef struct packed {                         // child AX
        logic [ID_WIDTH-1:0]   id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [7:0]            len;
        logic [2:0]            size;
        logic [1:0]            burst;
        logic                  plast;               // OOO: last child of its parent (aruser / awuser)
    } ch_t;

    typedef struct packed {
        logic [ID_WIDTH-1:0]   id;
        logic [DATA_WIDTH-1:0] data;
        logic [1:0]            resp;
        logic                  last;
    } rch_t;

    typedef struct packed {
        logic [DATA_WIDTH-1:0]   data;
        logic [DATA_WIDTH/8-1:0] strb;
        logic                    last;
    } wch_t;

    typedef struct packed {
        logic [ID_WIDTH-1:0] id;
        logic [1:0]          resp;
    } bch_t;

    // ---------------------------------------------------------
    // Helper functions (constants only)
    // ---------------------------------------------------------
    function automatic logic [7:0] f_child_len(input logic [ADDR_WIDTH-1:0] addr, input logic [7:0] rem,
                                               input logic [2:0] size, input logic [1:0] burst);
        logic [7:0] room;   // beats left in the line after the first one
        room = 8'(L_BPL - 1) - 8'((addr >> L_SIZE_FULL) & ADDR_WIDTH'(L_BPL - 1));
        if (size == 3'(L_SIZE_FULL) && burst == L_BURST_INCR) f_child_len = (rem < room) ? rem : room;
        else                                                  f_child_len = 8'd0;
    endfunction

    function automatic logic [ADDR_WIDTH-1:0] f_next_addr(input logic [ADDR_WIDTH-1:0] addr, input logic [7:0] clen,
                                                          input logic [2:0] size, input logic [1:0] burst,
                                                          input logic [L_WRAP_W-1:0] wmask);
        logic [ADDR_WIDTH-1:0] aligned, mask, step;
        aligned = (addr >> size) << size;
        mask    = ADDR_WIDTH'(wmask);
        step    = ADDR_WIDTH'(1) << size;
        case (burst)
            L_BURST_FIXED: f_next_addr = addr;
            L_BURST_WRAP:  f_next_addr = (aligned & ~mask) | ((aligned + step) & mask);
            default:       f_next_addr = aligned + (ADDR_WIDTH'(clen + 8'd1) << size);
        endcase
    endfunction

    function automatic logic [1:0] f_max2(input logic [1:0] a, input logic [1:0] b);
        f_max2 = (a > b) ? a : b;                   // worst response (OKAY < EXOKAY < SLVERR < DECERR)
    endfunction

    function automatic logic [L_WRAP_W-1:0] f_wrap_mask(input logic [7:0] len, input logic [2:0] size);
        f_wrap_mask = L_WRAP_W'(((12'(len) + 12'd1) << size) - 12'd1);
    endfunction

    // ---------------------------------------------------------
    // AR: parent -> children
    // ---------------------------------------------------------
    logic        rinfo_full, rinfo_hv;
    logic [7:0]  rinfo_head;
    logic        rinfo_pop, ar_accept;
    logic        ar_busy_q;
    par_t        ar_par_q;
    logic [7:0]  ar_clen;
    logic        ar_last_child, ar_child_v, ar_child_ready, ar_child_hs;
    logic        ar_ready_int, ar_valid_out;
    ch_t         ar_child, ar_child_out;

    assign ar_accept = slv_req_i.ar_valid && ar_ready_int;
    assign ar_ready_int = !ar_busy_q && !rinfo_full;

    assign ar_clen       = f_child_len(ar_par_q.addr, ar_par_q.rem, ar_par_q.size, ar_par_q.burst);
    assign ar_last_child = (ar_clen == ar_par_q.rem);
    assign ar_child_v    = ar_busy_q;
    assign ar_child_hs   = ar_child_v && ar_child_ready;
    assign ar_child      = '{id: ar_par_q.id, addr: ar_par_q.addr, len: ar_clen, size: ar_par_q.size, burst: ar_par_q.burst, plast: ar_last_child};

    always_ff @(posedge clk_i) begin : ar_par_reg
        if (!rst_ni) begin
            ar_busy_q <= 1'b0;
        end else if (ar_accept) begin
            ar_busy_q <= 1'b1;
        end else if (ar_child_hs && ar_last_child) begin
            ar_busy_q <= 1'b0;
        end
    end

    always_ff @(posedge clk_i) begin : ar_par_data
        if (ar_accept) begin
            ar_par_q <= '{id: slv_req_i.ar.id, addr: slv_req_i.ar.addr, rem: slv_req_i.ar.len, size: slv_req_i.ar.size,
                          burst: slv_req_i.ar.burst, wmask: f_wrap_mask(slv_req_i.ar.len, slv_req_i.ar.size)};
        end else if (ar_child_hs) begin
            ar_par_q.addr <= f_next_addr(ar_par_q.addr, ar_clen, ar_par_q.size, ar_par_q.burst, ar_par_q.wmask);
            ar_par_q.rem  <= ar_par_q.rem - ar_clen - 8'd1;
        end
    end

    generate
    if (!OOO_EN) begin : gen_v2_rinfo
        cache_fifo #(.WIDTH(8), .DEPTH(MAX_PARENTS)) rinfo_fifo_inst (
            .aclk(clk_i), .aresetn(rst_ni),
            .push_valid(ar_accept), .push_data(slv_req_i.ar.len), .full(rinfo_full),
            .head_valid(rinfo_hv), .head_data(rinfo_head), .pop(rinfo_pop),
            .count(), .count_next()
        );
    end else begin : gen_ooo_rinfo
        assign rinfo_full = 1'b0;
        assign rinfo_hv   = 1'b0;
        assign rinfo_head = '0;
    end
    endgenerate

    spill_register #(.T(ch_t)) ar_spill_inst (
        .clk_i, .rst_ni,
        .valid_i(ar_child_v), .ready_o(ar_child_ready), .data_i(ar_child),
        .valid_o(ar_valid_out), .ready_i(mst_resp_i.ar_ready), .data_o(ar_child_out)
    );

    // ---------------------------------------------------------
    // R: children -> parent stream
    // ---------------------------------------------------------
    logic       r_in_v, r_in_ready, r_hs, r_last_beat;
    logic [7:0] r_cnt_q;
    rch_t       r_in, r_out;
    logic       r_valid_out, r_ready_int;

    // v2: the parent's last beat comes from rinfo. OOO: the child's rlast AND its plast (ruser)
    assign r_in_v      = OOO_EN ? mst_resp_i.r_valid : (mst_resp_i.r_valid && rinfo_hv);
    assign r_last_beat = OOO_EN ? (mst_resp_i.r.last && mst_resp_i.r.user) : (r_cnt_q == rinfo_head);
    assign r_in        = '{id: mst_resp_i.r.id, data: mst_resp_i.r.data, resp: mst_resp_i.r.resp, last: r_last_beat};
    assign r_hs        = r_in_v && r_in_ready;
    assign r_ready_int = OOO_EN ? r_in_ready : (r_in_ready && rinfo_hv);
    assign rinfo_pop   = !OOO_EN && r_hs && r_last_beat;

    always_ff @(posedge clk_i) begin : r_cnt_reg
        if (!rst_ni)          r_cnt_q <= 8'd0;
        else if (r_hs)        r_cnt_q <= r_last_beat ? 8'd0 : r_cnt_q + 8'd1;
    end

    spill_register #(.T(rch_t)) r_spill_inst (
        .clk_i, .rst_ni,
        .valid_i(r_in_v), .ready_o(r_in_ready), .data_i(r_in),
        .valid_o(r_valid_out), .ready_i(slv_req_i.r_ready), .data_o(r_out)
    );

    // ---------------------------------------------------------
    // AW: parent -> children, with the W-length and child-B bookkeeping
    // ---------------------------------------------------------
    logic        aw_accept, aw_busy_q;
    par_t        aw_par_q;
    logic [7:0]  aw_clen;
    logic        aw_last_child, aw_child_v, aw_child_ready, aw_child_hs;
    ch_t         aw_child, aw_child_out;
    logic        wlen_full, wlen_hv, wlen_pop;
    logic [7:0]  wlen_head;
    logic        cb_full, cb_hv, cb_head_last, cb_pop;
    logic        aw_ready_int, aw_valid_out;

    assign aw_accept = slv_req_i.aw_valid && aw_ready_int;
    assign aw_ready_int = !aw_busy_q;

    assign aw_clen       = f_child_len(aw_par_q.addr, aw_par_q.rem, aw_par_q.size, aw_par_q.burst);
    assign aw_last_child = (aw_clen == aw_par_q.rem);
    assign aw_child_v    = aw_busy_q && !wlen_full && !cb_full;
    assign aw_child_hs   = aw_child_v && aw_child_ready;
    assign aw_child      = '{id: aw_par_q.id, addr: aw_par_q.addr, len: aw_clen, size: aw_par_q.size, burst: aw_par_q.burst, plast: aw_last_child};

    always_ff @(posedge clk_i) begin : aw_par_reg
        if (!rst_ni) begin
            aw_busy_q <= 1'b0;
        end else if (aw_accept) begin
            aw_busy_q <= 1'b1;
        end else if (aw_child_hs && aw_last_child) begin
            aw_busy_q <= 1'b0;
        end
    end

    always_ff @(posedge clk_i) begin : aw_par_data
        if (aw_accept) begin
            aw_par_q <= '{id: slv_req_i.aw.id, addr: slv_req_i.aw.addr, rem: slv_req_i.aw.len, size: slv_req_i.aw.size,
                          burst: slv_req_i.aw.burst, wmask: f_wrap_mask(slv_req_i.aw.len, slv_req_i.aw.size)};
        end else if (aw_child_hs) begin
            aw_par_q.addr <= f_next_addr(aw_par_q.addr, aw_clen, aw_par_q.size, aw_par_q.burst, aw_par_q.wmask);
            aw_par_q.rem  <= aw_par_q.rem - aw_clen - 8'd1;
        end
    end

    cache_fifo #(.WIDTH(8), .DEPTH(L_WLEN_DEPTH)) wlen_fifo_inst (
        .aclk(clk_i), .aresetn(rst_ni),
        .push_valid(aw_child_hs), .push_data(aw_clen), .full(wlen_full),
        .head_valid(wlen_hv), .head_data(wlen_head), .pop(wlen_pop),
        .count(), .count_next()
    );

    generate
    if (!OOO_EN) begin : gen_v2_cb
        cache_fifo #(.WIDTH(1), .DEPTH(L_CB_DEPTH)) cb_fifo_inst (
            .aclk(clk_i), .aresetn(rst_ni),
            .push_valid(aw_child_hs), .push_data(aw_last_child), .full(cb_full),
            .head_valid(cb_hv), .head_data(cb_head_last), .pop(cb_pop),
            .count(), .count_next()
        );
    end else begin : gen_ooo_cb
        assign cb_full      = 1'b0;
        assign cb_hv        = 1'b0;
        assign cb_head_last = 1'b0;
    end
    endgenerate

    spill_register #(.T(ch_t)) aw_spill_inst (
        .clk_i, .rst_ni,
        .valid_i(aw_child_v), .ready_o(aw_child_ready), .data_i(aw_child),
        .valid_o(aw_valid_out), .ready_i(mst_resp_i.aw_ready), .data_o(aw_child_out)
    );

    // ---------------------------------------------------------
    // W: re-mark wlast per child
    // ---------------------------------------------------------
    logic       w_in_v, w_in_ready, w_hs, w_last_beat;
    logic [7:0] w_cnt_q;
    wch_t       w_in, w_out;
    logic       w_valid_out, w_ready_int;

    assign w_in_v      = slv_req_i.w_valid && wlen_hv;
    assign w_last_beat = (w_cnt_q == wlen_head);
    assign w_in        = '{data: slv_req_i.w.data, strb: slv_req_i.w.strb, last: w_last_beat};
    assign w_hs        = w_in_v && w_in_ready;
    assign w_ready_int = w_in_ready && wlen_hv;
    assign wlen_pop    = w_hs && w_last_beat;

    always_ff @(posedge clk_i) begin : w_cnt_reg
        if (!rst_ni)          w_cnt_q <= 8'd0;
        else if (w_hs)        w_cnt_q <= w_last_beat ? 8'd0 : w_cnt_q + 8'd1;
    end

    spill_register #(.T(wch_t)) w_spill_inst (
        .clk_i, .rst_ni,
        .valid_i(w_in_v), .ready_o(w_in_ready), .data_i(w_in),
        .valid_o(w_valid_out), .ready_i(mst_resp_i.w_ready), .data_o(w_out)
    );

    // ---------------------------------------------------------
    // B: one B per parent, bresp OR-ed over the children
    // ---------------------------------------------------------
    logic       b_out_v_in, b_in_ready;
    logic [1:0] b_acc_q;
    bch_t       b_in, b_out;
    logic       b_valid_out, b_ready_int;

    // OOO: child B with buser = 0 is absorbed into b_acc_ooo[id] (worst bresp) and its ready is 1;
    // buser = 1 forwards max(b_acc_ooo[id], bresp) and clears the accumulator (ready = client ready)
    logic [1:0] b_acc_ooo [2**ID_WIDTH];

    assign b_out_v_in  = OOO_EN ? (mst_resp_i.b_valid && mst_resp_i.b.user) : (mst_resp_i.b_valid && cb_hv && cb_head_last);
    assign b_in        = '{id: mst_resp_i.b.id,
                           resp: OOO_EN ? f_max2(b_acc_ooo[mst_resp_i.b.id], mst_resp_i.b.resp) : (b_acc_q | mst_resp_i.b.resp)};
    assign b_ready_int = OOO_EN ? (mst_resp_i.b.user ? b_in_ready : 1'b1) : (cb_hv && (!cb_head_last || b_in_ready));
    assign cb_pop      = !OOO_EN && mst_resp_i.b_valid && b_ready_int;

    always_ff @(posedge clk_i) begin : b_acc_ooo_reg
        if (!rst_ni) begin
            for (int i = 0; i < 2**ID_WIDTH; i++) b_acc_ooo[i] <= 2'b00;
        end else if (OOO_EN && mst_resp_i.b_valid) begin
            if (!mst_resp_i.b.user)     b_acc_ooo[mst_resp_i.b.id] <= f_max2(b_acc_ooo[mst_resp_i.b.id], mst_resp_i.b.resp);
            else if (b_in_ready)        b_acc_ooo[mst_resp_i.b.id] <= 2'b00;
        end
    end

    always_ff @(posedge clk_i) begin : b_acc_reg
        if (!rst_ni)       b_acc_q <= 2'b00;
        else if (cb_pop)   b_acc_q <= cb_head_last ? 2'b00 : (b_acc_q | mst_resp_i.b.resp);
    end

    spill_register #(.T(bch_t)) b_spill_inst (
        .clk_i, .rst_ni,
        .valid_i(b_out_v_in), .ready_o(b_in_ready), .data_i(b_in),
        .valid_o(b_valid_out), .ready_i(slv_req_i.b_ready), .data_o(b_out)
    );

    // ---------------------------------------------------------
    // Output channel payloads (unused AXI attributes tied to 0)
    // ---------------------------------------------------------
    always_comb begin : out_payload
        mst_req_o            = '0;
        slv_resp_o           = '0;
        mst_req_o.ar_valid   = ar_valid_out;
        mst_req_o.aw_valid   = aw_valid_out;
        mst_req_o.w_valid    = w_valid_out;
        mst_req_o.r_ready    = r_ready_int;
        mst_req_o.b_ready    = b_ready_int;
        slv_resp_o.ar_ready  = ar_ready_int;
        slv_resp_o.aw_ready  = aw_ready_int;
        slv_resp_o.w_ready   = w_ready_int;
        slv_resp_o.r_valid   = r_valid_out;
        slv_resp_o.b_valid   = b_valid_out;
        mst_req_o.ar        = '0;
        mst_req_o.ar.id     = ar_child_out.id;
        mst_req_o.ar.addr   = ar_child_out.addr;
        mst_req_o.ar.len    = ar_child_out.len;
        mst_req_o.ar.size   = ar_child_out.size;
        mst_req_o.ar.burst  = ar_child_out.burst;
        mst_req_o.ar.user   = OOO_EN ? ar_child_out.plast : 1'b0;

        mst_req_o.aw        = '0;
        mst_req_o.aw.id     = aw_child_out.id;
        mst_req_o.aw.addr   = aw_child_out.addr;
        mst_req_o.aw.len    = aw_child_out.len;
        mst_req_o.aw.size   = aw_child_out.size;
        mst_req_o.aw.burst  = aw_child_out.burst;
        mst_req_o.aw.user   = OOO_EN ? aw_child_out.plast : 1'b0;

        mst_req_o.w         = '0;
        mst_req_o.w.data    = w_out.data;
        mst_req_o.w.strb    = w_out.strb;
        mst_req_o.w.last    = w_out.last;

        slv_resp_o.r        = '0;
        slv_resp_o.r.id     = r_out.id;
        slv_resp_o.r.data   = r_out.data;
        slv_resp_o.r.resp   = r_out.resp;
        slv_resp_o.r.last   = r_out.last;

        slv_resp_o.b        = '0;
        slv_resp_o.b.id     = b_out.id;
        slv_resp_o.b.resp   = b_out.resp;
    end

`ifndef SYNTHESIS
    // every child stays inside one line and its length is <= beats per line - 1
    a_ar_child_in_line: assert property (@(posedge clk_i) disable iff (!rst_ni)
        ar_child_hs |-> (ar_clen <= 8'(L_BPL - 1)) &&
        ((ar_par_q.addr >> L_SIZE_FULL) % L_BPL) + ar_clen < L_BPL);
    a_aw_child_in_line: assert property (@(posedge clk_i) disable iff (!rst_ni)
        aw_child_hs |-> (aw_clen <= 8'(L_BPL - 1)) &&
        ((aw_par_q.addr >> L_SIZE_FULL) % L_BPL) + aw_clen < L_BPL);
`endif

endmodule

`timescale 1ns / 1ps

// Memory side of the cache (m_axi_mem master).
//   fill path:  FRQ (line addresses, head with sticky wait on an older write-back of the same set) -> AR,
//               R -> fill buffer (FB, N_MSHR x BPL beats)
//   write-back: address FIFO + data FIFO (N_MSHR lines); the AW is issued only when the whole line is buffered,
//               W never waits for AWREADY and starts as soon as the AW is loaded; B -> wb_ack_ptr
// Fixed attributes: AR id 2, AW id 1, size 6 (64 B), INCR, len = beats per line - 1. HBM resp errors are ignored
// (flagged by a simulation assertion).
module cache_mem_if #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned N_MSHR      = 32,
    parameter bit          OOO_EN      = 1'b0,            // 1: sequence width of the OOO mode, BRAM FB/WBD above the threshold
    parameter int unsigned N_MQ        = 64,              // OOO only (sequence width)
    parameter int unsigned BUF_BRAM_TH = 64,              // OOO only: FB/WBD depth above which cache_bfifo is used
    localparam int unsigned L_BPL      = (1 << OFFSET_BITS) / (DATA_WIDTH / 8),
    localparam int unsigned L_LINE_W   = ADDR_WIDTH - OFFSET_BITS,
    localparam int unsigned L_SEQ_W    = OOO_EN ? ($clog2(N_MQ + N_MSHR) + 1) : ($clog2(N_MSHR) + 2)
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------- m_axi_mem ----------------
    output logic [ID_WIDTH-1:0]     m_axi_mem_arid,
    output logic [ADDR_WIDTH-1:0]   m_axi_mem_araddr,
    output logic [7:0]              m_axi_mem_arlen,
    output logic [2:0]              m_axi_mem_arsize,
    output logic [1:0]              m_axi_mem_arburst,
    output logic                    m_axi_mem_arvalid,
    input  logic                    m_axi_mem_arready,

    input  logic [ID_WIDTH-1:0]     m_axi_mem_rid,
    input  logic [DATA_WIDTH-1:0]   m_axi_mem_rdata,
    input  logic [1:0]              m_axi_mem_rresp,
    input  logic                    m_axi_mem_rvalid,
    output logic                    m_axi_mem_rready,
    input  logic                    m_axi_mem_rlast,

    output logic [ID_WIDTH-1:0]     m_axi_mem_awid,
    output logic [ADDR_WIDTH-1:0]   m_axi_mem_awaddr,
    output logic [7:0]              m_axi_mem_awlen,
    output logic [2:0]              m_axi_mem_awsize,
    output logic [1:0]              m_axi_mem_awburst,
    output logic                    m_axi_mem_awvalid,
    input  logic                    m_axi_mem_awready,

    output logic [DATA_WIDTH-1:0]   m_axi_mem_wdata,
    output logic [DATA_WIDTH/8-1:0] m_axi_mem_wstrb,
    output logic                    m_axi_mem_wlast,
    output logic                    m_axi_mem_wvalid,
    input  logic                    m_axi_mem_wready,

    input  logic [ID_WIDTH-1:0]     m_axi_mem_bid,
    input  logic [1:0]              m_axi_mem_bresp,
    input  logic                    m_axi_mem_bvalid,
    output logic                    m_axi_mem_bready,

    // ---------------- filter ----------------
    input  logic                    frq_push_valid,
    input  logic [L_LINE_W-1:0]     frq_line,
    input  logic                    frq_wait_v,
    input  logic [L_SEQ_W-1:0]      frq_wait_seq,
    input  logic [L_SEQ_W-1:0]      wb_dec_ptr,
    output logic [L_SEQ_W-1:0]      wb_ack_ptr,
    output logic                    wb_done,

    // ---------------- executor ----------------
    output logic                    fb_valid,
    output logic [DATA_WIDTH-1:0]   fb_data,
    input  logic                    fb_pop,

    input  logic                    wba_push_valid,
    input  logic [L_LINE_W-1:0]     wba_line,
    input  logic                    wbd_push_valid,
    input  logic [DATA_WIDTH-1:0]   wbd_data,
    input  logic                    wbd_last,
    output logic                    wbd_give,

    // ---------------- probes (OOO scheduler, cache_arscan_credits) ----------------
    output logic                    frq_full_o,           // FRQ full (AR scan back-pressure)
    output logic                    fb_push_o,            // FB beat written
    output logic [$clog2(N_MSHR*L_BPL+1)-1:0] fb_cnt_o    // FB entries stored
);

    localparam int unsigned L_FB_DEPTH = N_MSHR * L_BPL;
    localparam int unsigned L_FRQ_W    = L_LINE_W + 1 + L_SEQ_W;     // {wait_v, wait_seq, line}
    localparam int unsigned L_CNT_W    = $clog2(N_MSHR + 1);

    // window test: seq k lies in [ack, dec) modulo 2**L_SEQ_W
    function automatic logic f_inwin(input logic [L_SEQ_W-1:0] k, input logic [L_SEQ_W-1:0] a, input logic [L_SEQ_W-1:0] d);
        f_inwin = (L_SEQ_W'(k - a) < L_SEQ_W'(d - a));
    endfunction

    // ---------------------------------------------------------
    // FRQ -> AR
    // ---------------------------------------------------------
    logic                frq_full, frq_hv, frq_pop;
    logic [L_FRQ_W-1:0]  frq_head;
    logic                frq_head_wait_v;
    logic [L_SEQ_W-1:0]  frq_head_seq;
    logic [L_LINE_W-1:0] frq_head_line;
    logic                wait_clr_q;
    logic                ar_load, arvalid_q;
    logic [ADDR_WIDTH-1:0] araddr_q;
    logic [L_SEQ_W-1:0]  wb_ack_ptr_q;

    cache_fifo #(.WIDTH(L_FRQ_W), .DEPTH(N_MSHR)) frq_fifo_inst (
        .aclk, .aresetn,
        .push_valid(frq_push_valid), .push_data({frq_wait_v, frq_wait_seq, frq_line}), .full(frq_full),
        .head_valid(frq_hv), .head_data(frq_head), .pop(frq_pop),
        .count(), .count_next()
    );

    assign frq_full_o = frq_full;

    assign {frq_head_wait_v, frq_head_seq, frq_head_line} = frq_head;

    assign ar_load = frq_hv && (!frq_head_wait_v || wait_clr_q) && (!arvalid_q || m_axi_mem_arready);
    assign frq_pop = ar_load;

    // sticky wait: once the older write-back is acknowledged the wait never comes back
    always_ff @(posedge aclk) begin : wait_clr_reg
        if (!aresetn)                                                                   wait_clr_q <= 1'b0;
        else if (frq_pop)                                                               wait_clr_q <= 1'b0;
        else if (frq_hv && frq_head_wait_v && !f_inwin(frq_head_seq, wb_ack_ptr_q, wb_dec_ptr)) wait_clr_q <= 1'b1;
    end

    always_ff @(posedge aclk) begin : ar_reg
        if (!aresetn)                                     arvalid_q <= 1'b0;
        else if (ar_load)                                 arvalid_q <= 1'b1;
        else if (m_axi_mem_arready)                       arvalid_q <= 1'b0;
    end

    always_ff @(posedge aclk) begin : ar_addr_reg
        if (ar_load) araddr_q <= ADDR_WIDTH'({frq_head_line, {OFFSET_BITS{1'b0}}});
    end

    assign m_axi_mem_arvalid = arvalid_q;
    assign m_axi_mem_araddr  = araddr_q;
    assign m_axi_mem_arid    = ID_WIDTH'(2);
    assign m_axi_mem_arlen   = 8'(L_BPL - 1);
    assign m_axi_mem_arsize  = 3'd6;
    assign m_axi_mem_arburst = 2'b01;

    // ---------------------------------------------------------
    // R -> fill buffer
    // ---------------------------------------------------------
    logic                          fb_full, fb_push, rready_q;
    logic [$clog2(L_FB_DEPTH+1)-1:0] fb_cnt;

    assign fb_push = m_axi_mem_rvalid && rready_q;

    // FB storage: LUTRAM cache_fifo, or BRAM cache_bfifo in OOO mode above the threshold (doc §9)
    localparam bit L_FB_BRAM = OOO_EN && (L_FB_DEPTH > BUF_BRAM_TH);

    generate
    if (L_FB_BRAM) begin : gen_fb_bram
        cache_bfifo #(.WIDTH(DATA_WIDTH), .DEPTH(L_FB_DEPTH)) fb_fifo_inst (
            .aclk, .aresetn,
            .push_valid(fb_push), .push_data(m_axi_mem_rdata), .full(fb_full),
            .head_valid(fb_valid), .head_data(fb_data), .pop(fb_pop),
            .count(fb_cnt), .count_next()
        );
    end else begin : gen_fb_lut
        cache_fifo #(.WIDTH(DATA_WIDTH), .DEPTH(L_FB_DEPTH)) fb_fifo_inst (
            .aclk, .aresetn,
            .push_valid(fb_push), .push_data(m_axi_mem_rdata), .full(fb_full),
            .head_valid(fb_valid), .head_data(fb_data), .pop(fb_pop),
            .count(fb_cnt), .count_next()
        );
    end
    endgenerate

    assign fb_push_o = fb_push;
    assign fb_cnt_o  = fb_cnt;

    // registered ready with margin: ready for the next cycle only if two more beats fit
    always_ff @(posedge aclk) begin : rready_reg
        if (!aresetn) rready_q <= 1'b0;
        else          rready_q <= (($bits(fb_cnt)+1)'(fb_cnt) + ($bits(fb_cnt)+1)'(fb_push) <= ($bits(fb_cnt)+1)'(L_FB_DEPTH - 2));
    end

    assign m_axi_mem_rready = rready_q;

    // ---------------------------------------------------------
    // Write-back: address FIFO + data FIFO -> AW / W, B -> ack pointer
    // ---------------------------------------------------------
    logic                  wba_full, wba_hv, wba_pop;
    logic [L_LINE_W-1:0]   wba_head;
    logic                  wbd_full, wbd_hv, wbd_pop;
    logic [DATA_WIDTH:0]   wbd_head;
    logic [L_CNT_W-1:0]    lines_avail_q;        // complete lines buffered whose AW is not issued yet
    logic [L_CNT_W-1:0]    w_allowed_q;          // AWs issued whose W burst has not finished
    logic                  aw_load, awvalid_q, wlast_hs;
    logic [ADDR_WIDTH-1:0] awaddr_q;

    cache_fifo #(.WIDTH(L_LINE_W), .DEPTH(N_MSHR)) wba_fifo_inst (
        .aclk, .aresetn,
        .push_valid(wba_push_valid), .push_data(wba_line), .full(wba_full),
        .head_valid(wba_hv), .head_data(wba_head), .pop(wba_pop),
        .count(), .count_next()
    );

    // WBD storage: LUTRAM cache_fifo, or BRAM cache_bfifo in OOO mode above the threshold (doc §9)
    localparam bit L_WBD_BRAM = OOO_EN && (N_MSHR * L_BPL > BUF_BRAM_TH);

    generate
    if (L_WBD_BRAM) begin : gen_wbd_bram
        cache_bfifo #(.WIDTH(DATA_WIDTH + 1), .DEPTH(N_MSHR * L_BPL)) wbd_fifo_inst (
            .aclk, .aresetn,
            .push_valid(wbd_push_valid), .push_data({wbd_last, wbd_data}), .full(wbd_full),
            .head_valid(wbd_hv), .head_data(wbd_head), .pop(wbd_pop),
            .count(), .count_next()
        );
    end else begin : gen_wbd_lut
        cache_fifo #(.WIDTH(DATA_WIDTH + 1), .DEPTH(N_MSHR * L_BPL)) wbd_fifo_inst (
            .aclk, .aresetn,
            .push_valid(wbd_push_valid), .push_data({wbd_last, wbd_data}), .full(wbd_full),
            .head_valid(wbd_hv), .head_data(wbd_head), .pop(wbd_pop),
            .count(), .count_next()
        );
    end
    endgenerate

    // a line counts for the AW 3 cycles after its last beat in BRAM mode (the head shows 3 edges after the push)
    logic [2:0] wl_dly_q;
    logic       wl_push;
    always_ff @(posedge aclk) begin : wl_delay
        if (!aresetn) wl_dly_q <= '0;
        else          wl_dly_q <= {wl_dly_q[1:0], wbd_push_valid && wbd_last};
    end
    assign wl_push = L_WBD_BRAM ? wl_dly_q[2] : (wbd_push_valid && wbd_last);

    assign aw_load  = wba_hv && (lines_avail_q != '0) && (!awvalid_q || m_axi_mem_awready);
    assign wba_pop  = aw_load;

    always_ff @(posedge aclk) begin : aw_reg
        if (!aresetn)                    awvalid_q <= 1'b0;
        else if (aw_load)                awvalid_q <= 1'b1;
        else if (m_axi_mem_awready)      awvalid_q <= 1'b0;
    end

    always_ff @(posedge aclk) begin : aw_addr_reg
        if (aw_load) awaddr_q <= ADDR_WIDTH'({wba_head, {OFFSET_BITS{1'b0}}});
    end

    assign m_axi_mem_awvalid = awvalid_q;
    assign m_axi_mem_awaddr  = awaddr_q;
    assign m_axi_mem_awid    = ID_WIDTH'(1);
    assign m_axi_mem_awlen   = 8'(L_BPL - 1);
    assign m_axi_mem_awsize  = 3'd6;
    assign m_axi_mem_awburst = 2'b01;

    assign m_axi_mem_wvalid = wbd_hv && (w_allowed_q != '0);
    assign m_axi_mem_wdata  = wbd_head[DATA_WIDTH-1:0];
    assign m_axi_mem_wstrb  = '1;
    assign m_axi_mem_wlast  = wbd_head[DATA_WIDTH];
    assign wbd_pop          = m_axi_mem_wvalid && m_axi_mem_wready;
    assign wlast_hs         = wbd_pop && m_axi_mem_wlast;
    assign wbd_give         = wbd_pop;

    always_ff @(posedge aclk) begin : wb_counters
        if (!aresetn) begin
            lines_avail_q <= '0;
            w_allowed_q   <= '0;
        end else begin
            case ({wl_push, aw_load})
                2'b10:   lines_avail_q <= lines_avail_q + L_CNT_W'(1);
                2'b01:   lines_avail_q <= lines_avail_q - L_CNT_W'(1);
                default: ;
            endcase
            case ({aw_load, wlast_hs})
                2'b10:   w_allowed_q <= w_allowed_q + L_CNT_W'(1);
                2'b01:   w_allowed_q <= w_allowed_q - L_CNT_W'(1);
                default: ;
            endcase
        end
    end

    assign m_axi_mem_bready = 1'b1;
    assign wb_done          = m_axi_mem_bvalid && m_axi_mem_bready;

    always_ff @(posedge aclk) begin : ack_ptr_reg
        if (!aresetn)        wb_ack_ptr_q <= '0;
        else if (wb_done)    wb_ack_ptr_q <= wb_ack_ptr_q + L_SEQ_W'(1);
    end

    assign wb_ack_ptr = wb_ack_ptr_q;

`ifndef SYNTHESIS
    a_aw_needs_line: assert property (@(posedge aclk) disable iff (!aresetn) aw_load |-> (lines_avail_q != '0));
    a_lines_bound:   assert property (@(posedge aclk) disable iff (!aresetn) lines_avail_q <= L_CNT_W'(N_MSHR));
    a_w_after_aw:    assert property (@(posedge aclk) disable iff (!aresetn) m_axi_mem_wvalid |-> (w_allowed_q != '0));
    a_no_rresp_err:  assert property (@(posedge aclk) disable iff (!aresetn)
        (m_axi_mem_rvalid && m_axi_mem_rready) |-> (m_axi_mem_rresp == 2'b00 || m_axi_mem_rresp == 2'b01));
    a_no_bresp_err:  assert property (@(posedge aclk) disable iff (!aresetn)
        (m_axi_mem_bvalid && m_axi_mem_bready) |-> (m_axi_mem_bresp == 2'b00 || m_axi_mem_bresp == 2'b01));
    // outstanding write-backs stay inside the sequence window (inwin is unambiguous)
    a_wb_window:     assert property (@(posedge aclk) disable iff (!aresetn)
        OOO_EN || L_SEQ_W'(wb_dec_ptr - wb_ack_ptr_q) <= L_SEQ_W'(N_MSHR));
    a_fb_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) fb_push |-> !fb_full);
`endif

endmodule

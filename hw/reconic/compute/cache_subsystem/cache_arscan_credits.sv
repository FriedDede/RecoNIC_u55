`timescale 1ns / 1ps

// AR scan and credits of the OOO scheduler (doc/uarch_cache_v3.md §7.8, §7.9, §7.11 probes).
//   AR scan: ar_ptr walks the MQ scan RAM; a fill with a fill credit and a free FRQ slot is pushed to the FRQ
//            (line, wait_v, wait_seq), other entries are passed. The S3 push is used when the scan is at the tail.
//   Credits: rd / wr admission (S0), R FIFO (BPL per read grant, returned the next cycle with the unused beats,
//            1 per R pop), B FIFO (1 per write grant, 1 per B pop), write-back data (BPL per vd grant, 1 per W beat),
//            write-back ack (1 per vd grant, 1 per B handshake), fill (1 per FRQ push, 1 per fill retire).
//   fb_unclaimed: FB beats pushed and not claimed by a granted fill (+1 per fb_push, -BPL per fill grant).
module cache_arscan_credits #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned INDEX_BITS  = 9,
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_MSHR      = 16,
    parameter int unsigned N_MQ        = 64,
    parameter int unsigned N_WR        = 16,
    parameter int unsigned R_DEPTH     = 16,
    parameter int unsigned B_DEPTH     = 8,
    parameter int unsigned QW          = 8,                // ooo_q_t width (checked below)
    parameter int unsigned SCW         = 8,                // MQ scan entry width (checked below)
    parameter int unsigned FBW         = 10,               // fb_unclaimed width
    parameter int unsigned MQW         = 7,                // free-running MQ pointer width: clog2(N_MQ)+1
    parameter int unsigned SEQW        = 8,                // L_SEQ_W
    parameter int unsigned LINEW       = 26                // L_LINE_W
)(
    input  logic                  aclk,
    input  logic                  aresetn,

    // ---------------- S0 accepts (cache_filter) ----------------
    input  logic                  accept_ar,
    input  logic                  accept_aw,

    // ---------------- grants (cache_arb) ----------------
    input  logic                  gnt_v,
    input  logic [QW-1:0]         gnt_pl,
    input  logic                  mq_pop,

    // ---------------- beat module / memory side pulses ----------------
    input  logic                  r_pop,              // R FIFO pop (1 beat)
    input  logic                  b_pop,              // B FIFO pop
    input  logic                  fill_retire,        // last FB beat of a fill popped
    input  logic                  wbd_beat,           // one write-back data beat left on m_axi_mem W
    input  logic                  b_hs,               // m_axi_mem B handshake (write-back ack)
    input  logic                  frq_full,
    input  logic                  fb_push,            // one FB beat written

    // ---------------- MQ (cache_queues) ----------------
    input  logic [MQW-1:0]        mq_head_ptr,
    input  logic [MQW-1:0]        mq_tail_ptr,
    input  logic                  push_mq_v,          // S3 MQ push (scan bypass)
    input  logic [SCW-1:0]        scan_data,          // entry at scan_addr (bypass included)
    output logic [MQW-1:0]        scan_addr,

    // ---------------- S3 (for probes) ----------------
    input  logic                  s3_v,
    input  logic                  s3_fill,
    input  logic                  s3_vd,

    // ---------------- credit flags (to cache_arb and cache_filter) ----------------
    output logic                  rd_ok,
    output logic                  wr_ok,
    output logic                  r_ok,
    output logic                  b_ok,
    output logic                  wbd_ok,
    output logic                  wbc_ok,
    output logic [FBW-1:0]        fb_unc,

    // ---------------- FRQ push (cache_mem_if) ----------------
    output logic                  frq_push_v,
    output logic [LINEW-1:0]      frq_line,
    output logic                  frq_wait_v,
    output logic [SEQW-1:0]       frq_wait_seq,

    // ---------------- probes ----------------
    output logic [$clog2(N_MQ+1)-1:0] rob_cnt,        // rd_cnt + wr_cnt (admitted, not granted)
    output logic [$clog2(N_MSHR+1)-1:0] fills_out,    // N_MSHR - fill_cred
    output logic [$clog2(N_MSHR+1)-1:0] wb_out,       // N_MSHR - wbc_cred
    output logic [7:0]            fills_adm,
    output logic [7:0]            wb_adm
);

    `include "cache_ooo_qt.svh"
    localparam int unsigned N_RD   = N_MQ - N_WR;
    localparam int unsigned RDW    = $clog2(N_RD + 1);
    localparam int unsigned WRW    = $clog2(N_WR + 1);
    localparam int unsigned MCW    = $clog2(N_MSHR + 1);
    localparam int unsigned RCW    = $clog2(R_DEPTH + 1);
    localparam int unsigned BCW    = $clog2(B_DEPTH + 1);
    localparam int unsigned WDW    = $clog2(N_MSHR * L_BPL + 1);
    localparam int unsigned FBL    = $clog2(N_MSHR * L_BPL) + 2;
    localparam int unsigned CNTW   = $clog2(N_MQ + 1);

`ifndef SYNTHESIS
    initial begin
        assert (FBW == FBL) else $fatal(1, "cache_arscan_credits: FBW=%0d != %0d", FBW, FBL);
        assert (LINEW == L_LINE_W && SEQW == L_SEQ_W && SCW == L_SCAN_W)
            else $fatal(1, "cache_arscan_credits: port widths do not match the shared layout");
        assert (MQW == $clog2(N_MQ) + 1) else $fatal(1, "cache_arscan_credits: MQW");
    end
`endif

    // Payload view of the granted entry (shared layout, cache_ooo_qt.svh)
    ooo_q_t gp;
    assign gp = ooo_q_t'(gnt_pl);

    // ---------------------------------------------------------
    // Grant events
    // ---------------------------------------------------------
    logic rd_gnt, wr_gnt, vd_gnt, fill_gnt;
    assign rd_gnt   = gnt_v && !gp.is_wr;
    assign wr_gnt   = gnt_v &&  gp.is_wr;
    assign vd_gnt   = gnt_v &&  gp.vd;
    assign fill_gnt = gnt_v &&  gp.fill;

    // ---------------------------------------------------------
    // AR scan (§7.8)
    // ---------------------------------------------------------
    logic [MQW-1:0] ar_ptr_q, ar_ptr_d;
    logic           entry_ok, ent_fill, scan_push, scan_adv;
    logic [MCW-1:0] fill_cred_q, fill_cred_d;
    logic           fill_avail;

    assign entry_ok  = (ar_ptr_q != mq_tail_ptr) || push_mq_v;
    assign ent_fill  = scan_data[SC_FILL];
    assign fill_avail = (fill_cred_q != '0) && !frq_full;
    assign scan_push = entry_ok && ent_fill && fill_avail;
    assign scan_adv  = entry_ok && (!ent_fill || fill_avail);

    always_comb begin : ar_scan_next
        ar_ptr_d = ar_ptr_q;
        if (scan_adv || (mq_pop && (ar_ptr_q == mq_head_ptr))) ar_ptr_d = ar_ptr_q + MQW'(1);
    end

    always_ff @(posedge aclk) begin : ar_scan_reg
        if (!aresetn) ar_ptr_q <= '0;
        else          ar_ptr_q <= ar_ptr_d;
    end

    assign scan_addr   = ar_ptr_q;
    assign frq_push_v = scan_push;
    assign frq_line    = scan_data[SC_LINE_LSB +: L_LINE_W];
    assign frq_wait_v  = scan_data[SC_WAITV];
    assign frq_wait_seq = scan_data[L_SEQ_W-1:0];

    // ---------------------------------------------------------
    // Credit counters (next state) and registered flags
    // ---------------------------------------------------------
    logic [RDW-1:0] rd_cnt_q, rd_cnt_d;
    logic [WRW-1:0] wr_cnt_q, wr_cnt_d;
    logic [RCW-1:0] r_cred_q, r_cred_d, r_ret_q, r_ret_d;
    logic [BCW-1:0] b_cred_q, b_cred_d;
    logic [WDW-1:0] wbd_cred_q, wbd_cred_d;
    logic [MCW-1:0] wbc_cred_q, wbc_cred_d;
    logic [FBW-1:0] fb_unc_q, fb_unc_d;
    logic [RDW-1:0] rd_ret_beats_w;
    logic [7:0]     fills_adm_q, fills_adm_d, wb_adm_q, wb_adm_d;
    logic           rd_ok_q, wr_ok_q, r_ok_q, b_ok_q, wbd_ok_q, wbc_ok_q;
    logic [L_BB:0]  rbeats;

    always_comb begin : credit_next
        rd_cnt_d   = rd_cnt_q + RDW'(accept_ar) - RDW'(rd_gnt);
        wr_cnt_d   = wr_cnt_q + WRW'(accept_aw) - WRW'(wr_gnt);
        // R beats of the granted read: hi - lo + 1 (the R FIFO pushes one beat per line beat in [lo, hi])
        rbeats     = (L_BB+1)'(gp.hi - gp.lo) + (L_BB+1)'(1);
        r_ret_d    = rd_gnt ? RCW'(L_BPL) - RCW'(rbeats) : '0;
        r_cred_d   = r_cred_q - (rd_gnt ? RCW'(L_BPL) : '0) + (r_pop ? RCW'(1) : '0) + r_ret_q;
        b_cred_d   = b_cred_q - (wr_gnt ? BCW'(1) : '0) + (b_pop ? BCW'(1) : '0);
        wbd_cred_d = wbd_cred_q - (vd_gnt ? WDW'(L_BPL) : '0) + (wbd_beat ? WDW'(1) : '0);
        wbc_cred_d = wbc_cred_q - (vd_gnt ? MCW'(1) : '0) + (b_hs ? MCW'(1) : '0);
        fb_unc_d   = fb_unc_q + (fb_push ? FBW'(1) : '0) - (fill_gnt ? FBW'(L_BPL) : '0);
        fill_cred_d = fill_cred_q - (scan_push ? MCW'(1) : '0) + (fill_retire ? MCW'(1) : '0);
        fills_adm_d = fills_adm_q + ((accept_ar || accept_aw) ? 8'd1 : 8'd0)
                    - ((s3_v && !s3_fill) ? 8'd1 : 8'd0) - (fill_retire ? 8'd1 : 8'd0);
        wb_adm_d    = wb_adm_q + ((accept_ar || accept_aw) ? 8'd1 : 8'd0)
                    - ((s3_v && !s3_vd) ? 8'd1 : 8'd0) - (b_hs ? 8'd1 : 8'd0);
    end

    always_ff @(posedge aclk) begin : credit_reg
        if (!aresetn) begin
            rd_cnt_q    <= '0;
            wr_cnt_q    <= '0;
            r_cred_q    <= RCW'(R_DEPTH);
            r_ret_q     <= '0;
            b_cred_q    <= BCW'(B_DEPTH);
            wbd_cred_q  <= WDW'(N_MSHR * L_BPL);
            wbc_cred_q  <= MCW'(N_MSHR);
            fill_cred_q <= MCW'(N_MSHR);
            fb_unc_q    <= '0;
            fills_adm_q <= '0;
            wb_adm_q    <= '0;
            rd_ok_q     <= 1'b1;
            wr_ok_q     <= 1'b1;
            r_ok_q      <= 1'b1;
            b_ok_q      <= 1'b1;
            wbd_ok_q    <= 1'b1;
            wbc_ok_q    <= 1'b1;
        end else begin
            rd_cnt_q    <= rd_cnt_d;
            wr_cnt_q    <= wr_cnt_d;
            r_cred_q    <= r_cred_d;
            r_ret_q     <= r_ret_d;
            b_cred_q    <= b_cred_d;
            wbd_cred_q  <= wbd_cred_d;
            wbc_cred_q  <= wbc_cred_d;
            fill_cred_q <= fill_cred_d;
            fb_unc_q    <= fb_unc_d;
            fills_adm_q <= fills_adm_d;
            wb_adm_q    <= wb_adm_d;
            rd_ok_q     <= (rd_cnt_d < RDW'(N_RD));
            wr_ok_q     <= (wr_cnt_d < WRW'(N_WR));
            r_ok_q      <= (r_cred_d >= RCW'(L_BPL));
            b_ok_q      <= (b_cred_d >= BCW'(1));
            wbd_ok_q    <= (wbd_cred_d >= WDW'(L_BPL));
            wbc_ok_q    <= (wbc_cred_d >= MCW'(1));
        end
    end

    assign rd_ok  = rd_ok_q;
    assign wr_ok  = wr_ok_q;
    assign r_ok   = r_ok_q;
    assign b_ok   = b_ok_q;
    assign wbd_ok = wbd_ok_q;
    assign wbc_ok = wbc_ok_q;
    assign fb_unc = fb_unc_q;

    assign rob_cnt   = CNTW'(rd_cnt_q) + CNTW'(wr_cnt_q);
    assign fills_out = MCW'(N_MSHR) - fill_cred_q;
    assign wb_out    = MCW'(N_MSHR) - wbc_cred_q;
    assign fills_adm = fills_adm_q;
    assign wb_adm    = wb_adm_q;

`ifndef SYNTHESIS
    // §12 SVAs: credits in range, admission bounds, scan window, a fill grant has a fill credit history
    a_rd_cnt_bound: assert property (@(posedge aclk) disable iff (!aresetn) rd_cnt_q <= RDW'(N_RD));
    a_wr_cnt_bound: assert property (@(posedge aclk) disable iff (!aresetn) wr_cnt_q <= WRW'(N_WR));
    a_r_cred_bound: assert property (@(posedge aclk) disable iff (!aresetn) r_cred_q <= RCW'(R_DEPTH));
    a_b_cred_bound: assert property (@(posedge aclk) disable iff (!aresetn) b_cred_q <= BCW'(B_DEPTH));
    a_wbc_bound:    assert property (@(posedge aclk) disable iff (!aresetn) wbc_cred_q <= MCW'(N_MSHR));
    a_fill_bound:   assert property (@(posedge aclk) disable iff (!aresetn) fill_cred_q <= MCW'(N_MSHR));
    a_r_grant_fits: assert property (@(posedge aclk) disable iff (!aresetn) rd_gnt |-> (r_cred_q >= RCW'(L_BPL)));
    a_b_grant_fits: assert property (@(posedge aclk) disable iff (!aresetn) wr_gnt |-> (b_cred_q >= BCW'(1)));
    a_wbd_grant_fits: assert property (@(posedge aclk) disable iff (!aresetn) vd_gnt |-> (wbd_cred_q >= WDW'(L_BPL)));
    a_wbc_grant_fits: assert property (@(posedge aclk) disable iff (!aresetn) vd_gnt |-> (wbc_cred_q >= MCW'(1)));
    a_fill_grant_fb: assert property (@(posedge aclk) disable iff (!aresetn) fill_gnt |-> ($signed(fb_unc_q) > 0 || fb_push));
    a_ar_ptr_window: assert property (@(posedge aclk) disable iff (!aresetn)
        (MQW'(mq_tail_ptr - ar_ptr_q) <= MQW'(N_MQ)));
`endif

endmodule

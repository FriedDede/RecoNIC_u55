`timescale 1ns / 1ps

// Grant stage of the OOO scheduler (doc/uarch_cache_v3.md §7.6): eligibility of the MQ / RH / WH heads, oldest-first
// grant (gseq), the S3 direct path (lowest priority, only when no head is eligible) and the one-entry nxt_q
// look-ahead between the arbiter and the beat module's cur register.
//   grant_q = !nxt_v_q (registered): a grant pops its head, or fills nxt_q, or goes straight to cur (iss_take).
// Oldest-first: an eligible head X is granted when no other eligible head is older (f_older). The compare is
// modulo 2^GSEQ_W; for a difference of exactly 2^(GSEQ_W-1) the queue index breaks the tie, and if the three
// eligible heads form a modular cycle (no head is older than the other two) the fixed order MQ > RH > WH is used.
// This only affects which eligible head goes first (fairness); no ordering requirement depends on it (§7.10).
module cache_arb #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned INDEX_BITS  = 9,
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_MSHR      = 16,
    parameter int unsigned N_MQ        = 64,
    parameter int unsigned N_WR        = 16,
    parameter int unsigned QW          = 8,                // ooo_q_t width (checked below)
    parameter int unsigned FBW         = 10,               // fb_unclaimed width: clog2(N_MSHR*BPL) + 2
    parameter int unsigned GW          = 16                // gseq width (= GSEQ_W, checked below)
)(
    input  logic                  aclk,
    input  logic                  aresetn,

    // ---------------- queue heads (cache_queues) ----------------
    input  logic [QW-1:0]         mq_h,
    input  logic [QW-1:0]         rh_h,
    input  logic [QW-1:0]         wh_h,
    input  logic                  mq_hv,
    input  logic                  rh_hv,
    input  logic                  wh_hv,
    input  logic                  rh_empty,
    input  logic                  wh_empty,
    input  logic                  nzRM,
    input  logic                  nzWM,
    input  logic                  nzRW,
    input  logic                  nzWR,

    // ---------------- credits (cache_arscan_credits) ----------------
    input  logic                  r_ok,
    input  logic                  b_ok,
    input  logic                  wbd_ok,
    input  logic                  wbc_ok,
    input  logic [FBW-1:0]        fb_unclaimed,       // signed
    input  logic                  fb_push,

    // ---------------- S3 candidate (cache_route) ----------------
    input  logic                  s3_v,
    input  logic                  s3_is_wr,
    input  logic                  s3_route_mq,
    input  logic                  s3_wR,
    input  logic                  s3_wW,
    input  logic [QW-1:0]         s3_pl,

    // ---------------- beat module ----------------
    input  logic                  iss_take,
    output logic                  iss_valid,
    output logic [QW-1:0]         iss_data,
    output logic [1:0]            iss_src,            // queue of the issued entry: 0 none / direct, 1 RH, 2 WH, 3 MQ
    output logic                  iss_direct,         // the issued entry came from the S3 direct path

    // ---------------- outputs ----------------
    output logic [2:0]            pop_v,              // [0] MQ, [1] RH, [2] WH
    output logic                  direct,
    output logic                  gnt_v,              // a grant (pop or direct) this cycle
    output logic [QW-1:0]         gnt_pl,
    output logic                  nxt_v_q,
    output logic [GW-1:0]         nxt_gseq
);

    `include "cache_ooo_qt.svh"

`ifndef SYNTHESIS
    initial begin
        assert (L_QW == QW) else $fatal(1, "cache_arb: QW=%0d != ooo_q_t width %0d", QW, L_QW);
        assert (GSEQ_W == GW) else $fatal(1, "cache_arb: GW=%0d != GSEQ_W %0d", GW, GSEQ_W);
    end
`endif

    ooo_q_t mq_x, rh_x, wh_x, s3_x;
    assign mq_x = ooo_q_t'(mq_h);
    assign rh_x = ooo_q_t'(rh_h);
    assign wh_x = ooo_q_t'(wh_h);
    assign s3_x = ooo_q_t'(s3_pl);

    // a is older than b (fixed priority index pa / pb breaks the exact half-window tie)
    function automatic logic f_older(input logic [GSEQ_W-1:0] a, input logic [GSEQ_W-1:0] b, input int unsigned pa, input int unsigned pb);
        logic [GSEQ_W-1:0] d;
        d = a - b;
        if (d == GSEQ_W'(1) << (GSEQ_W - 1)) return (pa < pb);
        return ($signed(d) < 0);
    endfunction

    // ---------------------------------------------------------
    // Eligibility (§7.6)
    // ---------------------------------------------------------
    logic fb_pos, fb_zero, el_M, el_R, el_W;
    assign fb_pos  = ($signed(fb_unclaimed) > 0);
    assign fb_zero = (fb_unclaimed == '0);

    assign el_M = mq_hv && (!mq_x.wR || nzRM) && (!mq_x.wW || nzWM)
               && (mq_x.is_wr ? b_ok : r_ok)
               && (!mq_x.vd || (wbd_ok && wbc_ok))
               && (!mq_x.fill || fb_pos || (fb_zero && fb_push));
    assign el_R = rh_hv && (!rh_x.wW || nzWR) && r_ok;
    assign el_W = wh_hv && (!wh_x.wR || nzRW) && b_ok;

    // ---------------------------------------------------------
    // Oldest-first grant
    // ---------------------------------------------------------
    logic beat_M, beat_R, beat_W;     // some other eligible head is older
    logic strict_M, strict_R, strict_W, any_strict;
    logic g_M, g_R, g_W;

    assign beat_M = (el_R && f_older(rh_x.gseq, mq_x.gseq, 1, 0)) || (el_W && f_older(wh_x.gseq, mq_x.gseq, 2, 0));
    assign beat_R = (el_M && f_older(mq_x.gseq, rh_x.gseq, 0, 1)) || (el_W && f_older(wh_x.gseq, rh_x.gseq, 2, 1));
    assign beat_W = (el_M && f_older(mq_x.gseq, wh_x.gseq, 0, 2)) || (el_R && f_older(rh_x.gseq, wh_x.gseq, 1, 2));

    assign strict_M = el_M && !beat_M;
    assign strict_R = el_R && !beat_R;
    assign strict_W = el_W && !beat_W;
    assign any_strict = strict_M || strict_R || strict_W;

    // modular cycle among the eligible heads: fixed order
    assign g_M = any_strict ? strict_M : el_M;
    assign g_R = any_strict ? strict_R : (el_R && !el_M);
    assign g_W = any_strict ? strict_W : (el_W && !el_M && !el_R);

    logic grant_q;
    assign grant_q = !nxt_v_q;

    assign pop_v[0] = g_M && grant_q;
    assign pop_v[1] = g_R && grant_q;
    assign pop_v[2] = g_W && grant_q;

    // S3 direct path: no eligible head, target queue empty, no waits, credit for the direction (§7.6)
    logic tgt_empty;
    assign tgt_empty = s3_is_wr ? wh_empty : rh_empty;
    assign direct    = grant_q && s3_v && !s3_route_mq && tgt_empty && !s3_wR && !s3_wW
                    && !(el_M || el_R || el_W) && (s3_is_wr ? b_ok : r_ok);

    logic [1:0] src_now, nxt_src_q;
    logic       nxt_dir_q;
    logic gnt_any;
    assign gnt_any = (pop_v != 3'b000) || direct;
    assign gnt_v   = gnt_any;

    logic [QW-1:0] head_mux;
    assign head_mux = ({QW{g_M}} & mq_h) | ({QW{g_R}} & rh_h) | ({QW{g_W}} & wh_h);
    assign gnt_pl   = direct ? s3_pl : head_mux;
    assign src_now  = g_M ? 2'd3 : (g_R ? 2'd1 : (g_W ? 2'd2 : 2'd0));   // g_X are 0 when direct

    // ---------------------------------------------------------
    // nxt_q look-ahead (§7.6): a grant goes to nxt_q unless the beat module takes it now (bypass)
    // ---------------------------------------------------------
    logic [QW-1:0] nxt_q;

    assign iss_valid = nxt_v_q || gnt_any;
    assign iss_data  = nxt_v_q ? nxt_q : gnt_pl;
    assign iss_src    = nxt_v_q ? nxt_src_q : src_now;
    assign iss_direct = nxt_v_q ? nxt_dir_q : direct;

    always_ff @(posedge aclk) begin : nxt_meta_reg
        if (!iss_take) begin nxt_src_q <= iss_src; nxt_dir_q <= iss_direct; end
    end

    always_ff @(posedge aclk) begin : nxt_reg
        if (!iss_take) nxt_q <= iss_data;
    end

    always_ff @(posedge aclk) begin : nxt_v_reg
        if (!aresetn) nxt_v_q <= 1'b0;
        else          nxt_v_q <= iss_valid && !iss_take;
    end

    ooo_q_t nxt_x;
    assign nxt_x    = ooo_q_t'(nxt_q);
    assign nxt_gseq = nxt_x.gseq;

`ifndef SYNTHESIS
    // one grant per cycle, a direct entry pops nothing, a grant needs an empty nxt slot (§7.12)
    a_one_grant: assert property (@(posedge aclk) disable iff (!aresetn) $onehot0({g_M, g_R, g_W}));
    a_direct_no_pop: assert property (@(posedge aclk) disable iff (!aresetn) direct |-> (pop_v == 3'b000));
    a_gnt_needs_grant_q: assert property (@(posedge aclk) disable iff (!aresetn) gnt_any |-> !nxt_v_q);
    a_pop_needs_nz: assert property (@(posedge aclk) disable iff (!aresetn)
        pop_v[0] |-> (!mq_x.wR || nzRM) && (!mq_x.wW || nzWM));
    a_pop_fill_data: assert property (@(posedge aclk) disable iff (!aresetn)
        (pop_v[0] && mq_x.fill) |-> (fb_pos || (fb_zero && fb_push)));
`endif

endmodule

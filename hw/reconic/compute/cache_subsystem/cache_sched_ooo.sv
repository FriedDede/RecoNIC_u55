`timescale 1ns / 1ps

// Out-of-order scheduler of the lane cache (doc/uarch_cache_v3.md §0, §2, §7.0): structural wrapper.
//   cache_route          S1-S3 lookup side: pend tables, CAM compares, id counts, fences, routing, S3 payload, gseq
//   cache_queues         MQ (N_MQ) + MQ scan RAM, RH / WH (N_HQ): in-order queues, CAM keys, fence flags, releases
//   cache_arb            eligibility, oldest-first grant, S3 direct path, nxt_q look-ahead
//   cache_arscan_credits AR scan to the FRQ, admission / resource credits, fb_unclaimed, probe counters
// The beat module (cur_q, data array, R/B FIFOs, write-back push: cache_beat_ooo) consumes iss_valid / iss_data.
module cache_sched_ooo #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 7,                 // L = 128
    parameter int unsigned INDEX_BITS  = 6,                 // 32 KB, 4 ways, L = 128: 64 sets
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_MSHR      = 16,
    parameter int unsigned N_MQ        = 64,
    parameter int unsigned N_HQ        = 8,
    parameter int unsigned N_WR        = 16,
    parameter int unsigned R_DEPTH     = 16,
    parameter int unsigned B_DEPTH     = 8,
    // derived port widths (cache_ooo_pkg)
    parameter int unsigned BBW   = cache_ooo_pkg::f_bb(OFFSET_BITS, DATA_WIDTH),
    parameter int unsigned BPL   = cache_ooo_pkg::f_bpl(OFFSET_BITS, DATA_WIDTH),
    parameter int unsigned TBW   = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
    parameter int unsigned LINEW = ADDR_WIDTH - OFFSET_BITS,
    parameter int unsigned WAYW  = cache_ooo_pkg::f_wayw(WAYS),
    parameter int unsigned SEQW  = cache_ooo_pkg::f_seqw(N_MQ, N_MSHR),
    parameter int unsigned WSW   = cache_ooo_pkg::f_wsw(N_WR),
    parameter int unsigned QW    = cache_ooo_pkg::f_qw(ID_WIDTH, INDEX_BITS, TBW, BBW, WAYW, SEQW, WSW),
    parameter int unsigned SCW   = cache_ooo_pkg::f_scw(LINEW, SEQW),
    parameter int unsigned FBW   = cache_ooo_pkg::f_fbw(N_MSHR, BPL),
    parameter int unsigned MQW   = $clog2(N_MQ) + 1,
    parameter int unsigned GW    = 16
)(
    input  logic                       aclk,
    input  logic                       aresetn,

    // ---------------- S0 (cache_filter) ----------------
    input  logic                       accept_ar,           // AR accepted this cycle (admission)
    input  logic                       accept_aw,           // AW accepted this cycle (admission)
    output logic                       rd_ok,               // read admission available (registered)
    output logic                       wr_ok,               // write admission available (registered)
    output logic                       sched_init_done,     // init walk done: S0 may accept

    // ---------------- S1 (cache_filter) ----------------
    input  logic [3:0][INDEX_BITS-1:0] lk1_set,             // set replicas: 0,1 pend ways; 2 RH CAM; 3 WH CAM
    output logic [WAYS-1:0]            pend_s1,             // pending slot per way (registered by cache_filter)

    // ---------------- S2 (cache_filter) ----------------
    input  logic                       s2_is_wr,
    input  logic [ID_WIDTH-1:0]        s2_id,

    // ---------------- S3 (cache_filter) ----------------
    input  logic                       s3_v,
    input  logic                       s3_is_wr,
    input  logic                       s3_plast,
    input  logic [ID_WIDTH-1:0]        s3_id,
    input  logic [INDEX_BITS-1:0]      s3_set,
    input  logic [TBW-1:0]             s3_tag,
    input  logic [TBW-1:0]             s3_vtag,
    input  logic [WAYW-1:0]            s3_way,
    input  logic                       s3_hit,
    input  logic                       s3_phit,
    input  logic                       s3_fill,
    input  logic                       s3_fullw,
    input  logic                       s3_vd,
    input  logic                       s3_vp,
    input  logic [BBW-1:0]             s3_lo,
    input  logic [BBW-1:0]             s3_hi,
    input  logic [SEQW-1:0]            s3_k1,
    input  logic [SEQW-1:0]            s3_dec_b,
    input  logic [WSW-1:0]             s3_wslot,
    input  logic [SEQW-1:0]            wb_ack_ptr,

    // ---------------- memory side (cache_mem_if) ----------------
    output logic                       frq_push_v,
    output logic [LINEW-1:0]           frq_line,
    output logic                       frq_wait_v,
    output logic [SEQW-1:0]            frq_wait_seq,
    input  logic                       frq_full,
    input  logic                       fb_push,             // FB beat written
    input  logic                       wbd_beat,            // write-back data beat drained (W)
    input  logic                       b_hs,                // write-back B handshake

    // ---------------- beat module (cache_beat_ooo) ----------------
    input  logic                       iss_take,            // beat module takes iss_data this cycle
    input  logic                       cur_busy,            // beat module cur register holds an entry (probe: fence_cov)
    output logic                       iss_valid,
    output logic [QW-1:0]              iss_data,
    input  logic                       r_pop,               // R FIFO pop
    input  logic                       b_pop,               // B FIFO pop
    input  logic                       fill_retire,         // fill entry consumed (last FB beat)

    // ---------------- probes ----------------
    output logic [$clog2(N_MQ+1)-1:0]  mq_cnt,
    output logic [$clog2(N_HQ+1)-1:0]  rh_cnt,
    output logic [$clog2(N_HQ+1)-1:0]  wh_cnt,
    output logic [1:0]                 s3_route,            // 0 none, 1 RH, 2 WH, 3 MQ
    output logic                       s3_direct,           // the S3 entry takes the direct path (not pushed); probe
    output logic [GW-1:0]              gseq,
    output logic                       nxt_v_q,
    output logic [GW-1:0]              nxt_gseq,
    output logic [MQW-1:0]             ar_ptr,
    output logic [$clog2(N_MQ+1)-1:0]  rob_cnt,
    output logic [$clog2(N_MSHR+1)-1:0] fills_out,
    output logic [$clog2(N_MSHR+1)-1:0] wb_out,
    output logic [7:0]                 fills_adm,
    output logic [7:0]                 wb_adm,
    // simulation probes (hit-path counters forwarded from cache_route; 0 in synthesis)
    output int unsigned                cnt_hit_direct,
    output int unsigned                cnt_hit_hq,
    output int unsigned                cnt_hit_mq_phit,
    output int unsigned                cnt_hit_mq_id,
    output int unsigned                cnt_hit_mq_full,
    output int unsigned                cnt_hit_not_direct,
    output int unsigned                cnt_hit_mq_id_parked_pend,
    output logic [8:0]                 fence_cov,          // fence corner pulses (§17), bit order = FENCE_COV_NAMES (see assign)
    // grant event at the beat handshake (iss_valid && iss_take); fields of the granted payload (cache_ooo_qt.svh)
    output logic                       gnt_valid,
    output logic [GW-1:0]              gnt_gseq,
    output logic [ID_WIDTH-1:0]        gnt_id,
    output logic                       gnt_is_wr,
    output logic                       gnt_fill,
    output logic                       gnt_vd,
    output logic [INDEX_BITS-1:0]      gnt_set,
    output logic [WAYW-1:0]            gnt_way,
    output logic [1:0]                 gnt_src,            // queue of the granted entry: 0 none / direct, 1 RH, 2 WH, 3 MQ
    output logic                       gnt_direct          // the granted entry came from the S3 direct path
);

    // ---------------------------------------------------------
    // Parameter checks (doc/uarch_cache_v3.md §1)
    // ---------------------------------------------------------
`ifndef SYNTHESIS
    initial begin
        assert (N_MSHR >= 2 && N_MSHR <= 64) else $fatal(1, "cache_sched_ooo: N_MSHR=%0d outside [2,64]", N_MSHR);
        assert (N_MSHR <= N_MQ) else $fatal(1, "cache_sched_ooo: N_MSHR=%0d > N_MQ=%0d", N_MSHR, N_MQ);
        assert (N_MQ <= 64) else $fatal(1, "cache_sched_ooo: N_MQ=%0d > 64", N_MQ);
        assert ((N_MQ & (N_MQ - 1)) == 0 && N_MQ >= 2) else $fatal(1, "cache_sched_ooo: N_MQ=%0d not a power of two", N_MQ);
        assert ((N_HQ & (N_HQ - 1)) == 0 && N_HQ >= 2) else $fatal(1, "cache_sched_ooo: N_HQ=%0d not a power of two", N_HQ);
        assert ((N_WR & (N_WR - 1)) == 0 && N_WR >= 2) else $fatal(1, "cache_sched_ooo: N_WR=%0d not a power of two", N_WR);
        assert (N_WR < N_MQ) else $fatal(1, "cache_sched_ooo: N_WR=%0d >= N_MQ=%0d", N_WR, N_MQ);
        assert (ID_WIDTH <= 5) else $fatal(1, "cache_sched_ooo: ID_WIDTH=%0d > 5", ID_WIDTH);
        assert (WAYS == 1 || WAYS == 2 || WAYS == 4 || WAYS == 8) else $fatal(1, "cache_sched_ooo: WAYS=%0d", WAYS);
        assert (R_DEPTH >= BPL) else $fatal(1, "cache_sched_ooo: R_DEPTH=%0d < BPL=%0d", R_DEPTH, BPL);
        assert (N_MQ + N_MSHR <= 2 ** (SEQW - 1)) else $fatal(1, "cache_sched_ooo: N_MQ + N_MSHR > 2^(SEQW-1)");
    end
`endif

`include "cache_ooo_qt.svh"

    // ---------------------------------------------------------
    // Internal wires
    // ---------------------------------------------------------
    logic                    mq_pop;
    logic [2:0]              pop_v;
    logic                    direct;
    logic [QW-1:0]           mq_h, rh_h, wh_h, s3_pl, gnt_pl;
    logic                    mq_hv, rh_hv, wh_hv, rh_empty, wh_empty, mq_full, rh_full, wh_full;
    logic                    nzRM, nzRW, nzWM, nzWR;
    logic [N_HQ-1:0][INDEX_BITS-1:0] rh_ks, wh_ks;
    logic [N_HQ-1:0][((WAYS > 1) ? $clog2(WAYS) : 1)-1:0] rh_kw, wh_kw;
    logic [N_HQ-1:0][ID_WIDTH-1:0]   rh_kid, wh_kid;
    logic [N_HQ-1:0]         rh_val, wh_val;
    logic [$clog2(N_HQ)-1:0] rh_wr, rh_tail, wh_wr, wh_tail;
    logic                    rh_tail_fRM, rh_tail_fRW, wh_tail_fWM, wh_tail_fWR;
    logic                    push_mq_v, push_rh_v, push_wh_v;
    logic [QW-1:0]           push_d;
    logic [SCW-1:0]          push_scan_d, scan_data;
    logic [3:0]              flag_set;
    logic [MQW-1:0]          mq_head_ptr, mq_tail_ptr, ar_ptr_w;
    logic                    s3_route_mq, s3_wR, s3_wW;
    logic                    r_ok, b_ok, wbd_ok, wbc_ok;
    logic [FBW-1:0]          fb_unc;
    logic                    gnt_v;
    logic [3:0]              hq_af, hq_pf;
    logic                    fc_flag_pop, fc_rel_nhq;
    logic [4:0]              fc_route;
    logic [1:0]              iss_src;
    logic                    iss_direct;

    assign mq_pop = pop_v[0];

    // ---------------------------------------------------------
    // Probes
    // ---------------------------------------------------------
`ifndef SYNTHESIS
    assign cnt_hit_direct            = route_inst.cnt_hit_direct;
    assign cnt_hit_hq                = route_inst.cnt_hit_hq;
    assign cnt_hit_mq_phit           = route_inst.cnt_hit_mq_phit;
    assign cnt_hit_mq_id             = route_inst.cnt_hit_mq_id;
    assign cnt_hit_mq_full           = route_inst.cnt_hit_mq_full;
    assign cnt_hit_not_direct        = route_inst.cnt_hit_not_direct;
    assign cnt_hit_mq_id_parked_pend = route_inst.cnt_hit_mq_id_parked_pend;
`else
    assign cnt_hit_direct            = '0;
    assign cnt_hit_hq                = '0;
    assign cnt_hit_mq_phit           = '0;
    assign cnt_hit_mq_id             = '0;
    assign cnt_hit_mq_full           = '0;
    assign cnt_hit_not_direct        = '0;
    assign cnt_hit_mq_id_parked_pend = '0;
`endif
    // fence corner cover points (§17), 1-cycle pulses; bit order = FENCE_COV_NAMES in tb/tb_cache_subsystem_ooo.svh
    //   [0] flag_set_on_popping_tail           cache_queues: a flag is set on a tail that pops this cycle
    //   [1] coverage_rule_taken                cache_route: wait needed toward B, B's tail already flagged (wait suppressed)
    //   [2] coverage_rule_not_taken_tail_moved cache_route: wait needed, tail not flagged, an older flag on B still pending
    //   [3] waiter_after_earlier_waiter_popped cache_route: wait needed, tail not flagged, no flag pending, a flagged waiter popped since the last flag set on B
    //   [4] release_counter_at_N_HQ            cache_queues: a release counter reaches N_HQ
    //   [5] s3_full_empty_after_push_RH        cache_route: S3 read decision with RH full or empty, RH push in the previous cycle
    //   [6] s3_full_empty_after_push_WH        cache_route: S3 write decision with WH full or empty, WH push in the previous cycle
    //   [7] direct_with_cur_finishing_bypass   direct grant taken by the beat module while cur finishes (iss_take with cur busy)
    //   [8] grant_into_nxt_while_cur_busy      grant stored into nxt_q (not taken) while cur is busy
    assign fence_cov = {gnt_v && !iss_take && cur_busy, direct && iss_take && cur_busy,
                        fc_route[4], fc_route[3], fc_rel_nhq, fc_route[2], fc_route[1], fc_route[0], fc_flag_pop};

    // grant event: decode the payload being granted (iss_data is the entry taken by the beat module)
    ooo_q_t gnt_x;
    assign gnt_x       = ooo_q_t'(iss_data);
    assign gnt_valid   = iss_valid && iss_take;
    assign gnt_gseq    = gnt_x.gseq;
    assign gnt_id      = gnt_x.id;
    assign gnt_is_wr   = gnt_x.is_wr;
    assign gnt_fill    = gnt_x.fill;
    assign gnt_vd      = gnt_x.vd;
    assign gnt_set     = gnt_x.set;
    assign gnt_way     = gnt_x.way;
    assign gnt_src     = iss_src;
    assign gnt_direct  = iss_direct;
    assign s3_direct   = direct;

    // ---------------------------------------------------------
    // Instances
    // ---------------------------------------------------------
    cache_queues #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH), .OFFSET_BITS(OFFSET_BITS),
        .INDEX_BITS(INDEX_BITS), .WAYS(WAYS), .N_MSHR(N_MSHR), .N_MQ(N_MQ), .N_HQ(N_HQ), .N_WR(N_WR),
        .QW(QW), .SCW(SCW)
    ) queues_inst (
        .aclk, .aresetn,
        .mq_push_v(push_mq_v), .rh_push_v(push_rh_v), .wh_push_v(push_wh_v),
        .push_d, .push_scan_d, .flag_set,
        .pop_v,
        .mq_h, .rh_h, .wh_h, .mq_hv, .rh_hv, .wh_hv, .rh_empty, .wh_empty,
        .mq_full, .rh_full, .wh_full, .mq_cnt, .rh_cnt, .wh_cnt,
        .rh_ks, .rh_kw, .rh_kid, .rh_val, .wh_ks, .wh_kw, .wh_kid, .wh_val,
        .rh_wr, .rh_tail, .wh_wr, .wh_tail, .rh_tail_fRM, .rh_tail_fRW, .wh_tail_fWM, .wh_tail_fWR,
        .nzRM_q(nzRM), .nzRW_q(nzRW), .nzWM_q(nzWM), .nzWR_q(nzWR),
        .scan_addr(ar_ptr_w), .scan_data, .mq_head_ptr, .mq_tail_ptr,
        .hq_af, .hq_pf, .fc_flag_pop, .fc_rel_nhq
    );

    assign ar_ptr = ar_ptr_w;

    cache_route #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH), .OFFSET_BITS(OFFSET_BITS),
        .INDEX_BITS(INDEX_BITS), .WAYS(WAYS), .N_MSHR(N_MSHR), .N_MQ(N_MQ), .N_HQ(N_HQ), .N_WR(N_WR),
        .QW(QW), .SCW(SCW), .TBW(TBW), .BBW(BBW), .WAYW(WAYW), .SEQW(SEQW), .WSW(WSW), .GW(GW)
    ) route_inst (
        .aclk, .aresetn,
        .sched_init_done,
        .lk1_set, .pend_s1,
        .s2_is_wr, .s2_id,
        .s3_v, .s3_is_wr, .s3_plast, .s3_id, .s3_set, .s3_tag, .s3_vtag, .s3_way,
        .s3_hit, .s3_phit, .s3_fill, .s3_fullw, .s3_vd, .s3_vp, .s3_lo, .s3_hi,
        .s3_k1, .s3_dec_b, .s3_wslot, .wb_ack_ptr,
        .rh_ks, .rh_kw, .rh_kid, .rh_val, .wh_ks, .wh_kw, .wh_kid, .wh_val,
        .rh_full, .wh_full, .rh_empty, .wh_empty,
        .rh_wr, .rh_tail, .wh_wr, .wh_tail,
        .rh_tail_fRM, .rh_tail_fRW, .wh_tail_fWM, .wh_tail_fWR,
        .nzRM_q(nzRM), .nzRW_q(nzRW), .nzWM_q(nzWM), .nzWR_q(nzWR),
        .mq_h, .mq_pop, .direct,
        .push_mq_v, .push_rh_v, .push_wh_v, .push_d, .push_scan_d, .flag_set,
        .s3_pl, .s3_route_mq(s3_route_mq), .s3_wR(s3_wR), .s3_wW(s3_wW),
        .s3_route, .gseq,
        .hq_af, .hq_pf, .fc_route
    );

    cache_arb #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH), .OFFSET_BITS(OFFSET_BITS),
        .INDEX_BITS(INDEX_BITS), .WAYS(WAYS), .N_MSHR(N_MSHR), .N_MQ(N_MQ), .N_WR(N_WR),
        .QW(QW), .FBW(FBW), .GW(GW)
    ) arb_inst (
        .aclk, .aresetn,
        .mq_h, .rh_h, .wh_h, .mq_hv, .rh_hv, .wh_hv, .rh_empty, .wh_empty,
        .nzRM, .nzWM, .nzRW, .nzWR,
        .r_ok, .b_ok, .wbd_ok, .wbc_ok, .fb_unclaimed(fb_unc), .fb_push,
        .s3_v, .s3_is_wr, .s3_route_mq(s3_route_mq), .s3_wR(s3_wR), .s3_wW(s3_wW), .s3_pl,
        .iss_take, .iss_valid, .iss_data,
        .pop_v, .direct, .gnt_v, .gnt_pl, .nxt_v_q, .nxt_gseq, .iss_src, .iss_direct
    );

    cache_arscan_credits #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH), .OFFSET_BITS(OFFSET_BITS),
        .INDEX_BITS(INDEX_BITS), .WAYS(WAYS), .N_MSHR(N_MSHR), .N_MQ(N_MQ), .N_WR(N_WR),
        .R_DEPTH(R_DEPTH), .B_DEPTH(B_DEPTH), .QW(QW), .SCW(SCW), .FBW(FBW), .MQW(MQW),
        .SEQW(SEQW), .LINEW(LINEW)
    ) scan_inst (
        .aclk, .aresetn,
        .accept_ar, .accept_aw,
        .gnt_v, .gnt_pl, .mq_pop,
        .r_pop, .b_pop, .fill_retire, .wbd_beat, .b_hs, .frq_full, .fb_push,
        .mq_head_ptr, .mq_tail_ptr, .push_mq_v, .scan_data, .scan_addr(ar_ptr_w),
        .s3_v, .s3_fill, .s3_vd,
        .rd_ok, .wr_ok, .r_ok, .b_ok, .wbd_ok, .wbc_ok, .fb_unc,
        .frq_push_v, .frq_line, .frq_wait_v, .frq_wait_seq,
        .rob_cnt, .fills_out, .wb_out, .fills_adm, .wb_adm
    );

endmodule

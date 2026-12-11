`timescale 1ns / 1ps

// Lookup side of the OOO scheduler (doc/uarch_cache_v3.md §5.2, §7.3-7.5, §7.7, §10):
//   pend tables per way (pinc / pdec, LUTRAM) -> pend_s1 (S1)
//   CAM compares over RH / WH: sm1 (S1), idm / swm (S2), idm / slm (S3)
//   per-{id,dir} MQ counts (cinc / cdec) -> nz_id (S2, registered)
//   S3 routing, fence waits with the coverage rule, flag set requests, S3 payload, gseq, init walk.
// The request payload, the flags and the entries live in cache_queues; the grant decision in cache_arb.
module cache_route #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned INDEX_BITS  = 9,
    parameter int unsigned WAYS        = 4,
    parameter int unsigned N_MSHR      = 16,
    parameter int unsigned N_MQ        = 64,
    parameter int unsigned N_HQ        = 8,
    parameter int unsigned N_WR        = 16,
    parameter int unsigned QW          = 8,                // ooo_q_t width (checked below)
    parameter int unsigned SCW         = 8,                // MQ scan entry width (checked below)
    parameter int unsigned TBW         = 8,                // tag width
    parameter int unsigned BBW         = 1,                // beat index width (L_BB)
    parameter int unsigned WAYW        = 1,                // way index width (L_WAYW)
    parameter int unsigned SEQW        = 8,                // write-back sequence width (L_SEQ_W)
    parameter int unsigned WSW         = 4,                // W slot width (L_WSLOT_W)
    parameter int unsigned GW          = 16,               // gseq width (= GSEQ_W, checked below)
    localparam int unsigned HQW        = (N_HQ > 1) ? $clog2(N_HQ) : 1,
    localparam int unsigned CKW        = (WAYS > 1) ? $clog2(WAYS) : 1
)(
    input  logic                              aclk,
    input  logic                              aresetn,

    output logic                              sched_init_done,

    // ---------------- S1: set replicas (0,1: pend ways; 2: RH CAM; 3: WH CAM) ----------------
    input  logic [3:0][INDEX_BITS-1:0]        lk1_set,
    output logic [WAYS-1:0]                   pend_s1,

    // ---------------- S2: request id / direction ----------------
    input  logic                              s2_is_wr,
    input  logic [ID_WIDTH-1:0]               s2_id,

    // ---------------- S3: request and its decision (cache_filter) ----------------
    input  logic                              s3_v,
    input  logic                              s3_is_wr,
    input  logic                              s3_plast,
    input  logic [ID_WIDTH-1:0]               s3_id,
    input  logic [INDEX_BITS-1:0]             s3_set,
    input  logic [TBW-1:0]                    s3_tag,
    input  logic [TBW-1:0]                    s3_vtag,
    input  logic [WAYW-1:0]                   s3_way,
    input  logic                              s3_hit,
    input  logic                              s3_phit,
    input  logic                              s3_fill,
    input  logic                              s3_fullw,
    input  logic                              s3_vd,
    input  logic                              s3_vp,
    input  logic [BBW-1:0]                    s3_lo,
    input  logic [BBW-1:0]                    s3_hi,
    input  logic [SEQW-1:0]                   s3_k1,
    input  logic [SEQW-1:0]                   s3_dec_b,
    input  logic [WSW-1:0]                    s3_wslot,
    input  logic [SEQW-1:0]                   wb_ack_ptr,

    // ---------------- queue state (cache_queues) ----------------
    input  logic [N_HQ-1:0][INDEX_BITS-1:0]   rh_ks,
    input  logic [N_HQ-1:0][CKW-1:0]          rh_kw,
    input  logic [N_HQ-1:0][ID_WIDTH-1:0]     rh_kid,
    input  logic [N_HQ-1:0]                   rh_val,
    input  logic [N_HQ-1:0][INDEX_BITS-1:0]   wh_ks,
    input  logic [N_HQ-1:0][CKW-1:0]          wh_kw,
    input  logic [N_HQ-1:0][ID_WIDTH-1:0]     wh_kid,
    input  logic [N_HQ-1:0]                   wh_val,
    input  logic                              rh_full,
    input  logic                              wh_full,
    input  logic                              rh_empty,
    input  logic                              wh_empty,
    input  logic [HQW-1:0]                    rh_wr,
    input  logic [HQW-1:0]                    rh_tail,
    input  logic [HQW-1:0]                    wh_wr,
    input  logic [HQW-1:0]                    wh_tail,
    input  logic                              rh_tail_fRM,
    input  logic                              rh_tail_fRW,
    input  logic                              wh_tail_fWM,
    input  logic                              wh_tail_fWR,
    input  logic [3:0]                        hq_af,             // probes: any flag set per pair [0] RM [1] RW [2] WM [3] WR
    input  logic [3:0]                        hq_pf,             // probes: popped since the last flag set per pair
    input  logic                              nzRM_q,
    input  logic                              nzRW_q,
    input  logic                              nzWM_q,
    input  logic                              nzWR_q,

    // ---------------- MQ head (pdec / cdec on grant) and the arbiter ----------------
    input  logic [QW-1:0]                     mq_h,
    input  logic                              mq_pop,
    input  logic                              direct,

    // ---------------- outputs to cache_queues ----------------
    output logic                              push_mq_v,
    output logic                              push_rh_v,
    output logic                              push_wh_v,
    output logic [QW-1:0]                     push_d,
    output logic [SCW-1:0]                    push_scan_d,
    output logic [3:0]                        flag_set,          // [0] RM, [1] RW, [2] WM, [3] WR
    output logic [4:0]                        fc_route,          // fence probes (§17): [0] cover rule taken, [1] tail moved, [2] waiter after pop, [3] RH full/empty after push, [4] WH

    // ---------------- outputs to cache_arb (S3 candidate) ----------------
    output logic [QW-1:0]                     s3_pl,
    output logic                              s3_route_mq,
    output logic                              s3_wR,
    output logic                              s3_wW,

    // ---------------- probes ----------------
    output logic [1:0]                        s3_route,          // 0 none, 1 RH, 2 WH, 3 MQ
    output logic [GW-1:0]                     gseq
);

    localparam int unsigned NUM_SETS = 1 << INDEX_BITS;
    localparam int unsigned NCK      = 1 << (ID_WIDTH + 1);     // {id, dir} keys
    localparam int unsigned CW       = $clog2(N_MQ + 1);       // pend / id count width (7 b at N_MQ = 64)
    localparam int unsigned INIT_LEN = (NUM_SETS > NCK) ? NUM_SETS : NCK;
    localparam int unsigned L_IW     = $clog2(INIT_LEN);

    `include "cache_ooo_qt.svh"

`ifndef SYNTHESIS
    initial begin
        assert (L_QW == QW) else $fatal(1, "cache_route: QW=%0d != ooo_q_t width %0d", QW, L_QW);
        assert (L_SCAN_W == SCW) else $fatal(1, "cache_route: SCW=%0d != scan width %0d", SCW, L_SCAN_W);
        assert (GSEQ_W == GW) else $fatal(1, "cache_route: GW=%0d != GSEQ_W %0d", GW, GSEQ_W);
        assert (L_TB == TBW && L_BB == BBW && L_WAYW == WAYW && L_SEQ_W == SEQW && L_WSLOT_W == WSW)
            else $fatal(1, "cache_route: port widths do not match the shared layout");
    end
`endif

    // window test: seq k lies in [a, d) modulo 2**L_SEQ_W (v2 f_inwin)
    function automatic logic f_inwin(input logic [L_SEQ_W-1:0] k, input logic [L_SEQ_W-1:0] a, input logic [L_SEQ_W-1:0] d);
        f_inwin = (L_SEQ_W'(k - a) < L_SEQ_W'(d - a));
    endfunction

    // ---------------------------------------------------------
    // Init walk (§10): zero the pend and id tables; sched_init_done gates S0
    // ---------------------------------------------------------
    logic [L_IW-1:0] init_cnt_q;
    logic            init_done_q;

    always_ff @(posedge aclk) begin : init_walk
        if (!aresetn) begin
            init_cnt_q  <= '0;
            init_done_q <= 1'b0;
        end else if (!init_done_q) begin
            if (init_cnt_q == L_IW'(INIT_LEN - 1)) init_done_q <= 1'b1;
            else                                   init_cnt_q  <= init_cnt_q + L_IW'(1);
        end
    end

    assign sched_init_done = init_done_q;

    // ---------------------------------------------------------
    // S3 decision inputs (pend counts, id counts)
    // ---------------------------------------------------------
    logic                 push_mq, push_rh, push_wh;             // before the direct gating
    logic                 route_mq, route_rh, route_wh;
    logic                 wRM, wWM, wRW, wWR;                    // coverage-adjusted waits
    logic                 wR_pl, wW_pl;
    logic                 full_s3;

    // ---------------------------------------------------------
    // Pend tables (§5.2): per way, pinc (S3 MQ push) and pdec (MQ grant); pend = pinc != pdec
    // ---------------------------------------------------------
    function automatic logic [WAYW-1:0] mq_x_way(input logic [QW-1:0] v);
        ooo_q_t t;
        t = ooo_q_t'(v);
        return t.way;
    endfunction

    function automatic logic [INDEX_BITS-1:0] mq_x_set(input logic [QW-1:0] v);
        ooo_q_t t;
        t = ooo_q_t'(v);
        return t.set;
    endfunction

    function automatic logic mq_x_isw(input logic [QW-1:0] v);
        ooo_q_t t;
        t = ooo_q_t'(v);
        return t.is_wr;
    endfunction

    function automatic logic [ID_WIDTH-1:0] mq_x_id(input logic [QW-1:0] v);
        ooo_q_t t;
        t = ooo_q_t'(v);
        return t.id;
    endfunction

    logic [WAYS-1:0] pinc_we, pdec_we;

    always_comb begin : pend_we
        for (int w = 0; w < WAYS; w++) begin
            pinc_we[w] = push_mq && (s3_way == WAYW'(w));
            pdec_we[w] = mq_pop && (mq_x_way(mq_h) == WAYW'(w));
        end
    end

    for (genvar w = 0; w < WAYS; w++) begin : gen_pend
        localparam int unsigned REP = (w * 2 < WAYS) ? 0 : 1;   // S1 set replica for this way
        (* ram_style = "distributed" *) logic [CW-1:0] pinc_mem [NUM_SETS];
        (* ram_style = "distributed" *) logic [CW-1:0] pdec_mem [NUM_SETS];
        logic [CW-1:0] pinc_spo, pdec_spo, pinc_dpo, pdec_dpo;

        assign pinc_spo = pinc_mem[s3_set];
        assign pdec_spo = pdec_mem[mq_x_set(mq_h)];
        assign pinc_dpo = pinc_mem[lk1_set[REP]];
        assign pdec_dpo = pdec_mem[lk1_set[REP]];

        always_ff @(posedge aclk) begin : pinc_wr
            if (!init_done_q) begin
                if (int'(init_cnt_q) < NUM_SETS) pinc_mem[INDEX_BITS'(init_cnt_q)] <= '0;
            end else if (pinc_we[w]) begin
                pinc_mem[s3_set] <= pinc_spo + CW'(1);
            end
        end

        always_ff @(posedge aclk) begin : pdec_wr
            if (!init_done_q) begin
                if (int'(init_cnt_q) < NUM_SETS) pdec_mem[INDEX_BITS'(init_cnt_q)] <= '0;
            end else if (pdec_we[w]) begin
                pdec_mem[mq_x_set(mq_h)] <= pdec_spo + CW'(1);
            end
        end

        assign pend_s1[w] = (pinc_dpo != pdec_dpo);
    end

    // ---------------------------------------------------------
    // Per-{id,dir} MQ counts (§7.7)
    // ---------------------------------------------------------
    (* ram_style = "distributed" *) logic [CW-1:0] cinc_mem [NCK];
    (* ram_style = "distributed" *) logic [CW-1:0] cdec_mem [NCK];
    logic [ID_WIDTH:0]  s3_ck, s2_ck, mq_ck;
    logic [CW-1:0]      cinc_spo, cdec_spo, cinc_dpo, cdec_dpo;
    logic               nz_id_d, nz_id_q;

    assign s3_ck     = {s3_id, s3_is_wr};
    assign s2_ck     = {s2_id, s2_is_wr};
    assign mq_ck     = {mq_x_id(mq_h), mq_x_isw(mq_h)};
    assign cinc_spo  = cinc_mem[s3_ck];
    assign cdec_spo  = cdec_mem[mq_ck];
    assign cinc_dpo  = cinc_mem[s2_ck];
    assign cdec_dpo  = cdec_mem[s2_ck];

    always_ff @(posedge aclk) begin : cnt_wr
        if (!init_done_q) begin
            if (int'(init_cnt_q) < NCK) begin
                cinc_mem[(ID_WIDTH+1)'(init_cnt_q)] <= '0;
                cdec_mem[(ID_WIDTH+1)'(init_cnt_q)] <= '0;
            end
        end else begin
            if (push_mq) cinc_mem[s3_ck] <= cinc_spo + CW'(1);
            if (mq_pop)  cdec_mem[mq_ck] <= cdec_spo + CW'(1);
        end
    end

    // ---------------------------------------------------------
    // CAM (§7.4): S1 set compare (registered), S2 id compare and way vectors (registered), S3 selects
    // ---------------------------------------------------------
    logic [N_HQ-1:0] rh_sm1_d, rh_sm1_q, wh_sm1_d, wh_sm1_q;
    logic [N_HQ-1:0] rh_idm_d, rh_idm_q, wh_idm_d, wh_idm_q;
    logic [WAYS-1:0][N_HQ-1:0] rh_swm_d, rh_swm_q, wh_swm_d, wh_swm_q;
    logic            pt_rh, pt_wh;                              // the S3 request may push RH / WH next cycle
    logic            slm_rh, slm_wh, idm_rh, idm_wh;

    always_comb begin : cam_s1
        for (int i = 0; i < N_HQ; i++) begin
            rh_sm1_d[i] = rh_val[i] && (rh_ks[i] == lk1_set[2]);
            wh_sm1_d[i] = wh_val[i] && (wh_ks[i] == lk1_set[3]);
        end
    end

    always_ff @(posedge aclk) begin : cam_s1_reg
        rh_sm1_q <= rh_sm1_d;
        wh_sm1_q <= wh_sm1_d;
    end

    // the S3 push of the request ahead lands in the slot rh_wr / wh_wr (val is checked at S3)
    assign pt_rh = s3_v && !s3_is_wr && !rh_full;
    assign pt_wh = s3_v &&  s3_is_wr && !wh_full;

    always_comb begin : cam_s2
        for (int i = 0; i < N_HQ; i++) begin
            rh_idm_d[i] = (rh_val[i] && (rh_kid[i] == s2_id)) || (pt_rh && (rh_wr == HQW'(i)) && (s3_id == s2_id));
            wh_idm_d[i] = (wh_val[i] && (wh_kid[i] == s2_id)) || (pt_wh && (wh_wr == HQW'(i)) && (s3_id == s2_id));
        end
        for (int w = 0; w < WAYS; w++) begin
            for (int i = 0; i < N_HQ; i++) begin
                rh_swm_d[w][i] = rh_sm1_q[i] && (rh_kw[i] == CKW'(w));
                wh_swm_d[w][i] = wh_sm1_q[i] && (wh_kw[i] == CKW'(w));
            end
        end
    end

    always_ff @(posedge aclk) begin : cam_s2_reg
        rh_idm_q <= rh_idm_d;
        wh_idm_q <= wh_idm_d;
        rh_swm_q <= rh_swm_d;
        wh_swm_q <= wh_swm_d;
    end

    // nz_id (§7.7): an MQ entry of the same {id,dir} exists, or the request ahead goes to MQ with that key
    assign nz_id_d = (cinc_dpo != cdec_dpo) || (s3_v && route_mq && (s3_ck == s2_ck));

    always_ff @(posedge aclk) begin : nz_id_reg
        nz_id_q <= nz_id_d;
    end

    // S3 selects (val at S3, §7.4)
    assign slm_rh = |(rh_swm_q[s3_way] & rh_val);
    assign slm_wh = |(wh_swm_q[s3_way] & wh_val);
    assign idm_rh = |(rh_idm_q & rh_val);
    assign idm_wh = |(wh_idm_q & wh_val);

    // ---------------------------------------------------------
    // S3 waits (§7.5). Coverage rule: a wait toward B is 0 when B's tail already carries this consumer's flag.
    // ---------------------------------------------------------
    logic need_RM, need_WM, need_RW, need_WR;
    assign need_RM = !rh_empty && ((!s3_is_wr && idm_rh) || slm_rh);   // MQ waits on RH
    assign need_WM = !wh_empty && (( s3_is_wr && idm_wh) || slm_wh);   // MQ waits on WH
    assign need_RW = !rh_empty && slm_rh;                              // WH waits on RH
    assign need_WR = !wh_empty && slm_wh;                              // RH waits on WH
    assign wRM = need_RM && !rh_tail_fRM;
    assign wWM = need_WM && !wh_tail_fWM;
    assign wRW = need_RW && !rh_tail_fRW;
    assign wWR = need_WR && !wh_tail_fWR;

    // ---------------------------------------------------------
    // Routing (§7.3)
    // ---------------------------------------------------------
    assign full_s3   = s3_is_wr ? wh_full : rh_full;
    assign route_mq  = s3_fill || s3_phit || nz_id_q || full_s3 || (s3_fullw && (s3_vd || s3_vp));
    assign route_rh  = !route_mq && !s3_is_wr;
    assign route_wh  = !route_mq &&  s3_is_wr;

    assign push_mq = s3_v && route_mq && !direct;
    assign push_rh = s3_v && route_rh && !direct;
    assign push_wh = s3_v && route_wh && !direct;

    // waits of the S3 candidate (a direct entry has none: cache_arb requires !wR && !wW)
    assign wR_pl = route_mq ? wRM : (s3_is_wr ? wRW : 1'b0);
    assign wW_pl = route_mq ? wWM : (s3_is_wr ? 1'b0 : wWR);

    assign s3_route_mq = route_mq;
    assign s3_wR       = wR_pl;
    assign s3_wW       = wW_pl;
    assign s3_route    = !s3_v ? 2'd0 : (route_mq ? 2'd3 : (s3_is_wr ? 2'd2 : 2'd1));

    assign push_mq_v = push_mq;
    assign push_rh_v = push_rh;
    assign push_wh_v = push_wh;

    // flag requests: MQ waits on RH -> RH.fRM; MQ on WH -> WH.fWM; WH on RH -> RH.fRW; RH on WH -> WH.fWR
    assign flag_set[0] = push_mq && wRM;
    assign flag_set[1] = push_wh && wRW;
    assign flag_set[2] = push_mq && wWM;
    assign flag_set[3] = push_rh && wWR;

    // ---------------- fence corner cover points (§17), probes only ----------------
    logic [3:0] fc_p, fc_n, fc_tf;
    logic       push_rh_q, push_wh_q;
    assign fc_p  = {push_rh, push_mq, push_wh, push_mq};   // order [0] RM [1] RW [2] WM [3] WR
    assign fc_n  = {need_WR, need_WM, need_RW, need_RM};
    assign fc_tf = {wh_tail_fWR, wh_tail_fWM, rh_tail_fRW, rh_tail_fRM};
    assign fc_route[0] = |(fc_p & fc_n & fc_tf);
    assign fc_route[1] = |(fc_p & fc_n & ~fc_tf & hq_af);
    assign fc_route[2] = |(fc_p & fc_n & ~fc_tf & ~hq_af & hq_pf);
    always_ff @(posedge aclk) begin : fc_push_reg
        if (!aresetn) begin push_rh_q <= 1'b0; push_wh_q <= 1'b0; end
        else          begin push_rh_q <= push_rh;  push_wh_q <= push_wh;  end
    end
    assign fc_route[3] = s3_v && !direct && !s3_is_wr && (rh_full || rh_empty) && push_rh_q;
    assign fc_route[4] = s3_v && !direct &&  s3_is_wr && (wh_full || wh_empty) && push_wh_q;

    // ---------------------------------------------------------
    // S3 payload and gseq (§7.10)
    // ---------------------------------------------------------
    logic [L_BB-1:0]   pl_b_start, pl_nb;
    logic [L_TB-1:0]   s3_line_tag;
    logic [INDEX_BITS-1:0] s3_line_idx;
    logic              wait_v;
    logic [GSEQ_W-1:0] gseq_q;

    assign pl_b_start = s3_hit ? s3_lo : '0;
    assign pl_nb      = s3_hit ? (s3_hi - s3_lo) : L_BB'(L_BPL - 1);
    assign s3_line_tag = s3_tag;
    assign s3_line_idx = INDEX_BITS'(cache_ss_pkg::cache_idx_unhash(32'(s3_tag), 16'(s3_set), INDEX_BITS));
    assign wait_v    = f_inwin(s3_k1, wb_ack_ptr, s3_dec_b);

    always_comb begin : s3_payload
        ooo_q_t pl;
        pl = '0;
        pl.is_wr   = s3_is_wr;
        pl.id      = s3_id;
        pl.plast   = s3_plast;
        pl.set     = s3_set;
        pl.way     = s3_way;
        pl.tag     = s3_tag;
        pl.vtag    = s3_vtag;
        pl.hit     = s3_hit;
        pl.fill    = s3_fill;
        pl.vd      = s3_vd;
        pl.fullw   = s3_fullw;
        pl.phit    = s3_phit;
        pl.lo      = s3_lo;
        pl.hi      = s3_hi;
        pl.b_start = pl_b_start;
        pl.nb      = pl_nb;
        pl.wslot   = s3_wslot;
        pl.seq     = s3_dec_b;
        pl.gseq    = gseq_q;
        pl.wR      = wR_pl;
        pl.wW      = wW_pl;
        s3_pl      = pl;
    end

    assign push_d      = s3_pl;
    assign push_scan_d = {s3_line_tag, s3_line_idx, s3_fill, wait_v, s3_k1};

    always_ff @(posedge aclk) begin : gseq_reg
        if (!aresetn)    gseq_q <= '0;
        else if (s3_v)   gseq_q <= gseq_q + GSEQ_W'(1);
    end

    assign gseq = gseq_q;

`ifndef SYNTHESIS
    // hit-path counters (doc/uarch_cache_v3.md §11), simulation only
    int unsigned cnt_hit_direct, cnt_hit_hq, cnt_hit_mq_phit, cnt_hit_mq_id, cnt_hit_mq_full, cnt_hit_not_direct;
    int unsigned cnt_hit_mq_id_parked_pend;   // ASSUMED: id-parked entries (nz_id) whose slot is pending (phit)
    always_ff @(posedge aclk) begin : hit_cnt
        if (!aresetn) begin
            cnt_hit_direct     <= 0;
            cnt_hit_hq         <= 0;
            cnt_hit_mq_phit    <= 0;
            cnt_hit_mq_id      <= 0;
            cnt_hit_mq_full    <= 0;
            cnt_hit_not_direct <= 0;
            cnt_hit_mq_id_parked_pend <= 0;
        end else if (s3_v && (s3_hit || s3_phit)) begin
            if (direct)               cnt_hit_direct     <= cnt_hit_direct + 1;
            else                      cnt_hit_not_direct <= cnt_hit_not_direct + 1;
            if (!direct && !route_mq) cnt_hit_hq         <= cnt_hit_hq + 1;
            if (route_mq && s3_phit)  cnt_hit_mq_phit    <= cnt_hit_mq_phit + 1;
            if (route_mq && !s3_phit && nz_id_q) cnt_hit_mq_id <= cnt_hit_mq_id + 1;
            if (route_mq && s3_phit && nz_id_q)  cnt_hit_mq_id_parked_pend <= cnt_hit_mq_id_parked_pend + 1;
            if (route_mq && !s3_phit && !nz_id_q && full_s3) cnt_hit_mq_full <= cnt_hit_mq_full + 1;
        end
    end

    // §7.2 / §7.12 SVAs
    a_direct_empty: assert property (@(posedge aclk) disable iff (!aresetn)
        direct |-> (s3_is_wr ? wh_empty : rh_empty));
    a_direct_nowait: assert property (@(posedge aclk) disable iff (!aresetn)
        direct |-> (wR_pl == 1'b0 && wW_pl == 1'b0));
`endif

endmodule

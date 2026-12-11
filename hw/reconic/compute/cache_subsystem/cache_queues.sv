`timescale 1ns / 1ps

// Queues of the OOO scheduler (doc/uarch_cache_v3.md §7.1, §7.4, §7.5):
//   MQ (N_MQ, miss queue) with its AR-scan RAM, RH (N_HQ, read hits), WH (N_HQ, write hits), all in-order (cache_oq).
//   CAM keys (set, way, id) and valid bits of RH/WH, fence flags per queue, release counters and their nz flags,
//   and the MQ free-running head/tail pointers used by the AR scan.
// Flags: RH has fRM (MQ waits on RH) and fRW (WH waits on RH); WH has fWM (MQ waits on WH) and fWR (RH waits on WH).
// Release counters: rel_RM, rel_RW, rel_WM, rel_WR (rel_BC = releases of B for consumer C).
module cache_queues #(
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
    parameter int unsigned SCW         = 8                 // MQ scan entry width (checked below)
)(
    input  logic                       aclk,
    input  logic                       aresetn,

    // ---------------- pushes (cache_route, S3) ----------------
    input  logic                       mq_push_v,
    input  logic                       rh_push_v,
    input  logic                       wh_push_v,
    input  logic [QW-1:0]              push_d,             // payload, shared by the three queues
    input  logic [SCW-1:0]             push_scan_d,        // MQ scan entry (used with mq_push_v)
    input  logic [3:0]                 flag_set,           // [0] RM, [1] RW, [2] WM, [3] WR: set a flag on the tail

    // ---------------- pops (cache_arb grants) ----------------
    input  logic [2:0]                 pop_v,              // [0] MQ, [1] RH, [2] WH

    // ---------------- heads ----------------
    output logic [QW-1:0]              mq_h,
    output logic [QW-1:0]              rh_h,
    output logic [QW-1:0]              wh_h,
    output logic                       mq_hv,
    output logic                       rh_hv,
    output logic                       wh_hv,
    output logic                       rh_empty,
    output logic                       wh_empty,
    output logic                       mq_full,
    output logic                       rh_full,
    output logic                       wh_full,
    output logic [$clog2(N_MQ+1)-1:0]  mq_cnt,
    output logic [$clog2(N_HQ+1)-1:0]  rh_cnt,
    output logic [$clog2(N_HQ+1)-1:0]  wh_cnt,

    // ---------------- CAM over RH / WH (cache_route compares) ----------------
    output logic [N_HQ-1:0][INDEX_BITS-1:0]      rh_ks,
    output logic [N_HQ-1:0][((WAYS > 1) ? $clog2(WAYS) : 1)-1:0]    rh_kw,
    output logic [N_HQ-1:0][ID_WIDTH-1:0]        rh_kid,
    output logic [N_HQ-1:0]                      rh_val,
    output logic [N_HQ-1:0][INDEX_BITS-1:0]      wh_ks,
    output logic [N_HQ-1:0][((WAYS > 1) ? $clog2(WAYS) : 1)-1:0]    wh_kw,
    output logic [N_HQ-1:0][ID_WIDTH-1:0]        wh_kid,
    output logic [N_HQ-1:0]                      wh_val,

    // ---------------- tail / write slots and flags of RH / WH ----------------
    output logic [$clog2(N_HQ)-1:0]    rh_wr,
    output logic [$clog2(N_HQ)-1:0]    rh_tail,
    output logic [$clog2(N_HQ)-1:0]    wh_wr,
    output logic [$clog2(N_HQ)-1:0]    wh_tail,
    output logic                       rh_tail_fRM,
    output logic                       rh_tail_fRW,
    output logic                       wh_tail_fWM,
    output logic                       wh_tail_fWR,

    // ---------------- release counter nz flags (registered) ----------------
    output logic                       nzRM_q,
    output logic                       nzRW_q,
    output logic                       nzWM_q,
    output logic                       nzWR_q,

    // ---------------- fence probes (§17) ----------------
    output logic [3:0]                 hq_af,              // any flag set per pair: [0] RM [1] RW [2] WM [3] WR
    output logic [3:0]                 hq_pf,              // popped since the last flag set on the pair (sticky)
    output logic                       fc_flag_pop,        // a flag is set on a tail that pops this cycle
    output logic                       fc_rel_nhq,         // a release counter reaches N_HQ this cycle

    // ---------------- MQ scan (cache_arscan_credits) ----------------
    input  logic [$clog2(N_MQ):0]      scan_addr,          // free-running AR pointer
    output logic [SCW-1:0]             scan_data,          // entry at scan_addr, bypass from the S3 push
    output logic [$clog2(N_MQ):0]      mq_head_ptr,        // free-running
    output logic [$clog2(N_MQ):0]      mq_tail_ptr         // free-running
);

    localparam int unsigned MQ_IW  = $clog2(N_MQ);
    localparam int unsigned HQ_IW  = $clog2(N_HQ);
    localparam int unsigned REL_W  = 4;                    // counts up to N_HQ

    `include "cache_ooo_qt.svh"

    // ---------------------------------------------------------
    // Payload view and width checks
    // ---------------------------------------------------------
    ooo_q_t mq_x, rh_x, wh_x, push_x;
    assign mq_x   = ooo_q_t'(mq_h);
    assign rh_x   = ooo_q_t'(rh_h);
    assign wh_x   = ooo_q_t'(wh_h);
    assign push_x = ooo_q_t'(push_d);

`ifndef SYNTHESIS
    initial begin
        assert (L_QW == QW) else $fatal(1, "cache_queues: QW=%0d != ooo_q_t width %0d", QW, L_QW);
        assert (L_SCAN_W == SCW) else $fatal(1, "cache_queues: SCW=%0d != scan width %0d", SCW, L_SCAN_W);
    end
`endif

    // ---------------------------------------------------------
    // MQ, RH, WH (in order)
    // ---------------------------------------------------------
    logic [$clog2(N_MQ)-1:0] mq_head_idx, mq_wr_idx;
    logic [$clog2(N_MQ)-1:0] mq_tail_idx_u;
    logic                    mq_empty;
    logic [$clog2(N_HQ)-1:0] rh_head_idx, wh_head_idx;
    logic [$clog2(N_HQ)-1:0] rh_tail_idx, wh_tail_idx;

    cache_oq #(.WIDTH(QW), .DEPTH(N_MQ)) mq_oq_inst (
        .aclk, .aresetn,
        .push_v(mq_push_v), .push_d(push_d), .pop(pop_v[0]),
        .head_v(mq_hv), .head_d(mq_h), .head_idx(mq_head_idx), .wr_idx(mq_wr_idx), .tail_idx(mq_tail_idx_u),
        .full(mq_full), .empty(mq_empty), .count(mq_cnt)
    );

    cache_oq #(.WIDTH(QW), .DEPTH(N_HQ)) rh_oq_inst (
        .aclk, .aresetn,
        .push_v(rh_push_v), .push_d(push_d), .pop(pop_v[1]),
        .head_v(rh_hv), .head_d(rh_h), .head_idx(rh_head_idx), .wr_idx(rh_wr), .tail_idx(rh_tail_idx),
        .full(rh_full), .empty(rh_empty), .count(rh_cnt)
    );

    cache_oq #(.WIDTH(QW), .DEPTH(N_HQ)) wh_oq_inst (
        .aclk, .aresetn,
        .push_v(wh_push_v), .push_d(push_d), .pop(pop_v[2]),
        .head_v(wh_hv), .head_d(wh_h), .head_idx(wh_head_idx), .wr_idx(wh_wr), .tail_idx(wh_tail_idx),
        .full(wh_full), .empty(wh_empty), .count(wh_cnt)
    );

    assign rh_tail = rh_tail_idx;
    assign wh_tail = wh_tail_idx;

    // MQ free-running pointers (AR scan compares them; low bits index the body)
    always_ff @(posedge aclk) begin : mq_ptrs
        if (!aresetn) begin
            mq_head_ptr <= '0;
            mq_tail_ptr <= '0;
        end else begin
            if (pop_v[0])   mq_head_ptr <= mq_head_ptr + ($clog2(N_MQ)+1)'(1);
            if (mq_push_v)  mq_tail_ptr <= mq_tail_ptr + ($clog2(N_MQ)+1)'(1);
        end
    end

    // ---------------------------------------------------------
    // MQ scan RAM (line, fill, wait_v, wait_seq), written at the MQ push; bypass when the scan is at the tail
    // ---------------------------------------------------------
    (* ram_style = "distributed" *) logic [SCW-1:0] scan_mem [N_MQ];

    always_ff @(posedge aclk) begin : scan_wr
        if (mq_push_v) scan_mem[mq_wr_idx] <= push_scan_d;
    end

    always_comb begin : scan_rd
        if (mq_push_v && scan_addr == mq_tail_ptr) scan_data = push_scan_d;
        else                                       scan_data = scan_mem[scan_addr[MQ_IW-1:0]];
    end

    // ---------------------------------------------------------
    // CAM keys and valid bits (RH, WH). Key written at the push slot; valid cleared at the pop of the head.
    // ---------------------------------------------------------
    logic [N_HQ-1:0] rh_val_q, wh_val_q;

    always_ff @(posedge aclk) begin : cam_keys
        for (int i = 0; i < N_HQ; i++) begin
            if (rh_push_v && rh_wr == HQ_IW'(i)) begin
                rh_ks[i]  <= push_x.set;
                rh_kw[i]  <= push_x.way;
                rh_kid[i] <= push_x.id;
            end
            if (wh_push_v && wh_wr == HQ_IW'(i)) begin
                wh_ks[i]  <= push_x.set;
                wh_kw[i]  <= push_x.way;
                wh_kid[i] <= push_x.id;
            end
        end
    end

    always_ff @(posedge aclk) begin : cam_val
        if (!aresetn) begin
            rh_val_q <= '0;
            wh_val_q <= '0;
        end else begin
            for (int i = 0; i < N_HQ; i++) begin
                rh_val_q[i] <= (rh_push_v && rh_wr == HQ_IW'(i)) || (rh_val_q[i] && !(pop_v[1] && rh_head_idx == HQ_IW'(i)));
                wh_val_q[i] <= (wh_push_v && wh_wr == HQ_IW'(i)) || (wh_val_q[i] && !(pop_v[2] && wh_head_idx == HQ_IW'(i)));
            end
        end
    end

    assign rh_val = rh_val_q;
    assign wh_val = wh_val_q;

    // ---------------------------------------------------------
    // Fence flags (set on the tail, cleared when the entry pops) and release counters
    // ---------------------------------------------------------
    logic [N_HQ-1:0] rh_fRM_q, rh_fRW_q, wh_fWM_q, wh_fWR_q;
    logic [N_HQ-1:0] rh_fRM_d, rh_fRW_d, wh_fWM_d, wh_fWR_d;
    logic [REL_W-1:0] rel_RM_q, rel_RW_q, rel_WM_q, rel_WR_q;
    logic [REL_W-1:0] rel_RM_d, rel_RW_d, rel_WM_d, rel_WR_d;
    logic             inc_RM, inc_RW, inc_WM, inc_WR, dec_RM, dec_RW, dec_WM, dec_WR;

    always_comb begin : flags_next
        for (int i = 0; i < N_HQ; i++) begin
            rh_fRM_d[i] = !(pop_v[1] && rh_head_idx == HQ_IW'(i)) && (rh_fRM_q[i] || (flag_set[0] && rh_tail_idx == HQ_IW'(i)));
            rh_fRW_d[i] = !(pop_v[1] && rh_head_idx == HQ_IW'(i)) && (rh_fRW_q[i] || (flag_set[1] && rh_tail_idx == HQ_IW'(i)));
            wh_fWM_d[i] = !(pop_v[2] && wh_head_idx == HQ_IW'(i)) && (wh_fWM_q[i] || (flag_set[2] && wh_tail_idx == HQ_IW'(i)));
            wh_fWR_d[i] = !(pop_v[2] && wh_head_idx == HQ_IW'(i)) && (wh_fWR_q[i] || (flag_set[3] && wh_tail_idx == HQ_IW'(i)));
        end
    end

    // release on the pop of a flagged head (or of the tail that gets its flag this cycle)
    assign inc_RM = pop_v[1] && (rh_fRM_q[rh_head_idx] || (flag_set[0] && rh_tail_idx == rh_head_idx));
    assign inc_RW = pop_v[1] && (rh_fRW_q[rh_head_idx] || (flag_set[1] && rh_tail_idx == rh_head_idx));
    assign inc_WM = pop_v[2] && (wh_fWM_q[wh_head_idx] || (flag_set[2] && wh_tail_idx == wh_head_idx));
    assign inc_WR = pop_v[2] && (wh_fWR_q[wh_head_idx] || (flag_set[3] && wh_tail_idx == wh_head_idx));
    // consumer pops with its wait bit set
    assign dec_RM = pop_v[0] && mq_x.wR;
    assign dec_WM = pop_v[0] && mq_x.wW;
    assign dec_RW = pop_v[2] && wh_x.wR;
    assign dec_WR = pop_v[1] && rh_x.wW;

    always_comb begin : rel_next
        rel_RM_d = rel_RM_q + REL_W'(inc_RM) - REL_W'(dec_RM);
        rel_RW_d = rel_RW_q + REL_W'(inc_RW) - REL_W'(dec_RW);
        rel_WM_d = rel_WM_q + REL_W'(inc_WM) - REL_W'(dec_WM);
        rel_WR_d = rel_WR_q + REL_W'(inc_WR) - REL_W'(dec_WR);
    end

    always_ff @(posedge aclk) begin : flags_rel_reg
        if (!aresetn) begin
            rh_fRM_q <= '0;
            rh_fRW_q <= '0;
            wh_fWM_q <= '0;
            wh_fWR_q <= '0;
            rel_RM_q <= '0;
            rel_RW_q <= '0;
            rel_WM_q <= '0;
            rel_WR_q <= '0;
            nzRM_q   <= 1'b0;
            nzRW_q   <= 1'b0;
            nzWM_q   <= 1'b0;
            nzWR_q   <= 1'b0;
        end else begin
            rh_fRM_q <= rh_fRM_d;
            rh_fRW_q <= rh_fRW_d;
            wh_fWM_q <= wh_fWM_d;
            wh_fWR_q <= wh_fWR_d;
            rel_RM_q <= rel_RM_d;
            rel_RW_q <= rel_RW_d;
            rel_WM_q <= rel_WM_d;
            rel_WR_q <= rel_WR_d;
            nzRM_q   <= (rel_RM_d != '0);
            nzRW_q   <= (rel_RW_d != '0);
            nzWM_q   <= (rel_WM_d != '0);
            nzWR_q   <= (rel_WR_d != '0);
        end
    end

    assign rh_tail_fRM = rh_fRM_q[rh_tail_idx];
    assign rh_tail_fRW = rh_fRW_q[rh_tail_idx];
    assign wh_tail_fWM = wh_fWM_q[wh_tail_idx];
    assign wh_tail_fWR = wh_fWR_q[wh_tail_idx];

    // fence probes (§17): sticky 'a flagged waiter popped' per pair, cleared by a flag set on the pair
    logic [3:0] hq_pf_q, hq_inc_v;
    assign hq_af     = {|wh_fWR_q, |wh_fWM_q, |rh_fRW_q, |rh_fRM_q};
    assign hq_inc_v  = {inc_WR, inc_WM, inc_RW, inc_RM};
    always_ff @(posedge aclk) begin : hq_pf_reg
        if (!aresetn) hq_pf_q <= '0;
        else          hq_pf_q <= (hq_pf_q | hq_inc_v) & ~flag_set;
    end
    assign hq_pf      = hq_pf_q;
    assign fc_flag_pop = ((flag_set[0] | flag_set[1]) && pop_v[1] && (rh_tail_idx == rh_head_idx))
                      || ((flag_set[2] | flag_set[3]) && pop_v[2] && (wh_tail_idx == wh_head_idx));
    assign fc_rel_nhq = ((rel_RM_d == REL_W'(N_HQ)) && (rel_RM_q != REL_W'(N_HQ)))
                     || ((rel_RW_d == REL_W'(N_HQ)) && (rel_RW_q != REL_W'(N_HQ)))
                     || ((rel_WM_d == REL_W'(N_HQ)) && (rel_WM_q != REL_W'(N_HQ)))
                     || ((rel_WR_d == REL_W'(N_HQ)) && (rel_WR_q != REL_W'(N_HQ)));

`ifndef SYNTHESIS
    // §12 SVAs: no overflow, flags only where the consumer waits, counters stay in range
    a_rh_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) rh_push_v |-> !rh_full);
    a_wh_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) wh_push_v |-> !wh_full);
    a_mq_no_overflow: assert property (@(posedge aclk) disable iff (!aresetn) mq_push_v |-> !mq_full);
    a_flag_owner_rh:  assert property (@(posedge aclk) disable iff (!aresetn)
        flag_set[0] |-> !rh_fRM_q[rh_tail_idx] && rh_hv);
    a_flag_owner_wh:  assert property (@(posedge aclk) disable iff (!aresetn)
        flag_set[2] |-> !wh_fWM_q[wh_tail_idx] && wh_hv);
    a_rel_bound: assert property (@(posedge aclk) disable iff (!aresetn)
        (rel_RM_q <= REL_W'(N_HQ)) && (rel_RW_q <= REL_W'(N_HQ)) && (rel_WM_q <= REL_W'(N_HQ)) && (rel_WR_q <= REL_W'(N_HQ)));
    a_dec_rm_nz: assert property (@(posedge aclk) disable iff (!aresetn) dec_RM |-> nzRM_q);
    a_dec_wm_nz: assert property (@(posedge aclk) disable iff (!aresetn) dec_WM |-> nzWM_q);
    a_dec_rw_nz: assert property (@(posedge aclk) disable iff (!aresetn) dec_RW |-> nzRW_q);
    a_dec_wr_nz: assert property (@(posedge aclk) disable iff (!aresetn) dec_WR |-> nzWR_q);
`endif

endmodule

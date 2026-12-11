`timescale 1ns / 1ps

// Lookup front end of the DPA lane cache (WAYS-way set associative, true LRU, one request per cycle):
//   ARQ / AWQ (2-entry input queues) -> S0 arbiter + credit check -> tag RAMs (BRAM, read latency 2)
//   -> S1 (read in flight) -> S2 (hit / victim / fill decision, tag write) -> S3 (push ROB, push FRQ, LRU / wbseq write).
// Also: tag RAM reset walk, invalidation flush walk (range of pages), credits (ROB / fills / write-backs).
// Per way and set (tag_ram[way][set]): {valid, dirty, tag[TB]}. Per set (set_ram[set]): {wbseq[SEQ_W], rank[WAYS]}:
// wbseq = sequence number of the last write-back issued from this set (a later fill of the evicted line must wait for it),
// rank[w] = LRU rank of way w (0 = most recently used, WAYS-1 = least recently used; always a permutation).
// Victim: lowest invalid way, else the way of rank WAYS-1. See doc/uarch_cache_ways.md.
module cache_filter #(
    parameter int unsigned ADDR_WIDTH  = 32,
    parameter int unsigned DATA_WIDTH  = 512,
    parameter int unsigned ID_WIDTH    = 4,
    parameter int unsigned OFFSET_BITS = 6,
    parameter int unsigned INDEX_BITS  = 9,                // set index bits
    parameter int unsigned WAYS        = 4,                // 1, 2, 4 or 8
    parameter int unsigned CACHE_SIZE  = cache_ss_pkg::CACHE_SIZE,   // total data bytes (ways x sets x line), checked against the geometry
    parameter int unsigned N_MSHR      = 32,
    parameter int unsigned N_ROB       = 8,
    parameter bit          OOO_EN      = 1'b0,              // 1: scheduler mode (doc/uarch_cache_v3.md §5), N_ROB unused
    parameter int unsigned N_MQ        = 64,                // OOO only (sequence width)
    parameter int unsigned SLOT_W      = 1,                 // OOO only: W slot index width
    localparam int unsigned L_SIZE_BITS = $clog2(DATA_WIDTH / 8),
    localparam int unsigned L_BEAT_BITS = OFFSET_BITS - L_SIZE_BITS,
    localparam int unsigned L_BB        = (L_BEAT_BITS < 1) ? 1 : L_BEAT_BITS,
    localparam int unsigned L_BPL       = 1 << L_BEAT_BITS,
    localparam int unsigned L_TB        = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS,
    localparam int unsigned L_LINE_W    = ADDR_WIDTH - OFFSET_BITS,
    localparam int unsigned L_SEQ_W     = OOO_EN ? ($clog2(N_MQ + N_MSHR) + 1) : ($clog2(N_MSHR) + 2),
    localparam int unsigned L_WB        = $clog2(WAYS),
    localparam int unsigned L_WAYW      = (L_WB < 1) ? 1 : L_WB,
    localparam int unsigned L_RKW       = L_WAYW
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------- client AR / AW (children of cache_line_splitter) ----------------
    input  logic [ID_WIDTH-1:0]     s_axi_arid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_araddr,
    input  logic [7:0]              s_axi_arlen,
    input  logic                    s_axi_arvalid,
    output logic                    s_axi_arready,

    input  logic [ID_WIDTH-1:0]     s_axi_awid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  logic [7:0]              s_axi_awlen,
    input  logic [2:0]              s_axi_awsize,
    input  logic                    s_axi_awvalid,
    output logic                    s_axi_awready,

    // ---------------- W buffer ----------------
    input  logic                    burst_avail,
    input  logic                    burst_full_head,
    output logic                    burst_pop,

    // ---------------- executor (ROB push at S3, retire pulses) ----------------
    output logic                    rob_push_valid,
    output logic                    rob_is_wr,
    output logic [ID_WIDTH-1:0]     rob_id,
    output logic [INDEX_BITS-1:0]   rob_idx,
    output logic [L_WAYW-1:0]       rob_way,
    output logic [L_BB-1:0]         rob_lo,
    output logic [L_BB-1:0]         rob_hi,
    output logic [L_BB-1:0]         rob_b_start,
    output logic [L_BB-1:0]         rob_nb,
    output logic                    rob_hit,
    output logic                    rob_fill,
    output logic                    rob_vdirty,
    output logic [L_TB-1:0]         rob_vtag,
    input  logic                    rob_retire,
    input  logic                    fill_retire,

    // ---------------- memory side (FRQ push, write-back sequence) ----------------
    output logic                    frq_push_valid,
    output logic [L_LINE_W-1:0]     frq_line,
    output logic                    frq_wait_v,
    output logic [L_SEQ_W-1:0]      frq_wait_seq,
    output logic [L_SEQ_W-1:0]      wb_dec_ptr,
    input  logic [L_SEQ_W-1:0]      wb_ack_ptr,
    input  logic                    wb_done,

    // ---------------- externally triggered invalidation ----------------
    input  logic                    invalid_valid,
    input  logic [ADDR_WIDTH-1:0]   invalid_address_start,
    input  logic [ADDR_WIDTH-1:0]   invalid_address_end,
    output logic                    invalid_done,

    // ---------------- OOO only (doc/uarch_cache_v3.md §5, §7.0); tied off in v2 ----------------
    input  logic                    s_axi_aruser,           // plast of the AR child
    input  logic                    s_axi_awuser,           // plast of the AW child
    input  logic [SLOT_W-1:0]       burst_slot,             // W slot of the burst at the winfo head
    input  logic                    sched_init_done,
    input  logic                    rd_ok,                  // read admission (scheduler, registered)
    input  logic                    wr_ok,                  // write admission
    input  logic                    sched_drained,          // scheduler idle (for invalidation)
    input  logic [WAYS-1:0]         pend_s1,                // pending slot per way (cache_route, S1)
    output logic [3:0][INDEX_BITS-1:0] lk1_set,             // S1 set replicas: 0,1 pend ways; 2 RH CAM; 3 WH CAM
    output logic                    accept_ar,
    output logic                    accept_aw,
    output logic                    s2_is_wr,
    output logic [ID_WIDTH-1:0]     s2_id,
    output logic                    s3_v,
    output logic                    s3_is_wr,
    output logic                    s3_plast,
    output logic [ID_WIDTH-1:0]     s3_id,
    output logic [INDEX_BITS-1:0]   s3_set,
    output logic [L_TB-1:0]         s3_tag,
    output logic [L_TB-1:0]         s3_vtag,
    output logic [L_WAYW-1:0]       s3_way,
    output logic                    s3_hit,
    output logic                    s3_phit,
    output logic                    s3_fill,
    output logic                    s3_fullw,
    output logic                    s3_vd,
    output logic                    s3_vp,
    output logic [L_BB-1:0]         s3_lo,
    output logic [L_BB-1:0]         s3_hi,
    output logic [L_SEQ_W-1:0]      s3_k1,
    output logic [L_SEQ_W-1:0]      s3_dec_b,
    output logic [SLOT_W-1:0]       s3_wslot
);

    // ---------------------------------------------------------
    // Geometry, types
    // ---------------------------------------------------------
    localparam int unsigned NUM_SETS  = 1 << INDEX_BITS;
    localparam int unsigned PAGE_BITS = L_TB + INDEX_BITS;      // {tag, index} = page number
    localparam int unsigned L_WE_W    = 2 + L_TB;
    localparam int unsigned L_SE_W    = L_SEQ_W + WAYS * L_RKW;
    localparam int unsigned L_RCW     = $clog2(N_ROB + 1);
    localparam int unsigned L_MCW     = $clog2(N_MSHR + 1);

    typedef struct packed {                         // way entry
        logic                valid;
        logic                dirty;
        logic [L_TB-1:0]     tag;
    } we_t;

    typedef struct packed {                         // per-set state
        logic [L_SEQ_W-1:0]            wbseq;
        logic [WAYS-1:0][L_RKW-1:0]    rank;        // rank[w] at [w*L_RKW +: L_RKW]
    } se_t;

    typedef struct packed {                         // S1 / S2 request
        logic                  is_wr;
        logic [ID_WIDTH-1:0]   id;
        logic [L_TB-1:0]       tag;
        logic [INDEX_BITS-1:0] idx;
        logic [L_BB-1:0]       lo;
        logic [L_BB-1:0]       hi;
        logic                  full;                // write covers the whole line, all strobes set
        logic                  plast;               // OOO: last child of its parent
        logic [SLOT_W-1:0]     wslot;               // OOO: W slot (writes)
    } stage_t;

    typedef struct packed {                         // S3 request (after the tag decision)
        logic                  is_wr;
        logic [ID_WIDTH-1:0]   id;
        logic [L_TB-1:0]       tag;
        logic [INDEX_BITS-1:0] idx;
        logic [L_BB-1:0]       lo;
        logic [L_BB-1:0]       hi;
        logic                  hit;
        logic                  fill;
        logic                  vdirty;
        logic [L_TB-1:0]       vtag;
        logic [L_SEQ_W-1:0]    k1;
        logic [L_SEQ_W-1:0]    dec_b;
        logic [L_WAYW-1:0]     way;                 // way hit / allocated
        logic [WAYS-1:0]       sel;                 // one-hot of way
        logic [WAYS-1:0][L_RKW-1:0] rank;           // ranks read at S2
        logic [WAYS-1:0][WAYS-1:0]  lt;             // lt[i][j] = rank[i] < rank[j]
        logic                  plast;               // OOO
        logic [SLOT_W-1:0]     wslot;               // OOO
        logic                  phit;                // OOO: tag match on a pending way
        logic                  vp;                  // OOO: chosen victim way is pending
        logic                  fullw;               // OOO: full-line write miss
    } s3_t;

    typedef struct packed {                         // AR queue entry
        logic [ID_WIDTH-1:0]   id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [INDEX_BITS-1:0] set;                 // hashed set, computed at the push
        logic [L_BB-1:0]       len;
        logic                  plast;               // OOO
    } arq_t;

    typedef struct packed {                         // AW queue entry
        logic [ID_WIDTH-1:0]   id;
        logic [ADDR_WIDTH-1:0] addr;
        logic [INDEX_BITS-1:0] set;                 // hashed set, computed at the push
        logic [L_BB-1:0]       len;
        logic                  geom_full;           // line aligned, len == BPL-1, size == full beat
        logic                  plast;               // OOO
    } awq_t;

    // READY stays 1: the lane testbench monitors tag_ram_state == 2'd1.
    typedef enum logic [1:0] {
        RESET       = 2'd0,
        READY       = 2'd1,
        FLUSHING    = 2'd2,
        FLUSH_DRAIN = 2'd3
    } tag_ram_state_t;

    // window test: seq k lies in [a, d) modulo 2**L_SEQ_W
    function automatic logic f_inwin(input logic [L_SEQ_W-1:0] k, input logic [L_SEQ_W-1:0] a, input logic [L_SEQ_W-1:0] d);
        f_inwin = (L_SEQ_W'(k - a) < L_SEQ_W'(d - a));
    endfunction

    // line offset of the beat: address bits [OFFSET_BITS-1:L_SIZE_BITS] (0 when a line is one beat)
    function automatic logic [L_BB-1:0] f_beat(input logic [ADDR_WIDTH-1:0] addr);
        f_beat = L_BB'((addr >> L_SIZE_BITS) & ADDR_WIDTH'(L_BPL - 1));
    endfunction

    // ---------------------------------------------------------
    // Signals
    // ---------------------------------------------------------
    tag_ram_state_t tag_ram_state;
    logic [INDEX_BITS-1:0] tag_ram_reset_i;
    logic [PAGE_BITS-1:0]  flush_page, flush_page_end;
    logic                  invalid_done_reg;

    logic                  prefer_w_q;
    logic                  arq_full, arq_hv, arq_pop, awq_full, awq_hv, awq_pop;
    arq_t                  arq_in, arq_h;
    awq_t                  awq_in, awq_h;
    logic [$bits(arq_t)-1:0] arq_head_raw;
    logic [$bits(awq_t)-1:0] awq_head_raw;
    logic [INDEX_BITS-1:0] arq_idx, awq_idx;
    logic                  blk_ar, blk_aw, elig_ar, elig_aw, pick_w, gate, accept;

    logic                  s1_v_q, s2_v_q, s3_v_q;
    stage_t                s1_q, s2_q, s0_req;
    s3_t                   s3_q;

    // tag RAMs (one per way) and the per-set RAM (wbseq, ranks); write request registered
    (* ram_style = "block" *) logic [L_WE_W-1:0] tag_ram [WAYS][NUM_SETS];
    (* ram_style = "block" *) logic [L_SE_W-1:0] set_ram [NUM_SETS];
    logic                  tag_wr_en_q, tag_wr_en_d;          // some write (way RAM or set RAM) pending
    logic [WAYS-1:0]       tag_wr_we_q, tag_wr_we_d;          // per-way write enables
    logic                  tag_wr_rst_q, tag_wr_rst_d;        // the pending write is a reset-walk write
    logic [INDEX_BITS-1:0] tag_wr_addr_q, tag_wr_addr_d;
    logic [L_WE_W-1:0]     tag_wr_data_q, tag_wr_data_d;      // shared by all ways
    logic [INDEX_BITS-1:0] tag_rd_addr;
    logic [L_WE_W-1:0]     tag_rd_q [WAYS], tag_rdata_raw [WAYS];
    logic [L_SE_W-1:0]     set_rd_q, set_rdata_raw;
    we_t                   te [WAYS];
    se_t                   se;
    logic                  set_wr_en;
    logic [L_SE_W-1:0]     set_wr_data;

    // flush read-modify-write pipeline
    logic                  fl_v1_q, fl_v2_q;
    logic [L_TB-1:0]       fl_tag1_q, fl_tag2_q, flush_tag;
    logic [INDEX_BITS-1:0] fl_idx1_q, fl_idx2_q, flush_index, flush_set;
    logic [WAYS-1:0]       flush_hit_oh;

    // S2 decision
    logic                  s2_hit, s2_vdirty, s2_fill, s2_vict_inv, any_inv;
    logic [WAYS-1:0]       s2_hit_oh, s2_sel_oh, inv_vec, inv_oh, lru_oh, vict_oh, dirty_vec;
    logic [L_WAYW-1:0]     s2_way;
    logic [L_TB-1:0]       s2_vtag;
    logic                  s2_hit_dirty;
    logic [WAYS-1:0][WAYS-1:0] s2_lt;
    logic                  s2_phit, s2_fullw, s2_vp;          // OOO
    logic [WAYS-1:0]       pend_s2_q;                         // OOO: pending slot per way at S2
    logic [INDEX_BITS-1:0] s1_idx_rep_q [4];                  // OOO: S1 set replicas
    // S3 LRU update
    logic [WAYS-1:0]       s3_inc;
    logic [WAYS-1:0][L_RKW-1:0] s3_rank_new;
    logic [L_SEQ_W-1:0]    s3_wbseq_new;
    logic [L_SEQ_W-1:0]    wb_dec_ptr_q;

    // credits
    logic [L_RCW-1:0]      rob_cred_q, rob_plus;
    logic [L_MCW-1:0]      fill_cred_q, fill_plus, wbc_cred_q, wbc_plus;
    logic                  rob_ok_q, fill_ok_q, wbc_ok_q;
    logic                  fill_give_s3, wbc_give_s3, drained, drained_cred;

    // probes (stable names used by the testbenches)
    logic [L_RCW-1:0]      rob_cnt;
    logic [L_MCW-1:0]      fills_out, wb_out;

    // ---------------------------------------------------------
    // Input queues
    // ---------------------------------------------------------
    // hashed set of a line address (cache_ss_pkg::cache_set_hash)
    function automatic logic [INDEX_BITS-1:0] f_set(input logic [ADDR_WIDTH-1:0] a);
        logic [L_TB-1:0]       t;
        logic [INDEX_BITS-1:0] i;
        t = a[ADDR_WIDTH-1 -: L_TB];
        i = a[OFFSET_BITS +: INDEX_BITS];
        return INDEX_BITS'(cache_ss_pkg::cache_set_hash(32'(t), 16'(i), INDEX_BITS));
    endfunction

    assign arq_in = '{id: s_axi_arid, addr: s_axi_araddr, set: f_set(s_axi_araddr), len: L_BB'(s_axi_arlen),
                      plast: s_axi_aruser};
    assign awq_in = '{id: s_axi_awid, addr: s_axi_awaddr, set: f_set(s_axi_awaddr), len: L_BB'(s_axi_awlen),
                      geom_full: (s_axi_awaddr[OFFSET_BITS-1:0] == '0) && (s_axi_awlen == 8'(L_BPL - 1))
                                 && (s_axi_awsize == 3'(L_SIZE_BITS)), plast: s_axi_awuser};

    assign s_axi_arready = !arq_full;
    assign s_axi_awready = !awq_full;

    cache_fifo #(.WIDTH($bits(arq_t)), .DEPTH(2)) arq_fifo_inst (
        .aclk, .aresetn,
        .push_valid(s_axi_arvalid && s_axi_arready), .push_data(arq_in), .full(arq_full),
        .head_valid(arq_hv), .head_data(arq_head_raw), .pop(arq_pop),
        .count(), .count_next()
    );

    cache_fifo #(.WIDTH($bits(awq_t)), .DEPTH(2)) awq_fifo_inst (
        .aclk, .aresetn,
        .push_valid(s_axi_awvalid && s_axi_awready), .push_data(awq_in), .full(awq_full),
        .head_valid(awq_hv), .head_data(awq_head_raw), .pop(awq_pop),
        .count(), .count_next()
    );

    assign arq_h   = arq_t'(arq_head_raw);
    assign awq_h   = awq_t'(awq_head_raw);
    assign arq_idx = arq_h.set;
    assign awq_idx = awq_h.set;

    // ---------------------------------------------------------
    // S0: arbitration and accept
    // ---------------------------------------------------------
    assign blk_ar = (s1_v_q && s1_q.idx == arq_idx) || (s2_v_q && s2_q.idx == arq_idx) || (tag_wr_en_q && tag_wr_addr_q == arq_idx);
    assign blk_aw = (s1_v_q && s1_q.idx == awq_idx) || (s2_v_q && s2_q.idx == awq_idx) || (tag_wr_en_q && tag_wr_addr_q == awq_idx);

    assign elig_ar = arq_hv && !blk_ar && (!OOO_EN || rd_ok);
    assign elig_aw = awq_hv && burst_avail && !blk_aw && (!OOO_EN || wr_ok);
    assign pick_w  = elig_aw && (!elig_ar || prefer_w_q);
    assign gate    = (tag_ram_state == READY) && !invalid_valid
                     && (OOO_EN ? sched_init_done : (rob_ok_q && fill_ok_q && wbc_ok_q));
    assign accept  = gate && (elig_ar || elig_aw);
    assign accept_ar = accept && !pick_w;
    assign accept_aw = accept && pick_w;

    assign arq_pop   = accept && !pick_w;
    assign awq_pop   = accept && pick_w;
    assign burst_pop = awq_pop;

    always_comb begin : s0_request
        if (pick_w) begin
            s0_req = '{is_wr: 1'b1, id: awq_h.id, tag: awq_h.addr[ADDR_WIDTH-1 -: L_TB], idx: awq_idx,
                       lo: f_beat(awq_h.addr), hi: f_beat(awq_h.addr) + awq_h.len,
                       full: awq_h.geom_full && burst_full_head, plast: awq_h.plast, wslot: burst_slot};
        end else begin
            s0_req = '{is_wr: 1'b0, id: arq_h.id, tag: arq_h.addr[ADDR_WIDTH-1 -: L_TB], idx: arq_idx,
                       lo: f_beat(arq_h.addr), hi: f_beat(arq_h.addr) + arq_h.len,
                       full: 1'b0, plast: arq_h.plast, wslot: '0};
        end
    end

    always_ff @(posedge aclk) begin : arb_pref
        if (!aresetn)          prefer_w_q <= 1'b0;
        else if (accept)       prefer_w_q <= !pick_w;      // the one not served last wins a tie
    end

    // ---------------------------------------------------------
    // Tag RAM: write request registered (decided at t, written at the end of t+1), read latency 2
    // ---------------------------------------------------------
    // the flush walk goes over lines {tag, index}; a line lives in set index ^ fold(tag)
    assign {flush_tag, flush_index} = flush_page;
    assign flush_set = INDEX_BITS'(cache_ss_pkg::cache_set_hash(32'(flush_tag), 16'(flush_index), INDEX_BITS));

    always_comb begin : tag_rd_addr_mux
        if (tag_ram_state == FLUSHING) tag_rd_addr = flush_set;
        else if (pick_w)               tag_rd_addr = awq_idx;
        else                           tag_rd_addr = arq_idx;
    end

    always_ff @(posedge aclk) begin : tag_ram_wr
        for (int w = 0; w < WAYS; w++) begin
            if (tag_wr_we_q[w]) tag_ram[w][tag_wr_addr_q] <= tag_wr_data_q;
        end
    end

    always_ff @(posedge aclk) begin : tag_ram_rd
        for (int w = 0; w < WAYS; w++) begin
            tag_rd_q[w]      <= tag_ram[w][tag_rd_addr];
            tag_rdata_raw[w] <= tag_rd_q[w];
        end
    end

    // per-set RAM: written at the same edge as the way RAM (S3 of the lookup) or by the reset walk
    function automatic logic [L_SE_W-1:0] f_set_init();
        se_t r;
        r.wbseq = '0;
        for (int w = 0; w < WAYS; w++) r.rank[w] = L_RKW'(w);
        return L_SE_W'(r);
    endfunction

    assign set_wr_en   = s3_v_q || tag_wr_rst_q;
    assign set_wr_data = tag_wr_rst_q ? f_set_init() : L_SE_W'(se_t'{wbseq: s3_wbseq_new, rank: s3_rank_new});

    always_ff @(posedge aclk) begin : set_ram_wr
        if (set_wr_en) set_ram[tag_wr_addr_q] <= set_wr_data;
    end

    always_ff @(posedge aclk) begin : set_ram_rd
        set_rd_q      <= set_ram[tag_rd_addr];
        set_rdata_raw <= set_rd_q;
    end

    always_comb begin : unpack_rdata
        for (int w = 0; w < WAYS; w++) te[w] = we_t'(tag_rdata_raw[w]);
        se = se_t'(set_rdata_raw);
    end

    // one-hot to index
    function automatic logic [L_WAYW-1:0] f_enc(input logic [WAYS-1:0] oh);
        logic [L_WAYW-1:0] r;
        r = '0;
        for (int w = 0; w < WAYS; w++) if (oh[w]) r = r | L_WAYW'(w);
        return r;
    endfunction

    // flush: ways whose valid entry holds the page tag
    always_comb begin : flush_match
        for (int w = 0; w < WAYS; w++) flush_hit_oh[w] = te[w].valid && (te[w].tag == fl_tag2_q);
    end

    generate
    if (!OOO_EN) begin : gen_v2_s2
        always_comb begin : s2_decide
            s2_vtag = '0;
            for (int w = 0; w < WAYS; w++) begin
                s2_hit_oh[w] = te[w].valid && (te[w].tag == s2_q.tag);
                inv_vec[w]   = !te[w].valid;
                dirty_vec[w] = te[w].dirty;
                lru_oh[w]    = (se.rank[w] == L_RKW'(WAYS - 1));
            end
            any_inv  = |inv_vec;
            inv_oh   = inv_vec & (~inv_vec + WAYS'(1));              // lowest set bit
            vict_oh  = any_inv ? inv_oh : lru_oh;
            for (int w = 0; w < WAYS; w++) if (vict_oh[w]) s2_vtag = s2_vtag | te[w].tag;
            s2_hit       = |s2_hit_oh;
            s2_sel_oh    = s2_hit ? s2_hit_oh : vict_oh;
            s2_way       = f_enc(s2_sel_oh);
            s2_vict_inv  = !s2_hit && any_inv;
            s2_vdirty    = !s2_hit && !any_inv && |(lru_oh & dirty_vec);
            s2_fill      = !s2_hit && !(s2_q.is_wr && s2_q.full);
            s2_hit_dirty = |(s2_hit_oh & dirty_vec);
            for (int i = 0; i < WAYS; i++) begin
                for (int j = 0; j < WAYS; j++) s2_lt[i][j] = (i != j) && (se.rank[i] < se.rank[j]);
            end
            s2_phit  = 1'b0;
            s2_fullw = 1'b0;
            s2_vp    = 1'b0;
        end
    end else begin : gen_ooo_s2
        // S2 decision (OOO, doc §5.3): a tag match on a pending way is a phit (no allocation, no fill, routed to MQ);
        // the victim skips pending ways: invalid-first, else LRU among the non-pending ways, else the LRU way
        always_comb begin : s2_decide_ooo
            logic [WAYS-1:0] np, inv_np, inv_oh_np, lrunp_oh;
            s2_vtag = '0;
            for (int w = 0; w < WAYS; w++) begin
                s2_hit_oh[w] = te[w].valid && (te[w].tag == s2_q.tag);
                inv_vec[w]   = !te[w].valid;
                dirty_vec[w] = te[w].dirty;
                lru_oh[w]    = (se.rank[w] == L_RKW'(WAYS - 1));
            end
            for (int i = 0; i < WAYS; i++) begin
                for (int j = 0; j < WAYS; j++) s2_lt[i][j] = (i != j) && (se.rank[i] < se.rank[j]);
            end
            np        = ~pend_s2_q;
            inv_np    = inv_vec & np;
            any_inv   = |inv_np;
            inv_oh_np = inv_np & (~inv_np + WAYS'(1));
            for (int w = 0; w < WAYS; w++) begin
                lrunp_oh[w] = np[w];
                for (int v = 0; v < WAYS; v++) if (v != w) lrunp_oh[w] = lrunp_oh[w] && (pend_s2_q[v] || s2_lt[v][w]);
            end
            vict_oh      = any_inv ? inv_oh_np : ((|np) ? lrunp_oh : lru_oh);
            for (int w = 0; w < WAYS; w++) if (vict_oh[w]) s2_vtag = s2_vtag | te[w].tag;
            s2_hit       = |s2_hit_oh;
            s2_phit      = |(s2_hit_oh & pend_s2_q);
            s2_sel_oh    = s2_hit ? s2_hit_oh : vict_oh;
            s2_way       = f_enc(s2_sel_oh);
            s2_vict_inv  = !s2_hit && any_inv;
            s2_vdirty    = !s2_hit && |(vict_oh & dirty_vec);
            s2_fill      = !s2_hit && !(s2_q.is_wr && s2_q.full);
            s2_fullw     = !s2_hit && s2_q.is_wr && s2_q.full;
            s2_vp        = |(vict_oh & pend_s2_q);
            s2_hit_dirty = |(s2_hit_oh & dirty_vec);
        end
    end
    endgenerate

    // S3: LRU / wbseq update (the selected way becomes MRU; the ways that were more recent age by one)
    always_comb begin : s3_lru
        for (int i = 0; i < WAYS; i++) begin
            s3_inc[i]      = |(s3_q.sel & s3_q.lt[i]);
            s3_rank_new[i] = s3_q.sel[i] ? L_RKW'(0) : (s3_q.rank[i] + L_RKW'(s3_inc[i]));
        end
        s3_wbseq_new = s3_q.vdirty ? s3_q.dec_b : s3_q.k1;
    end

    // write request priority: reset walk, flush, lookup (never active together)
    always_comb begin : tag_wr_req
        tag_wr_addr_d = s2_q.idx;
        tag_wr_data_d = we_t'{valid: 1'b1, dirty: s2_q.is_wr | s2_hit_dirty, tag: s2_q.tag};
        tag_wr_we_d   = s2_v_q ? s2_sel_oh : '0;
        if (tag_ram_state == RESET) begin
            tag_wr_addr_d = tag_ram_reset_i;
            tag_wr_data_d = '0;
            tag_wr_we_d   = '1;
        end else if (fl_v2_q) begin
            // flush: clear valid and dirty of the matching way (invalidation drops the line: no later write-back)
            tag_wr_addr_d = fl_idx2_q;
            tag_wr_data_d = we_t'{valid: 1'b0, dirty: 1'b0, tag: fl_tag2_q};
            tag_wr_we_d   = flush_hit_oh;
        end
        tag_wr_en_d  = (tag_ram_state == RESET) || (fl_v2_q && |flush_hit_oh) || s2_v_q;
        tag_wr_rst_d = (tag_ram_state == RESET);
    end

    always_ff @(posedge aclk) begin : tag_wr_req_en_reg
        if (!aresetn) begin
            tag_wr_en_q  <= 1'b0;
            tag_wr_we_q  <= '0;
            tag_wr_rst_q <= 1'b0;
        end else begin
            tag_wr_en_q  <= tag_wr_en_d;
            tag_wr_we_q  <= tag_wr_we_d;
            tag_wr_rst_q <= tag_wr_rst_d;
        end
    end

    always_ff @(posedge aclk) begin : tag_wr_req_reg
        tag_wr_addr_q <= tag_wr_addr_d;
        tag_wr_data_q <= tag_wr_data_d;
    end

    // flush read-modify-write pipeline: page read at stage 0 (FLUSHING cycle), tag at stage 2
    always_ff @(posedge aclk) begin : flush_pipe_v
        if (!aresetn) begin
            fl_v1_q <= 1'b0;
            fl_v2_q <= 1'b0;
        end else begin
            fl_v1_q <= (tag_ram_state == FLUSHING);
            fl_v2_q <= fl_v1_q;
        end
    end

    always_ff @(posedge aclk) begin : flush_pipe_d
        fl_tag1_q <= flush_tag;
        fl_idx1_q <= flush_set;
        fl_tag2_q <= fl_tag1_q;
        fl_idx2_q <= fl_idx1_q;
    end

    // ---------------------------------------------------------
    // Reset walk / invalidation walk
    // ---------------------------------------------------------
    assign drained_cred = OOO_EN ? (sched_drained && !s1_v_q && !s2_v_q && !s3_v_q)
                        : ((rob_cred_q == L_RCW'(N_ROB)) && (fill_cred_q == L_MCW'(N_MSHR)) && (wbc_cred_q == L_MCW'(N_MSHR)));
    assign drained      = drained_cred && !tag_wr_en_q;

    always_ff @(posedge aclk) begin : tag_update_logic
        if (!aresetn) begin
            tag_ram_state    <= RESET;
            tag_ram_reset_i  <= '0;
            flush_page       <= '0;
            invalid_done_reg <= 1'b0;
        end else begin
            invalid_done_reg <= 1'b0;                  // invalid_done pulses for exactly one cycle

            case (tag_ram_state)
                RESET: begin
                    if (tag_ram_reset_i == INDEX_BITS'(NUM_SETS - 1)) tag_ram_state <= READY;
                    else                                              tag_ram_reset_i <= tag_ram_reset_i + INDEX_BITS'(1);
                end
                READY: begin
                    // start only when nothing is in flight; !invalid_done_reg: the requester drops invalid_valid
                    // the cycle after it sees invalid_done
                    if (invalid_valid && !invalid_done_reg && drained) begin
                        if (invalid_address_start[ADDR_WIDTH-1 -: PAGE_BITS] <= invalid_address_end[ADDR_WIDTH-1 -: PAGE_BITS]) begin
                            flush_page     <= invalid_address_start[ADDR_WIDTH-1 -: PAGE_BITS];
                            flush_page_end <= invalid_address_end[ADDR_WIDTH-1 -: PAGE_BITS];
                            tag_ram_state  <= FLUSHING;
                        end else begin
                            invalid_done_reg <= 1'b1;  // malformed range: nothing to invalidate, just ack
                        end
                    end
                end
                FLUSHING: begin
                    if (flush_page == flush_page_end) tag_ram_state <= FLUSH_DRAIN;
                    else                              flush_page    <= flush_page + PAGE_BITS'(1);
                end
                FLUSH_DRAIN: begin
                    if (!fl_v1_q && !fl_v2_q) begin
                        tag_ram_state    <= READY;
                        invalid_done_reg <= 1'b1;
                    end
                end
                default: ;
            endcase
        end
    end

    assign invalid_done = invalid_done_reg;

    // ---------------------------------------------------------
    // S1 / S2 / S3 pipeline registers
    // ---------------------------------------------------------
    always_ff @(posedge aclk) begin : stage_valid
        if (!aresetn) begin
            s1_v_q <= 1'b0;
            s2_v_q <= 1'b0;
            s3_v_q <= 1'b0;
        end else begin
            s1_v_q <= accept;
            s2_v_q <= s1_v_q;
            s3_v_q <= s2_v_q;
        end
    end

    always_ff @(posedge aclk) begin : stage_data
        s1_q <= s0_req;
        s2_q <= s1_q;
        s3_q <= '{is_wr: s2_q.is_wr, id: s2_q.id, tag: s2_q.tag, idx: s2_q.idx, lo: s2_q.lo, hi: s2_q.hi,
                  hit: s2_hit, fill: s2_fill, vdirty: s2_vdirty, vtag: s2_vtag, k1: se.wbseq, dec_b: wb_dec_ptr_q,
                  way: s2_way, sel: s2_sel_oh, rank: se.rank, lt: s2_lt,
                  plast: s2_q.plast, wslot: s2_q.wslot, phit: s2_phit, vp: s2_vp, fullw: s2_fullw};
    end

    // OOO: S1 set replicas (fanout of the pend tables and the CAMs) and the S2 pending snapshot
    always_ff @(posedge aclk) begin : s1_idx_rep_reg
        for (int i = 0; i < 4; i++) s1_idx_rep_q[i] <= s0_req.idx;
    end

    generate
    if (OOO_EN) begin : gen_ooo_pend
        always_ff @(posedge aclk) begin : pend_s2_reg
            if (!aresetn) pend_s2_q <= '0;
            else          pend_s2_q <= pend_s1;
        end
    end else begin : gen_v2_pend
        assign pend_s2_q = '0;
    end
    endgenerate

    assign lk1_set = {s1_idx_rep_q[3], s1_idx_rep_q[2], s1_idx_rep_q[1], s1_idx_rep_q[0]};
    assign s2_is_wr = s2_q.is_wr;
    assign s2_id    = s2_q.id;

    assign s3_v      = s3_v_q;
    assign s3_is_wr  = s3_q.is_wr;
    assign s3_plast  = s3_q.plast;
    assign s3_id     = s3_q.id;
    assign s3_set    = s3_q.idx;
    assign s3_tag    = s3_q.tag;
    assign s3_vtag   = s3_q.vtag;
    assign s3_way    = s3_q.way;
    assign s3_hit    = s3_q.hit;
    assign s3_phit   = s3_q.phit;
    assign s3_fill   = s3_q.fill;
    assign s3_fullw  = s3_q.fullw;
    assign s3_vd     = s3_q.vdirty;
    assign s3_vp     = s3_q.vp;
    assign s3_lo     = s3_q.lo;
    assign s3_hi     = s3_q.hi;
    assign s3_k1     = s3_q.k1;
    assign s3_dec_b  = s3_q.dec_b;
    assign s3_wslot  = s3_q.wslot;

    always_ff @(posedge aclk) begin : wb_dec_reg
        if (!aresetn)                     wb_dec_ptr_q <= '0;
        else if (s2_v_q && s2_vdirty)     wb_dec_ptr_q <= wb_dec_ptr_q + L_SEQ_W'(1);
    end

    assign wb_dec_ptr = wb_dec_ptr_q;

    // ---------------------------------------------------------
    // S3: ROB / FRQ push
    // ---------------------------------------------------------
    assign rob_push_valid = s3_v_q;
    assign rob_is_wr      = s3_q.is_wr;
    assign rob_id         = s3_q.id;
    assign rob_idx        = s3_q.idx;
    assign rob_way        = s3_q.way;
    assign rob_lo         = s3_q.lo;
    assign rob_hi         = s3_q.hi;
    assign rob_b_start    = s3_q.hit ? s3_q.lo : '0;
    assign rob_nb         = s3_q.hit ? (s3_q.hi - s3_q.lo) : L_BB'(L_BPL - 1);
    assign rob_hit        = s3_q.hit;
    assign rob_fill       = s3_q.fill;
    assign rob_vdirty     = s3_q.vdirty;
    assign rob_vtag       = s3_q.vtag;

    assign frq_push_valid = s3_v_q && s3_q.fill;
    // line address = {tag, set ^ fold(tag)} (s3_q.idx is the hashed set)
    assign frq_line       = {s3_q.tag, INDEX_BITS'(cache_ss_pkg::cache_idx_unhash(32'(s3_q.tag), 16'(s3_q.idx), INDEX_BITS))};
    assign frq_wait_v     = f_inwin(s3_q.k1, wb_ack_ptr, s3_q.dec_b);
    assign frq_wait_seq   = s3_q.k1;

    // ---------------------------------------------------------
    // Credits (reset to max, *_ok_q registered)
    //   rob:  taken at S0, back when the executor retires the entry
    //   fill: taken at S0, back at S3 if no fill is needed, else when the executor consumes the fill entry
    //   wbc:  taken at S0, back at S3 if no write-back is needed, else on the write-back's B
    // ---------------------------------------------------------
    generate
    if (!OOO_EN) begin : gen_v2_cred
        assign fill_give_s3 = s3_v_q && !s3_q.fill;
        assign wbc_give_s3  = s3_v_q && !s3_q.vdirty;

        assign rob_plus  = rob_cred_q  + L_RCW'(rob_retire);
        assign fill_plus = fill_cred_q + L_MCW'(fill_give_s3) + L_MCW'(fill_retire);
        assign wbc_plus  = wbc_cred_q  + L_MCW'(wbc_give_s3)  + L_MCW'(wb_done);

        always_ff @(posedge aclk) begin : credits
            if (!aresetn) begin
                rob_cred_q  <= L_RCW'(N_ROB);
                fill_cred_q <= L_MCW'(N_MSHR);
                wbc_cred_q  <= L_MCW'(N_MSHR);
                rob_ok_q    <= 1'b1;
                fill_ok_q   <= 1'b1;
                wbc_ok_q    <= 1'b1;
            end else begin
                rob_cred_q  <= rob_plus  - L_RCW'(accept);
                fill_cred_q <= fill_plus - L_MCW'(accept);
                wbc_cred_q  <= wbc_plus  - L_MCW'(accept);
                rob_ok_q    <= accept ? (rob_plus  >= L_RCW'(2)) : (rob_plus  >= L_RCW'(1));
                fill_ok_q   <= accept ? (fill_plus >= L_MCW'(2)) : (fill_plus >= L_MCW'(1));
                wbc_ok_q    <= accept ? (wbc_plus  >= L_MCW'(2)) : (wbc_plus  >= L_MCW'(1));
            end
        end

        assign rob_cnt   = L_RCW'(N_ROB)  - rob_cred_q;
        assign fills_out = L_MCW'(N_MSHR) - fill_cred_q;
        assign wb_out    = L_MCW'(N_MSHR) - wbc_cred_q;
    end else begin : gen_ooo_cred
        // OOO: admission and resource credits live in cache_arscan_credits (cache_sched_ooo)
        assign rob_ok_q  = 1'b1;
        assign fill_ok_q = 1'b1;
        assign wbc_ok_q  = 1'b1;
        assign rob_cnt   = '0;
        assign fills_out = '0;
        assign wb_out    = '0;
    end
    endgenerate

`ifndef SYNTHESIS
    initial begin
        assert (WAYS == 1 || WAYS == 2 || WAYS == 4 || WAYS == 8) else $fatal(1, "cache_filter: WAYS=%0d must be 1, 2, 4 or 8", WAYS);
        assert (N_MSHR >= 2 && N_MSHR <= 64) else $fatal(1, "cache_filter: N_MSHR=%0d outside [2,64]", N_MSHR);
        // flush read-modify-write: pages that hash to the same set within 3 cycles (the write lands 3 cycles after the read) are
        // safe because they carry different tags: each one matches (and writes) only its own way, or none; one set is enough
        assert (NUM_SETS >= 2) else $fatal(1, "cache_filter: NUM_SETS=%0d < 2", NUM_SETS);
        assert ((1 << (L_WB + INDEX_BITS + L_BEAT_BITS)) * (DATA_WIDTH / 8) == CACHE_SIZE)
            else $fatal(1, "cache_filter: ways x sets x line = %0d bytes != CACHE_SIZE (%0d)",
                        (1 << (L_WB + INDEX_BITS + L_BEAT_BITS)) * (DATA_WIDTH / 8), CACHE_SIZE);
        assert (INDEX_BITS <= cache_ss_pkg::CACHE_MAX_IB)
            else $fatal(1, "cache_filter: INDEX_BITS=%0d > cache_ss_pkg::CACHE_MAX_IB=%0d (hash functions)", INDEX_BITS, cache_ss_pkg::CACHE_MAX_IB);
        assert (L_TB <= 32) else $fatal(1, "cache_filter: tag width %0d > 32 (hash functions take a 32-bit tag)", L_TB);
    end

    // ---- N-way state invariants (doc/uarch_cache_ways.md A12) ----
    // ranks of the set read at S2 form a permutation of 0..WAYS-1
    logic rank_perm_ok, dup_tag;
    always_comb begin : sva_helpers
        logic [(1<<L_RKW)-1:0] seen;
        seen = '0; rank_perm_ok = 1'b1; dup_tag = 1'b0;
        for (int w = 0; w < WAYS; w++) begin
            if (int'(se.rank[w]) >= WAYS) rank_perm_ok = 1'b0;
            else if (seen[se.rank[w]]) rank_perm_ok = 1'b0;
            else seen[se.rank[w]] = 1'b1;
            for (int v = w + 1; v < WAYS; v++) if (te[w].valid && te[v].valid && te[w].tag == te[v].tag) dup_tag = 1'b1;
        end
    end
    a_s2_onehot: assert property (@(posedge aclk) disable iff (!aresetn)
        s2_v_q |-> $onehot0(s2_hit_oh) && $onehot(s2_sel_oh));
    a_rank_perm: assert property (@(posedge aclk) disable iff (!aresetn) s2_v_q |-> rank_perm_ok);
    a_no_dup_tag: assert property (@(posedge aclk) disable iff (!aresetn) s2_v_q |-> !dup_tag);
    a_inv_first: assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN)
        (s2_v_q && !s2_hit && any_inv) |-> !te[s2_way].valid);
    a_s3_wr_pending: assert property (@(posedge aclk) disable iff (!aresetn)
        s3_v_q |-> (tag_wr_en_q && tag_wr_addr_q == s3_q.idx));
    a_no_s3_rst: assert property (@(posedge aclk) disable iff (!aresetn) !(s3_v_q && tag_wr_rst_q));
    a_flush_onehot0: assert property (@(posedge aclk) disable iff (!aresetn) fl_v2_q |-> $onehot0(flush_hit_oh));

    a_rob_cred_bound:  assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN) rob_cred_q  <= L_RCW'(N_ROB));
    a_fill_cred_bound: assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN) fill_cred_q <= L_MCW'(N_MSHR));
    a_wbc_cred_bound:  assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN) wbc_cred_q  <= L_MCW'(N_MSHR));
    // the flush never runs with work in flight
    a_flush_drained:   assert property (@(posedge aclk) disable iff (!aresetn)
        (tag_ram_state == FLUSHING) |-> drained_cred);
    // the lookup never starts while a tag write to the same set is pending (S1 / S2 / registered write)
    a_no_accept_wr_pending: assert property (@(posedge aclk) disable iff (!aresetn)
        accept |-> !(tag_wr_en_q && tag_wr_addr_q == tag_rd_addr));
    // client lengths fit the beats-per-line field (the splitter guarantees it)
    a_arlen_in_line: assert property (@(posedge aclk) disable iff (!aresetn)
        (s_axi_arvalid && s_axi_arready) |-> (s_axi_arlen < 8'(L_BPL)));
    a_awlen_in_line: assert property (@(posedge aclk) disable iff (!aresetn)
        (s_axi_awvalid && s_axi_awready) |-> (s_axi_awlen < 8'(L_BPL)));
    // a wait on the write-back sequence is only possible inside the outstanding window
    a_wb_window: assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN)
        s3_v_q |-> (L_SEQ_W'(s3_q.dec_b - wb_ack_ptr) <= L_SEQ_W'(N_MSHR)));
    a_wb_wait_window: assert property (@(posedge aclk) disable iff (!aresetn || OOO_EN)
        (s3_v_q && frq_wait_v) |-> (L_SEQ_W'(s3_q.k1 - wb_ack_ptr) < L_SEQ_W'(N_MSHR)));
`endif

endmodule

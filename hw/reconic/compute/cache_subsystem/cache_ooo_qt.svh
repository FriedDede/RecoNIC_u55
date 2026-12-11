// cache_ooo_qt.svh: widths and the queue payload of the lane cache out-of-order scheduler (doc/uarch_cache_v3.md §1, §7.1).
// Included in module scope (after the parameter list) by cache_sched_ooo, cache_route, cache_queues, cache_arb,
// cache_arscan_credits and (phase B) cache_beat_ooo. Every module passes the payload as a flat vector of width QW and
// casts it with ooo_q_t, so the layout below is the single definition.
// Needs from the including module: ADDR_WIDTH, OFFSET_BITS, DATA_WIDTH, ID_WIDTH, INDEX_BITS, WAYS, N_MSHR, N_MQ, N_WR.
localparam int unsigned L_SIZE_BITS = $clog2(DATA_WIDTH / 8);
localparam int unsigned L_BEAT_BITS = OFFSET_BITS - L_SIZE_BITS;                // beat index bits in a line (may be 0)
localparam int unsigned L_BB        = (L_BEAT_BITS < 1) ? 1 : L_BEAT_BITS;
localparam int unsigned L_BPL       = 1 << L_BEAT_BITS;
localparam int unsigned L_TB        = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS;
localparam int unsigned L_LINE_W    = ADDR_WIDTH - OFFSET_BITS;
localparam int unsigned L_WB        = $clog2(WAYS);
localparam int unsigned L_WAYW      = (L_WB < 1) ? 1 : L_WB;
localparam int unsigned L_SEQ_W     = $clog2(N_MQ + N_MSHR) + 1;                // §1: clog2(N_MQ + N_MSHR) + 1
localparam int unsigned GSEQ_W      = 16;                                       // lead decision Q1 (2026-12-10)
localparam int unsigned L_WSLOT_W   = (N_WR > 1) ? $clog2(N_WR) : 1;
// MQ scan entry {line, fill, wait_v, wait_seq} (§7.8)
localparam int unsigned L_SCAN_W    = L_LINE_W + 2 + L_SEQ_W;
localparam int unsigned SC_SEQ_LSB  = 0;
localparam int unsigned SC_WAITV    = L_SEQ_W;
localparam int unsigned SC_FILL     = L_SEQ_W + 1;
localparam int unsigned SC_LINE_LSB = L_SEQ_W + 2;

// Queue payload (MQ, RH, WH, nxt, cur). Field names follow §7.1; lo/hi/hit/tag/wslot are the v2 ROB fields.
// wR / wW: fence waits on RH and WH (§7.5). gseq: arbiter age (§7.10).
typedef struct packed {
    logic                  is_wr;
    logic [ID_WIDTH-1:0]   id;
    logic                  plast;
    logic [INDEX_BITS-1:0] set;
    logic [L_WAYW-1:0]     way;
    logic [L_TB-1:0]       tag;
    logic [L_TB-1:0]       vtag;
    logic                  hit;
    logic                  fill;
    logic                  vd;
    logic                  fullw;
    logic                  phit;
    logic [L_BB-1:0]       lo;
    logic [L_BB-1:0]       hi;
    logic [L_BB-1:0]       b_start;                  // boff
    logic [L_BB-1:0]       nb;                       // len
    logic [L_WSLOT_W-1:0]  wslot;
    logic [L_SEQ_W-1:0]    seq;                      // write-back sequence (vd entries)
    logic [GSEQ_W-1:0]     gseq;
    logic                  wR;
    logic                  wW;
} ooo_q_t;

localparam int unsigned L_QW = $bits(ooo_q_t);

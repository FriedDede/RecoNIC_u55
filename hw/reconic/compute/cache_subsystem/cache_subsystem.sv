`include "axi_assign.svh"
`include "axi_typedef.svh"

module cache_subsystem 
    import cache_ss_pkg::*;
    import axi_pkg::*;
#(
    parameter ADDR_WIDTH    = 40,
    parameter DATA_WIDTH    = 512, // Standard AXI width
    parameter ID_WIDTH      = 4,
    parameter CACHE_SIZE    = cache_ss_pkg::CACHE_SIZE,         // total data bytes (ways x sets x line)
    parameter OFFSET_BITS   = $clog2(cache_ss_pkg::CACHE_BLOCK_SIZE),   // line offset bits (the wrapper overrides)
    parameter INDEX_BITS    = $clog2(cache_ss_pkg::CACHE_SIZE / (cache_ss_pkg::CACHE_BLOCK_SIZE * cache_ss_pkg::CACHE_WAYS)),   // set index bits (the wrapper overrides)
    parameter int unsigned WAYS = cache_ss_pkg::CACHE_WAYS,   // associativity (1, 2, 4, 8)

    parameter MAX_BURST_LEN = 16,
    parameter PAGE_SIZE     = 2*1024*1024,

    parameter int unsigned N_MSHR = cache_ss_pkg::CACHE_N_MSHR,   // misses in flight
    parameter int unsigned N_ROB  = cache_ss_pkg::CACHE_N_ROB,    // requests between lookup and execution
    // out-of-order mode (doc/uarch_cache_v3.md §0-§2); OOO_EN=0 is the v2 datapath
    parameter bit          OOO_EN = cache_ss_pkg::CACHE_OOO_EN,
    parameter int unsigned N_MQ   = cache_ss_pkg::CACHE_N_MQ,
    parameter int unsigned N_HQ   = cache_ss_pkg::CACHE_N_HQ,
    parameter int unsigned N_WR   = cache_ss_pkg::CACHE_N_WR,
    parameter int unsigned BUF_BRAM_TH = cache_ss_pkg::CACHE_BUF_BRAM_TH
)
(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------------------------------------------------
    // SLAVE - user logic
    // ---------------------------------------------------------

    input  logic [ID_WIDTH-1:0]     s_axi_arid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_araddr,
    input  logic [7:0]              s_axi_arlen,
    input  logic [2:0]              s_axi_arsize,
    input  logic [1:0]              s_axi_arburst,
    input  logic                    s_axi_arvalid,
    output logic                    s_axi_arready,

    output logic [ID_WIDTH-1:0]     s_axi_rid,
    output logic [DATA_WIDTH-1:0]   s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    input  logic [ID_WIDTH-1:0]     s_axi_awid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  logic [7:0]              s_axi_awlen,
    input  logic [2:0]              s_axi_awsize,
    input  logic [1:0]              s_axi_awburst,
    input  logic                    s_axi_awvalid,
    output logic                    s_axi_awready,

    input  logic [DATA_WIDTH-1:0]   s_axi_wdata,
    input  logic [DATA_WIDTH/8-1:0] s_axi_wstrb,
    input  logic                    s_axi_wlast,
    input  logic                    s_axi_wvalid,
    output logic                    s_axi_wready,

    output logic [ID_WIDTH-1:0]     s_axi_bid,
    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready,

    // ---------------------------------------------------------
    // MASTER - BACKING memory
    // ---------------------------------------------------------

    output logic [ID_WIDTH-1:0]     m_axi_mem_arid,
    output logic [ADDR_WIDTH-1:0]   m_axi_mem_araddr,
    output logic [7:0]              m_axi_mem_arlen,   // Fixed to 255 (256 beats)
    output logic [2:0]              m_axi_mem_arsize,  // Fixed to 6 (64 bytes)
    output logic [1:0]              m_axi_mem_arburst, // INCR type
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
    output logic [DATA_WIDTH/8-1:0] m_axi_mem_wstrb, // All 1s (Write full width)
    output logic                    m_axi_mem_wlast,
    output logic                    m_axi_mem_wvalid,
    input  logic                    m_axi_mem_wready,

    input  logic [ID_WIDTH-1:0]     m_axi_mem_bid,
    input  logic [1:0]              m_axi_mem_bresp,
    input  logic                    m_axi_mem_bvalid,
    output logic                    m_axi_mem_bready,

    input   logic                    invalid_valid,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_start,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_end,
    output  logic                    invalid_done,

    // OOO only: plast of the children (cache_line_splitter aruser / awuser / ruser / buser); tied off in v2
    input   logic                    s_axi_aruser,
    input   logic                    s_axi_awuser,
    output  logic                    s_axi_ruser,
    output  logic                    s_axi_buser
);

// ---------------------------------------------------------
// Geometry
// ---------------------------------------------------------
localparam int unsigned L_SIZE_BITS = $clog2(DATA_WIDTH / 8);
localparam int unsigned L_BEAT_BITS = OFFSET_BITS - L_SIZE_BITS;
localparam int unsigned L_BB        = (L_BEAT_BITS < 1) ? 1 : L_BEAT_BITS;
localparam int unsigned L_BPL       = 1 << L_BEAT_BITS;
localparam int unsigned L_TB        = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS;
localparam int unsigned L_LINE_W    = ADDR_WIDTH - OFFSET_BITS;
localparam int unsigned L_SEQ_W     = OOO_EN ? ($clog2(N_MQ + N_MSHR) + 1) : ($clog2(N_MSHR) + 2);
localparam int unsigned L_WB        = $clog2(WAYS);
localparam int unsigned L_WAYW      = (L_WB < 1) ? 1 : L_WB;
localparam int unsigned L_D_W       = OOO_EN ? (N_WR * L_BPL) : (((N_MSHR * L_BPL) < 64) ? (N_MSHR * L_BPL) : 64);   // W buffer depth (beats)
localparam int unsigned L_SLOT_W    = (N_WR > 1) ? $clog2(N_WR) : 1;                                                  // OOO: W slot index
localparam int unsigned L_QW        = cache_ooo_pkg::f_qw(ID_WIDTH, INDEX_BITS, L_TB, L_BB, L_WAYW, L_SEQ_W, L_SLOT_W);

// filter <-> wbuf
logic                    burst_avail, burst_full_head, burst_pop;
logic [L_SLOT_W-1:0]     burst_slot;
// wbuf <-> exec / beat
logic                    w_valid, w_pop;
logic [DATA_WIDTH-1:0]   w_data;
logic [DATA_WIDTH/8-1:0] w_strb;
logic [L_SLOT_W-1:0]     wbuf_rd_slot, slot_free_id;
logic [L_BB-1:0]         wbuf_rd_beat;
logic                    slot_free;
logic [DATA_WIDTH-1:0]   wbuf_rd_data;
logic [DATA_WIDTH/8-1:0] wbuf_rd_strb;
// filter <-> exec (ROB push, retire pulses) (v2)
logic                    rob_push_valid, rob_is_wr, rob_hit, rob_fill, rob_vdirty, rob_retire, fill_retire;
logic [ID_WIDTH-1:0]     rob_id;
logic [INDEX_BITS-1:0]   rob_idx;
logic [L_WAYW-1:0]       rob_way;
logic [L_BB-1:0]         rob_lo, rob_hi, rob_b_start, rob_nb;
logic [L_TB-1:0]         rob_vtag;
// filter outputs (frq_* used by v2 only; the OOO scheduler drives the memory side)
logic                    frq_push_valid, frq_wait_v, wb_done;
logic [L_LINE_W-1:0]     frq_line;
logic [L_SEQ_W-1:0]      frq_wait_seq, wb_dec_ptr, wb_ack_ptr;
logic                    mem_frq_push_valid, mem_frq_wait_v;
logic [L_LINE_W-1:0]     mem_frq_line;
logic [L_SEQ_W-1:0]      mem_frq_wait_seq;
logic                    mem_frq_full, mem_fb_push;
logic [$clog2(N_MSHR*L_BPL+1)-1:0] mem_fb_cnt;
// exec / beat <-> mem_if
logic                    fb_valid, fb_pop, wba_push_valid, wbd_push_valid, wbd_last, wbd_give;
logic [DATA_WIDTH-1:0]   fb_data, wbd_data;
logic [L_LINE_W-1:0]     wba_line;
// filter <-> scheduler (OOO)
logic                    sch_accept_ar, sch_accept_aw, sch_rd_ok, sch_wr_ok, sch_init_done, sch_drained;
logic [3:0][INDEX_BITS-1:0] lk1_set;
logic [WAYS-1:0]         sch_pend_s1;
logic                    s2_is_wr;
logic [ID_WIDTH-1:0]     s2_id;
logic                    s3_v, s3_is_wr, s3_plast, s3_hit, s3_phit, s3_fill, s3_fullw, s3_vd, s3_vp;
logic [ID_WIDTH-1:0]     s3_id;
logic [INDEX_BITS-1:0]   s3_set;
logic [L_TB-1:0]         s3_tag, s3_vtag;
logic [L_WAYW-1:0]       s3_way;
logic [L_BB-1:0]         s3_lo, s3_hi;
logic [L_SEQ_W-1:0]      s3_k1, s3_dec_b;
logic [L_SLOT_W-1:0]     s3_wslot;
// scheduler <-> beat / mem_if (OOO)
logic                    sch_iss_valid, sch_iss_take, sch_r_pop, sch_b_pop, sch_fill_retire;
logic [L_QW-1:0]         sch_iss_data;
logic                    sch_frq_push_v, sch_frq_wait_v;
logic [L_LINE_W-1:0]     sch_frq_line;
logic [L_SEQ_W-1:0]      sch_frq_wait_seq;
logic                    beat_fill_retire, beat_cur_v;
logic [$clog2(N_MQ+1)-1:0] sch_mq_cnt, sch_rob_cnt;
logic [$clog2(N_HQ+1)-1:0] sch_rh_cnt, sch_wh_cnt;
logic [1:0]              sch_s3_route;
logic [15:0]             sch_gseq, sch_nxt_gseq;
logic                    sch_nxt_v;
logic [$clog2(N_MQ):0]    sch_ar_ptr;
logic [$clog2(N_MSHR+1)-1:0] sch_fills_out, sch_wb_out;
logic [7:0]              sch_fills_adm, sch_wb_adm;

// ---------------------------------------------------------
// Memory side mux (FRQ): the scheduler drives it in OOO mode, cache_filter in v2
// ---------------------------------------------------------
assign mem_frq_push_valid = OOO_EN ? sch_frq_push_v : frq_push_valid;
assign mem_frq_wait_v     = OOO_EN ? sch_frq_wait_v : frq_wait_v;
assign mem_frq_line       = OOO_EN ? sch_frq_line   : frq_line;
assign mem_frq_wait_seq   = OOO_EN ? sch_frq_wait_seq : frq_wait_seq;

cache_filter #(
    .ADDR_WIDTH  (ADDR_WIDTH),
    .DATA_WIDTH  (DATA_WIDTH),
    .ID_WIDTH    (ID_WIDTH),
    .OFFSET_BITS (OFFSET_BITS),
    .INDEX_BITS  (INDEX_BITS),
    .WAYS        (WAYS),
    .CACHE_SIZE  (CACHE_SIZE),
    .N_MSHR      (N_MSHR),
    .N_ROB       (N_ROB),
    .OOO_EN      (OOO_EN),
    .N_MQ        (N_MQ),
    .SLOT_W      (L_SLOT_W)
) cache_filter_instance (
    .aclk                  (aclk),
    .aresetn               (aresetn),

    .s_axi_arid            (s_axi_arid),
    .s_axi_araddr          (s_axi_araddr),
    .s_axi_arlen           (s_axi_arlen),
    .s_axi_arvalid         (s_axi_arvalid),
    .s_axi_arready         (s_axi_arready),

    .s_axi_awid            (s_axi_awid),
    .s_axi_awaddr          (s_axi_awaddr),
    .s_axi_awlen           (s_axi_awlen),
    .s_axi_awsize          (s_axi_awsize),
    .s_axi_awvalid         (s_axi_awvalid),
    .s_axi_awready         (s_axi_awready),

    .burst_avail           (burst_avail),
    .burst_full_head       (burst_full_head),
    .burst_pop             (burst_pop),

    .rob_push_valid        (rob_push_valid),
    .rob_is_wr             (rob_is_wr),
    .rob_id                (rob_id),
    .rob_idx               (rob_idx),
    .rob_way               (rob_way),
    .rob_lo                (rob_lo),
    .rob_hi                (rob_hi),
    .rob_b_start           (rob_b_start),
    .rob_nb                (rob_nb),
    .rob_hit               (rob_hit),
    .rob_fill              (rob_fill),
    .rob_vdirty            (rob_vdirty),
    .rob_vtag              (rob_vtag),
    .rob_retire            (rob_retire),
    .fill_retire           (fill_retire),

    .frq_push_valid        (frq_push_valid),
    .frq_line              (frq_line),
    .frq_wait_v            (frq_wait_v),
    .frq_wait_seq          (frq_wait_seq),
    .wb_dec_ptr            (wb_dec_ptr),
    .wb_ack_ptr            (wb_ack_ptr),
    .wb_done               (wb_done),

    .invalid_valid         (invalid_valid),
    .invalid_address_start (invalid_address_start),
    .invalid_address_end   (invalid_address_end),
    .invalid_done          (invalid_done),

    .s_axi_aruser          (s_axi_aruser),
    .s_axi_awuser          (s_axi_awuser),
    .burst_slot            (burst_slot),
    .sched_init_done       (sch_init_done),
    .rd_ok                 (sch_rd_ok),
    .wr_ok                 (sch_wr_ok),
    .sched_drained         (sch_drained),
    .pend_s1               (sch_pend_s1),
    .lk1_set               (lk1_set),
    .accept_ar             (sch_accept_ar),
    .accept_aw             (sch_accept_aw),
    .s2_is_wr              (s2_is_wr),
    .s2_id                 (s2_id),
    .s3_v                  (s3_v),
    .s3_is_wr              (s3_is_wr),
    .s3_plast              (s3_plast),
    .s3_id                 (s3_id),
    .s3_set                (s3_set),
    .s3_tag                (s3_tag),
    .s3_vtag               (s3_vtag),
    .s3_way                (s3_way),
    .s3_hit                (s3_hit),
    .s3_phit               (s3_phit),
    .s3_fill               (s3_fill),
    .s3_fullw              (s3_fullw),
    .s3_vd                 (s3_vd),
    .s3_vp                 (s3_vp),
    .s3_lo                 (s3_lo),
    .s3_hi                 (s3_hi),
    .s3_k1                 (s3_k1),
    .s3_dec_b              (s3_dec_b),
    .s3_wslot              (s3_wslot)
);

cache_wbuf #(
    .DATA_WIDTH (DATA_WIDTH),
    .D_W        (L_D_W),
    .OOO_EN     (OOO_EN),
    .BPL        (L_BPL),
    .SLOT_W     (L_SLOT_W),
    .BBW        (L_BB)
) cache_wbuf_instance (
    .aclk            (aclk),
    .aresetn         (aresetn),

    .s_axi_wdata     (s_axi_wdata),
    .s_axi_wstrb     (s_axi_wstrb),
    .s_axi_wlast     (s_axi_wlast),
    .s_axi_wvalid    (s_axi_wvalid),
    .s_axi_wready    (s_axi_wready),

    .burst_avail     (burst_avail),
    .burst_full_head (burst_full_head),
    .burst_pop       (burst_pop),

    .w_valid         (w_valid),
    .w_data          (w_data),
    .w_strb          (w_strb),
    .w_pop           (w_pop),

    .burst_slot      (burst_slot),
    .rd_slot         (wbuf_rd_slot),
    .rd_beat         (wbuf_rd_beat),
    .rd_data         (wbuf_rd_data),
    .rd_strb         (wbuf_rd_strb),
    .slot_free       (slot_free),
    .slot_free_id    (slot_free_id)
);

cache_mem_if #(
    .ADDR_WIDTH  (ADDR_WIDTH),
    .DATA_WIDTH  (DATA_WIDTH),
    .ID_WIDTH    (ID_WIDTH),
    .OFFSET_BITS (OFFSET_BITS),
    .N_MSHR      (N_MSHR),
    .OOO_EN      (OOO_EN),
    .N_MQ        (N_MQ),
    .BUF_BRAM_TH (BUF_BRAM_TH)
) cache_mem_if_instance (
    .aclk              (aclk),
    .aresetn           (aresetn),

    .m_axi_mem_arid    (m_axi_mem_arid),
    .m_axi_mem_araddr  (m_axi_mem_araddr),
    .m_axi_mem_arlen   (m_axi_mem_arlen),
    .m_axi_mem_arsize  (m_axi_mem_arsize),
    .m_axi_mem_arburst (m_axi_mem_arburst),
    .m_axi_mem_arvalid (m_axi_mem_arvalid),
    .m_axi_mem_arready (m_axi_mem_arready),

    .m_axi_mem_rid     (m_axi_mem_rid),
    .m_axi_mem_rdata   (m_axi_mem_rdata),
    .m_axi_mem_rresp   (m_axi_mem_rresp),
    .m_axi_mem_rvalid  (m_axi_mem_rvalid),
    .m_axi_mem_rready  (m_axi_mem_rready),
    .m_axi_mem_rlast   (m_axi_mem_rlast),

    .m_axi_mem_awid    (m_axi_mem_awid),
    .m_axi_mem_awaddr  (m_axi_mem_awaddr),
    .m_axi_mem_awlen   (m_axi_mem_awlen),
    .m_axi_mem_awsize  (m_axi_mem_awsize),
    .m_axi_mem_awburst (m_axi_mem_awburst),
    .m_axi_mem_awvalid (m_axi_mem_awvalid),
    .m_axi_mem_awready (m_axi_mem_awready),

    .m_axi_mem_wdata   (m_axi_mem_wdata),
    .m_axi_mem_wstrb   (m_axi_mem_wstrb),
    .m_axi_mem_wlast   (m_axi_mem_wlast),
    .m_axi_mem_wvalid  (m_axi_mem_wvalid),
    .m_axi_mem_wready  (m_axi_mem_wready),

    .m_axi_mem_bid     (m_axi_mem_bid),
    .m_axi_mem_bresp   (m_axi_mem_bresp),
    .m_axi_mem_bvalid  (m_axi_mem_bvalid),
    .m_axi_mem_bready  (m_axi_mem_bready),

    .frq_push_valid    (mem_frq_push_valid),
    .frq_line          (mem_frq_line),
    .frq_wait_v        (mem_frq_wait_v),
    .frq_wait_seq      (mem_frq_wait_seq),
    .wb_dec_ptr        (wb_dec_ptr),
    .wb_ack_ptr        (wb_ack_ptr),
    .wb_done           (wb_done),

    .fb_valid          (fb_valid),
    .fb_data           (fb_data),
    .fb_pop            (fb_pop),

    .wba_push_valid    (wba_push_valid),
    .wba_line          (wba_line),
    .wbd_push_valid    (wbd_push_valid),
    .wbd_data          (wbd_data),
    .wbd_last          (wbd_last),
    .wbd_give          (wbd_give),

    .frq_full_o        (mem_frq_full),
    .fb_push_o         (mem_fb_push),
    .fb_cnt_o          (mem_fb_cnt)
);

// ---------------------------------------------------------
// Executor: v2 request queue + in-order beat pipeline (OOO_EN = 0), or the OOO scheduler + beat module (OOO_EN = 1)
// ---------------------------------------------------------
generate
if (!OOO_EN) begin : gen_v2
    cache_exec #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .ID_WIDTH    (ID_WIDTH),
        .OFFSET_BITS (OFFSET_BITS),
        .INDEX_BITS  (INDEX_BITS),
        .WAYS        (WAYS),
        .N_ROB       (N_ROB),
        .WBD_CREDITS (N_MSHR * L_BPL)    // = WB data FIFO depth in beats
    ) cache_exec_instance (
        .aclk            (aclk),
        .aresetn         (aresetn),

        .rob_push_valid  (rob_push_valid),
        .rob_is_wr       (rob_is_wr),
        .rob_id          (rob_id),
        .rob_idx         (rob_idx),
        .rob_way         (rob_way),
        .rob_lo          (rob_lo),
        .rob_hi          (rob_hi),
        .rob_b_start     (rob_b_start),
        .rob_nb          (rob_nb),
        .rob_hit         (rob_hit),
        .rob_fill        (rob_fill),
        .rob_vdirty      (rob_vdirty),
        .rob_vtag        (rob_vtag),
        .rob_retire      (rob_retire),
        .fill_retire     (fill_retire),

        .w_valid         (w_valid),
        .w_data          (w_data),
        .w_strb          (w_strb),
        .w_pop           (w_pop),

        .fb_valid        (fb_valid),
        .fb_data         (fb_data),
        .fb_pop          (fb_pop),

        .wba_push_valid  (wba_push_valid),
        .wba_line        (wba_line),
        .wbd_push_valid  (wbd_push_valid),
        .wbd_data        (wbd_data),
        .wbd_last        (wbd_last),
        .wbd_give        (wbd_give),

        .s_axi_rid       (s_axi_rid),
        .s_axi_rdata     (s_axi_rdata),
        .s_axi_rresp     (s_axi_rresp),
        .s_axi_rlast     (s_axi_rlast),
        .s_axi_rvalid    (s_axi_rvalid),
        .s_axi_rready    (s_axi_rready),

        .s_axi_bid       (s_axi_bid),
        .s_axi_bresp     (s_axi_bresp),
        .s_axi_bvalid    (s_axi_bvalid),
        .s_axi_bready    (s_axi_bready)
    );

    // OOO-only nets tied off
    assign sch_init_done = 1'b0;
    assign sch_rd_ok     = 1'b0;
    assign sch_wr_ok     = 1'b0;
    assign sch_drained   = 1'b0;
    assign sch_pend_s1   = '0;
    assign wbuf_rd_slot  = '0;
    assign wbuf_rd_beat  = '0;
    assign slot_free     = 1'b0;
    assign slot_free_id  = '0;
    assign sch_frq_push_v = 1'b0;
    assign sch_frq_wait_v = 1'b0;
    assign sch_frq_line   = '0;
    assign sch_frq_wait_seq = '0;
    assign s_axi_ruser   = 1'b0;
    assign s_axi_buser   = 1'b0;
end else begin : gen_ooo
    // filter outputs of the v2 request path are not used in OOO mode
    assign rob_retire     = 1'b0;
    assign fill_retire    = 1'b0;

    cache_sched_ooo #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .ID_WIDTH    (ID_WIDTH),
        .OFFSET_BITS (OFFSET_BITS),
        .INDEX_BITS  (INDEX_BITS),
        .WAYS        (WAYS),
        .N_MSHR      (N_MSHR),
        .N_MQ        (N_MQ),
        .N_HQ        (N_HQ),
        .N_WR        (N_WR),
        .R_DEPTH     (16),
        .B_DEPTH     (8)
    ) cache_sched_ooo_instance (
        .aclk                (aclk),
        .aresetn             (aresetn),
        .accept_ar           (sch_accept_ar),
        .accept_aw           (sch_accept_aw),
        .rd_ok               (sch_rd_ok),
        .wr_ok               (sch_wr_ok),
        .sched_init_done     (sch_init_done),
        .lk1_set             (lk1_set),
        .pend_s1             (sch_pend_s1),
        .s2_is_wr            (s2_is_wr),
        .s2_id               (s2_id),
        .s3_v                (s3_v),
        .s3_is_wr            (s3_is_wr),
        .s3_plast            (s3_plast),
        .s3_id               (s3_id),
        .s3_set              (s3_set),
        .s3_tag              (s3_tag),
        .s3_vtag             (s3_vtag),
        .s3_way              (s3_way),
        .s3_hit              (s3_hit),
        .s3_phit             (s3_phit),
        .s3_fill             (s3_fill),
        .s3_fullw            (s3_fullw),
        .s3_vd               (s3_vd),
        .s3_vp               (s3_vp),
        .s3_lo               (s3_lo),
        .s3_hi               (s3_hi),
        .s3_k1               (s3_k1),
        .s3_dec_b            (s3_dec_b),
        .s3_wslot            (s3_wslot),
        .wb_ack_ptr          (wb_ack_ptr),
        .frq_push_v          (sch_frq_push_v),
        .frq_line            (sch_frq_line),
        .frq_wait_v          (sch_frq_wait_v),
        .frq_wait_seq        (sch_frq_wait_seq),
        .frq_full            (mem_frq_full),
        .fb_push             (mem_fb_push),
        .wbd_beat            (wbd_give),
        .b_hs                (wb_done),
        .iss_take            (sch_iss_take),
        .cur_busy            (beat_cur_v),
        .iss_valid           (sch_iss_valid),
        .iss_data            (sch_iss_data),
        .r_pop               (sch_r_pop),
        .b_pop               (sch_b_pop),
        .fill_retire         (sch_fill_retire),
        .mq_cnt              (sch_mq_cnt),
        .rh_cnt              (sch_rh_cnt),
        .wh_cnt              (sch_wh_cnt),
        .s3_route            (sch_s3_route),
        .gseq                (sch_gseq),
        .nxt_v_q             (sch_nxt_v),
        .nxt_gseq            (sch_nxt_gseq),
        .ar_ptr              (sch_ar_ptr),
        .rob_cnt             (sch_rob_cnt),
        .fills_out           (sch_fills_out),
        .wb_out              (sch_wb_out),
        .fills_adm           (sch_fills_adm),
        .wb_adm              (sch_wb_adm)
    );

    cache_beat_ooo #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .ID_WIDTH    (ID_WIDTH),
        .OFFSET_BITS (OFFSET_BITS),
        .INDEX_BITS  (INDEX_BITS),
        .WAYS        (WAYS),
        .N_MSHR      (N_MSHR),
        .N_MQ        (N_MQ),
        .N_WR        (N_WR),
        .R_DEPTH     (16),
        .B_DEPTH     (8)
    ) cache_beat_ooo_instance (
        .aclk            (aclk),
        .aresetn         (aresetn),
        .iss_valid       (sch_iss_valid),
        .iss_data        (sch_iss_data),
        .iss_take        (sch_iss_take),
        .fill_retire     (beat_fill_retire),
        .cur_v_o         (beat_cur_v),
        .wr_rd_slot      (wbuf_rd_slot),
        .wr_rd_beat      (wbuf_rd_beat),
        .wr_rd_data      (wbuf_rd_data),
        .wr_rd_strb      (wbuf_rd_strb),
        .slot_free       (slot_free),
        .slot_free_id    (slot_free_id),
        .fb_valid        (fb_valid),
        .fb_data         (fb_data),
        .fb_pop          (fb_pop),
        .wba_push_valid  (wba_push_valid),
        .wba_line        (wba_line),
        .wbd_push_valid  (wbd_push_valid),
        .wbd_data        (wbd_data),
        .wbd_last        (wbd_last),
        .s_axi_rid       (s_axi_rid),
        .s_axi_rdata     (s_axi_rdata),
        .s_axi_rresp     (s_axi_rresp),
        .s_axi_rlast     (s_axi_rlast),
        .s_axi_ruser     (s_axi_ruser),
        .s_axi_rvalid    (s_axi_rvalid),
        .s_axi_rready    (s_axi_rready),
        .s_axi_bid       (s_axi_bid),
        .s_axi_bresp     (s_axi_bresp),
        .s_axi_buser     (s_axi_buser),
        .s_axi_bvalid    (s_axi_bvalid),
        .s_axi_bready    (s_axi_bready)
    );

    assign sch_r_pop       = s_axi_rvalid && s_axi_rready;
    assign sch_b_pop       = s_axi_bvalid && s_axi_bready;
    assign sch_fill_retire = beat_fill_retire;
    assign sch_drained     = (sch_mq_cnt == '0) && (sch_rh_cnt == '0) && (sch_wh_cnt == '0) && !sch_nxt_v
                             && !beat_cur_v && (sch_fills_out == '0) && (sch_wb_out == '0);
    // the wbuf read path of the beat module is used in OOO mode only; v2 drives w_pop
    assign w_pop = 1'b0;
end
endgenerate

initial begin
    assert (PAGE_SIZE == (1 << OFFSET_BITS))
    else $fatal(1, "PAGE_SIZE (%0d) must be equal to 2**OFFSET_BITS (2**%0d)", PAGE_SIZE, OFFSET_BITS);
    assert (N_MSHR >= 2 && N_MSHR <= 64)
    else $fatal(1, "cache_subsystem: N_MSHR=%0d outside [2,64]", N_MSHR);
end

endmodule

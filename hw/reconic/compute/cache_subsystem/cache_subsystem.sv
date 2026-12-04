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
    parameter int unsigned N_ROB  = cache_ss_pkg::CACHE_N_ROB     // requests between lookup and execution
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
    output  logic                    invalid_done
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
localparam int unsigned L_SEQ_W     = $clog2(N_MSHR) + 2;
localparam int unsigned L_WB        = $clog2(WAYS);
localparam int unsigned L_WAYW      = (L_WB < 1) ? 1 : L_WB;
localparam int unsigned L_D_W       = ((N_MSHR * L_BPL) < 64) ? (N_MSHR * L_BPL) : 64;   // W FIFO depth (beats)

// filter <-> wbuf
logic                    burst_avail, burst_full_head, burst_pop;
// wbuf <-> exec
logic                    w_valid, w_pop;
logic [DATA_WIDTH-1:0]   w_data;
logic [DATA_WIDTH/8-1:0] w_strb;
// filter <-> exec (ROB push, retire pulses)
logic                    rob_push_valid, rob_is_wr, rob_hit, rob_fill, rob_vdirty, rob_retire, fill_retire;
logic [ID_WIDTH-1:0]     rob_id;
logic [INDEX_BITS-1:0]   rob_idx;
logic [L_WAYW-1:0]       rob_way;
logic [L_BB-1:0]         rob_lo, rob_hi, rob_b_start, rob_nb;
logic [L_TB-1:0]         rob_vtag;
// filter <-> mem_if
logic                    frq_push_valid, frq_wait_v, wb_done;
logic [L_LINE_W-1:0]     frq_line;
logic [L_SEQ_W-1:0]      frq_wait_seq, wb_dec_ptr, wb_ack_ptr;
// exec <-> mem_if
logic                    fb_valid, fb_pop, wba_push_valid, wbd_push_valid, wbd_last, wbd_give;
logic [DATA_WIDTH-1:0]   fb_data, wbd_data;
logic [L_LINE_W-1:0]     wba_line;

cache_filter #(
    .ADDR_WIDTH  (ADDR_WIDTH),
    .DATA_WIDTH  (DATA_WIDTH),
    .ID_WIDTH    (ID_WIDTH),
    .OFFSET_BITS (OFFSET_BITS),
    .INDEX_BITS  (INDEX_BITS),
    .WAYS        (WAYS),
    .CACHE_SIZE  (CACHE_SIZE),
    .N_MSHR      (N_MSHR),
    .N_ROB       (N_ROB)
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
    .invalid_done          (invalid_done)
);

cache_wbuf #(
    .DATA_WIDTH (DATA_WIDTH),
    .D_W        (L_D_W)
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
    .w_pop           (w_pop)
);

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

cache_mem_if #(
    .ADDR_WIDTH  (ADDR_WIDTH),
    .DATA_WIDTH  (DATA_WIDTH),
    .ID_WIDTH    (ID_WIDTH),
    .OFFSET_BITS (OFFSET_BITS),
    .N_MSHR      (N_MSHR)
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

    .frq_push_valid    (frq_push_valid),
    .frq_line          (frq_line),
    .frq_wait_v        (frq_wait_v),
    .frq_wait_seq      (frq_wait_seq),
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
    .wbd_give          (wbd_give)
);

initial begin
    assert (PAGE_SIZE == (1 << OFFSET_BITS))
    else $fatal(1, "PAGE_SIZE (%0d) must be equal to 2**OFFSET_BITS (2**%0d)", PAGE_SIZE, OFFSET_BITS);
end

endmodule

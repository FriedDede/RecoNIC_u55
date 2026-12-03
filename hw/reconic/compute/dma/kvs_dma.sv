// kvs_dma: RTL DMA engine of the KVS DM lanes, taking PG022-format commands and status words.
// Port names follow the former AXI DataMover wrapper (I1: kept, overriding the AXI naming rule), independent
// read and write engines sharing only the clock (F14), parametric outstanding bursts.
// Spec: dma/doc/spec.md, dma/doc/arch.md, dma/doc/uarch.md §7 (+ §14 errata R8).
module kvs_dma #(
  parameter int unsigned MAX_OUTSTANDING_RD = 32,
  parameter int unsigned MAX_OUTSTANDING_WR = 32,
  parameter int unsigned RD_FIFO_DEPTH      = 64,
  parameter int unsigned MAX_BURST          = 64,
  parameter int unsigned RD_CMD_Q_DEPTH     = 16,
  parameter int unsigned WR_CMD_Q_DEPTH     = 16,
  parameter int unsigned STS_DEPTH          = 32,
  parameter int unsigned RD_AR_CREDIT       = 0
) (
  // Clock / reset
  input  logic         axi_clk,
  input  logic         axi_resetn,

  // AXI4 master: AR
  output logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] M00_AXI_1_araddr,
  output logic [1:0]   M00_AXI_1_arburst,
  output logic [3:0]   M00_AXI_1_arcache,
  output logic [3:0]   M00_AXI_1_arid,
  output logic [7:0]   M00_AXI_1_arlen,
  output logic [2:0]   M00_AXI_1_arprot,
  input  logic         M00_AXI_1_arready,
  output logic [2:0]   M00_AXI_1_arsize,
  output logic [3:0]   M00_AXI_1_aruser,
  output logic         M00_AXI_1_arvalid,
  // AXI4 master: AW
  output logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] M00_AXI_1_awaddr,
  output logic [1:0]   M00_AXI_1_awburst,
  output logic [3:0]   M00_AXI_1_awcache,
  output logic [3:0]   M00_AXI_1_awid,
  output logic [7:0]   M00_AXI_1_awlen,
  output logic [2:0]   M00_AXI_1_awprot,
  input  logic         M00_AXI_1_awready,
  output logic [2:0]   M00_AXI_1_awsize,
  output logic [3:0]   M00_AXI_1_awuser,
  output logic         M00_AXI_1_awvalid,
  // AXI4 master: B
  output logic         M00_AXI_1_bready,
  input  logic [1:0]   M00_AXI_1_bresp,
  input  logic         M00_AXI_1_bvalid,
  // AXI4 master: R
  input  logic [511:0] M00_AXI_1_rdata,
  input  logic         M00_AXI_1_rlast,
  output logic         M00_AXI_1_rready,
  input  logic [1:0]   M00_AXI_1_rresp,
  input  logic         M00_AXI_1_rvalid,
  // AXI4 master: W
  output logic [511:0] M00_AXI_1_wdata,
  output logic         M00_AXI_1_wlast,
  input  logic         M00_AXI_1_wready,
  output logic [63:0]  M00_AXI_1_wstrb,
  output logic         M00_AXI_1_wvalid,

  // Read status
  output logic [7:0]   m_axis_dm_mm2s_status_tdata,
  output logic [0:0]   m_axis_dm_mm2s_status_tkeep,
  output logic         m_axis_dm_mm2s_status_tlast,
  input  logic         m_axis_dm_mm2s_status_tready,
  output logic         m_axis_dm_mm2s_status_tvalid,
  // Read stream
  output logic [511:0] m_axis_dm_mm2s_tdata,
  output logic [63:0]  m_axis_dm_mm2s_tkeep,
  output logic         m_axis_dm_mm2s_tlast,
  input  logic         m_axis_dm_mm2s_tready,
  output logic         m_axis_dm_mm2s_tvalid,
  // Write status
  output logic [7:0]   m_axis_dm_s2mm_status_tdata,
  output logic [0:0]   m_axis_dm_s2mm_status_tkeep,
  output logic         m_axis_dm_s2mm_status_tlast,
  input  logic         m_axis_dm_s2mm_status_tready,
  output logic         m_axis_dm_s2mm_status_tvalid,
  // Read command
  input  logic [79:0]  s_axis_dm_mm2s_cmd_tdata,
  output logic         s_axis_dm_mm2s_cmd_tready,
  input  logic         s_axis_dm_mm2s_cmd_tvalid,
  // Write command
  input  logic [79:0]  s_axis_dm_s2mm_cmd_tdata,
  output logic         s_axis_dm_s2mm_cmd_tready,
  input  logic         s_axis_dm_s2mm_cmd_tvalid,
  // Write stream
  input  logic [511:0] s_axis_dm_s2mm_tdata,
  input  logic [63:0]  s_axis_dm_s2mm_tkeep,
  input  logic         s_axis_dm_s2mm_tlast,
  output logic         s_axis_dm_s2mm_tready,
  input  logic         s_axis_dm_s2mm_tvalid
);

  import kvs_dma_pkg::*;

  // Local reset flops, one per engine, no reset themselves (D-U8, R8)
  logic rd_rstn_q;
  logic wr_rstn_q;

  always_ff @(posedge axi_clk) begin
    rd_rstn_q <= axi_resetn;
    wr_rstn_q <= axi_resetn;
  end

  // Constant outputs (I6, A6, F16)
  assign M00_AXI_1_arid    = 4'd0;
  assign M00_AXI_1_arsize  = AXI_SIZE_64B;
  assign M00_AXI_1_arburst = AXI_BURST_INCR;
  assign M00_AXI_1_arcache = AXI_CACHE;
  assign M00_AXI_1_arprot  = 3'b000;
  assign M00_AXI_1_aruser  = 4'd0;
  assign M00_AXI_1_awid    = 4'd0;
  assign M00_AXI_1_awsize  = AXI_SIZE_64B;
  assign M00_AXI_1_awburst = AXI_BURST_INCR;
  assign M00_AXI_1_awcache = AXI_CACHE;
  assign M00_AXI_1_awprot  = 3'b000;
  assign M00_AXI_1_awuser  = 4'd0;

  assign m_axis_dm_mm2s_status_tkeep = 1'b1;
  assign m_axis_dm_mm2s_status_tlast = 1'b1;
  assign m_axis_dm_s2mm_status_tkeep = 1'b1;
  assign m_axis_dm_s2mm_status_tlast = 1'b1;

  kvs_dma_rd #(
    .MAX_OUTSTANDING_RD (MAX_OUTSTANDING_RD),
    .RD_FIFO_DEPTH      (RD_FIFO_DEPTH),
    .MAX_BURST          (MAX_BURST),
    .RD_CMD_Q_DEPTH     (RD_CMD_Q_DEPTH),
    .STS_DEPTH          (STS_DEPTH),
    .RD_AR_CREDIT       (RD_AR_CREDIT)
  ) rd_inst (
    .aclk              (axi_clk),
    .aresetn           (rd_rstn_q),
    .s_axis_cmd_tdata  (s_axis_dm_mm2s_cmd_tdata),
    .s_axis_cmd_tvalid (s_axis_dm_mm2s_cmd_tvalid),
    .s_axis_cmd_tready (s_axis_dm_mm2s_cmd_tready),
    .m_axi_araddr      (M00_AXI_1_araddr),
    .m_axi_arlen       (M00_AXI_1_arlen),
    .m_axi_arvalid     (M00_AXI_1_arvalid),
    .m_axi_arready     (M00_AXI_1_arready),
    .m_axi_rdata       (M00_AXI_1_rdata),
    .m_axi_rresp       (M00_AXI_1_rresp),
    .m_axi_rlast       (M00_AXI_1_rlast),
    .m_axi_rvalid      (M00_AXI_1_rvalid),
    .m_axi_rready      (M00_AXI_1_rready),
    .m_axis_tdata      (m_axis_dm_mm2s_tdata),
    .m_axis_tkeep      (m_axis_dm_mm2s_tkeep),
    .m_axis_tlast      (m_axis_dm_mm2s_tlast),
    .m_axis_tvalid     (m_axis_dm_mm2s_tvalid),
    .m_axis_tready     (m_axis_dm_mm2s_tready),
    .m_axis_sts_tdata  (m_axis_dm_mm2s_status_tdata),
    .m_axis_sts_tvalid (m_axis_dm_mm2s_status_tvalid),
    .m_axis_sts_tready (m_axis_dm_mm2s_status_tready)
  );

  kvs_dma_wr #(
    .MAX_OUTSTANDING_WR (MAX_OUTSTANDING_WR),
    .MAX_BURST          (MAX_BURST),
    .WR_CMD_Q_DEPTH     (WR_CMD_Q_DEPTH),
    .STS_DEPTH          (STS_DEPTH)
  ) wr_inst (
    .aclk              (axi_clk),
    .aresetn           (wr_rstn_q),
    .s_axis_cmd_tdata  (s_axis_dm_s2mm_cmd_tdata),
    .s_axis_cmd_tvalid (s_axis_dm_s2mm_cmd_tvalid),
    .s_axis_cmd_tready (s_axis_dm_s2mm_cmd_tready),
    .m_axi_awaddr      (M00_AXI_1_awaddr),
    .m_axi_awlen       (M00_AXI_1_awlen),
    .m_axi_awvalid     (M00_AXI_1_awvalid),
    .m_axi_awready     (M00_AXI_1_awready),
    .m_axi_wdata       (M00_AXI_1_wdata),
    .m_axi_wstrb       (M00_AXI_1_wstrb),
    .m_axi_wlast       (M00_AXI_1_wlast),
    .m_axi_wvalid      (M00_AXI_1_wvalid),
    .m_axi_wready      (M00_AXI_1_wready),
    .m_axi_bresp       (M00_AXI_1_bresp),
    .m_axi_bvalid      (M00_AXI_1_bvalid),
    .m_axi_bready      (M00_AXI_1_bready),
    .s_axis_tdata      (s_axis_dm_s2mm_tdata),
    .s_axis_tkeep      (s_axis_dm_s2mm_tkeep),
    .s_axis_tlast      (s_axis_dm_s2mm_tlast),
    .s_axis_tvalid     (s_axis_dm_s2mm_tvalid),
    .s_axis_tready     (s_axis_dm_s2mm_tready),
    .m_axis_sts_tdata  (m_axis_dm_s2mm_status_tdata),
    .m_axis_sts_tvalid (m_axis_dm_s2mm_status_tvalid),
    .m_axis_sts_tready (m_axis_dm_s2mm_status_tready)
  );

  // ---------------------------------------------------------------------------------------------
  // Elaboration checks (§7.3), also in synthesis (review m1)
  // ---------------------------------------------------------------------------------------------
  if (MAX_OUTSTANDING_RD < 1 || MAX_OUTSTANDING_RD > 64) begin : gen_chk_out_rd
    $fatal(1, "kvs_dma: MAX_OUTSTANDING_RD (%0d) must be in 1..64 (C4)", MAX_OUTSTANDING_RD);
  end
  if (MAX_OUTSTANDING_WR < 1 || MAX_OUTSTANDING_WR > 64) begin : gen_chk_out_wr
    $fatal(1, "kvs_dma: MAX_OUTSTANDING_WR (%0d) must be in 1..64 (C4)", MAX_OUTSTANDING_WR);
  end
  if (MAX_BURST < 1 || MAX_BURST > 64 || (MAX_BURST & (MAX_BURST - 1)) != 0) begin : gen_chk_mb
    $fatal(1, "kvs_dma: MAX_BURST (%0d) must be one of 1,2,4,...,64", MAX_BURST);
  end
  if (RD_FIFO_DEPTH < 2 || (RD_FIFO_DEPTH & (RD_FIFO_DEPTH - 1)) != 0) begin : gen_chk_rdf
    $fatal(1, "kvs_dma: RD_FIFO_DEPTH (%0d) must be a power of two >= 2", RD_FIFO_DEPTH);
  end
  if (RD_CMD_Q_DEPTH < 2 || (RD_CMD_Q_DEPTH & (RD_CMD_Q_DEPTH - 1)) != 0) begin : gen_chk_rcq
    $fatal(1, "kvs_dma: RD_CMD_Q_DEPTH (%0d) must be a power of two >= 2", RD_CMD_Q_DEPTH);
  end
  if (WR_CMD_Q_DEPTH < 2 || (WR_CMD_Q_DEPTH & (WR_CMD_Q_DEPTH - 1)) != 0) begin : gen_chk_wcq
    $fatal(1, "kvs_dma: WR_CMD_Q_DEPTH (%0d) must be a power of two >= 2", WR_CMD_Q_DEPTH);
  end
  if (STS_DEPTH < 2 || (STS_DEPTH & (STS_DEPTH - 1)) != 0) begin : gen_chk_sts
    $fatal(1, "kvs_dma: STS_DEPTH (%0d) must be a power of two >= 2", STS_DEPTH);
  end
  if (RD_AR_CREDIT > 1) begin : gen_chk_cred
    $fatal(1, "kvs_dma: RD_AR_CREDIT (%0d) must be 0 or 1", RD_AR_CREDIT);
  end
  if (RD_AR_CREDIT == 1 && RD_FIFO_DEPTH < MAX_BURST) begin : gen_chk_cred_depth
    $fatal(1, "kvs_dma: RD_AR_CREDIT=1 needs RD_FIFO_DEPTH (%0d) >= MAX_BURST (%0d)",
           RD_FIFO_DEPTH, MAX_BURST);
  end
  if (DMA_CMD_W < DMA_ADDR_W + 40) begin : gen_chk_cmd_w
    $fatal(1, "kvs_dma: command word (%0d bits) too narrow for SADDR of %0d bits (PG022 layout needs %0d)",
           DMA_CMD_W, DMA_ADDR_W, DMA_ADDR_W + 40);
  end

  // ---------------------------------------------------------------------------------------------
  // Simulation-only port checks (§7.4)
  // ---------------------------------------------------------------------------------------------
`ifndef SYNTHESIS

  // Port counters: outstanding bursts at the AXI port
  int   sim_ar_out;
  int   sim_aw_out;
  logic sim_rst_prev_q;
  logic sim_ar_hs;
  logic sim_r_hs;
  logic sim_aw_hs;
  logic sim_b_hs;

  assign sim_ar_hs = M00_AXI_1_arvalid && M00_AXI_1_arready;
  assign sim_r_hs  = M00_AXI_1_rvalid && M00_AXI_1_rready;
  assign sim_aw_hs = M00_AXI_1_awvalid && M00_AXI_1_awready;
  assign sim_b_hs  = M00_AXI_1_bvalid && M00_AXI_1_bready;

  always_ff @(posedge axi_clk) begin
    sim_rst_prev_q <= axi_resetn;
    // A16: reset with transactions outstanding
    if (!axi_resetn && sim_rst_prev_q && (sim_ar_out != 0 || sim_aw_out != 0))
      $error("kvs_dma: reset with AXI transactions outstanding (AR %0d, AW %0d) (%m)",
             sim_ar_out, sim_aw_out);
    if (!axi_resetn) begin
      sim_ar_out <= 0;
      sim_aw_out <= 0;
    end else begin
      sim_ar_out <= sim_ar_out + int'(sim_ar_hs) - int'(sim_r_hs && M00_AXI_1_rlast);
      sim_aw_out <= sim_aw_out + int'(sim_aw_hs) - int'(sim_b_hs);
      // F11 / F12
      if (sim_ar_out > int'(MAX_OUTSTANDING_RD))
        $error("kvs_dma: %0d reads outstanding > MAX_OUTSTANDING_RD (%m)", sim_ar_out);
      if (sim_aw_out > int'(MAX_OUTSTANDING_WR))
        $error("kvs_dma: %0d writes outstanding > MAX_OUTSTANDING_WR (%m)", sim_aw_out);
      // Responses without a request
      if (sim_r_hs && sim_ar_out == 0)
        $error("kvs_dma: R handshake with no read outstanding (%m)");
      if (sim_b_hs && sim_aw_out == 0)
        $error("kvs_dma: B handshake with no write outstanding (%m)");
    end
  end

  // I7: valid held and payload stable while valid && !ready. Checked when the engine was out of
  // reset in the stalled cycle (its outputs in the next cycle are then not reset values).
  typedef struct packed {
    logic         stall;
    logic [576:0] payload;
  } sim_hold_t;

  sim_hold_t sim_mm2s_q, sim_rsts_q, sim_wsts_q, sim_ar_q, sim_aw_q, sim_w_q;

  function automatic void sim_chk_hold(input sim_hold_t prev, input logic valid,
                                       input logic [576:0] payload, input string name);
    if (prev.stall && (!valid || payload != prev.payload))
      $error("kvs_dma: I7 violation on %s: valid=%0b, payload changed=%0b", name, valid,
             payload != prev.payload);
  endfunction

  always_ff @(posedge axi_clk) begin
    sim_chk_hold(sim_mm2s_q, m_axis_dm_mm2s_tvalid,
                 577'({m_axis_dm_mm2s_tdata, m_axis_dm_mm2s_tkeep, m_axis_dm_mm2s_tlast}),
                 "m_axis_dm_mm2s");
    sim_chk_hold(sim_rsts_q, m_axis_dm_mm2s_status_tvalid, 577'(m_axis_dm_mm2s_status_tdata),
                 "m_axis_dm_mm2s_status");
    sim_chk_hold(sim_wsts_q, m_axis_dm_s2mm_status_tvalid, 577'(m_axis_dm_s2mm_status_tdata),
                 "m_axis_dm_s2mm_status");
    sim_chk_hold(sim_ar_q, M00_AXI_1_arvalid, 577'({M00_AXI_1_araddr, M00_AXI_1_arlen}), "AR");
    sim_chk_hold(sim_aw_q, M00_AXI_1_awvalid, 577'({M00_AXI_1_awaddr, M00_AXI_1_awlen}), "AW");
    sim_chk_hold(sim_w_q, M00_AXI_1_wvalid,
                 577'({M00_AXI_1_wdata, M00_AXI_1_wstrb, M00_AXI_1_wlast}), "W");

    sim_mm2s_q.stall   <= rd_rstn_q && m_axis_dm_mm2s_tvalid && !m_axis_dm_mm2s_tready;
    sim_mm2s_q.payload <= 577'({m_axis_dm_mm2s_tdata, m_axis_dm_mm2s_tkeep, m_axis_dm_mm2s_tlast});
    sim_rsts_q.stall   <= rd_rstn_q && m_axis_dm_mm2s_status_tvalid
                          && !m_axis_dm_mm2s_status_tready;
    sim_rsts_q.payload <= 577'(m_axis_dm_mm2s_status_tdata);
    sim_wsts_q.stall   <= wr_rstn_q && m_axis_dm_s2mm_status_tvalid
                          && !m_axis_dm_s2mm_status_tready;
    sim_wsts_q.payload <= 577'(m_axis_dm_s2mm_status_tdata);
    sim_ar_q.stall     <= rd_rstn_q && M00_AXI_1_arvalid && !M00_AXI_1_arready;
    sim_ar_q.payload   <= 577'({M00_AXI_1_araddr, M00_AXI_1_arlen});
    sim_aw_q.stall     <= wr_rstn_q && M00_AXI_1_awvalid && !M00_AXI_1_awready;
    sim_aw_q.payload   <= 577'({M00_AXI_1_awaddr, M00_AXI_1_awlen});
    sim_w_q.stall      <= wr_rstn_q && M00_AXI_1_wvalid && !M00_AXI_1_wready;
    sim_w_q.payload    <= 577'({M00_AXI_1_wdata, M00_AXI_1_wstrb, M00_AXI_1_wlast});
  end
`endif

endmodule

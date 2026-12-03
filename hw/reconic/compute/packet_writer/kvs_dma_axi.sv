// kvs_dma_axi: kvs_dma with an AXI_BUS master and AMD-named streams (uarch_pw_pr §5).
// Pure wires around kvs_dma: lock/qos/region/atop/user tied off, the 4-bit kvs_dma ID (always 0)
// is resized to the bus ID width.
module kvs_dma_axi #(
  parameter int unsigned MAX_OUTSTANDING_RD = 32,
  parameter int unsigned MAX_OUTSTANDING_WR = 32,
  parameter int unsigned RD_FIFO_DEPTH      = 64,
  parameter int unsigned MAX_BURST          = 64,
  parameter int unsigned RD_CMD_Q_DEPTH     = 16,
  parameter int unsigned WR_CMD_Q_DEPTH     = 16,
  parameter int unsigned STS_DEPTH          = 32,
  parameter int unsigned RD_AR_CREDIT       = 0
) (
  input  logic         axi_clk,
  input  logic         axi_resetn,

  AXI_BUS.Master       m_axi,

  // MM2S (read): command, data stream, status
  input  logic         s_axis_mm2s_cmd_tvalid,
  input  logic [79:0]  s_axis_mm2s_cmd_tdata,
  output logic         s_axis_mm2s_cmd_tready,
  output logic         m_axis_mm2s_tvalid,
  output logic [511:0] m_axis_mm2s_tdata,
  output logic [63:0]  m_axis_mm2s_tkeep,
  output logic         m_axis_mm2s_tlast,
  input  logic         m_axis_mm2s_tready,
  output logic         m_axis_mm2s_sts_tvalid,
  output logic [7:0]   m_axis_mm2s_sts_tdata,
  input  logic         m_axis_mm2s_sts_tready,

  // S2MM (write): command, data stream, status
  input  logic         s_axis_s2mm_cmd_tvalid,
  input  logic [79:0]  s_axis_s2mm_cmd_tdata,
  output logic         s_axis_s2mm_cmd_tready,
  input  logic         s_axis_s2mm_tvalid,
  input  logic [511:0] s_axis_s2mm_tdata,
  input  logic [63:0]  s_axis_s2mm_tkeep,
  input  logic         s_axis_s2mm_tlast,
  output logic         s_axis_s2mm_tready,
  output logic         m_axis_s2mm_sts_tvalid,
  output logic [7:0]   m_axis_s2mm_sts_tdata,
  input  logic         m_axis_s2mm_sts_tready
);

  logic [kvs_pkg::MEM_ADDR_WIDTH-1:0] araddr, awaddr;
  logic [1:0]   arburst, awburst;
  logic [3:0]   arcache, awcache, arid, awid;
  logic [7:0]   arlen, awlen;
  logic [2:0]   arprot, awprot, arsize, awsize;
  logic         arvalid, awvalid, arready, awready;
  logic         bready, bvalid, rready, rvalid, rlast, wready, wvalid, wlast;
  logic [1:0]   bresp, rresp;
  logic [511:0] rdata, wdata;
  logic [63:0]  wstrb;

  kvs_dma #(
    .MAX_OUTSTANDING_RD (MAX_OUTSTANDING_RD),
    .MAX_OUTSTANDING_WR (MAX_OUTSTANDING_WR),
    .RD_FIFO_DEPTH      (RD_FIFO_DEPTH),
    .MAX_BURST          (MAX_BURST),
    .RD_CMD_Q_DEPTH     (RD_CMD_Q_DEPTH),
    .WR_CMD_Q_DEPTH     (WR_CMD_Q_DEPTH),
    .STS_DEPTH          (STS_DEPTH),
    .RD_AR_CREDIT       (RD_AR_CREDIT)
  ) kvs_dma_inst (
    .axi_clk                      (axi_clk),
    .axi_resetn                   (axi_resetn),
    .M00_AXI_1_araddr             (araddr),
    .M00_AXI_1_arburst            (arburst),
    .M00_AXI_1_arcache            (arcache),
    .M00_AXI_1_arid               (arid),
    .M00_AXI_1_arlen              (arlen),
    .M00_AXI_1_arprot             (arprot),
    .M00_AXI_1_arready            (arready),
    .M00_AXI_1_arsize             (arsize),
    .M00_AXI_1_aruser             (),
    .M00_AXI_1_arvalid            (arvalid),
    .M00_AXI_1_awaddr             (awaddr),
    .M00_AXI_1_awburst            (awburst),
    .M00_AXI_1_awcache            (awcache),
    .M00_AXI_1_awid               (awid),
    .M00_AXI_1_awlen              (awlen),
    .M00_AXI_1_awprot             (awprot),
    .M00_AXI_1_awready            (awready),
    .M00_AXI_1_awsize             (awsize),
    .M00_AXI_1_awuser             (),
    .M00_AXI_1_awvalid            (awvalid),
    .M00_AXI_1_bready             (bready),
    .M00_AXI_1_bresp              (bresp),
    .M00_AXI_1_bvalid             (bvalid),
    .M00_AXI_1_rdata              (rdata),
    .M00_AXI_1_rlast              (rlast),
    .M00_AXI_1_rready             (rready),
    .M00_AXI_1_rresp              (rresp),
    .M00_AXI_1_rvalid             (rvalid),
    .M00_AXI_1_wdata              (wdata),
    .M00_AXI_1_wlast              (wlast),
    .M00_AXI_1_wready             (wready),
    .M00_AXI_1_wstrb              (wstrb),
    .M00_AXI_1_wvalid             (wvalid),
    .m_axis_dm_mm2s_status_tdata  (m_axis_mm2s_sts_tdata),
    .m_axis_dm_mm2s_status_tkeep  (),
    .m_axis_dm_mm2s_status_tlast  (),
    .m_axis_dm_mm2s_status_tready (m_axis_mm2s_sts_tready),
    .m_axis_dm_mm2s_status_tvalid (m_axis_mm2s_sts_tvalid),
    .m_axis_dm_mm2s_tdata         (m_axis_mm2s_tdata),
    .m_axis_dm_mm2s_tkeep         (m_axis_mm2s_tkeep),
    .m_axis_dm_mm2s_tlast         (m_axis_mm2s_tlast),
    .m_axis_dm_mm2s_tready        (m_axis_mm2s_tready),
    .m_axis_dm_mm2s_tvalid        (m_axis_mm2s_tvalid),
    .m_axis_dm_s2mm_status_tdata  (m_axis_s2mm_sts_tdata),
    .m_axis_dm_s2mm_status_tkeep  (),
    .m_axis_dm_s2mm_status_tlast  (),
    .m_axis_dm_s2mm_status_tready (m_axis_s2mm_sts_tready),
    .m_axis_dm_s2mm_status_tvalid (m_axis_s2mm_sts_tvalid),
    .s_axis_dm_mm2s_cmd_tdata     (s_axis_mm2s_cmd_tdata),
    .s_axis_dm_mm2s_cmd_tready    (s_axis_mm2s_cmd_tready),
    .s_axis_dm_mm2s_cmd_tvalid    (s_axis_mm2s_cmd_tvalid),
    .s_axis_dm_s2mm_cmd_tdata     (s_axis_s2mm_cmd_tdata),
    .s_axis_dm_s2mm_cmd_tready    (s_axis_s2mm_cmd_tready),
    .s_axis_dm_s2mm_cmd_tvalid    (s_axis_s2mm_cmd_tvalid),
    .s_axis_dm_s2mm_tdata         (s_axis_s2mm_tdata),
    .s_axis_dm_s2mm_tkeep         (s_axis_s2mm_tkeep),
    .s_axis_dm_s2mm_tlast         (s_axis_s2mm_tlast),
    .s_axis_dm_s2mm_tready        (s_axis_s2mm_tready),
    .s_axis_dm_s2mm_tvalid        (s_axis_s2mm_tvalid)
  );

  // AW
  assign m_axi.aw_id     = $bits(m_axi.aw_id)'(awid);
  assign m_axi.aw_addr   = awaddr;
  assign m_axi.aw_len    = awlen;
  assign m_axi.aw_size   = awsize;
  assign m_axi.aw_burst  = awburst;
  assign m_axi.aw_lock   = 1'b0;
  assign m_axi.aw_cache  = awcache;
  assign m_axi.aw_prot   = awprot;
  assign m_axi.aw_qos    = '0;
  assign m_axi.aw_region = '0;
  assign m_axi.aw_atop   = '0;
  assign m_axi.aw_user   = '0;
  assign m_axi.aw_valid  = awvalid;
  assign awready         = m_axi.aw_ready;
  // W
  assign m_axi.w_data    = wdata;
  assign m_axi.w_strb    = wstrb;
  assign m_axi.w_last    = wlast;
  assign m_axi.w_user    = '0;
  assign m_axi.w_valid   = wvalid;
  assign wready          = m_axi.w_ready;
  // B (id/user ignored: single in-order ID)
  assign bresp           = m_axi.b_resp;
  assign bvalid          = m_axi.b_valid;
  assign m_axi.b_ready   = bready;
  // AR
  assign m_axi.ar_id     = $bits(m_axi.ar_id)'(arid);
  assign m_axi.ar_addr   = araddr;
  assign m_axi.ar_len    = arlen;
  assign m_axi.ar_size   = arsize;
  assign m_axi.ar_burst  = arburst;
  assign m_axi.ar_lock   = 1'b0;
  assign m_axi.ar_cache  = arcache;
  assign m_axi.ar_prot   = arprot;
  assign m_axi.ar_qos    = '0;
  assign m_axi.ar_region = '0;
  assign m_axi.ar_user   = '0;
  assign m_axi.ar_valid  = arvalid;
  assign arready         = m_axi.ar_ready;
  // R (id/user ignored)
  assign rdata           = m_axi.r_data;
  assign rresp           = m_axi.r_resp;
  assign rlast           = m_axi.r_last;
  assign rvalid          = m_axi.r_valid;
  assign m_axi.r_ready   = rready;

`ifndef SYNTHESIS
  initial begin
    if ($bits(m_axi.aw_addr) != kvs_pkg::MEM_ADDR_WIDTH)
      $fatal(1, "kvs_dma_axi: m_axi address width %0d != kvs_pkg::MEM_ADDR_WIDTH", $bits(m_axi.aw_addr));
    if ($bits(m_axi.w_data) != 512)
      $fatal(1, "kvs_dma_axi: m_axi data width %0d != 512", $bits(m_axi.w_data));
  end
  // kvs_dma drives ID 0 (truncation to a narrow bus ID is safe)
  always @(posedge axi_clk) begin
    if (axi_resetn && (awid != 4'd0 || arid != 4'd0))
      $error("kvs_dma_axi: kvs_dma drove a non-zero AXI ID");
  end
`endif

endmodule

// kvs_dma_rd: read engine (MM2S). Commands -> splitter -> AR; R beats annotated from the tracking
// queue and written to the read data FIFO; FIFO head -> m_axis; status on the command's last beat.
// Spec: dma/doc/uarch.md §5, errata R2 (null_pend_q), R6 (R input register without CE), R7, A1, A2.
module kvs_dma_rd #(
  parameter int unsigned MAX_OUTSTANDING_RD = 16,
  parameter int unsigned RD_FIFO_DEPTH      = 64,
  parameter int unsigned MAX_BURST          = 64,
  parameter int unsigned RD_CMD_Q_DEPTH     = 16,
  parameter int unsigned STS_DEPTH          = 32,
  parameter int unsigned RD_AR_CREDIT       = 0
) (
  input  logic                                aclk,
  input  logic                                aresetn,

  // Command
  input  logic [kvs_dma_pkg::DMA_CMD_W-1:0]   s_axis_cmd_tdata,
  input  logic                                s_axis_cmd_tvalid,
  output logic                                s_axis_cmd_tready,

  // AXI4 AR
  output logic [kvs_dma_pkg::DMA_ADDR_W-1:0]  m_axi_araddr,
  output logic [7:0]                          m_axi_arlen,
  output logic                                m_axi_arvalid,
  input  logic                                m_axi_arready,

  // AXI4 R
  input  logic [kvs_dma_pkg::DMA_DATA_W-1:0]  m_axi_rdata,
  input  logic [1:0]                          m_axi_rresp,
  input  logic                                m_axi_rlast,
  input  logic                                m_axi_rvalid,
  output logic                                m_axi_rready,

  // Read stream
  output logic [kvs_dma_pkg::DMA_DATA_W-1:0]  m_axis_tdata,
  output logic [kvs_dma_pkg::DMA_KEEP_W-1:0]  m_axis_tkeep,
  output logic                                m_axis_tlast,
  output logic                                m_axis_tvalid,
  input  logic                                m_axis_tready,

  // Status
  output logic [kvs_dma_pkg::DMA_STS_W-1:0]   m_axis_sts_tdata,
  output logic                                m_axis_sts_tvalid,
  input  logic                                m_axis_sts_tready
);

  import kvs_dma_pkg::*;

  localparam int unsigned L_TRK_DEPTH = (MAX_OUTSTANDING_RD < 2) ? 2
                                        : 2 ** $clog2(MAX_OUTSTANDING_RD);
  localparam int unsigned L_TRK_CW    = $clog2(L_TRK_DEPTH + 1);
  localparam int unsigned L_OCC_W     = $clog2(RD_FIFO_DEPTH + 1);
  localparam int unsigned L_CRED_W    = $clog2(RD_FIFO_DEPTH + 1);   // A1

  // ---------------------------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------------------------
  // Command queue / splitter
  dma_cmd_t              cmd_dec;
  dma_cmd_t              cmd_head;
  logic                  cmd_head_valid;
  logic                  cmd_head_ready;
  burst_t                sb;
  logic                  sv;
  logic                  sts_rsv_ready;
  logic                  sts_rsv_take;

  // ar_issue
  logic                  arvalid_q;
  logic [DMA_BADDR_W-1:0] ar_baddr_q;
  logic [7:0]            ar_len_q;
  logic                  null_pend_q;      // R2
  logic                  ar_free;
  logic                  cred_ok;
  logic                  go_data;
  logic                  go_null;
  logic                  go;

  // Tracking queue
  rd_trk_t               trk_in;
  logic                  trk_s_ready;
  rd_trk_t               th;
  logic                  tv;
  logic                  trk_pop;
  logic [L_TRK_CW-1:0]   trk_count;

  // r_ingest
  logic                  r_hs;
  logic                  r_valid_q;
  logic                  rready_q;
  logic [DMA_DATA_W-1:0] r_data_q;
  logic [1:0]            r_resp_q;
  logic                  r_last_q;
  logic                  err_slv_q;
  logic                  err_dec_q;
  logic [L_OCC_W-1:0]    occ_q;
  logic [L_OCC_W-1:0]    occ_d;
  logic [L_CRED_W-1:0]   cred_q;
  logic                  slv;
  logic                  dec;
  logic                  eoc;
  logic                  nodata_go;
  rd_ent_t               beat_ent;
  rd_ent_t               null_ent;
  rd_ent_t               dq_in;
  logic                  dq_push;
  logic                  dq_s_ready;

  // rd_out
  rd_ent_t               dh;
  logic                  dv;
  logic                  dq_m_ready;
  logic                  fifo_pop;
  logic                  sts_push_valid;

  // ---------------------------------------------------------------------------------------------
  // Command queue (F1, P6)
  // ---------------------------------------------------------------------------------------------
  assign cmd_dec = decode_cmd(s_axis_cmd_tdata, MAX_BURST);

  kvs_dma_fifo #(
    .WIDTH ($bits(dma_cmd_t)),
    .DEPTH (RD_CMD_Q_DEPTH),
    .LIMIT (RD_CMD_Q_DEPTH)
  ) cmd_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (cmd_dec),
    .s_valid (s_axis_cmd_tvalid),
    .s_ready (s_axis_cmd_tready),
    .m_data  (cmd_head),
    .m_valid (cmd_head_valid),
    .m_ready (cmd_head_ready),
    .count   ()
  );

  kvs_dma_splitter #(
    .MAX_BURST (MAX_BURST)
  ) splitter_inst (
    .aclk          (aclk),
    .aresetn       (aresetn),
    .s_cmd         (cmd_head),
    .s_cmd_valid   (cmd_head_valid),
    .s_cmd_ready   (cmd_head_ready),
    .sts_rsv_ready (sts_rsv_ready),
    .sts_rsv_take  (sts_rsv_take),
    .m_burst       (sb),
    .m_burst_valid (sv),
    .m_burst_ready (go)
  );

  // ---------------------------------------------------------------------------------------------
  // ar_issue (§5.4): tracking entry pushed when ar_q is loaded (D-U3)
  // ---------------------------------------------------------------------------------------------
  assign ar_free = !arvalid_q || m_axi_arready;
  assign cred_ok = (RD_AR_CREDIT == 0) || (cred_q >= L_CRED_W'(sb.len) + 1'b1);
  assign go_data = sv && !sb.is_null && ar_free && trk_s_ready && cred_ok && !null_pend_q;
  assign go_null = sv && sb.is_null && (trk_count == '0) && trk_s_ready && cred_ok
                   && !null_pend_q;
  assign go      = go_data || go_null;

  assign trk_in.last      = sb.last;
  assign trk_in.keep_code = sb.keep_code;
  assign trk_in.eof       = sb.eof;
  assign trk_in.tag       = sb.tag;
  assign trk_in.interr    = sb.interr;
  assign trk_in.is_null   = sb.is_null;

  kvs_dma_fifo #(
    .WIDTH ($bits(rd_trk_t)),
    .DEPTH (L_TRK_DEPTH),
    .LIMIT (MAX_OUTSTANDING_RD)
  ) trk_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (trk_in),
    .s_valid (go),
    .s_ready (trk_s_ready),
    .m_data  (th),
    .m_valid (tv),
    .m_ready (trk_pop),
    .count   (trk_count)
  );

  assign m_axi_araddr  = {ar_baddr_q, 6'b0};
  assign m_axi_arlen   = ar_len_q;
  assign m_axi_arvalid = arvalid_q;

  // ---------------------------------------------------------------------------------------------
  // r_ingest (§5.5)
  // ---------------------------------------------------------------------------------------------
  assign r_hs         = m_axi_rvalid && rready_q;
  assign m_axi_rready = rready_q;

  assign slv = resp_slv(r_resp_q) | err_slv_q;
  assign dec = resp_dec(r_resp_q) | err_dec_q;
  assign eoc = r_last_q && th.last;   // last beat of the last burst of the command

  assign nodata_go = !r_valid_q && tv && th.is_null && (occ_q < L_OCC_W'(RD_FIFO_DEPTH));

  always_comb begin
    beat_ent           = '0;
    beat_ent.data      = r_data_q;
    beat_ent.keep_code = th.keep_code;
    beat_ent.eoc       = eoc;
    beat_ent.tlast     = eoc && th.eof;
    beat_ent.status    = mk_sts(th.tag, th.interr, slv, dec);
    beat_ent.nodata    = 1'b0;

    null_ent           = '0;
    null_ent.eoc       = 1'b1;
    null_ent.status    = mk_sts(th.tag, 1'b1, 1'b0, 1'b0);   // 0x10 | tag
    null_ent.nodata    = 1'b1;
  end

  assign dq_push = r_valid_q || nodata_go;
  assign dq_in   = r_valid_q ? beat_ent : null_ent;
  assign trk_pop = (r_valid_q && r_last_q) || nodata_go;

  kvs_dma_fifo #(
    .WIDTH ($bits(rd_ent_t)),
    .DEPTH (RD_FIFO_DEPTH),
    .LIMIT (RD_FIFO_DEPTH)
  ) data_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (dq_in),
    .s_valid (dq_push),
    .s_ready (dq_s_ready),
    .m_data  (dh),
    .m_valid (dv),
    .m_ready (dq_m_ready),
    .count   ()
  );

  assign occ_d = occ_q + L_OCC_W'(r_hs) + L_OCC_W'(nodata_go) - L_OCC_W'(fifo_pop);

  // Control: synchronous reset
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      arvalid_q   <= 1'b0;
      null_pend_q <= 1'b0;
      r_valid_q   <= 1'b0;
      rready_q    <= 1'b0;
      err_slv_q   <= 1'b0;
      err_dec_q   <= 1'b0;
      occ_q       <= '0;
      cred_q      <= L_CRED_W'(RD_FIFO_DEPTH);
    end else begin
      if (go_data)            arvalid_q <= 1'b1;
      else if (m_axi_arready) arvalid_q <= 1'b0;

      if (go_null)        null_pend_q <= 1'b1;
      else if (nodata_go) null_pend_q <= 1'b0;

      r_valid_q <= r_hs;

      if (r_valid_q) begin
        err_slv_q <= eoc ? 1'b0 : slv;
        err_dec_q <= eoc ? 1'b0 : dec;
      end

      occ_q    <= occ_d;
      rready_q <= (RD_AR_CREDIT == 0) ? (occ_d < L_OCC_W'(RD_FIFO_DEPTH)) : 1'b1;

      // Credits (RD_AR_CREDIT=1, D9): reserve len+1 on ar_q load (null: 1), release per pop
      cred_q <= cred_q - (go ? (L_CRED_W'(sb.len) + 1'b1) : '0) + L_CRED_W'(fifo_pop);
    end
  end

  // Data: no reset. R input register loads every cycle (R6a), qualified by r_valid_q.
  always_ff @(posedge aclk) begin
    if (go_data) begin
      ar_baddr_q <= sb.baddr;
      ar_len_q   <= sb.len;
    end
    r_data_q <= m_axi_rdata;
    r_resp_q <= m_axi_rresp;
    r_last_q <= m_axi_rlast;
  end

  // ---------------------------------------------------------------------------------------------
  // rd_out (§5.6)
  // ---------------------------------------------------------------------------------------------
  assign m_axis_tvalid  = dv && !dh.nodata;
  assign m_axis_tdata   = dh.data;
  assign m_axis_tkeep   = dh.eoc ? keep_from_code(dh.keep_code) : {DMA_KEEP_W{1'b1}};
  assign m_axis_tlast   = dh.tlast;
  assign dq_m_ready     = dh.nodata || m_axis_tready;
  assign fifo_pop       = dv && dq_m_ready;
  assign sts_push_valid = fifo_pop && dh.eoc;

  kvs_dma_sts_q #(
    .STS_DEPTH (STS_DEPTH)
  ) sts_q_inst (
    .aclk          (aclk),
    .aresetn       (aresetn),
    .rsv_ready     (sts_rsv_ready),
    .rsv_take      (sts_rsv_take),
    .push_valid    (sts_push_valid),
    .push_data     (dh.status),
    .m_axis_tdata  (m_axis_sts_tdata),
    .m_axis_tvalid (m_axis_sts_tvalid),
    .m_axis_tready (m_axis_sts_tready)
  );

  // ---------------------------------------------------------------------------------------------
  // Simulation-only checks (§5.8)
  // ---------------------------------------------------------------------------------------------
`ifndef SYNTHESIS
  longint unsigned sim_r_cnt;
  longint unsigned sim_s_cnt;
  logic            sim_past_rst_q;    // 1 from the second cycle after reset release

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      sim_r_cnt       <= 0;
      sim_s_cnt       <= 0;
      sim_past_rst_q  <= 1'b0;
    end else begin
      sim_past_rst_q  <= 1'b1;
      if (r_hs) sim_r_cnt <= sim_r_cnt + 1;
      if (m_axis_tvalid && m_axis_tready) sim_s_cnt <= sim_s_cnt + 1;

      // A13: unaligned SADDR
      if (s_axis_cmd_tvalid && s_axis_cmd_tready && s_axis_cmd_tdata[37:32] != 6'd0)
        $error("kvs_dma_rd: unaligned SADDR 0x%0h (%m)", s_axis_cmd_tdata[32 +: DMA_ADDR_W]);

      // No overflow
      if (dq_push && !dq_s_ready)
        $error("kvs_dma_rd: data FIFO push while full (%m)");
      if (go && !trk_s_ready)
        $error("kvs_dma_rd: tracking push while full (%m)");

      // R2
      if (r_hs && nodata_go)
        $error("kvs_dma_rd: R handshake and nodata push in the same cycle (%m)");

      // R beat consistency
      if (r_valid_q && !(tv && !th.is_null))
        $error("kvs_dma_rd: R beat with no outstanding data burst (%m)");

      // F5: no stream beat before its R beat
      if (m_axis_tvalid && m_axis_tready && (sim_s_cnt + 1 > sim_r_cnt))
        $error("kvs_dma_rd: stream beat %0d ahead of R beats %0d (%m)", sim_s_cnt + 1, sim_r_cnt);

      // F13
      if (RD_AR_CREDIT == 0) begin
        if (!rready_q && sim_past_rst_q && occ_q != L_OCC_W'(RD_FIFO_DEPTH))
          $error("kvs_dma_rd: rready low with occ %0d < %0d (%m)", occ_q, RD_FIFO_DEPTH);
      end else begin
        if (sim_past_rst_q && !rready_q)
          $error("kvs_dma_rd: rready low in credit mode (%m)");
        if (int'(occ_q) > int'(RD_FIFO_DEPTH) - int'(cred_q))
          $error("kvs_dma_rd: occ %0d above DEPTH-cred %0d (%m)", occ_q,
                 int'(RD_FIFO_DEPTH) - int'(cred_q));
      end
      if (occ_q > L_OCC_W'(RD_FIFO_DEPTH))
        $error("kvs_dma_rd: occ %0d above RD_FIFO_DEPTH (%m)", occ_q);

      // F3 at the port
      if (m_axi_arvalid && m_axi_arready) begin
        if (int'(m_axi_arlen) >= int'(MAX_BURST))
          $error("kvs_dma_rd: arlen %0d >= MAX_BURST (%m)", m_axi_arlen);
        if (m_axi_araddr[5:0] != 6'd0)
          $error("kvs_dma_rd: araddr 0x%0h not 64B aligned (%m)", m_axi_araddr);
        if (int'({1'b0, m_axi_araddr[11:6]}) + int'(m_axi_arlen) > 63)
          $error("kvs_dma_rd: AR crosses 4 KB (araddr 0x%0h arlen %0d) (%m)",
                 m_axi_araddr, m_axi_arlen);
      end

      // nodata entries carry INTERR | tag
      if (dv && dh.nodata && dh.status[7:4] != 4'h1)
        $error("kvs_dma_rd: nodata entry with status 0x%0h (%m)", dh.status);
    end
  end
`endif

endmodule

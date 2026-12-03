// kvs_dma_wr: write engine (S2MM). Commands -> splitter -> AW (cut-through: a burst's W beats
// never go out before its AWVALID); the write stream goes through a registered input slice, is
// normalized per command (pad / drop) and paired with the W descriptors; B responses are tracked
// in order and one status is pushed per command after its last B.
// Spec: dma/doc/uarch.md §6, errata R6 (B input register without CE), R7, A6;
// review fixes M1 (W not waiting for AWREADY), M2 (registered write-stream input).
module kvs_dma_wr #(
  parameter int unsigned MAX_OUTSTANDING_WR = 16,
  parameter int unsigned MAX_BURST          = 64,
  parameter int unsigned WR_CMD_Q_DEPTH     = 16,
  parameter int unsigned STS_DEPTH          = 32
) (
  input  logic                                aclk,
  input  logic                                aresetn,

  // Command
  input  logic [kvs_dma_pkg::DMA_CMD_W-1:0]   s_axis_cmd_tdata,
  input  logic                                s_axis_cmd_tvalid,
  output logic                                s_axis_cmd_tready,

  // AXI4 AW
  output logic [kvs_dma_pkg::DMA_ADDR_W-1:0]  m_axi_awaddr,
  output logic [7:0]                          m_axi_awlen,
  output logic                                m_axi_awvalid,
  input  logic                                m_axi_awready,

  // AXI4 W
  output logic [kvs_dma_pkg::DMA_DATA_W-1:0]  m_axi_wdata,
  output logic [kvs_dma_pkg::DMA_KEEP_W-1:0]  m_axi_wstrb,
  output logic                                m_axi_wlast,
  output logic                                m_axi_wvalid,
  input  logic                                m_axi_wready,

  // AXI4 B
  input  logic [1:0]                          m_axi_bresp,
  input  logic                                m_axi_bvalid,
  output logic                                m_axi_bready,

  // Write stream (tkeep ignored, A12)
  input  logic [kvs_dma_pkg::DMA_DATA_W-1:0]  s_axis_tdata,
  input  logic [kvs_dma_pkg::DMA_KEEP_W-1:0]  s_axis_tkeep,
  input  logic                                s_axis_tlast,
  input  logic                                s_axis_tvalid,
  output logic                                s_axis_tready,

  // Status
  output logic [kvs_dma_pkg::DMA_STS_W-1:0]   m_axis_sts_tdata,
  output logic                                m_axis_sts_tvalid,
  input  logic                                m_axis_sts_tready
);

  import kvs_dma_pkg::*;

  localparam int unsigned L_TRK_DEPTH = (MAX_OUTSTANDING_WR < 2) ? 2
                                        : 2 ** $clog2(MAX_OUTSTANDING_WR);
  localparam int unsigned L_TRK_CW    = $clog2(L_TRK_DEPTH + 1);
  localparam int unsigned L_W_W       = DMA_DATA_W + DMA_KEEP_W + 1;   // {wdata, wstrb, wlast}

  typedef enum logic [1:0] {
    M_NORM = 2'd0,
    M_PAD  = 2'd1,
    M_DROP = 2'd2
  } mode_e;

  // Write-stream beat held in the input slice
  typedef struct packed {
    logic [DMA_DATA_W-1:0] data;
    logic                  last;
  } in_beat_t;

  // Upstream beat tracker (M2): which stream beats belong to an accepted command. Same rule as
  // the intake (§6.5) restricted to the beats it takes from the stream: NORM counts n_beats,
  // early tlast ends the command, a missing tlast (EOF=1) drops through the next tlast.
  typedef struct packed {
    logic                    act;
    logic                    drop;
    logic [DMA_NBEATS_W-1:0] rem;
    logic                    rem_one;
    logic                    eof;
  } up_st_t;

  typedef struct packed {
    up_st_t st;
    logic   pop;
  } up_res_t;

  // Next tracker state for one hypothesis: take = a beat is taken, l = its tlast.
  function automatic up_res_t up_next(input up_st_t s, input logic take, input logic l,
                                      input wr_iq_t h, input logic hv);
    up_res_t r;
    logic    cend;
    r.st = s;
    cend = 1'b0;
    if (take) begin
      if (s.drop) begin
        cend = l;
      end else if (s.rem_one) begin
        cend = l || !s.eof;
        if (!cend) r.st.drop = 1'b1;               // missing tlast: drop through tlast
      end else if (l) begin
        cend = 1'b1;                               // early tlast: rest of the command is pads
      end else begin
        r.st.rem     = s.rem - DMA_NBEATS_W'(1);
        r.st.rem_one = (s.rem == DMA_NBEATS_W'(2));
      end
    end
    r.pop = (!s.act || cend) && hv;
    if (r.pop) begin
      r.st.act     = !h.is_null;                   // null command: skipped, takes no beats
      r.st.drop    = 1'b0;
      r.st.rem     = h.n_beats;
      r.st.rem_one = (h.n_beats == DMA_NBEATS_W'(1));
      r.st.eof     = h.eof;
    end else if (cend) begin
      r.st.act  = 1'b0;
      r.st.drop = 1'b0;
    end
    return r;
  endfunction

  // ---------------------------------------------------------------------------------------------
  // Signals
  // ---------------------------------------------------------------------------------------------
  // Command intake
  dma_cmd_t               dc;
  wr_iq_t                 iq_in;
  logic                   cmd_q_s_ready;
  logic                   iq_s_ready;
  logic                   iq2_s_ready;
  logic                   cmd_hs;
  dma_cmd_t               cmd_head;
  logic                   cmd_head_valid;
  logic                   cmd_head_ready;
  logic                   sts_rsv_ready;
  logic                   sts_rsv_take;

  // aw_issue
  burst_t                 ab;
  logic                   sv;
  logic                   awvalid_q;
  logic [DMA_BADDR_W-1:0] aw_baddr_q;
  logic [7:0]             aw_len_q;
  logic                   aw_free;
  logic                   go_data;
  logic                   go_null;
  logic                   go;
  logic                   aw_hs;
  bt_t                    bt_in;
  logic                   bt_s_ready;
  logic [L_TRK_CW-1:0]    bt_count;
  wd_t                    wd_in;
  logic                   wd_s_ready;

  // Input slice and upstream tracker (M2)
  wr_iq_t                 iq2h;
  logic                   iq2v;
  logic                   iq2_pop;
  up_st_t                 up_q;
  up_res_t                up_r0;
  up_res_t                up_r1;
  up_res_t                up_r2;
  up_res_t                up_r;
  logic                   up_tready_q;
  logic                   up_take;
  in_beat_t               in_beat;
  logic                   in_valid_q;
  logic                   ins_valid_q;
  logic                   ins_valid_d;
  in_beat_t               in_q;
  in_beat_t               ins_q;
  logic                   in_out_free;
  logic                   in_park;

  // wr_intake
  wr_iq_t                 iqh;
  logic                   iqv;
  logic                   iq_pop;
  logic                   act_q;
  logic                   act_d;
  mode_e                  mode_q;
  mode_e                  mode_d;
  logic [DMA_NBEATS_W-1:0] rem_q;
  logic [DMA_NBEATS_W-1:0] rem_d;
  logic                   rem_one_q;        // (rem_q == 1), precomputed (T5)
  logic                   eof_q;
  logic                   eof_d;
  logic                   tready_q;         // intake takes a beat from the input slice
  logic                   tready_d;
  logic                   s_hs;
  logic                   rem_one;
  logic                   emit_str;
  logic                   emit_pad;
  logic                   emit;
  nb_t                    e;
  logic                   cmd_end;
  logic                   slot_free;
  logic                   ib_valid_q;
  logic                   ib_valid_d;
  logic                   ibs_valid_q;
  logic                   ibs_valid_d;
  nb_t                    ib_q;
  nb_t                    ibs_q;
  logic                   ib_free;
  logic                   ib_park;
  logic                   nb_valid;
  logic                   nb_ready;
  nb_t                    nb;

  // w_stage
  wd_t                    wdh;
  logic                   wdv;
  logic                   wd_pop;
  logic                   w_in_ready;
  logic                   w_go;
  logic                   bl;
  logic                   cl;
  logic [L_W_W-1:0]       w_beat;
  logic [7:0]             wcnt_q;
  logic                   wo_valid_q;
  logic                   ws_valid_q;
  logic [L_W_W-1:0]       wo_q;
  logic [L_W_W-1:0]       ws_q;
  logic                   w_out_free;
  logic                   w_park;
  logic                   wdone_push;
  logic                   wdone_s_ready;
  logic                   wdn;
  logic                   wdone_v;
  logic                   wdone_pop;

  // b_handler
  logic                   bready_q;
  logic                   b_valid_q;
  logic [1:0]             b_resp_q;
  logic                   berr_slv_q;
  logic                   berr_dec_q;
  bt_t                    bth;
  logic                   btv;
  logic                   bt_pop;
  logic                   slv;
  logic                   dec;
  logic                   null_go;
  logic                   sts_push_valid;
  logic [DMA_STS_W-1:0]   sts_push_data;

  // ---------------------------------------------------------------------------------------------
  // Command intake (§6.3, F1, F15). iq feeds the intake, iq2 the upstream tracker.
  // ---------------------------------------------------------------------------------------------
  assign dc                = decode_cmd(s_axis_cmd_tdata, MAX_BURST);
  assign s_axis_cmd_tready = cmd_q_s_ready && iq_s_ready && iq2_s_ready;
  assign cmd_hs            = s_axis_cmd_tvalid && s_axis_cmd_tready;

  assign iq_in.n_beats = dc.n_beats;
  assign iq_in.eof     = dc.eof;
  assign iq_in.is_null = dc.is_null;

  kvs_dma_fifo #(
    .WIDTH ($bits(dma_cmd_t)),
    .DEPTH (WR_CMD_Q_DEPTH),
    .LIMIT (WR_CMD_Q_DEPTH)
  ) cmd_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (dc),
    .s_valid (cmd_hs),
    .s_ready (cmd_q_s_ready),
    .m_data  (cmd_head),
    .m_valid (cmd_head_valid),
    .m_ready (cmd_head_ready),
    .count   ()
  );

  kvs_dma_fifo #(
    .WIDTH ($bits(wr_iq_t)),
    .DEPTH (WR_CMD_Q_DEPTH),
    .LIMIT (WR_CMD_Q_DEPTH)
  ) iq_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (iq_in),
    .s_valid (cmd_hs),
    .s_ready (iq_s_ready),
    .m_data  (iqh),
    .m_valid (iqv),
    .m_ready (iq_pop),
    .count   ()
  );

  kvs_dma_fifo #(
    .WIDTH ($bits(wr_iq_t)),
    .DEPTH (WR_CMD_Q_DEPTH),
    .LIMIT (WR_CMD_Q_DEPTH)
  ) iq2_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (iq_in),
    .s_valid (cmd_hs),
    .s_ready (iq2_s_ready),
    .m_data  (iq2h),
    .m_valid (iq2v),
    .m_ready (iq2_pop),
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
    .m_burst       (ab),
    .m_burst_valid (sv),
    .m_burst_ready (go)
  );

  // ---------------------------------------------------------------------------------------------
  // aw_issue (§6.4): bt and wd are both pushed when aw_q is loaded (D-U3, M1). A burst's W beats
  // can then leave as soon as its AW is presented, never before its AWVALID (D1), and W never
  // waits for AWREADY (AXI4 A3.3.1). wd occupancy <= bt occupancy, so wd never overflows.
  // ---------------------------------------------------------------------------------------------
  assign aw_free = !awvalid_q || m_axi_awready;
  assign go_data = sv && !ab.is_null && aw_free && bt_s_ready;
  assign go_null = sv && ab.is_null && (bt_count == '0) && bt_s_ready;
  assign go      = go_data || go_null;
  assign aw_hs   = awvalid_q && m_axi_awready;

  assign bt_in.last    = ab.last;
  assign bt_in.tag     = ab.tag;
  assign bt_in.interr  = ab.interr;
  assign bt_in.is_null = ab.is_null;

  assign wd_in.len       = ab.len;
  assign wd_in.last      = ab.last;
  assign wd_in.keep_code = ab.keep_code;

  kvs_dma_fifo #(
    .WIDTH ($bits(bt_t)),
    .DEPTH (L_TRK_DEPTH),
    .LIMIT (MAX_OUTSTANDING_WR)
  ) bt_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (bt_in),
    .s_valid (go),
    .s_ready (bt_s_ready),
    .m_data  (bth),
    .m_valid (btv),
    .m_ready (bt_pop),
    .count   (bt_count)
  );

  kvs_dma_fifo #(
    .WIDTH ($bits(wd_t)),
    .DEPTH (L_TRK_DEPTH),
    .LIMIT (L_TRK_DEPTH)
  ) wd_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (wd_in),
    .s_valid (go_data),
    .s_ready (wd_s_ready),
    .m_data  (wdh),
    .m_valid (wdv),
    .m_ready (wd_pop),
    .count   ()
  );

  assign m_axi_awaddr  = {aw_baddr_q, 6'b0};
  assign m_axi_awlen   = aw_len_q;
  assign m_axi_awvalid = awvalid_q;

  // ---------------------------------------------------------------------------------------------
  // Write-stream input slice (M2b): 2-entry skid (in_q output, ins_q skid), registered tready.
  // A beat is taken only while the upstream tracker has an accepted command that needs it or is
  // dropping its excess (F15). tvalid/tlast only select between three precomputed tracker
  // outcomes; the data and the intake decision run from registered slice outputs.
  // ---------------------------------------------------------------------------------------------
  assign up_take = s_axis_tvalid && up_tready_q;
  assign up_r0   = up_next(up_q, 1'b0, 1'b0, iq2h, iq2v);
  assign up_r1   = up_next(up_q, 1'b1, 1'b0, iq2h, iq2v);
  assign up_r2   = up_next(up_q, 1'b1, 1'b1, iq2h, iq2v);
  assign up_r    = !up_take ? up_r0 : (s_axis_tlast ? up_r2 : up_r1);
  assign iq2_pop = up_r.pop;

  assign in_beat.data = s_axis_tdata;
  assign in_beat.last = s_axis_tlast;

  assign in_out_free = !in_valid_q || s_hs;
  assign in_park     = up_take && !in_out_free;
  assign ins_valid_d = in_park ? 1'b1 : (in_out_free ? 1'b0 : ins_valid_q);

  assign s_axis_tready = up_tready_q;

  // ---------------------------------------------------------------------------------------------
  // wr_intake (§6.5) on the slice output: stream normalization, 2-entry intake buffer
  // (ib_q output, ibs_q skid)
  // ---------------------------------------------------------------------------------------------
  assign s_hs     = in_valid_q && tready_q;
  assign rem_one  = rem_one_q;
  assign emit_str = s_hs && (mode_q == M_NORM);
  assign emit_pad = act_q && (mode_q == M_PAD) && !ibs_valid_q;
  assign emit     = emit_str || emit_pad;

  assign e.data   = emit_pad ? '0 : in_q.data;
  assign e.pad    = emit_pad;
  assign e.eoc    = rem_one;
  assign e.interr = emit_pad ? 1'b1 : (rem_one && eof_q && !in_q.last);

  assign cmd_end   = (emit_str && rem_one && (in_q.last || !eof_q))
                  || (emit_pad && rem_one)
                  || (s_hs && (mode_q == M_DROP) && in_q.last);
  assign slot_free = !act_q || cmd_end;
  assign iq_pop    = slot_free && iqv;

  // Next command state (priority order as in §6.5)
  always_comb begin
    act_d  = act_q;
    mode_d = mode_q;
    rem_d  = rem_q;
    eof_d  = eof_q;
    if (iq_pop) begin
      act_d  = !iqh.is_null;            // null command: skipped in 1 cycle
      mode_d = M_NORM;
      rem_d  = iqh.n_beats;
      eof_d  = iqh.eof;
    end else if (cmd_end) begin
      act_d  = 1'b0;
      mode_d = M_NORM;
    end else if (emit_str) begin
      if (rem_one) begin
        mode_d = M_DROP;                // eof_q && !tlast: missing tlast
      end else begin
        rem_d = rem_q - DMA_NBEATS_W'(1);
        if (in_q.last) mode_d = M_PAD;  // early tlast
      end
    end else if (emit_pad) begin
      rem_d = rem_q - DMA_NBEATS_W'(1);
    end
  end

  // Intake buffer (skid template, coding-style-guide §2)
  assign ib_free     = !ib_valid_q || nb_ready;
  assign ib_park     = emit && !ib_free;
  assign ib_valid_d  = ib_free ? (ibs_valid_q || emit) : ib_valid_q;
  assign ibs_valid_d = ib_park ? 1'b1 : (ib_free ? 1'b0 : ibs_valid_q);
  assign tready_d    = act_d && (((mode_d == M_NORM) && !ibs_valid_d) || (mode_d == M_DROP));

  assign nb_valid = ib_valid_q;
  assign nb       = ib_q;

  // ---------------------------------------------------------------------------------------------
  // w_stage (§6.6)
  // ---------------------------------------------------------------------------------------------
  assign w_in_ready = !ws_valid_q;
  assign nb_ready   = wdv && w_in_ready;
  assign w_go       = nb_valid && nb_ready;
  assign bl         = (wcnt_q == wdh.len);      // last beat of the burst
  assign cl         = bl && wdh.last;           // last beat of the command
  assign w_beat     = {nb.data,
                       nb.pad ? {DMA_KEEP_W{1'b0}}
                              : (cl ? keep_from_code(wdh.keep_code) : {DMA_KEEP_W{1'b1}}),
                       bl};
  assign wd_pop     = w_go && bl;
  assign wdone_push = w_go && cl;
  assign w_out_free = !wo_valid_q || m_axi_wready;
  assign w_park     = w_go && !w_out_free;

  kvs_dma_fifo #(
    .WIDTH (1),
    .DEPTH (L_TRK_DEPTH),
    .LIMIT (L_TRK_DEPTH)
  ) wdone_q_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (nb.interr),
    .s_valid (wdone_push),
    .s_ready (wdone_s_ready),
    .m_data  (wdn),
    .m_valid (wdone_v),
    .m_ready (wdone_pop),
    .count   ()
  );

  assign m_axi_wvalid                            = wo_valid_q;
  assign {m_axi_wdata, m_axi_wstrb, m_axi_wlast} = wo_q;

  // ---------------------------------------------------------------------------------------------
  // b_handler (§6.7)
  // ---------------------------------------------------------------------------------------------
  assign m_axi_bready = bready_q;
  assign slv          = resp_slv(b_resp_q) | berr_slv_q;
  assign dec          = resp_dec(b_resp_q) | berr_dec_q;
  assign null_go      = !b_valid_q && btv && bth.is_null;
  assign bt_pop       = b_valid_q || null_go;
  assign wdone_pop    = b_valid_q && bth.last;

  assign sts_push_valid = (b_valid_q && bth.last) || null_go;
  assign sts_push_data  = null_go ? {4'h1, bth.tag} : mk_sts(bth.tag, bth.interr | wdn, slv, dec);

  kvs_dma_sts_q #(
    .STS_DEPTH (STS_DEPTH)
  ) sts_q_inst (
    .aclk          (aclk),
    .aresetn       (aresetn),
    .rsv_ready     (sts_rsv_ready),
    .rsv_take      (sts_rsv_take),
    .push_valid    (sts_push_valid),
    .push_data     (sts_push_data),
    .m_axis_tdata  (m_axis_sts_tdata),
    .m_axis_tvalid (m_axis_sts_tvalid),
    .m_axis_tready (m_axis_sts_tready)
  );

  // ---------------------------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------------------------
  // Control: synchronous reset
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      awvalid_q   <= 1'b0;
      up_q        <= '0;
      up_tready_q <= 1'b0;
      in_valid_q  <= 1'b0;
      ins_valid_q <= 1'b0;
      act_q       <= 1'b0;
      mode_q      <= M_NORM;
      tready_q    <= 1'b0;
      ib_valid_q  <= 1'b0;
      ibs_valid_q <= 1'b0;
      wcnt_q      <= '0;
      wo_valid_q  <= 1'b0;
      ws_valid_q  <= 1'b0;
      bready_q    <= 1'b0;
      b_valid_q   <= 1'b0;
      berr_slv_q  <= 1'b0;
      berr_dec_q  <= 1'b0;
    end else begin
      // aw_issue
      if (go_data)            awvalid_q <= 1'b1;
      else if (m_axi_awready) awvalid_q <= 1'b0;

      // input slice + upstream tracker
      up_q        <= up_r.st;
      up_tready_q <= !ins_valid_d && up_r.st.act;
      if (in_out_free) in_valid_q <= ins_valid_q || up_take;
      ins_valid_q <= ins_valid_d;

      // wr_intake
      act_q       <= act_d;
      mode_q      <= mode_d;
      tready_q    <= tready_d;
      ib_valid_q  <= ib_valid_d;
      ibs_valid_q <= ibs_valid_d;

      // w_stage
      if (w_go) wcnt_q <= bl ? 8'd0 : wcnt_q + 8'd1;
      if (w_out_free)      wo_valid_q <= ws_valid_q || w_go;
      if (w_park)          ws_valid_q <= 1'b1;
      else if (w_out_free) ws_valid_q <= 1'b0;

      // b_handler
      bready_q  <= 1'b1;
      b_valid_q <= m_axi_bvalid && bready_q;
      if (b_valid_q) begin
        berr_slv_q <= bth.last ? 1'b0 : slv;
        berr_dec_q <= bth.last ? 1'b0 : dec;
      end
    end
  end

  // Data: no reset
  always_ff @(posedge aclk) begin
    // aw_issue
    if (go_data) begin
      aw_baddr_q <= ab.baddr;
      aw_len_q   <= ab.len;
    end
    // input slice
    if (in_out_free && (ins_valid_q || up_take)) in_q <= ins_valid_q ? ins_q : in_beat;
    if (in_park) ins_q <= in_beat;
    // wr_intake (A6: buffers load only on emit / skid moves)
    rem_q     <= rem_d;
    rem_one_q <= (rem_d == DMA_NBEATS_W'(1));
    eof_q     <= eof_d;
    if (ib_free && (ibs_valid_q || emit)) ib_q <= ibs_valid_q ? ibs_q : e;
    if (ib_park) ibs_q <= e;
    // w_stage
    if (w_out_free && (ws_valid_q || w_go)) wo_q <= ws_valid_q ? ws_q : w_beat;
    if (w_park) ws_q <= w_beat;
    // b_handler: B input register loads every cycle (R6a), qualified by b_valid_q
    b_resp_q <= m_axi_bresp;
  end

  // ---------------------------------------------------------------------------------------------
  // Simulation-only checks (§6.8)
  // ---------------------------------------------------------------------------------------------
`ifndef SYNTHESIS
  int unsigned     sim_cmd_bursts_q[$];   // bursts per command, in command order
  int unsigned     sim_aw_cnt;            // AW handshakes of the current command
  logic            sim_aw_last_q;         // aw_q holds the last burst of its command
  longint unsigned sim_b_total;
  longint unsigned sim_b_used;
  longint unsigned sim_w_hs;
  longint unsigned sim_w_allowed;         // sum of len+1 over bursts loaded into aw_q

  always @(posedge aclk) begin
    if (!aresetn) begin
      sim_cmd_bursts_q.delete();
      sim_aw_cnt    <= 0;
      sim_b_total   <= 0;
      sim_b_used    <= 0;
      sim_w_hs      <= 0;
      sim_w_allowed <= 0;
    end else begin
      automatic longint unsigned b_used = sim_b_used;

      if (go_data) sim_aw_last_q <= ab.last;

      // A13: unaligned SADDR
      if (cmd_hs && s_axis_cmd_tdata[37:32] != 6'd0)
        $error("kvs_dma_wr: unaligned SADDR 0x%0h (%m)", s_axis_cmd_tdata[32 +: DMA_ADDR_W]);

      // No overflow
      if (go_data && !wd_s_ready)
        $error("kvs_dma_wr: W descriptor push while full (%m)");
      if (wdone_push && !wdone_s_ready)
        $error("kvs_dma_wr: wdone push while full (%m)");
      if (go && !bt_s_ready)
        $error("kvs_dma_wr: B tracking push while full (%m)");

      // F15 / M2: the input slice takes a beat only for an active tracked command, and the
      // intake never starves on a slice beat that no command will take
      if (up_take && !up_q.act)
        $error("kvs_dma_wr: stream beat taken with no tracked command (%m)");
      if (in_valid_q && !act_q && !iqv)
        $error("kvs_dma_wr: buffered stream beat with no command in the intake queue (%m)");

      // B consistency
      if (b_valid_q && !(btv && !bth.is_null))
        $error("kvs_dma_wr: B with no outstanding data burst (%m)");
      if (b_valid_q && bth.last && !wdone_v)
        $error("kvs_dma_wr: last B of a command before its last W beat (%m)");

      // Beat agreement
      if (w_go && (nb.eoc != cl))
        $error("kvs_dma_wr: normalized beat eoc=%0b, W descriptor end=%0b (%m)", nb.eoc, cl);

      // F10 at the port: a status needs every B of its command
      if (aw_hs) begin
        if (sim_aw_last_q) begin
          sim_cmd_bursts_q.push_back(sim_aw_cnt + 1);
          sim_aw_cnt <= 0;
        end else begin
          sim_aw_cnt <= sim_aw_cnt + 1;
        end
      end
      if (go_null) sim_cmd_bursts_q.push_back(0);
      if (m_axi_bvalid && m_axi_bready) sim_b_total <= sim_b_total + 1;
      if (sts_push_valid) begin
        automatic int unsigned n = 0;
        if (sim_cmd_bursts_q.size() == 0)
          $error("kvs_dma_wr: status push with no issued command (%m)");
        else
          n = sim_cmd_bursts_q.pop_front();
        if (sim_b_total - b_used < longint'(n))
          $error("kvs_dma_wr: status before all %0d B of its command (%m)", n);
        b_used = b_used + n;
      end
      sim_b_used <= b_used;

      // F3 at the port
      if (aw_hs) begin
        if (int'(m_axi_awlen) >= int'(MAX_BURST))
          $error("kvs_dma_wr: awlen %0d >= MAX_BURST (%m)", m_axi_awlen);
        if (m_axi_awaddr[5:0] != 6'd0)
          $error("kvs_dma_wr: awaddr 0x%0h not 64B aligned (%m)", m_axi_awaddr);
        if (int'({1'b0, m_axi_awaddr[11:6]}) + int'(m_axi_awlen) > 63)
          $error("kvs_dma_wr: AW crosses 4 KB (awaddr 0x%0h awlen %0d) (%m)",
                 m_axi_awaddr, m_axi_awlen);
      end

      // W after its AW is presented (M1): W beats <= beats of bursts loaded into aw_q in
      // earlier cycles
      if (go_data) sim_w_allowed <= sim_w_allowed + longint'(ab.len) + 1;
      if (m_axi_wvalid && m_axi_wready) begin
        sim_w_hs <= sim_w_hs + 1;
        if (sim_w_hs + 1 > sim_w_allowed)
          $error("kvs_dma_wr: W beat %0d ahead of its AW (%m)", sim_w_hs + 1);
      end
    end
  end
`endif

endmodule

// RX router: 1 -> N_LANES packet demux, round-robin per packet, one st_metadata pulse per packet
// in the same cycle as the first beat. Input skid + combinational lane gating.
module dpa_rx_router
  import metadata_pkg::*;
#(
  parameter int N_LANES         = 1,
  parameter int AXIS_DATA_WIDTH = 512,
  parameter int AXIS_KEEP_WIDTH = 64,
  parameter int HEADER_BYTES    = 42,
  parameter logic [1:0] TARGET_CACHE = dpa_pkg::DEFAULT_TARGET_CACHE
) (
  input  logic                       aclk,
  input  logic                       aresetn,

  input  logic                       s_axis_tvalid,
  input  logic [AXIS_DATA_WIDTH-1:0] s_axis_tdata,
  input  logic [AXIS_KEEP_WIDTH-1:0] s_axis_tkeep,
  input  logic                       s_axis_tlast,
  input  logic [15:0]                s_axis_tuser_size,
  output logic                       s_axis_tready,

  input  logic                       lane_rst_done      [N_LANES],

  output logic                       m_axis_tvalid      [N_LANES],
  output logic [AXIS_DATA_WIDTH-1:0] m_axis_tdata       [N_LANES],
  output logic [AXIS_KEEP_WIDTH-1:0] m_axis_tkeep       [N_LANES],
  output logic                       m_axis_tlast       [N_LANES],
  input  logic                       m_axis_tready      [N_LANES],

  output st_metadata                 m_metadata         [N_LANES],
  output logic                       m_metadata_valid   [N_LANES],
  input  logic                       m_metadata_ready   [N_LANES]
);

  localparam int SEL_W  = (N_LANES > 1) ? $clog2(N_LANES) : 1;
  localparam int L_PAY_W = 16;
  localparam int L_HDR_W = 6;
  localparam int L_USER_W = L_PAY_W + L_HDR_W;
  localparam logic [15:0] L_HDR_16 = 16'(HEADER_BYTES);

  // State
  logic                 rst_ok_q;
  logic                 in_pkt_q;
  logic [SEL_W-1:0]     sel_q;
  logic [SEL_W-1:0]     rr_q;
  logic [7:0]           idx_q [N_LANES];

  // Pre-skid size arithmetic
  logic                 ge;
  logic [L_HDR_W-1:0]   hdr6;
  logic [L_PAY_W-1:0]   pay16;
  logic [L_USER_W-1:0]  pre_user;

  // Skid outputs
  logic                       sk_tvalid;
  logic [AXIS_DATA_WIDTH-1:0] sk_tdata;
  logic [AXIS_KEEP_WIDTH-1:0] sk_tkeep;
  logic                       sk_tlast;
  logic [L_USER_W-1:0]        sk_tuser;
  logic                       sk_tready;
  logic                       skid_s_tready;

  // Lane selection / gating
  logic                 first;
  logic [SEL_W-1:0]     sel_comb;
  logic [SEL_W-1:0]     cur_sel;
  logic [N_LANES-1:0]   sel_oh;
  logic [N_LANES-1:0]   lane_rdy;
  logic [N_LANES-1:0]   lane_vld;
  logic                 fire;
  logic [SEL_W-1:0]     rr_next;

  assign first = ~in_pkt_q;

  logic all_rst_done;

  always_comb begin
    all_rst_done = 1'b1;
    for (int i = 0; i < N_LANES; i++) all_rst_done = all_rst_done & lane_rst_done[i];
  end

  // ASSUMED: s_axis_tready low until every lane is out of reset (registered &lane_rst_done), uarch 2.3
  always_ff @(posedge aclk) begin
    if (!aresetn) rst_ok_q <= 1'b0;
    else          rst_ok_q <= all_rst_done;
  end

  // Size arithmetic before the skid (only the first beat's value is used)
  always_comb begin
    ge       = (s_axis_tuser_size >= L_HDR_16);
    hdr6     = ge ? L_HDR_W'(HEADER_BYTES) : s_axis_tuser_size[L_HDR_W-1:0];
    pay16    = ge ? (s_axis_tuser_size - L_HDR_16) : '0;
    pre_user = {pay16, hdr6};
  end

  dpa_axis_skid #(
    .DATA_W (AXIS_DATA_WIDTH),
    .KEEP_W (AXIS_KEEP_WIDTH),
    .USER_W (L_USER_W)
  ) in_skid_inst (
    .aclk          (aclk),
    .aresetn       (aresetn),
    .s_axis_tvalid (s_axis_tvalid & rst_ok_q),
    .s_axis_tdata  (s_axis_tdata),
    .s_axis_tkeep  (s_axis_tkeep),
    .s_axis_tlast  (s_axis_tlast),
    .s_axis_tuser  (pre_user),
    .s_axis_tready (skid_s_tready),
    .m_axis_tvalid (sk_tvalid),
    .m_axis_tdata  (sk_tdata),
    .m_axis_tkeep  (sk_tkeep),
    .m_axis_tlast  (sk_tlast),
    .m_axis_tuser  (sk_tuser),
    .m_axis_tready (sk_tready)
  );

  assign s_axis_tready = skid_s_tready & rst_ok_q;

  // LANE SELECTION (F4): hook for the future registration mechanism.
  // Available inputs: sk_tdata (first beat, stable while sk_tvalid), rr_q. Single output: sel_comb.
  always_comb begin
    sel_comb = rr_q;
  end

  assign cur_sel = first ? sel_comb : sel_q;

  always_comb begin
    for (int i = 0; i < N_LANES; i++) begin
      sel_oh[i]   = (cur_sel == SEL_W'(i));
      lane_rdy[i] = m_axis_tready[i] & (first ? m_metadata_ready[i] : 1'b1);
    end
  end

  assign sk_tready = |(sel_oh & lane_rdy);
  assign fire      = sk_tvalid & sk_tready;

  always_comb begin
    for (int i = 0; i < N_LANES; i++) begin
      lane_vld[i]         = sk_tvalid & sel_oh[i] & (first ? m_metadata_ready[i] : 1'b1);
      m_axis_tvalid[i]    = lane_vld[i];
      m_axis_tdata[i]     = sk_tdata;
      m_axis_tkeep[i]     = sk_tkeep;
      m_axis_tlast[i]     = sk_tlast;
      m_metadata_valid[i] = lane_vld[i] & m_axis_tready[i] & first;

      m_metadata[i].ip             = {sk_tdata[215:208], sk_tdata[223:216], sk_tdata[231:224], sk_tdata[239:232]};
      m_metadata[i].mac            = {sk_tdata[55:48], sk_tdata[63:56], sk_tdata[71:64],
                                      sk_tdata[79:72], sk_tdata[87:80], sk_tdata[95:88]};
      m_metadata[i].opcode         = WRITE;
      m_metadata[i].index          = idx_q[i];
      m_metadata[i].target_address = 32'd0;
      m_metadata[i].payload_size   = 22'(sk_tuser[L_USER_W-1:L_HDR_W]);
      m_metadata[i].header_size    = 16'(sk_tuser[L_HDR_W-1:0]);
      m_metadata[i].target_cache   = TARGET_CACHE;
      m_metadata[i].target_core    = 2'd0;
    end
  end

  assign rr_next = (cur_sel == SEL_W'(N_LANES - 1)) ? '0 : (cur_sel + SEL_W'(1));

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      in_pkt_q <= 1'b0;
      sel_q    <= '0;
      rr_q     <= '0;
      for (int i = 0; i < N_LANES; i++) idx_q[i] <= 8'd0;
    end else if (fire) begin
      in_pkt_q <= ~sk_tlast;
      if (first) begin
        sel_q <= cur_sel;
        rr_q  <= rr_next;
        for (int i = 0; i < N_LANES; i++) begin
          if (sel_oh[i]) idx_q[i] <= idx_q[i] + 8'd1;
        end
      end
    end
  end

endmodule

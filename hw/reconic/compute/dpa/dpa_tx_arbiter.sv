// TX arbiter: N_LANES -> 1, per-packet round-robin. The grant is frozen the first cycle a packet
// is presented (not accepted) and held until its tlast is accepted. tuser_size is passed through
// on every beat. Output through a dpa_axis_skid.
module dpa_tx_arbiter #(
  parameter int N_LANES         = 1,
  parameter int AXIS_DATA_WIDTH = 512,
  parameter int AXIS_KEEP_WIDTH = 64
) (
  input  logic                       aclk,
  input  logic                       aresetn,

  input  logic                       s_axis_tvalid     [N_LANES],
  input  logic                       s_axis_tlast      [N_LANES],
  input  logic [AXIS_DATA_WIDTH-1:0] s_axis_tdata      [N_LANES],
  input  logic [AXIS_KEEP_WIDTH-1:0] s_axis_tkeep      [N_LANES],
  input  logic [15:0]                s_axis_tuser_size [N_LANES],
  output logic                       s_axis_tready     [N_LANES],

  output logic                       m_axis_tvalid,
  output logic                       m_axis_tlast,
  input  logic                       m_axis_tready,
  output logic [AXIS_DATA_WIDTH-1:0] m_axis_tdata,
  output logic [AXIS_KEEP_WIDTH-1:0] m_axis_tkeep,
  output logic [15:0]                m_axis_tuser_size
);

  localparam int SEL_W = (N_LANES > 1) ? $clog2(N_LANES) : 1;

  logic              locked_q;
  logic [SEL_W-1:0]  sel_q;
  logic [SEL_W-1:0]  rr_q;

  logic [N_LANES-1:0] req;
  logic               any_req;
  logic [SEL_W-1:0]   grant;
  logic [SEL_W-1:0]   cur_sel;
  logic               core_vld;
  logic               core_tlast;
  logic [AXIS_DATA_WIDTH-1:0] core_tdata;
  logic [AXIS_KEEP_WIDTH-1:0] core_tkeep;
  logic [15:0]                core_tuser;
  logic               skid_tready;
  logic               fire;
  logic [SEL_W-1:0]   rr_next;

  always_comb begin
    any_req = 1'b0;
    grant   = '0;
    for (int i = 0; i < N_LANES; i++) req[i] = s_axis_tvalid[i];
    // first requesting lane in the order rr_q, rr_q+1, ... (mod N_LANES)
    for (int k = N_LANES - 1; k >= 0; k--) begin
      int idx;
      idx = int'(rr_q) + k;
      if (idx >= N_LANES) idx = idx - N_LANES;
      if (req[idx]) begin
        any_req = 1'b1;
        grant   = SEL_W'(idx);
      end
    end
  end

  assign cur_sel = locked_q ? sel_q : grant;

  always_comb begin
    core_vld   = 1'b0;
    core_tlast = 1'b0;
    core_tdata = '0;
    core_tkeep = '0;
    core_tuser = '0;
    for (int i = 0; i < N_LANES; i++) begin
      if (cur_sel == SEL_W'(i)) begin
        core_vld   = locked_q ? s_axis_tvalid[i] : any_req;
        core_tlast = s_axis_tlast[i];
        core_tdata = s_axis_tdata[i];
        core_tkeep = s_axis_tkeep[i];
        core_tuser = s_axis_tuser_size[i];
      end
    end
  end

  assign fire = core_vld & skid_tready;

  always_comb begin
    for (int i = 0; i < N_LANES; i++) begin
      s_axis_tready[i] = (cur_sel == SEL_W'(i)) & (locked_q | core_vld) & skid_tready;
    end
  end

  assign rr_next = (cur_sel == SEL_W'(N_LANES - 1)) ? '0 : (cur_sel + SEL_W'(1));

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      locked_q <= 1'b0;
      sel_q    <= '0;
      rr_q     <= '0;
    end else if (core_vld) begin
      if (!locked_q) rr_q <= rr_next;       // grant event, per-packet RR
      if (fire && core_tlast) begin
        locked_q <= 1'b0;
      end else begin
        locked_q <= 1'b1;
        sel_q    <= cur_sel;
      end
    end
  end

  dpa_axis_skid #(
    .DATA_W (AXIS_DATA_WIDTH),
    .KEEP_W (AXIS_KEEP_WIDTH),
    .USER_W (16)
  ) out_skid_inst (
    .aclk          (aclk),
    .aresetn       (aresetn),
    .s_axis_tvalid (core_vld),
    .s_axis_tdata  (core_tdata),
    .s_axis_tkeep  (core_tkeep),
    .s_axis_tlast  (core_tlast),
    .s_axis_tuser  (core_tuser),
    .s_axis_tready (skid_tready),
    .m_axis_tvalid (m_axis_tvalid),
    .m_axis_tdata  (m_axis_tdata),
    .m_axis_tkeep  (m_axis_tkeep),
    .m_axis_tlast  (m_axis_tlast),
    .m_axis_tuser  (m_axis_tuser_size),
    .m_axis_tready (m_axis_tready)
  );

endmodule

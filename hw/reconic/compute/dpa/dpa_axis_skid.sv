// Full-throughput AXI-Stream register slice (registered data/valid and registered ready).
// Main register o_* plus one skid register k_*; s_axis_tready = ~k_vld_q (flop output).
// Latency 1 cycle, 1 beat/cycle with m_axis_tready held high.
module dpa_axis_skid #(
  parameter int DATA_W = 512,
  parameter int KEEP_W = 64,
  parameter int USER_W = 16
) (
  input  logic              aclk,
  input  logic              aresetn,

  input  logic              s_axis_tvalid,
  input  logic [DATA_W-1:0] s_axis_tdata,
  input  logic [KEEP_W-1:0] s_axis_tkeep,
  input  logic              s_axis_tlast,
  input  logic [USER_W-1:0] s_axis_tuser,
  output logic              s_axis_tready,

  output logic              m_axis_tvalid,
  output logic [DATA_W-1:0] m_axis_tdata,
  output logic [KEEP_W-1:0] m_axis_tkeep,
  output logic              m_axis_tlast,
  output logic [USER_W-1:0] m_axis_tuser,
  input  logic              m_axis_tready
);

  localparam int L_W = DATA_W + KEEP_W + 1 + USER_W;

  logic [L_W-1:0] o_q;
  logic [L_W-1:0] k_q;
  logic           o_vld_q;
  logic           k_vld_q;

  logic [L_W-1:0] s_pack;
  logic           o_free;

  assign s_pack = {s_axis_tdata, s_axis_tkeep, s_axis_tlast, s_axis_tuser};
  assign o_free = ~o_vld_q | m_axis_tready;

  assign s_axis_tready = ~k_vld_q;
  assign m_axis_tvalid = o_vld_q;
  assign {m_axis_tdata, m_axis_tkeep, m_axis_tlast, m_axis_tuser} = o_q;

  // Control state
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      o_vld_q <= 1'b0;
      k_vld_q <= 1'b0;
    end else if (!k_vld_q) begin
      if (o_free) begin
        o_vld_q <= s_axis_tvalid;
      end else if (s_axis_tvalid) begin
        k_vld_q <= 1'b1;
      end
    end else if (m_axis_tready) begin
      // o_vld_q is 1 here; o takes k
      o_vld_q <= 1'b1;
      k_vld_q <= 1'b0;
    end
  end

  // Data registers (no reset)
  always_ff @(posedge aclk) begin
    if (!k_vld_q) begin
      if (o_free) o_q <= s_pack;
      else        k_q <= s_pack;   // loaded every stalled cycle, valid in k_vld_q
    end else if (m_axis_tready) begin
      o_q <= k_q;
    end
  end

endmodule

// kvs_dma_sts_q: status queue with slot reservation. A slot is reserved when the splitter accepts
// a command (rsv_take), so a status push never needs room and completion never waits on tready.
// Spec: dma/doc/uarch.md §3 (F6, F10, F16, D8), A2.
module kvs_dma_sts_q #(
  parameter int unsigned STS_DEPTH = 32   // power of two, >= 2
) (
  input  logic                               aclk,
  input  logic                               aresetn,

  output logic                               rsv_ready,
  input  logic                               rsv_take,

  input  logic                               push_valid,
  input  logic [kvs_dma_pkg::DMA_STS_W-1:0]  push_data,

  output logic [kvs_dma_pkg::DMA_STS_W-1:0]  m_axis_tdata,
  output logic                               m_axis_tvalid,
  input  logic                               m_axis_tready
);

  import kvs_dma_pkg::*;

  localparam int unsigned L_TW = $clog2(STS_DEPTH + 1);

  logic [L_TW-1:0] tot_q;      // reserved-not-pushed + held
  logic [L_TW-1:0] tot_d;
  logic            rsv_ready_q;
  logic            pop;
  logic            fifo_s_ready;

  kvs_dma_fifo #(
    .WIDTH (DMA_STS_W),
    .DEPTH (STS_DEPTH),
    .LIMIT (STS_DEPTH)
  ) fifo_inst (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_data  (push_data),
    .s_valid (push_valid),
    .s_ready (fifo_s_ready),
    .m_data  (m_axis_tdata),
    .m_valid (m_axis_tvalid),
    .m_ready (m_axis_tready),
    .count   ()
  );

  assign pop       = m_axis_tvalid && m_axis_tready;
  assign tot_d     = tot_q + L_TW'(rsv_take) - L_TW'(pop);
  assign rsv_ready = rsv_ready_q;

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      tot_q       <= '0;
      rsv_ready_q <= 1'b0;
    end else begin
      tot_q       <= tot_d;
      rsv_ready_q <= (tot_d < L_TW'(STS_DEPTH));
    end
  end

`ifndef SYNTHESIS
  // Reservations taken but not yet pushed
  int rsv_out_q;

  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      rsv_out_q <= 0;
    end else begin
      rsv_out_q <= rsv_out_q + int'(rsv_take) - int'(push_valid);
      if (rsv_take && !rsv_ready_q)
        $error("kvs_dma_sts_q: rsv_take while rsv_ready is 0 (%m)");
      if (push_valid && rsv_out_q == 0)
        $error("kvs_dma_sts_q: status push without a reservation (%m)");
      if (push_valid && !fifo_s_ready)
        $error("kvs_dma_sts_q: status push while the FIFO is full (%m)");
    end
  end
`endif

endmodule

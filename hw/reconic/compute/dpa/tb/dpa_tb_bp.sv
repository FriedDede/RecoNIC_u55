`timescale 1ns/1ps
// Shared TB helper: random ready generator (per-cycle probability plus long low bursts).
// ready is a registered (NBA) output, so DUT/monitors sample a stable value at each posedge.
module dpa_tb_bp (
  input  logic        clk,
  input  int unsigned p_ready,        // percent of cycles ready is high outside bursts (0..100)
  input  int unsigned p_burst,        // per-mille chance per cycle to start a low burst
  input  int unsigned burst_len_max,  // burst length 16..burst_len_max cycles
  input  logic        force_low,      // hard hold-off (directed head-of-line tests)
  output logic        ready
);
  int unsigned cnt;
  initial begin
    ready = 1'b0;
    cnt   = 0;
  end
  always @(posedge clk) begin
    if (p_burst == 0) cnt = 0;   // bursts stop as soon as the profile has no bursts (set_ideal after a stalled profile)
    if (force_low) begin
      ready <= 1'b0;
    end else if (cnt > 0) begin
      cnt   = cnt - 1;
      ready <= 1'b0;
    end else if ($urandom_range(999) < p_burst) begin
      cnt   = $urandom_range(burst_len_max, 16);
      ready <= 1'b0;
    end else begin
      ready <= ($urandom_range(99) < p_ready);
    end
  end
endmodule

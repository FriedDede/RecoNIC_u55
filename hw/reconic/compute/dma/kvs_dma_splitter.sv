// kvs_dma_splitter: splits each decoded command into INCR bursts of <= MAX_BURST beats that never
// cross 4 KB. The first burst ends at the next MAX_BURST boundary of the beat address (or the end
// of the command); later bursts are MAX_BURST-aligned. One burst per cycle. Reserves a status slot
// when it accepts a command. The output is a 2-entry skid (output register + skid register), so
// m_burst_ready does not reach s_cmd_ready.
// Spec: dma/doc/uarch.md §4 (F3, A1, A11, P6, D5, D-U1), errata R1, R6b, R9.
module kvs_dma_splitter #(
  parameter int unsigned MAX_BURST = 64   // power of two, 1..64
) (
  input  logic                  aclk,
  input  logic                  aresetn,

  input  var kvs_dma_pkg::dma_cmd_t s_cmd,
  input  logic                  s_cmd_valid,
  output logic                  s_cmd_ready,

  input  logic                  sts_rsv_ready,
  output logic                  sts_rsv_take,

  output kvs_dma_pkg::burst_t   m_burst,
  output logic                  m_burst_valid,
  input  logic                  m_burst_ready
);

  import kvs_dma_pkg::*;

  localparam logic [6:0] L_MB = 7'(MAX_BURST);

  // Control (reset)
  logic                    active_q;
  logic                    out_valid_q;
  logic                    skid_valid_q;
  // Data (no reset)
  logic [DMA_BADDR_W-1:0]  addr_q;
  logic [DMA_NBEATS_W-1:0] rem_q;
  logic                    rem_fits_q;
  logic [5:0]              keep_q;
  logic                    eof_q;
  logic [3:0]              tag_q;
  logic                    interr_q;
  burst_t                  out_q;
  burst_t                  skid_q;

  logic                    in_ready;   // skid register empty
  logic                    out_free;   // output register empty or emptied this cycle
  logic                    accept;
  logic                    cont;
  logic                    emit;
  logic                    park;
  burst_t                  b;
  logic [DMA_BADDR_W-1:0]  addr_d;
  logic [DMA_NBEATS_W-1:0] rem_d;
  logic                    rem_fits_d;

  assign in_ready     = !skid_valid_q;
  assign out_free     = !out_valid_q || m_burst_ready;
  assign s_cmd_ready  = !active_q && sts_rsv_ready && in_ready;
  assign accept       = s_cmd_valid && s_cmd_ready;
  assign cont         = active_q && in_ready;
  assign emit         = accept || cont;
  assign park         = emit && !out_free;
  assign sts_rsv_take = accept;

  assign m_burst       = out_q;
  assign m_burst_valid = out_valid_q;

  // Burst being emitted and next state
  always_comb begin
    b          = '0;
    addr_d     = addr_q;
    rem_d      = rem_q;
    rem_fits_d = rem_fits_q;
    if (!active_q) begin
      b.baddr     = s_cmd.baddr;
      b.len       = s_cmd.is_null ? 8'd0 : {1'b0, s_cmd.first_nb - 7'd1};
      b.first     = 1'b1;
      b.last      = s_cmd.first_last;
      b.keep_code = s_cmd.keep_code;
      b.eof       = s_cmd.eof;
      b.tag       = s_cmd.tag;
      b.interr    = s_cmd.interr;
      b.is_null   = s_cmd.is_null;
      addr_d      = s_cmd.baddr + DMA_BADDR_W'(s_cmd.first_nb);
      rem_d       = s_cmd.n_beats - DMA_NBEATS_W'(s_cmd.first_nb);
      rem_fits_d  = s_cmd.fits2;                                   // R9
    end else begin
      b.baddr     = addr_q;
      b.len       = rem_fits_q ? {1'b0, rem_q[6:0] - 7'd1} : 8'(MAX_BURST - 1);
      b.first     = 1'b0;
      b.last      = rem_fits_q;
      b.keep_code = keep_q;
      b.eof       = eof_q;
      b.tag       = tag_q;
      b.interr    = interr_q;
      b.is_null   = 1'b0;
      addr_d      = addr_q + DMA_BADDR_W'(MAX_BURST);
      rem_d       = rem_q - DMA_NBEATS_W'(MAX_BURST);
      rem_fits_d  = (rem_q <= DMA_NBEATS_W'(2 * MAX_BURST));
    end
  end

  // Control: synchronous reset
  always_ff @(posedge aclk) begin
    if (!aresetn) begin
      active_q     <= 1'b0;
      out_valid_q  <= 1'b0;
      skid_valid_q <= 1'b0;
    end else begin
      if (emit)          active_q     <= !b.last;
      if (out_free)      out_valid_q  <= skid_valid_q || emit;
      if (park)          skid_valid_q <= 1'b1;
      else if (out_free) skid_valid_q <= 1'b0;
    end
  end

  // Data: no reset
  always_ff @(posedge aclk) begin
    if (out_free && (skid_valid_q || emit)) out_q <= skid_valid_q ? skid_q : b;
    if (park) skid_q <= b;
    if (emit && !b.last) begin
      addr_q     <= addr_d;
      rem_q      <= rem_d;
      rem_fits_q <= rem_fits_d;
    end
    if (accept) begin
      keep_q   <= s_cmd.keep_code;
      eof_q    <= s_cmd.eof;
      tag_q    <= s_cmd.tag;
      interr_q <= s_cmd.interr;
    end
  end

  // Elaboration check (uarch §4), also in synthesis (review m1)
  if (MAX_BURST < 1 || MAX_BURST > 64 || (MAX_BURST & (MAX_BURST - 1)) != 0) begin : gen_chk_mb
    $fatal(1, "kvs_dma_splitter: MAX_BURST (%0d) must be a power of two in 1..64", MAX_BURST);
  end

`ifndef SYNTHESIS

  // F3 burst rules, checked on every m_burst handshake
  dma_cmd_t                sim_cmd_q[$];
  dma_cmd_t                sim_cur;
  logic                    sim_exp_first;
  logic [DMA_BADDR_W-1:0]  sim_exp_addr;
  int unsigned             sim_sum;

  always @(posedge aclk) begin
    if (!aresetn) begin
      sim_cmd_q.delete();
      sim_exp_first <= 1'b1;
      sim_exp_addr  <= '0;
      sim_sum       <= 0;
    end else begin
      if (accept) sim_cmd_q.push_back(s_cmd);
      if (m_burst_valid && m_burst_ready) begin
        automatic dma_cmd_t    c   = sim_cur;
        automatic logic [DMA_BADDR_W-1:0] ea  = sim_exp_addr;
        automatic int unsigned sum = sim_sum;
        if (m_burst.first != sim_exp_first)
          $error("kvs_dma_splitter: first=%0b, expected %0b (%m)", m_burst.first, sim_exp_first);
        if (sim_exp_first) begin
          if (sim_cmd_q.size() == 0) begin
            $error("kvs_dma_splitter: burst with no accepted command (%m)");
          end else begin
            c = sim_cmd_q.pop_front();
          end
          sim_cur = c;
          ea      = c.baddr;
          sum     = 0;
        end
        if (m_burst.baddr != ea)
          $error("kvs_dma_splitter: baddr 0x%0h, expected 0x%0h (%m)", m_burst.baddr, ea);
        if (!m_burst.first && ((m_burst.baddr[5:0] & 6'(MAX_BURST - 1)) != 6'd0))
          $error("kvs_dma_splitter: non-first burst not MAX_BURST-aligned (%m)");
        if (int'(m_burst.len) + 1 > MAX_BURST)
          $error("kvs_dma_splitter: len %0d above MAX_BURST-1 (%m)", m_burst.len);
        if (int'({1'b0, m_burst.baddr[5:0]}) + int'(m_burst.len) > 63)
          $error("kvs_dma_splitter: burst crosses 4 KB (baddr 0x%0h len %0d) (%m)",
                 m_burst.baddr, m_burst.len);
        if (m_burst.is_null) begin
          if (!(m_burst.first && m_burst.last && m_burst.len == 8'd0))
            $error("kvs_dma_splitter: malformed null burst (%m)");
        end else begin
          sum = sum + int'(m_burst.len) + 1;
          ea  = ea + DMA_BADDR_W'(int'(m_burst.len) + 1);
        end
        if (m_burst.last && !m_burst.is_null && sum != int'(c.n_beats))
          $error("kvs_dma_splitter: command beats %0d, bursts cover %0d (%m)", c.n_beats, sum);
        sim_exp_first <= m_burst.last;
        sim_exp_addr  <= ea;
        sim_sum       <= sum;
      end
    end
  end
`endif

endmodule

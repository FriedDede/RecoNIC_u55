//==============================================================================
// SPDX-License-Identifier: MIT
//
//==============================================================================
//
// QDMA H2C (host-to-card) non-RoCE stimulus and checker.
//
// Drives NUM_PKTS Ethernet/IPv4/UDP frames (UDP dport != 4791, so non-RoCE) on
// the QDMA H2C AXI4-Stream, which goes straight into the RDMA core non-RoCE TX
// input and is merged there with the RoCE TX traffic. The CMAC TX stream is
// monitored: RoCEv2 frames (UDP dport 4791) are skipped, every other frame
// must match the next expected H2C frame beat by beat (tdata under tkeep,
// tkeep, tlast), in order.
//
// Frame lengths cycle through LEN_TABLE (single beat, partial last beat,
// exact multiple of 64 bytes, multi-beat), the payload is a pattern of the
// frame index and byte offset so that reordering or corruption is detected.
//
// Plusargs: +H2C_PKTS=<n> overrides NUM_PKTS (0 disables the stimulus).
//
//==============================================================================
`timescale 1ns/1ps

module rn_tb_h2c #(
  parameter int NUM_PKTS    = 16,
  // axis_clk cycles to wait after start before the first frame
  parameter int START_DELAY = 2000,
  // idle cycles between frames
  parameter int GAP_CYCLES  = 20
)(
  input                start,

  // QDMA H2C stimulus
  output logic         m_axis_h2c_tvalid,
  output logic [511:0] m_axis_h2c_tdata,
  output logic  [63:0] m_axis_h2c_tkeep,
  output logic         m_axis_h2c_tlast,
  output logic  [15:0] m_axis_h2c_tuser_size,
  input                m_axis_h2c_tready,

  // CMAC TX monitor
  input                s_axis_cmac_tx_tvalid,
  input        [511:0] s_axis_cmac_tx_tdata,
  input         [63:0] s_axis_cmac_tx_tkeep,
  input                s_axis_cmac_tx_tlast,
  input                s_axis_cmac_tx_tready,

  output logic         h2c_all_checked,

  input                axis_clk,
  input                axis_rstn
);

localparam int ROCE_UDP_PORT = 4791;
localparam int H2C_UDP_DPORT = 5001;
localparam int LEN_TABLE [6] = '{64, 60, 128, 65, 200, 1514};

typedef struct {
  logic [511:0] tdata;
  logic  [63:0] tkeep;
  logic         tlast;
} beat_t;

int    num_pkts;
beat_t exp_beats[$];   // expected H2C beats, in order, consumed by the monitor
int    pkt_len[$];

// ---------------------------------------------------------------------------
// Frame builder
// ---------------------------------------------------------------------------
function automatic void build_frame(input int idx, input int len, ref byte unsigned f[]);
  int ip_len  = len - 14;
  int udp_len = len - 34;
  f = new[len];
  // Ethernet: dst MAC, src MAC, ethertype IPv4
  foreach (f[i]) f[i] = 8'(idx*7 + i);           // payload pattern, headers overwritten below
  {f[0],f[1],f[2],f[3],f[4],f[5]}    = 48'h02_00_00_00_00_02;
  {f[6],f[7],f[8],f[9],f[10],f[11]}  = 48'h02_00_00_00_00_01;
  {f[12],f[13]}                      = 16'h0800;
  if (len >= 42) begin
    // IPv4 header (checksum left 0: not checked on this path)
    f[14] = 8'h45; f[15] = 8'h00;
    {f[16],f[17]} = 16'(ip_len);
    {f[18],f[19]} = 16'(idx);                    // identification = frame index
    {f[20],f[21]} = 16'h4000;
    f[22] = 8'h40; f[23] = 8'd17;                // TTL, UDP
    {f[24],f[25]} = 16'h0000;
    {f[26],f[27],f[28],f[29]} = 32'h0a_00_00_01;
    {f[30],f[31],f[32],f[33]} = 32'h0a_00_00_02;
    // UDP header, non-RoCE destination port
    {f[34],f[35]} = 16'(1024 + idx);
    {f[36],f[37]} = 16'(H2C_UDP_DPORT);
    {f[38],f[39]} = 16'(udp_len);
    {f[40],f[41]} = 16'h0000;
  end
endfunction

function automatic void frame_to_beats(input byte unsigned f[], ref beat_t q[$]);
  int nbeats = (f.size() + 63) / 64;
  for (int b = 0; b < nbeats; b++) begin
    beat_t bt;
    bt.tdata = '0;
    bt.tkeep = '0;
    for (int k = 0; k < 64; k++) begin
      if (b*64 + k < f.size()) begin
        bt.tdata[8*k +: 8] = f[b*64 + k];
        bt.tkeep[k]        = 1'b1;
      end
    end
    bt.tlast = (b == nbeats-1);
    q.push_back(bt);
  end
endfunction

// Stimulus beats (driver copy) and expected beats (monitor copy)
beat_t drv_beats[$];

initial begin
  num_pkts = NUM_PKTS;
  void'($value$plusargs("H2C_PKTS=%d", num_pkts));
  for (int p = 0; p < num_pkts; p++) begin
    byte unsigned f[];
    build_frame(p, LEN_TABLE[p % $size(LEN_TABLE)], f);
    pkt_len.push_back(f.size());
    frame_to_beats(f, drv_beats);
  end
  exp_beats = drv_beats;
  $display("INFO: [rn_tb_h2c] %0d H2C non-RoCE frames, %0d beats prepared", num_pkts, drv_beats.size());
end

// ---------------------------------------------------------------------------
// Driver: AXI4-Stream master, holds the beat until tready
// ---------------------------------------------------------------------------
int drv_idx;      // next beat to present
int drv_pkt;      // current frame
int wait_cnt;
logic started;

always_ff @(posedge axis_clk) begin
  if (!axis_rstn) begin
    m_axis_h2c_tvalid     <= 1'b0;
    m_axis_h2c_tdata      <= '0;
    m_axis_h2c_tkeep      <= '0;
    m_axis_h2c_tlast      <= 1'b0;
    m_axis_h2c_tuser_size <= '0;
    drv_idx  <= 0;
    drv_pkt  <= 0;
    wait_cnt <= 0;
    started  <= 1'b0;
  end
  else begin
    if (start && !started) begin
      started  <= 1'b1;
      wait_cnt <= START_DELAY;
    end

    if (m_axis_h2c_tvalid && m_axis_h2c_tready) begin
      m_axis_h2c_tvalid <= 1'b0;
      if (m_axis_h2c_tlast) begin
        $display("INFO: [rn_tb_h2c] time=%0t sent H2C frame %0d (%0d bytes)", $time, drv_pkt, pkt_len[drv_pkt]);
        drv_pkt  <= drv_pkt + 1;
        wait_cnt <= GAP_CYCLES;
      end
    end

    if (started && wait_cnt > 0) begin
      wait_cnt <= wait_cnt - 1;
    end
    else if (started && drv_idx < drv_beats.size() &&
             (!m_axis_h2c_tvalid || m_axis_h2c_tready) &&
             !(m_axis_h2c_tvalid && m_axis_h2c_tlast)) begin
      m_axis_h2c_tvalid     <= 1'b1;
      m_axis_h2c_tdata      <= drv_beats[drv_idx].tdata;
      m_axis_h2c_tkeep      <= drv_beats[drv_idx].tkeep;
      m_axis_h2c_tlast      <= drv_beats[drv_idx].tlast;
      m_axis_h2c_tuser_size <= 16'(pkt_len[drv_pkt]);
      drv_idx               <= drv_idx + 1;
    end
  end
end

// ---------------------------------------------------------------------------
// Monitor / checker on CMAC TX
// ---------------------------------------------------------------------------
logic in_frame;     // inside a frame on CMAC TX
logic is_roce;      // classification of the current frame (taken on 1st beat)
int   rx_pkt;       // H2C frames matched
int   roce_pkt;     // RoCE frames skipped
int   beat_in_pkt;
int   errors;

function automatic logic beat_is_roce(input logic [511:0] d);
  // ethertype IPv4, IP proto UDP, UDP dport 4791 (bytes 12-13, 23, 36-37)
  return ({d[8*12 +: 8], d[8*13 +: 8]} == 16'h0800) &&
         (d[8*23 +: 8] == 8'd17) &&
         ({d[8*36 +: 8], d[8*37 +: 8]} == 16'(ROCE_UDP_PORT));
endfunction

function automatic logic [511:0] keep_mask(input logic [63:0] k);
  logic [511:0] m;
  for (int i = 0; i < 64; i++) m[8*i +: 8] = {8{k[i]}};
  return m;
endfunction

always_ff @(posedge axis_clk) begin
  if (!axis_rstn) begin
    in_frame    <= 1'b0;
    is_roce     <= 1'b0;
    rx_pkt      <= 0;
    roce_pkt    <= 0;
    beat_in_pkt <= 0;
    errors      <= 0;
  end
  else if (s_axis_cmac_tx_tvalid && s_axis_cmac_tx_tready) begin
    logic roce_now;
    roce_now = in_frame ? is_roce : beat_is_roce(s_axis_cmac_tx_tdata);
    if (!in_frame) is_roce <= roce_now;
    in_frame <= !s_axis_cmac_tx_tlast;

    if (roce_now) begin
      if (s_axis_cmac_tx_tlast) roce_pkt <= roce_pkt + 1;
    end
    else begin
      beat_t e;
      if (exp_beats.size() == 0) begin
        errors <= errors + 1;
        $error("ERROR: [rn_tb_h2c] time=%0t unexpected non-RoCE beat on CMAC TX: %x %x %x",
               $time, s_axis_cmac_tx_tdata, s_axis_cmac_tx_tkeep, s_axis_cmac_tx_tlast);
      end
      else begin
        e = exp_beats.pop_front();
        if (((s_axis_cmac_tx_tdata & keep_mask(e.tkeep)) !== e.tdata) ||
            (s_axis_cmac_tx_tkeep !== e.tkeep) || (s_axis_cmac_tx_tlast !== e.tlast)) begin
          errors <= errors + 1;
          $error("ERROR: [rn_tb_h2c] time=%0t H2C frame %0d beat %0d mismatch\n - Expected (tlast, tkeep, tdata) = (%x, %x, %x)\n - Captured (tlast, tkeep, tdata) = (%x, %x, %x)",
                 $time, rx_pkt, beat_in_pkt, e.tlast, e.tkeep, e.tdata,
                 s_axis_cmac_tx_tlast, s_axis_cmac_tx_tkeep, s_axis_cmac_tx_tdata);
        end
      end
      beat_in_pkt <= s_axis_cmac_tx_tlast ? 0 : beat_in_pkt + 1;
      if (s_axis_cmac_tx_tlast) begin
        $display("INFO: [rn_tb_h2c] time=%0t received H2C frame %0d on CMAC TX", $time, rx_pkt);
        rx_pkt <= rx_pkt + 1;
        if (rx_pkt + 1 == num_pkts)
          $display("INFO: [rn_tb_h2c] time=%0t all %0d H2C frames received on CMAC TX, %0d with errors so far (%0d RoCE frames interleaved)",
                   $time, num_pkts, errors, roce_pkt);
      end
    end
  end
end

assign h2c_all_checked = (rx_pkt == num_pkts) && (errors == 0);

final begin
  if (errors != 0 || rx_pkt != num_pkts || exp_beats.size() != 0)
    $error("ERROR: [rn_tb_h2c] FAILED - H2C frames sent=%0d, received=%0d of %0d, errors=%0d, RoCE frames seen=%0d",
           drv_pkt, rx_pkt, num_pkts, errors, roce_pkt);
  else
    $display("INFO: [rn_tb_h2c] PASSED - %0d H2C frames received intact on CMAC TX, %0d RoCE frames seen",
             rx_pkt, roce_pkt);
end

endmodule: rn_tb_h2c

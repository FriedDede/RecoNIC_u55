//==============================================================================
// SPDX-License-Identifier: MIT
//
// Menshen RMT pipeline wrapper.
//
// Sits on the RX path inside reconic, between the CMAC RX stream (coming from
// the shell's packet adapter) and packet_classification:
//
//   s_axis_cmac_rx -> menshen_wrapper -> packet_classification
//
// Every incoming packet goes through here. For now this is a pure passthrough;
// it will later host the full RMT pipeline (parser -> match/action stages ->
// deparser). Since the deparser may change packet length, m_axis_tuser_size
// is an output of this block and must be recomputed by the pipeline.
//==============================================================================
`timescale 1ns/1ps

module menshen_wrapper #(
  parameter AXIS_DATA_WIDTH = 512,
  parameter AXIS_KEEP_WIDTH = AXIS_DATA_WIDTH / 8,
  parameter AXIS_USER_WIDTH = 16    // tuser_size width
) (
  // Packets in (from CMAC RX / packet adapter)
  input                        s_axis_tvalid,
  input  [AXIS_DATA_WIDTH-1:0] s_axis_tdata,
  input  [AXIS_KEEP_WIDTH-1:0] s_axis_tkeep,
  input                        s_axis_tlast,
  input  [AXIS_USER_WIDTH-1:0] s_axis_tuser_size,
  input                 [31:0] s_axis_tuser_idx,   // debug packet index, tie to 0 if unused
  output                       s_axis_tready,

  // Packets out (to packet classification)
  output                       m_axis_tvalid,
  output [AXIS_DATA_WIDTH-1:0] m_axis_tdata,
  output [AXIS_KEEP_WIDTH-1:0] m_axis_tkeep,
  output                       m_axis_tlast,
  output [AXIS_USER_WIDTH-1:0] m_axis_tuser_size,
  output                [31:0] m_axis_tuser_idx,
  input                        m_axis_tready,

  input axis_aclk,
  input axis_rstn
);

// TODO: replace with the Menshen RMT pipeline (+ control path for table config)
assign m_axis_tvalid     = s_axis_tvalid;
assign m_axis_tdata      = s_axis_tdata;
assign m_axis_tkeep      = s_axis_tkeep;
assign m_axis_tlast      = s_axis_tlast;
assign m_axis_tuser_size = s_axis_tuser_size;
assign m_axis_tuser_idx  = s_axis_tuser_idx;
assign s_axis_tready     = m_axis_tready;

endmodule: menshen_wrapper

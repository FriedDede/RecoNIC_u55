//==============================================================================
// Copyright (C) 2023, Advanced Micro Devices, Inc. All rights reserved.
// SPDX-License-Identifier: MIT
//
//==============================================================================
`timescale 1ns/1ps

module reconic # (
  parameter AXIL_REG_ADDR_WIDTH  = 12,
  parameter AXIL_CTRL_ADDR_WIDTH = 13,
  parameter AXIL_DATA_WIDTH      = 32,
  parameter AXIS_DATA_WIDTH      = 512,
  parameter AXIS_KEEP_WIDTH      = 64,
  parameter AXIS_USER_WIDTH      = 16
) (
  // Table control interface
  input         s_axil_ctrl_awvalid,
  input  [31:0] s_axil_ctrl_awaddr,
  output        s_axil_ctrl_awready,
  input         s_axil_ctrl_wvalid,
  input  [31:0] s_axil_ctrl_wdata,
  output        s_axil_ctrl_wready,
  output        s_axil_ctrl_bvalid,
  output  [1:0] s_axil_ctrl_bresp,
  input         s_axil_ctrl_bready,
  input         s_axil_ctrl_arvalid,
  input  [31:0] s_axil_ctrl_araddr,
  output        s_axil_ctrl_arready,
  output        s_axil_ctrl_rvalid,
  output [31:0] s_axil_ctrl_rdata,
  output  [1:0] s_axil_ctrl_rresp,
  input         s_axil_ctrl_rready,

  // Register control interface
  input         s_axil_reg_awvalid,
  input  [31:0] s_axil_reg_awaddr,
  output        s_axil_reg_awready,
  input         s_axil_reg_wvalid,
  input  [31:0] s_axil_reg_wdata,
  output        s_axil_reg_wready,
  output        s_axil_reg_bvalid,
  output  [1:0] s_axil_reg_bresp,
  input         s_axil_reg_bready,
  input         s_axil_reg_arvalid,
  input  [31:0] s_axil_reg_araddr,
  output        s_axil_reg_arready,
  output        s_axil_reg_rvalid,
  output [31:0] s_axil_reg_rdata,
  output  [1:0] s_axil_reg_rresp,
  input         s_axil_reg_rready,

  // Compute Logic Register control interface
  input         s_axil_cl_reg_awvalid,
  input  [31:0] s_axil_cl_reg_awaddr,
  output        s_axil_cl_reg_awready,
  input         s_axil_cl_reg_wvalid,
  input  [31:0] s_axil_cl_reg_wdata,
  output        s_axil_cl_reg_wready,
  output        s_axil_cl_reg_bvalid,
  output  [1:0] s_axil_cl_reg_bresp,
  input         s_axil_cl_reg_bready,
  input         s_axil_cl_reg_arvalid,
  input  [31:0] s_axil_cl_reg_araddr,
  output        s_axil_cl_reg_arready,
  output        s_axil_cl_reg_rvalid,
  output [31:0] s_axil_cl_reg_rdata,
  output  [1:0] s_axil_cl_reg_rresp,
  input         s_axil_cl_reg_rready,

  // Receive packets from CMAC RX path
  input            s_axis_cmac_rx_tvalid,
  input    [511:0] s_axis_cmac_rx_tdata,
  input     [63:0] s_axis_cmac_rx_tkeep,
  input            s_axis_cmac_rx_tlast,
  input     [15:0] s_axis_cmac_rx_tuser_size,
`ifdef DEBUG
  input     [31:0] s_axis_cmac_rx_tuser_idx,
`endif
  output           s_axis_cmac_rx_tready,

  // Send roce packets to rdma rx path
  output           m_axis_user2rdma_roce_from_cmac_rx_tvalid,
  output   [511:0] m_axis_user2rdma_roce_from_cmac_rx_tdata,
  output    [63:0] m_axis_user2rdma_roce_from_cmac_rx_tkeep,
  output           m_axis_user2rdma_roce_from_cmac_rx_tlast,
  input            m_axis_user2rdma_roce_from_cmac_rx_tready,

  // Send non-roce packets to QDMA rx path
  output           m_axis_qdma_c2h_tvalid,
  output   [511:0] m_axis_qdma_c2h_tdata,
  output    [63:0] m_axis_qdma_c2h_tkeep,
  output           m_axis_qdma_c2h_tlast,
  output    [15:0] m_axis_qdma_c2h_tuser_size,
  input            m_axis_qdma_c2h_tready,

  // Get ALL packets from rdma tx path
  input            s_axis_merged_tx_tvalid,
  input    [511:0] s_axis_merged_tx_tdata,
  input     [63:0] s_axis_merged_tx_tkeep,
  input            s_axis_merged_tx_tlast,
  output           s_axis_merged_tx_tready,

  // Send packets to CMAC tx path
  output           m_axis_cmac_tx_tvalid,
  output   [511:0] m_axis_cmac_tx_tdata,
  output    [63:0] m_axis_cmac_tx_tkeep,
  output           m_axis_cmac_tx_tlast,
  output    [15:0] m_axis_cmac_tx_tuser_size,
  input            m_axis_cmac_tx_tready,

  // Compute Logic AXI interface for memory access
  AXI_BUS.Master     m_axi_dram [dpa_pkg::N_LANES-1 : 0],

  input          axil_aclk,
  input          axil_rstn,
  input          axis_aclk,
  input          axis_rstn
);

/*
 * Packet classification metadata (263 bits)
 * @index      : debug index of the incoming packet
 * @ip_src/dst : IP addresses
 * @udp_*port  : UDP ports
 * @opcode     : RoCE opcode
 * @pktlen     : packet length in bytes
 * @dma_length : length in bytes of the DMA operation
 * @r_key      : remote key
 * @se         : solicited event
 * @psn/msn    : packet / message sequence number
 * @is_rdma    : packet is RDMA
 * Only index and pktlen are driven on input; the parser fills the rest.
 */
typedef struct packed {
  logic [31:0] index;
  logic [31:0] ip_src;
  logic [31:0] ip_dst;
  logic [15:0] udp_sport;
  logic [15:0] udp_dport;
  logic  [4:0] opcode;
  logic [15:0] pktlen;
  logic [31:0] dma_length;
  logic [31:0] r_key;
  logic        se;
  logic [23:0] psn;
  logic [23:0] msn;
  logic        is_rdma;
} pc_metadata_t;

localparam METADATA_WIDTH = $bits(pc_metadata_t);

// RX stream: Menshen -> packet classification
logic         rx_tvalid;
logic [511:0] rx_tdata;
logic  [63:0] rx_tkeep;
logic         rx_tlast;
logic  [15:0] rx_tuser_size;
logic  [31:0] rx_tuser_idx;
logic         rx_tready;
logic         rx_sop;     // next RX beat is the first of a packet

pc_metadata_t                             pc_in_metadata;
logic                                     pc_in_metadata_valid;
(* mark_debug = "true" *) pc_metadata_t   pc_out_metadata;
(* mark_debug = "true" *) logic           pc_out_metadata_valid;

(* mark_debug = "true" *) logic [63:0] axis_clk_latency_timer;
(* mark_debug = "true" *) logic [63:0] axil_clk_latency_timer;

logic   [1:0] pkt_filter_err;
logic   [1:0] packet_filter_err;   // pkt_filter_err @ axil_aclk
logic         roce_pkt_recved;
logic         non_roce_pkt_recved;


// -----------------------------------------------------------------------------------------------------------------------------------------
// RX
// -----------------------------------------------------------------------------------------------------------------------------------------
    
// Menshen RMT pipeline
menshen_wrapper #(
  .AXIS_DATA_WIDTH(AXIS_DATA_WIDTH),
  .AXIS_KEEP_WIDTH(AXIS_KEEP_WIDTH),
  .AXIS_USER_WIDTH(AXIS_USER_WIDTH)
) i_menshen (
  .s_axis_tvalid     (s_axis_cmac_rx_tvalid),
  .s_axis_tdata      (s_axis_cmac_rx_tdata),
  .s_axis_tkeep      (s_axis_cmac_rx_tkeep),
  .s_axis_tlast      (s_axis_cmac_rx_tlast),
  .s_axis_tuser_size (s_axis_cmac_rx_tuser_size),
`ifdef DEBUG
  .s_axis_tuser_idx  (s_axis_cmac_rx_tuser_idx),
`else
  .s_axis_tuser_idx  (32'd0),
`endif
  .s_axis_tready     (s_axis_cmac_rx_tready),

  .m_axis_tvalid     (rx_tvalid),
  .m_axis_tdata      (rx_tdata),
  .m_axis_tkeep      (rx_tkeep),
  .m_axis_tlast      (rx_tlast),
  .m_axis_tuser_size (rx_tuser_size),
  .m_axis_tuser_idx  (rx_tuser_idx),
  .m_axis_tready     (rx_tready),

  .axis_aclk (axis_aclk),
  .axis_rstn (axis_rstn)
);

// Metadata is presented with the first beat of each packet
always_ff @(posedge axis_aclk) begin
  if (!axis_rstn)
    rx_sop <= 1'b1;
  else if (rx_tvalid && rx_tready)
    rx_sop <= rx_tlast;
end

always_comb begin
  pc_in_metadata        = '0;
  pc_in_metadata.index  = rx_tuser_idx;
  pc_in_metadata.pktlen = rx_tuser_size;
end
assign pc_in_metadata_valid = rx_tvalid && rx_tready && rx_sop;

// Packet classification: 
// RoCE -> RDMA RX (user2rdma) 
// everything else -> QDMA C2H (qdma_c2h)
packet_classification #(
  .METADATA_WIDTH(METADATA_WIDTH)
) packet_classification_inst (
  .user_metadata_in       (pc_in_metadata),
  .user_metadata_in_valid (pc_in_metadata_valid),
  .user_metadata_out      (pc_out_metadata),
  .user_metadata_out_valid(pc_out_metadata_valid),

  .s_axis_tdata           (rx_tdata),
  .s_axis_tkeep           (rx_tkeep),
  .s_axis_tvalid          (rx_tvalid),
  .s_axis_tlast           (rx_tlast),
  .s_axis_tready          (rx_tready),

  .m_axis_roce_tdata      (m_axis_user2rdma_roce_from_cmac_rx_tdata),
  .m_axis_roce_tkeep      (m_axis_user2rdma_roce_from_cmac_rx_tkeep),
  .m_axis_roce_tuser_size (),
  .m_axis_roce_tvalid     (m_axis_user2rdma_roce_from_cmac_rx_tvalid),
  .m_axis_roce_tready     (m_axis_user2rdma_roce_from_cmac_rx_tready),
  .m_axis_roce_tlast      (m_axis_user2rdma_roce_from_cmac_rx_tlast),

  .m_axis_non_roce_tdata      (m_axis_qdma_c2h_tdata),
  .m_axis_non_roce_tkeep      (m_axis_qdma_c2h_tkeep),
  .m_axis_non_roce_tuser_size (m_axis_qdma_c2h_tuser_size),
  .m_axis_non_roce_tvalid     (m_axis_qdma_c2h_tvalid),
  .m_axis_non_roce_tready     (m_axis_qdma_c2h_tready),
  .m_axis_non_roce_tlast      (m_axis_qdma_c2h_tlast),

  .s_axil_ctrl_awaddr     (s_axil_ctrl_awaddr[AXIL_CTRL_ADDR_WIDTH-1:0]),
  .s_axil_ctrl_awvalid    (s_axil_ctrl_awvalid),
  .s_axil_ctrl_awready    (s_axil_ctrl_awready),
  .s_axil_ctrl_wdata      (s_axil_ctrl_wdata),
  .s_axil_ctrl_wvalid     (s_axil_ctrl_wvalid),
  .s_axil_ctrl_wready     (s_axil_ctrl_wready),
  .s_axil_ctrl_bresp      (s_axil_ctrl_bresp),
  .s_axil_ctrl_bvalid     (s_axil_ctrl_bvalid),
  .s_axil_ctrl_bready     (s_axil_ctrl_bready),
  .s_axil_ctrl_araddr     (s_axil_ctrl_araddr[AXIL_CTRL_ADDR_WIDTH-1:0]),
  .s_axil_ctrl_arvalid    (s_axil_ctrl_arvalid),
  .s_axil_ctrl_arready    (s_axil_ctrl_arready),
  .s_axil_ctrl_rdata      (s_axil_ctrl_rdata),
  .s_axil_ctrl_rvalid     (s_axil_ctrl_rvalid),
  .s_axil_ctrl_rready     (s_axil_ctrl_rready),
  .s_axil_ctrl_rresp      (s_axil_ctrl_rresp),

  .pkt_filter_err         (pkt_filter_err),

  .axis_aclk (axis_aclk),
  .axis_rstn (axis_rstn),
  .axil_aclk (axil_aclk),
  .axil_rstn (axil_rstn)
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// TX
// -----------------------------------------------------------------------------------------------------------------------------------------
         
// TX path: passthrough from RDMA/QDMA merge to CMAC
assign m_axis_cmac_tx_tvalid     = s_axis_merged_tx_tvalid;
assign m_axis_cmac_tx_tdata      = s_axis_merged_tx_tdata;
assign m_axis_cmac_tx_tkeep      = s_axis_merged_tx_tkeep;
assign m_axis_cmac_tx_tlast      = s_axis_merged_tx_tlast;
assign m_axis_cmac_tx_tuser_size = 16'd0;
assign s_axis_merged_tx_tready   = m_axis_cmac_tx_tready;

// -----------------------------------------------------------------------------------------------------------------------------------------
// DPA
// -----------------------------------------------------------------------------------------------------------------------------------------

dpa_wrapper #(
  .AXIL_ADDR_WIDTH(AXIL_REG_ADDR_WIDTH),
  .AXIL_DATA_WIDTH(AXIL_DATA_WIDTH),
  .AXIS_DATA_WIDTH(AXIS_DATA_WIDTH),
  .AXIS_KEEP_WIDTH(AXIS_KEEP_WIDTH)
) i_dpa (
  .s_axil_awvalid(s_axil_cl_reg_awvalid),
  .s_axil_awaddr (s_axil_cl_reg_awaddr),
  .s_axil_awready(s_axil_cl_reg_awready),
  .s_axil_wvalid (s_axil_cl_reg_wvalid),
  .s_axil_wdata  (s_axil_cl_reg_wdata),
  .s_axil_wready (s_axil_cl_reg_wready),
  .s_axil_bvalid (s_axil_cl_reg_bvalid),
  .s_axil_bresp  (s_axil_cl_reg_bresp),
  .s_axil_bready (s_axil_cl_reg_bready),
  .s_axil_arvalid(s_axil_cl_reg_arvalid),
  .s_axil_araddr (s_axil_cl_reg_araddr),
  .s_axil_arready(s_axil_cl_reg_arready),
  .s_axil_rvalid (s_axil_cl_reg_rvalid),
  .s_axil_rdata  (s_axil_cl_reg_rdata),
  .s_axil_rresp  (s_axil_cl_reg_rresp),
  .s_axil_rready (s_axil_cl_reg_rready),

  .m_axi_dram(m_axi_dram),

  // RX/TX packet paths not connected yet (C1): RX idle, TX drained
  .s_axis_rx_tvalid    (1'b0),
  .s_axis_rx_tdata     ('0),
  .s_axis_rx_tkeep     ('0),
  .s_axis_rx_tlast     (1'b0),
  .s_axis_rx_tuser_size('0),
  .s_axis_rx_tready    (),

  .m_axis_tx_tvalid    (),
  .m_axis_tx_tdata     (),
  .m_axis_tx_tkeep     (),
  .m_axis_tx_tlast     (),
  .m_axis_tx_tuser_size(),
  .m_axis_tx_tready    (1'b1),

  .axil_aclk (axil_aclk),
  .axil_rstn (axil_rstn),
  .axis_aclk (axis_aclk),
  .axis_rstn (axis_rstn)
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// DEBUG REGISTERS AND TIMERS
// -----------------------------------------------------------------------------------------------------------------------------------------
            
// Register control
// fatal_err[1]: RDMA FIFO in packet_filter overflowed
// fatal_err[0]: non-RDMA FIFO in packet_filter overflowed
rn_reg_control #(
  .AXIL_ADDR_WIDTH(AXIL_REG_ADDR_WIDTH),
  .AXIL_DATA_WIDTH(AXIL_DATA_WIDTH)
) rn_reg_control_inst (
  .s_axil_reg_awvalid(s_axil_reg_awvalid),
  .s_axil_reg_awaddr (s_axil_reg_awaddr[AXIL_REG_ADDR_WIDTH-1:0]),
  .s_axil_reg_awready(s_axil_reg_awready),
  .s_axil_reg_wvalid (s_axil_reg_wvalid ),
  .s_axil_reg_wdata  (s_axil_reg_wdata  ),
  .s_axil_reg_wready (s_axil_reg_wready ),
  .s_axil_reg_bvalid (s_axil_reg_bvalid ),
  .s_axil_reg_bresp  (s_axil_reg_bresp  ),
  .s_axil_reg_bready (s_axil_reg_bready ),
  .s_axil_reg_arvalid(s_axil_reg_arvalid),
  .s_axil_reg_araddr (s_axil_reg_araddr[AXIL_REG_ADDR_WIDTH-1:0]),
  .s_axil_reg_arready(s_axil_reg_arready),
  .s_axil_reg_rvalid (s_axil_reg_rvalid ),
  .s_axil_reg_rdata  (s_axil_reg_rdata  ),
  .s_axil_reg_rresp  (s_axil_reg_rresp  ),
  .s_axil_reg_rready (s_axil_reg_rready ),

  .roce_pkt_recved    (roce_pkt_recved),
  .non_roce_pkt_recved(non_roce_pkt_recved),
  .fatal_err          ({30'd0, packet_filter_err}),

  .axil_aclk (axil_aclk),
  .axil_arstn(axil_rstn)
);

// Convert signals @ axis_aclk to axil_aclk
xpm_cdc_single #(
  .DEST_SYNC_FF(4), // DECIMAL; range: 2-10
  .INIT_SYNC_FF(0), // DECIMAL; 0=disable simulation init values, 1=enable simulation init values
  .SIM_ASSERT_CHK(1), // DECIMAL; 0=disable simulation messages, 1=enable simulation messages
  .SRC_INPUT_REG(1) // DECIMAL; 0=do not register input, 1=register input
) roce_pkt_recved_cdc (
  .dest_out(roce_pkt_recved), 
  .dest_clk(axil_aclk), 
  .src_clk(axis_aclk), 
  .src_in(pc_out_metadata_valid)
);

xpm_cdc_single #(
  .DEST_SYNC_FF(4), // DECIMAL; range: 2-10
  .INIT_SYNC_FF(0), // DECIMAL; 0=disable simulation init values, 1=enable simulation init values
  .SIM_ASSERT_CHK(1), // DECIMAL; 0=disable simulation messages, 1=enable simulation messages
  .SRC_INPUT_REG(1) // DECIMAL; 0=do not register input, 1=register input
) non_roce_pkt_recved_cdc (
  .dest_out(non_roce_pkt_recved), 
  .dest_clk(axil_aclk), 
  .src_clk(axis_aclk), 
  .src_in(m_axis_qdma_c2h_tvalid && m_axis_qdma_c2h_tready && m_axis_qdma_c2h_tlast)
);

xpm_cdc_array_single #(
   .DEST_SYNC_FF(4),   // DECIMAL; range: 2-10
   .INIT_SYNC_FF(0),   // DECIMAL; 0=disable simulation init values, 1=enable simulation init values
   .SIM_ASSERT_CHK(1), // DECIMAL; 0=disable simulation messages, 1=enable simulation messages
   .SRC_INPUT_REG(1),  // DECIMAL; 0=do not register input, 1=register input
   .WIDTH(2)           // DECIMAL; range: 1-1024
) pkt_filter_err_cdc (
   .dest_out(packet_filter_err), // WIDTH-bit output: src_in synchronized to the destination clock 
                                 // domain. This output is registered.

   .dest_clk(axil_aclk),   // 1-bit input: Clock signal for the destination clock domain.
   .src_clk(axis_aclk),    // 1-bit input: optional; required when SRC_INPUT_REG = 1
   .src_in(pkt_filter_err) // WIDTH-bit input: Input single-bit array to be synchronized to destination 
                           //  clock domain. It is assumed that each bit of the array is unrelated to 
                           //  the others. This is reflected in the constraints applied to this macro. 
                           //  To transfer a binary value losslessly across the two clock domains, use 
                           //  the XPM_CDC_GRAY macro instead.
);

always_ff @(posedge axis_aclk)
begin
  if(!axis_rstn) begin
    axis_clk_latency_timer <= 64'd0;
  end
  else begin
    axis_clk_latency_timer <= axis_clk_latency_timer + 64'd1;
  end
end

always_ff @(posedge axil_aclk)
begin
  if(!axil_rstn) begin
    axil_clk_latency_timer <= 64'd0;
  end
  else begin
    axil_clk_latency_timer <= axil_clk_latency_timer + 64'd1;
  end
end

endmodule: reconic

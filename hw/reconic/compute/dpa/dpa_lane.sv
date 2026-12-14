//==============================================================================
// Copyright (C) 2023, Advanced Micro Devices, Inc. All rights reserved.
// SPDX-License-Identifier: MIT
//
//==============================================================================
`timescale 1ns/1ps
`include "axi_assign.svh"
`include "axi_typedef.svh"
`include "hbm_axi.svh"

module dpa_lane
  import axi_pkg::*;
  import dpa_pkg::*;
  import metadata_pkg::*;
# (
  parameter AXIL_ADDR_WIDTH  = 12,
  parameter AXIL_DATA_WIDTH  = 32,
  parameter AXIS_DATA_WIDTH  = 512,
  parameter AXIS_KEEP_WIDTH  = 64,
  parameter bit ENABLE_CACHE = 1'b1,
  parameter logic [3:0] LANE_ID = 4'b0
) (
  // register control interface
  AXI_LITE.Slave     s_axil_ctrl,   
  // master AXI interface for device memory access
  AXI_BUS.Master     m_axim_dram,

  // packet stream from the RX router (axis_aclk)
  input  logic                       s_axis_rx_tvalid,
  input  logic [AXIS_DATA_WIDTH-1:0] s_axis_rx_tdata,
  input  logic [AXIS_KEEP_WIDTH-1:0] s_axis_rx_tkeep,
  input  logic                       s_axis_rx_tlast,
  output logic                       s_axis_rx_tready,

  input  st_metadata                 metadata_in,
  input  logic                       metadata_in_valid,
  output logic                       metadata_in_ready,

  // packet stream to the TX arbiter (axis_aclk)
  output logic                       m_axis_tx_tvalid,
  output logic [AXIS_DATA_WIDTH-1:0] m_axis_tx_tdata,
  output logic [AXIS_KEEP_WIDTH-1:0] m_axis_tx_tkeep,
  output logic                       m_axis_tx_tlast,
  output logic [15:0]                m_axis_tx_tuser_size,
  input  logic                       m_axis_tx_tready,

  // cache_pu_rstn[0] released (consumed by the RX router)
  output logic                       lane_rst_done,
 
  input          axil_aclk,
  input          axil_rstn,
  input          axis_aclk,
  input          axis_rstn
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// AXIL CTRL FROM HOST
// Register control: s_axil reads/writes the descriptor memory directly
// (axil_aclk domain); the descriptor memory is shared by the host and all CEs
// -----------------------------------------------------------------------------------------------------------------------------------------

AXI_BUS #(
    .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth     ),
    .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth     ),
    .AXI_ID_WIDTH   ( dpa_pkg::IdWidth          ),
    .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth     )
) axi_ctrl_to_desc ();

AXI_BUS #(
  .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth ),
  .AXI_DATA_WIDTH ( AXIL_DATA_WIDTH       ),
  .AXI_ID_WIDTH   ( dpa_pkg::IdWidth      ),
  .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth )
) axi_ctrl_narrow ();

// AXI-Lite -> AXI4 (single-beat, ID 0)
axi_lite_to_axi_intf #(
  .AXI_DATA_WIDTH ( AXIL_DATA_WIDTH )
) i_ctrl_lite_to_axi (
  .in             ( s_axil_ctrl       ),
  .slv_aw_cache_i ( '0              ),
  .slv_ar_cache_i ( '0              ),
  .out            ( axi_ctrl_narrow )
);

// 32 -> 64 bit to match the descriptor memory data width
axi_dw_converter_intf #(
  .AXI_ID_WIDTH            ( dpa_pkg::IdWidth      ),
  .AXI_ADDR_WIDTH          ( dpa_pkg::ce_AddrWidth ),
  .AXI_SLV_PORT_DATA_WIDTH ( AXIL_DATA_WIDTH       ),
  .AXI_MST_PORT_DATA_WIDTH ( dpa_pkg::ce_DataWidth ),
  .AXI_USER_WIDTH          ( dpa_pkg::ce_UserWidth )
) i_ctrl_dw_upsize (
  .clk_i  ( axil_aclk           ),
  .rst_ni ( axil_rstn           ),
  .slv    ( axi_ctrl_narrow     ),
  .mst    ( axi_ctrl_to_desc    )
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// CLOCK AND RESET SIGNALS
// -----------------------------------------------------------------------------------------------------------------------------------------
                          
logic internal_axis_rstn;
assign internal_axis_rstn = axis_rstn;

// descriptor memory clock domain
localparam cd_mode DESC_CLK_DOM_MODE = SAME_CLOCK;
logic desc_mem_clk;
logic desc_mem_reset_n;
assign desc_mem_clk     = axis_aclk;         
assign desc_mem_reset_n = internal_axis_rstn;

// cache memory clock domain
localparam cd_mode CACHE_CLK_DOM_MODE = SAME_CLOCK;
logic cache_arstn;
logic cache_aclk;
logic cache_pu_rstn [dpa_pkg::DRAM_CH_NUMBER];
assign cache_aclk = axis_aclk;

// -----------------------------------------------------------------------------------------------------------------------------------------
// MEMORY CHANNELS TO DRAM
// -----------------------------------------------------------------------------------------------------------------------------------------

AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::DramIdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_dpa_to_dram[dpa_pkg::DRAM_CH_NUMBER-1:0]();

// The CE sees device memory in its 2 GB window 0x8000_0000-0xFFFF_FFFF
// (compute_engine.sv address map). Keep only the offset in that window, so
// CE 0x8000_0000 + X reaches device memory (HBM) address X.
localparam int unsigned CE_DRAM_OFFSET_WIDTH = 31;

axi_modify_address_intf #(
  .AXI_SLV_PORT_ADDR_WIDTH ( cache_ss_pkg::AddrWidth  ),
  .AXI_MST_PORT_ADDR_WIDTH ( 64                       ),
  .AXI_DATA_WIDTH          ( cache_ss_pkg::DataWidth  ),
  .AXI_ID_WIDTH            ( dpa_pkg::DramIdWidth     ),
  .AXI_USER_WIDTH          ( cache_ss_pkg::UserWidth  )
) i_dram_remap (
  .slv           ( axim_dpa_to_dram[0] ),
  // 16GB HBM ADDRESSING: 34bit
  // 63 : 35  - unused
  // 34 : 31  - LANE_ID: 2GB block (33 = HBM stack, 32:31 = block in the 8GB stack);
  //            LANE_ID < MAX_HBM_LANES (asserted below), so 34:33 stay 0 for now
  // 30 : 0   - 2GB address space for each compute engine
  .mst_aw_addr_i ( {29'b0, LANE_ID, (axim_dpa_to_dram[0].aw_addr[CE_DRAM_OFFSET_WIDTH-1:0])} ),
  .mst_ar_addr_i ( {29'b0, LANE_ID, (axim_dpa_to_dram[0].ar_addr[CE_DRAM_OFFSET_WIDTH-1:0])} ),
  .mst           ( m_axim_dram     )
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// Compute engine 
// -----------------------------------------------------------------------------------------------------------------------------------------

// ce to descriptor ring
  dpa_pkg::axim64_core2mem_req_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_ce2desc_req;
  dpa_pkg::axim64_core2mem_resp_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_ce2desc_resp;
  // ce to cache
  dpa_pkg::axim64_core2mem_req_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_ce2cache_req;
  dpa_pkg::axim64_core2mem_resp_t [dpa_pkg::DRAM_CH_NUMBER-1 : 0] m_axim_ce2cache_resp;

// Compute engine parameters are in dpa_pkg.sv. The cores come from hw/riscv-cores:
// VexRiscv (compute_engine_vex, CE_CORE=vex -> CE_VEX, default), VexiiRiscv (compute_engine_vex2, CE_CORE=vex2 -> CE_VEX2), riscv-mini
// (compute_engine_mini, CE_CORE=mini -> CE_MINI) or snitch (compute_engine_snitch, CE_CORE=snitch)
`ifdef CE_VEX
compute_engine_vex #(
`elsif CE_VEX2
compute_engine_vex2 #(
`elsif CE_MINI
compute_engine_mini #(
`else
compute_engine_snitch #(
`endif
  // desc_mem / cache clocks relative to the CE ref_clk (axis_aclk): SAME_CLOCK removes the CE output CDCs when the CE cluster also
  // runs on ref_clk (CLUSTER_CLK_DOM_MODE in compute_engine_*.sv)
  .DESC_CLK_DOM_MODE  ( DESC_CLK_DOM_MODE  ),
  .CACHE_CLK_DOM_MODE ( CACHE_CLK_DOM_MODE )
) compute_engine_instance (

  .ref_clk(axis_aclk),
  .ref_areset_n(internal_axis_rstn),

  .m_axim_dram_req(m_axim_ce2cache_req),
  .m_axim_dram_resp(m_axim_ce2cache_resp),
  .dram_axim_clk(cache_aclk),
  .dram_axim_reset_n(cache_pu_rstn),

  .m_axim_desc_req(m_axim_ce2desc_req),
  .m_axim_desc_resp(m_axim_ce2desc_resp),
  .desc_axim_clk(desc_mem_clk),
  .desc_axim_reset_n(desc_mem_reset_n)
);

// -----------------------------------------------------------------------------------------------------------------------------------------
//  DESCRIPTOR/COMPLETION RING Memory
// -----------------------------------------------------------------------------------------------------------------------------------------

// One 4 KB descriptor memory shared by the host (register control) and every
// core. desc_mux prepends its slave-port index to the ID, so its master port is
// dpa_pkg::desc_bram_id_width wide. desc_mem is built with that same ID
// width: dropping the port-select bits misroutes B/R responses between the
// masters.

localparam int unsigned DESC_MEM_ADDR_WIDTH = dpa_pkg::DESC_MEM_ADDR_WIDTH; // 4 KB
localparam int unsigned DESC_MUX_SLV_PORTS  = dpa_pkg::DESC_MUX_SLV_PORTS; // CEs + host + PW + PR
localparam int unsigned DESC_MUX_HOST_PORT  = dpa_pkg::DESC_PORT_HOST;

// desc_mux slave ports: [DRAM_CH_NUMBER-1:0] CEs, [DESC_PORT_HOST] host,
// [DESC_PORT_PW] packet writer (dm_control), [DESC_PORT_PR] packet reader
AXI_BUS #(
    .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth       ),
    .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth       ),
    .AXI_ID_WIDTH   ( dpa_pkg::ce_IdWidthToUncore ),
    .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth       )
) axi_cdc2mux_desc [DESC_MUX_SLV_PORTS-1:0] ();

// axim channels: riscv_desc_output -> desc_mem, one per CE
for (genvar i = 0; i < dpa_pkg::DRAM_CH_NUMBER; i++) begin : desc_assign

  `AXI_ASSIGN_FROM_REQ (axi_cdc2mux_desc[i], m_axim_ce2desc_req[i])
  `AXI_ASSIGN_TO_RESP  (m_axim_ce2desc_resp[i], axi_cdc2mux_desc[i])

end : desc_assign

// clock domain conversion: axil_aclk (register control) -> desc_mem

AXI_BUS #(
  .AXI_ADDR_WIDTH (dpa_pkg::ce_AddrWidth),
  .AXI_DATA_WIDTH (dpa_pkg::ce_DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::IdWidth),
  .AXI_USER_WIDTH (dpa_pkg::ce_UserWidth)
) axi_ctrl_cdc2mem ();

  axi_cdc_intf #(
    .AXI_ID_WIDTH   (dpa_pkg::IdWidth),
    .AXI_ADDR_WIDTH (dpa_pkg::ce_AddrWidth),
    .AXI_DATA_WIDTH (dpa_pkg::ce_DataWidth),
    .AXI_USER_WIDTH (dpa_pkg::ce_UserWidth),
    .LOG_DEPTH(3),
    .SYNC_STAGES(2)
  ) axi_cdc_ctrl_desc (
    .src_clk_i  (axil_aclk),
    .src_rst_ni (axil_rstn),
    .src        (axi_ctrl_to_desc),

    .dst_clk_i  (desc_mem_clk),
    .dst_rst_ni (desc_mem_reset_n),
    .dst        (axi_ctrl_cdc2mem)
  );

// host ID (dpa_pkg::IdWidth) zero-extended to the CE ID width on the way in,
// truncated back on B/R: the mux returns the ID it was given, so nothing is lost
`AXI_ASSIGN(axi_cdc2mux_desc[DESC_MUX_HOST_PORT], axi_ctrl_cdc2mem)

// packet writer / packet reader descriptor masters
AXI_BUS #(
    .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth       ),
    .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth       ),
    .AXI_ID_WIDTH   ( dpa_pkg::ce_IdWidthToUncore ),
    .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth       )
) axim_pw_to_desc ();

AXI_BUS #(
    .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth       ),
    .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth       ),
    .AXI_ID_WIDTH   ( dpa_pkg::ce_IdWidthToUncore ),
    .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth       )
) axim_pr_to_desc ();

`AXI_ASSIGN(axi_cdc2mux_desc[dpa_pkg::DESC_PORT_PW], axim_pw_to_desc)
`AXI_ASSIGN(axi_cdc2mux_desc[dpa_pkg::DESC_PORT_PR], axim_pr_to_desc)

// host + CEs + PW + PR -> descriptor memory access mux

AXI_BUS #(
    .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth       ),
    .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth       ),
    .AXI_ID_WIDTH   ( dpa_pkg::desc_bram_id_width ),
    .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth       )
) axi_cdc2desc_mem();

axi_mux_intf #(
    .SLV_AXI_ID_WIDTH (dpa_pkg::ce_IdWidthToUncore),
    .MST_AXI_ID_WIDTH (dpa_pkg::desc_bram_id_width),
    .AXI_ADDR_WIDTH   (dpa_pkg::ce_AddrWidth       ),
    .AXI_DATA_WIDTH   (dpa_pkg::ce_DataWidth       ),
    .AXI_USER_WIDTH   (dpa_pkg::ce_UserWidth       ),
    .NO_SLV_PORTS     (DESC_MUX_SLV_PORTS),
    .MAX_W_TRANS      (1),
    .FALL_THROUGH     (0),
    .SPILL_AW (1), .SPILL_W (1), .SPILL_B (1),
    .SPILL_AR (1), .SPILL_R (1)
  ) desc_mux (
    .clk_i  (desc_mem_clk),
    .rst_ni (desc_mem_reset_n),
    .test_i ('0),
    .slv    (axi_cdc2mux_desc),
    .mst    (axi_cdc2desc_mem)
  );

// Descriptor memory: RTL block RAM behind axi_to_mem (rtl_bram),
// DESC_MEM_ADDR_WIDTH bits of storage, 1-cycle read latency
rtl_bram #(
    .ADDR_WIDTH       ( dpa_pkg::ce_AddrWidth       ),
    .CACHE_ADDR_WIDTH ( DESC_MEM_ADDR_WIDTH         ),
    .DATA_WIDTH       ( dpa_pkg::ce_DataWidth       ),
    .ID_WIDTH         ( dpa_pkg::desc_bram_id_width ),
    // the mailbox (words 0..15) is zeroed after every lane reset: a stale GO must not boot the CE (C6/D23)
    .CLR_WORDS        ( dpa_pkg::DESC_MBOX_BYTES / (dpa_pkg::ce_DataWidth / 8) )
) desc_mem (
    .aclk    ( desc_mem_clk     ),
    .aresetn ( desc_mem_reset_n ),
    .slv     ( axi_cdc2desc_mem )
);

`ifndef SYNTHESIS
// the cleared words of desc_mem start at word 0
initial assert (dpa_pkg::DESC_MBOX_OFFSET == 0) else $error("dpa_lane: desc_mem clear assumes DESC_MBOX_OFFSET == 0");
`endif

// -----------------------------------------------------------------------------------------------------------------------------------------
//  CACHE SUBSYSTEM AND MEMORY ACCESS
// -----------------------------------------------------------------------------------------------------------------------------------------

for (genvar i = 0; i < dpa_pkg::DRAM_CH_NUMBER; i++) begin : cache_pu_rst
  logic [1:0] rst_q;
  (* MAX_FANOUT = 256 *) logic rstn_q;

  always_ff @(posedge cache_aclk or negedge cache_arstn) begin
    if (!cache_arstn) begin
      rst_q  <= 2'b00;
      rstn_q <= 1'b0;
    end else begin
      rst_q  <= {rst_q[0], 1'b1};
      rstn_q <= rst_q[1];
    end
  end

  assign cache_pu_rstn[i] = rstn_q;
end : cache_pu_rst

AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (cache_ss_pkg::IdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_ce_to_cache[dpa_pkg::DRAM_CH_NUMBER-1:0]();

for (genvar i = 0; i < dpa_pkg::DRAM_CH_NUMBER; i++) begin : dw_cache

    AXI_BUS #(
        .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth       ),
        .AXI_DATA_WIDTH ( dpa_pkg::ce_DataWidth       ),
        .AXI_ID_WIDTH   ( dpa_pkg::ce_IdWidthToUncore ),
        .AXI_USER_WIDTH ( dpa_pkg::ce_UserWidth       )
    ) axim_ce2dw ();

    AXI_BUS #(
        .AXI_ADDR_WIDTH ( cache_ss_pkg::AddrWidth  ),
        .AXI_DATA_WIDTH ( cache_ss_pkg::DataWidth  ),
        .AXI_ID_WIDTH   ( cache_ss_pkg::IdWidth    ),
        .AXI_USER_WIDTH ( cache_ss_pkg::UserWidth  )
    ) axim_dw2cut ();

    `AXI_ASSIGN_FROM_REQ (axim_ce2dw, m_axim_ce2cache_req[i])
    `AXI_ASSIGN_TO_RESP  (m_axim_ce2cache_resp[i], axim_ce2dw)

    axi_dw_converter_intf #(
      .AXI_ID_WIDTH            (dpa_pkg::ce_IdWidthToUncore),
      .AXI_ADDR_WIDTH          (dpa_pkg::ce_AddrWidth),
      .AXI_SLV_PORT_DATA_WIDTH (dpa_pkg::ce_DataWidth),

      .AXI_MST_PORT_DATA_WIDTH (cache_ss_pkg::DataWidth),
      .AXI_USER_WIDTH          (dpa_pkg::ce_UserWidth),

      .AXI_MAX_READS(dpa_pkg::CE_DW_MAX_READS)
    ) i_ce_dw_upsize (
      .clk_i  (cache_aclk),
      .rst_ni (cache_pu_rstn[i]),

      .slv    (axim_ce2dw),
      .mst    (axim_dw2cut)
    );

    // 2-entry FIFO (1 cycle latency, full throughput) after the upsizer: breaks the upsizer R/B logic -> cache path. The upsizer's R ready
    // (last narrow beat of the wide beat: 5-CARRY8 address arithmetic, mst_r_ready -> i_slv_r_arb) drives only the FIFO read pointer/count,
    // not the enables of the 512 bit data registers of a spill register (the FIFO memory is written on push only).
    axi_fifo_intf #(
      .ADDR_WIDTH   (cache_ss_pkg::AddrWidth),
      .DATA_WIDTH   (cache_ss_pkg::DataWidth),
      .ID_WIDTH     (cache_ss_pkg::IdWidth),
      .USER_WIDTH   (cache_ss_pkg::UserWidth),
      .DEPTH        (2),
      .FALL_THROUGH (0)
    ) i_ce_dw_cut (
      .clk_i  (cache_aclk),
      .rst_ni (cache_pu_rstn[i]),
      .test_i (1'b0),
      .slv    (axim_dw2cut),
      .mst    (axim_ce_to_cache[i])
    );

end : dw_cache


// -----------------------------------------------------------------------------------------------------------------------------------------
//  PACKET WRITER / PACKET READER
// -----------------------------------------------------------------------------------------------------------------------------------------

// PW "cache" kvs_dma bus (S2MM writes and MM2S reads) and "mem" kvs_dma bus, each behind a register slice
AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (cache_ss_pkg::IdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_pw_cache_raw (), axim_pw_cache ();

AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::CacheIdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_pw_mem_raw (), axim_pw_mem ();

// MM2S wires between packet_reader and dma_packet_writer (1:1, no buffering)
logic         mm2s_cmd_tvalid, mm2s_cmd_tready;
logic [79:0]  mm2s_cmd_tdata;
logic         mm2s_sts_tvalid, mm2s_sts_tready;
logic [7:0]   mm2s_sts_tdata;
logic         mm2s_tvalid, mm2s_tready, mm2s_tlast;
logic [511:0] mm2s_tdata;
logic [63:0]  mm2s_tkeep;

// cache invalidation handshake (PW -> cache, same clock)
logic        pw_invalid_valid, pw_invalid_done;
logic [31:0] pw_invalid_address_start, pw_invalid_address_end;

// debug counters, left for the ILA (no CSR)
(* mark_debug = "true" *) logic [31:0] dbg_ack_cnt, dbg_oom_cnt;
(* mark_debug = "true" *) logic [31:0] dbg_pkt_cnt, dbg_inv_cnt, dbg_err_cnt;

assign lane_rst_done = cache_pu_rstn[0];

dma_packet_writer #(
  .CACHE_LINE_BYTES ( cache_ss_pkg::CACHE_BLOCK_SIZE ),
  .RING_BASE        ( dpa_pkg::DESC_RX_RING_BASE     ),
  .NUM_DESC         ( dpa_pkg::DESC_RX_RING_ENTRIES  ),
  .PR_MAX_INFLIGHT  ( dpa_pkg::PR_MAX_INFLIGHT       )
) pw_inst (
  .aclk                   ( axis_aclk                ),
  .arst_n                 ( internal_axis_rstn       ),
  .cache_arst_n           ( cache_pu_rstn[0]         ),

  .axim_dm_to_mem         ( axim_pw_mem_raw          ),
  .axim_dm_to_cache       ( axim_pw_cache_raw        ),
  .axim_pw_to_desc        ( axim_pw_to_desc          ),

  .axis_in_tvalid         ( s_axis_rx_tvalid         ),
  .axis_in_tdata          ( s_axis_rx_tdata          ),
  .axis_in_tkeep          ( s_axis_rx_tkeep          ),
  .axis_in_tlast          ( s_axis_rx_tlast          ),
  .axis_in_tready         ( s_axis_rx_tready         ),

  .metadata_in            ( metadata_in              ),
  .metadata_in_valid      ( metadata_in_valid        ),
  .metadata_in_ready      ( metadata_in_ready        ),

  .s_axis_mm2s_cmd_tvalid ( mm2s_cmd_tvalid          ),
  .s_axis_mm2s_cmd_tdata  ( mm2s_cmd_tdata           ),
  .s_axis_mm2s_cmd_tready ( mm2s_cmd_tready          ),
  .m_axis_mm2s_sts_tvalid ( mm2s_sts_tvalid          ),
  .m_axis_mm2s_sts_tdata  ( mm2s_sts_tdata           ),
  .m_axis_mm2s_sts_tready ( mm2s_sts_tready          ),
  .m_axis_mm2s_tvalid     ( mm2s_tvalid              ),
  .m_axis_mm2s_tdata      ( mm2s_tdata               ),
  .m_axis_mm2s_tkeep      ( mm2s_tkeep               ),
  .m_axis_mm2s_tlast      ( mm2s_tlast               ),
  .m_axis_mm2s_tready     ( mm2s_tready              ),

  .dbg_ack_cnt            ( dbg_ack_cnt              ),
  .dbg_oom_cnt            ( dbg_oom_cnt              ),

  .invalid_valid          ( pw_invalid_valid         ),
  .invalid_address_start  ( pw_invalid_address_start ),
  .invalid_address_end    ( pw_invalid_address_end   ),
  .invalid_done           ( pw_invalid_done          )
);

// PR TX stream -> skid (breaks the combinational mm2s -> TX tready/data path)
logic                       pr_tx_tvalid, pr_tx_tlast, pr_tx_tready;
logic [AXIS_DATA_WIDTH-1:0] pr_tx_tdata;
logic [AXIS_KEEP_WIDTH-1:0] pr_tx_tkeep;
logic [15:0]                pr_tx_tuser_size;

packet_reader #(
  .MAX_INFLIGHT     ( dpa_pkg::PR_MAX_INFLIGHT       ),
  .RING_BASE        ( dpa_pkg::DESC_TX_RING_BASE     ),
  .NUM_DESC         ( dpa_pkg::DESC_TX_RING_ENTRIES  ),
  .CACHE_LINE_BYTES ( cache_ss_pkg::CACHE_BLOCK_SIZE )
) pr_inst (
  .clk                    ( axis_aclk                ),
  .rstn                   ( cache_pu_rstn[0]         ),

  .axim_pr_to_desc        ( axim_pr_to_desc          ),

  .m_axis_mm2s_cmd_tvalid ( mm2s_cmd_tvalid          ),
  .m_axis_mm2s_cmd_tdata  ( mm2s_cmd_tdata           ),
  .m_axis_mm2s_cmd_tready ( mm2s_cmd_tready          ),
  .s_axis_mm2s_sts_tvalid ( mm2s_sts_tvalid          ),
  .s_axis_mm2s_sts_tdata  ( mm2s_sts_tdata           ),
  .s_axis_mm2s_sts_tready ( mm2s_sts_tready          ),
  .s_axis_mm2s_tvalid     ( mm2s_tvalid              ),
  .s_axis_mm2s_tdata      ( mm2s_tdata               ),
  .s_axis_mm2s_tkeep      ( mm2s_tkeep               ),
  .s_axis_mm2s_tlast      ( mm2s_tlast               ),
  .s_axis_mm2s_tready     ( mm2s_tready              ),

  .m_axis_tx_tvalid       ( pr_tx_tvalid             ),
  .m_axis_tx_tdata        ( pr_tx_tdata              ),
  .m_axis_tx_tkeep        ( pr_tx_tkeep              ),
  .m_axis_tx_tlast        ( pr_tx_tlast              ),
  .m_axis_tx_tready       ( pr_tx_tready             ),
  .m_axis_tx_tuser_size   ( pr_tx_tuser_size         ),

  .dbg_pkt_cnt            ( dbg_pkt_cnt              ),
  .dbg_inv_cnt            ( dbg_inv_cnt              ),
  .dbg_err_cnt            ( dbg_err_cnt              )
);

dpa_axis_skid #(
  .DATA_W ( 512 ),
  .KEEP_W ( 64  ),
  .USER_W ( 16  )
) tx_skid_inst (
  .aclk          ( axis_aclk            ),
  .aresetn       ( cache_pu_rstn[0]     ),
  .s_axis_tvalid ( pr_tx_tvalid         ),
  .s_axis_tdata  ( pr_tx_tdata          ),
  .s_axis_tkeep  ( pr_tx_tkeep          ),
  .s_axis_tlast  ( pr_tx_tlast          ),
  .s_axis_tuser  ( pr_tx_tuser_size     ),
  .s_axis_tready ( pr_tx_tready         ),
  .m_axis_tvalid ( m_axis_tx_tvalid     ),
  .m_axis_tdata  ( m_axis_tx_tdata      ),
  .m_axis_tkeep  ( m_axis_tx_tkeep      ),
  .m_axis_tlast  ( m_axis_tx_tlast      ),
  .m_axis_tuser  ( m_axis_tx_tuser_size ),
  .m_axis_tready ( m_axis_tx_tready     )
);

// register slices on the PW mux inputs (the CE input already has i_ce_dw_cut)
axi_cut_intf #(
  .ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .DATA_WIDTH (cache_ss_pkg::DataWidth),
  .ID_WIDTH   (cache_ss_pkg::IdWidth),
  .USER_WIDTH (cache_ss_pkg::UserWidth)
) i_pw_cache_cut (
  .clk_i  (cache_aclk),
  .rst_ni (cache_pu_rstn[0]),
  .in     (axim_pw_cache_raw),
  .out    (axim_pw_cache)
);

axi_cut_intf #(
  .ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .DATA_WIDTH (cache_ss_pkg::DataWidth),
  .ID_WIDTH   (dpa_pkg::CacheIdWidth),
  .USER_WIDTH (cache_ss_pkg::UserWidth)
) i_pw_mem_cut (
  .clk_i  (cache_aclk),
  .rst_ni (cache_pu_rstn[0]),
  .in     (axim_pw_mem_raw),
  .out    (axim_pw_mem)
);

// -----------------------------------------------------------------------------------------------------------------------------------------
//  CACHE MUX -> CACHE -> HBM MUX
// -----------------------------------------------------------------------------------------------------------------------------------------

// cache_mux slave ports: [0] CE, [1] PW (cache kvs_dma); master ID = CacheIdWidth
AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (cache_ss_pkg::IdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) cache_mux_slv [dpa_pkg::CACHE_MUX_SLV_PORTS-1:0]();

AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::CacheIdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_cmux_to_cache [dpa_pkg::DRAM_CH_NUMBER-1:0]();

// hbm_mux slave ports: [0] cache memory port (or bypass), [1] PW mem kvs_dma; master ID = DramIdWidth
AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::CacheIdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) hbm_mux_slv [dpa_pkg::HBM_MUX_SLV_PORTS-1:0]();

AXI_BUS #(
  .AXI_ADDR_WIDTH (cache_ss_pkg::AddrWidth),
  .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
  .AXI_ID_WIDTH   (dpa_pkg::CacheIdWidth),
  .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
) axim_cache_to_hmux [dpa_pkg::DRAM_CH_NUMBER-1:0]();

// PW (and its cut) exist once per lane: DRAM_CH_NUMBER == 1 is asserted below
for (genvar i = 0; i < dpa_pkg::DRAM_CH_NUMBER; i++) begin : rx_cache

  `AXI_ASSIGN(cache_mux_slv[0], axim_ce_to_cache[i])
  `AXI_ASSIGN(cache_mux_slv[1], axim_pw_cache)

  axi_mux_intf #(
    .SLV_AXI_ID_WIDTH (cache_ss_pkg::IdWidth),
    .MST_AXI_ID_WIDTH (dpa_pkg::CacheIdWidth),
    .AXI_ADDR_WIDTH   (cache_ss_pkg::AddrWidth),
    .AXI_DATA_WIDTH   (cache_ss_pkg::DataWidth),
    .AXI_USER_WIDTH   (cache_ss_pkg::UserWidth),
    .NO_SLV_PORTS     (dpa_pkg::CACHE_MUX_SLV_PORTS),
    .MAX_W_TRANS      (1),
    .FALL_THROUGH     (0),
    .SPILL_AW (1), .SPILL_W (1), .SPILL_B (1),
    .SPILL_AR (1), .SPILL_R (1)
  ) i_cache_mux (
    .clk_i  (cache_aclk),
    .rst_ni (cache_pu_rstn[i]),
    .test_i ('0),
    .slv    (cache_mux_slv),
    .mst    (axim_cmux_to_cache[i])
  );

  if (ENABLE_CACHE) begin : gen_cache
    cache_axi_wrapper #(
    .ADDR_WIDTH(cache_ss_pkg::AddrWidth),
    .DATA_WIDTH(cache_ss_pkg::DataWidth),
    .ID_WIDTH(dpa_pkg::CacheIdWidth),
    .CACHE_BLOCK_SIZE(cache_ss_pkg::CACHE_BLOCK_SIZE),
    .CACHE_SIZE(cache_ss_pkg::CACHE_SIZE)
  ) cache_axi_wrapper_instance (
    .aclk(cache_aclk),
    .aresetn(cache_pu_rstn[i]),

    .s_axi(axim_cmux_to_cache[i]),

    .m_axi_mem(axim_cache_to_hmux[i]),

    .invalid_valid        (pw_invalid_valid),
    .invalid_address_start(pw_invalid_address_start),
    .invalid_address_end  (pw_invalid_address_end),
    .invalid_done         (pw_invalid_done)
  );
  end : gen_cache
  else begin : gen_no_cache
    // cache bypassed: cache_mux output goes straight to the hbm_mux; no cache to invalidate
    `AXI_ASSIGN(axim_cache_to_hmux[i], axim_cmux_to_cache[i])
    assign pw_invalid_done = pw_invalid_valid;
  end : gen_no_cache

  `AXI_ASSIGN(hbm_mux_slv[0], axim_cache_to_hmux[i])
  `AXI_ASSIGN(hbm_mux_slv[1], axim_pw_mem)

  axi_mux_intf #(
    .SLV_AXI_ID_WIDTH (dpa_pkg::CacheIdWidth),
    .MST_AXI_ID_WIDTH (dpa_pkg::DramIdWidth),
    .AXI_ADDR_WIDTH   (cache_ss_pkg::AddrWidth),
    .AXI_DATA_WIDTH   (cache_ss_pkg::DataWidth),
    .AXI_USER_WIDTH   (cache_ss_pkg::UserWidth),
    .NO_SLV_PORTS     (dpa_pkg::HBM_MUX_SLV_PORTS),
    .MAX_W_TRANS      (1),
    .FALL_THROUGH     (0),
    .SPILL_AW (1), .SPILL_W (1), .SPILL_B (1),
    .SPILL_AR (1), .SPILL_R (1)
  ) i_hbm_mux (
    .clk_i  (cache_aclk),
    .rst_ni (cache_pu_rstn[i]),
    .test_i ('0),
    .slv    (hbm_mux_slv),
    .mst    (axim_dpa_to_dram[i])
  );

end: rx_cache

rstgen i_rstgen_cache (
    .clk_i        ( cache_aclk                  ),
    .rst_ni       ( internal_axis_rstn          ),
    .test_mode_i  ( '0                          ),
    .rst_no       ( cache_arstn                 ),
    .init_no      (                             ) // keep open
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// DESIGN CONSTRAINT COMPLIANCE
// -----------------------------------------------------------------------------------------------------------------------------------------

// single channel memory 
// TODO: Multi channel support
initial begin
  if (dpa_pkg::DRAM_CH_NUMBER != 1) begin
    $fatal(1, "DRAM_CH_NUMBER must be equal to 1, as each dpa_lane use only one channel. Current value: %0d", dpa_pkg::DRAM_CH_NUMBER);
  end
end

// CE -> cache path has no ID width converter: the cache must take the CE's
// full ID, or the crossbar port-select bits are lost and responses misroute
initial begin
  assert (cache_ss_pkg::IdWidth == dpa_pkg::ce_IdWidthToUncore)
    else $fatal(1, "cache_ss_pkg::IdWidth (%0d) must equal dpa_pkg::ce_IdWidthToUncore (%0d)", cache_ss_pkg::IdWidth, dpa_pkg::ce_IdWidthToUncore);
end

// ID chain: CE/PW (3) -> cache_mux (+1) -> cache -> hbm_mux (+1) -> m_axim_dram
initial begin
  assert (dpa_pkg::CacheIdWidth == cache_ss_pkg::IdWidth + $clog2(2))
    else $fatal(1, "dpa_pkg::CacheIdWidth (%0d) must be cache_ss_pkg::IdWidth (%0d) + 1", dpa_pkg::CacheIdWidth, cache_ss_pkg::IdWidth);
  assert (dpa_pkg::DramIdWidth == dpa_pkg::CacheIdWidth + $clog2(2))
    else $fatal(1, "dpa_pkg::DramIdWidth (%0d) must be dpa_pkg::CacheIdWidth (%0d) + 1", dpa_pkg::DramIdWidth, dpa_pkg::CacheIdWidth);
end

// m_axi_dram ID ports are 5 bits (dev_mem_3to1_axi_crossbar ID_WIDTH); multi-core
// lanes need an axi_id_remap in front of the shell
initial begin
  assert (dpa_pkg::DramIdWidth <= 5)
    else $fatal(1, "dpa_pkg::DramIdWidth (%0d) exceeds the m_axi_dram ID width (5): multi-core lanes need an axi_id_remap", dpa_pkg::DramIdWidth);
end

// the kvs_dma / cache address width is the CE address width (32 bit)
initial begin
  assert (cache_ss_pkg::AddrWidth == kvs_pkg::MEM_ADDR_WIDTH)
    else $fatal(1, "cache_ss_pkg::AddrWidth (%0d) must equal kvs_pkg::MEM_ADDR_WIDTH (%0d)", cache_ss_pkg::AddrWidth, kvs_pkg::MEM_ADDR_WIDTH);
end

// packet_writer, packet_reader and kvs_dma are 512 bit
initial begin
  assert (AXIS_DATA_WIDTH == 512 && AXIS_KEEP_WIDTH == 64)
    else $fatal(1, "dpa_lane: AXIS_DATA_WIDTH=%0d / AXIS_KEEP_WIDTH=%0d, must be 512 / 64", AXIS_DATA_WIDTH, AXIS_KEEP_WIDTH);
end

// LANE_ID picks the lane's 2 GB HBM block: only the first stack (4 blocks) is used for now
initial begin
  assert (LANE_ID < dpa_pkg::MAX_HBM_LANES)
    else $fatal(1, "dpa_lane: LANE_ID=%0d, must be < %0d (one 2 GB HBM block per lane, first stack only)", LANE_ID, dpa_pkg::MAX_HBM_LANES);
end

endmodule: dpa_lane

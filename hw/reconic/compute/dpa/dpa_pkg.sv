`include "axi_typedef.svh"

package dpa_pkg; import axi_pkg::*;


// DPA PARAMETERS
localparam  N_LANES = 1;
localparam  ENABLE_CACHE = 1;
// target_cache mode of the RX router metadata: 01 = header to cache, full packet to memory
localparam logic [1:0] DEFAULT_TARGET_CACHE = 2'b01;
// Host AXI-Lite: each lane owns a DESC_MEM_ADDR_WIDTH window of the CL register space
// (lane i at BAR2 0x410000 + i * 2**DESC_MEM_ADDR_WIDTH). The crossbar decodes a 64 KB window
// at 0x10000 (reconic_axil_crossbar.tcl M02): at most 16 lanes.
localparam int unsigned DESC_MEM_ADDR_WIDTH = 12; // 4 KB descriptor memory per lane
localparam int unsigned MAX_LANES           = 16;
// Device memory: each lane gets a 2 GB HBM block picked by LANE_ID (dpa_lane i_dram_remap).
// 16 GB HBM = 8 blocks, but only one stack (4 blocks) is used for now: at most 4 lanes.
localparam int unsigned MAX_HBM_LANES       = 4;



// DPA_LANE COMPUTE ENGINE PARAMETERS
localparam BOOT_ADDR            = 32'h0000_0000;
localparam CORE_NUMBER          = 1;
localparam CLUSTER_NUMBER       = 1;
localparam TOTAL_CORE_NUMBER    = CORE_NUMBER * CLUSTER_NUMBER;
localparam PERIF_NUMBER         = 0; // uart, timer, plic
localparam DRAM_CH_NUMBER       = CLUSTER_NUMBER; // snitch clusters
localparam ce_AddrWidth         = 32;
localparam ce_DataWidth         = 64;
localparam ce_IdWidthCore       = 1;
// ID width of the CE uncore port, per core (the CE define is a compile flag of every flow, see dpa/tb/run_lane_tb_xcm.sh):
//   VexRiscv (CE_VEX): 1 + clog2(CORE_NUMBER) = clog2(2 * CORE_NUMBER) = 1 for one core: only the port-select bits (I$/D$ and the core)
//                      leave the CE, the constant 0 id of the VexRiscv buses is dropped inside compute_engine_vex
//   VexiiRiscv (CE_VEX2): clog2(3 * CORE_NUMBER) = 2 for one core: port-select bits only (I$/D$/io and the core), the constant 0 id
//                      of the VexiiRiscv buses is dropped inside compute_engine_vex2
//   riscv-mini (CE_MINI): 1 + clog2(2 * CORE_NUMBER) = 2 (the tile's 5-bit ids are remapped to 1 + 1 bits; structural minimum would be 1 + clog2(CORE_NUMBER))
//   snitch (default):  1 + clog2(3 * CORE_NUMBER) = 3 (each core exposes 3 channels)
`ifdef CE_VEX
localparam ce_IdWidthToUncore   = ce_IdWidthCore + $clog2(1 * CORE_NUMBER);
`elsif CE_VEX2
localparam ce_IdWidthToUncore   = $clog2(3 * CORE_NUMBER);
`elsif CE_MINI
localparam ce_IdWidthToUncore   = ce_IdWidthCore + $clog2(2 * CORE_NUMBER);
`else
localparam ce_IdWidthToUncore   = ce_IdWidthCore + $clog2(3 * CORE_NUMBER);
`endif
localparam ce_IdWidthToPerifs   = ce_IdWidthToUncore + $clog2(CLUSTER_NUMBER); 
localparam ce_IdWidth_unif_dram = ce_IdWidthToUncore + $clog2(CLUSTER_NUMBER); 
localparam ce_UserWidth         = 1;

// AXI ID widths along the lane (each mux adds $clog2(slave ports) select bits):
// CE (ce_IdWidthToUncore) -> cache_mux (CE + PW/PR kvs_dma) -> cache -> hbm_mux (cache + mem kvs_dma) -> m_axim_dram.
localparam int unsigned CACHE_MUX_SLV_PORTS = 2;
localparam int unsigned HBM_MUX_SLV_PORTS   = 2;
localparam int unsigned CacheIdWidth        = ce_IdWidthToUncore + $clog2(CACHE_MUX_SLV_PORTS);
localparam int unsigned DramIdWidth         = CacheIdWidth + $clog2(HBM_MUX_SLV_PORTS);

// Descriptor memory masters: CE(s), host, packet writer, packet reader.
localparam int unsigned DESC_MUX_SLV_PORTS  = DRAM_CH_NUMBER + 3;
localparam int unsigned DESC_PORT_HOST      = DRAM_CH_NUMBER;
localparam int unsigned DESC_PORT_PW        = DRAM_CH_NUMBER + 1;
localparam int unsigned DESC_PORT_PR        = DRAM_CH_NUMBER + 2;
// Descriptor BRAM AXI ID width: the desc_mux (DESC_MUX_SLV_PORTS slave ports) prepends
// $clog2(DESC_MUX_SLV_PORTS) port-select bits to ce_IdWidthToUncore.
// desc_mem (rtl_bram) takes this ID width.
localparam int unsigned desc_bram_id_width  = ce_IdWidthToUncore + $clog2(DESC_MUX_SLV_PORTS);

// Descriptor memory map (byte offsets in the lane window; mirrored in dpa_desc_map.h)
localparam int unsigned DESC_MBOX_OFFSET    = 'h000;
localparam int unsigned DESC_MBOX_BYTES     = 'h80;   // 16 harts x 8 B: cleared by desc_mem after every lane reset
localparam int unsigned DESC_RX_RING_BASE   = 'h400;   // 0x080..0x3FF = job area (896 B)
localparam int unsigned DESC_RX_RING_ENTRIES = 256;    // 2 KB, = desc_pkg::NUM_RX_DESC
localparam int unsigned DESC_TX_RING_BASE   = 'hC00;
localparam int unsigned DESC_TX_RING_ENTRIES = 128;    // 1 KB, = desc_pkg::NUM_TX_DESC

// CE -> cache data width upsizer (dpa_lane dw_cache, axi_dw_converter AXI_MAX_READS): one concurrent load per core, 4 minimum
localparam int unsigned CE_DW_MAX_READS     = (CORE_NUMBER > 4) ? CORE_NUMBER : 4;

// Packet reader MM2S commands in flight (= packet_reader.MAX_INFLIGHT = dma_packet_writer.PR_MAX_INFLIGHT)
localparam int unsigned PR_MAX_INFLIGHT     = 32;


typedef logic [ce_AddrWidth-1:0]          ce2mem_addr_t;
typedef logic [ce_DataWidth-1:0]          ce2mem_data_t;
typedef logic [ce_DataWidth/8-1:0]        ce2mem_strb_t;
typedef logic [ce_IdWidthToUncore-1:0]    ce2mem_narrow_id_t;
typedef logic [ce_UserWidth-1:0]          ce2mem_user_t;

`AXI_TYPEDEF_ALL(axim64_core2mem, ce2mem_addr_t,  ce2mem_narrow_id_t,  ce2mem_data_t,  ce2mem_strb_t,  ce2mem_user_t)

// AXI STREAMING TO AXI MM 512 bit INTERFACE PARAMETERS

localparam int unsigned AddrWidth = 64;
localparam int unsigned DataWidth = 512;
localparam int unsigned IdWidth = 1;
localparam int unsigned UserWidth = 48;

typedef logic [AddrWidth-1:0]       addr_t;
typedef logic [DataWidth-1:0]       data_t;
typedef logic [DataWidth/8-1:0]     strb_t;
typedef logic [IdWidth-1:0]         narrow_id_t;
typedef logic [UserWidth-1:0]       user_t;

`AXI_TYPEDEF_ALL(axim512_dpa, addr_t, narrow_id_t, data_t, strb_t, user_t)

 localparam logic [31:0] NODE_IP         = 32'hC0643300;
 localparam logic [47:0] NODE_MAC        = 48'h020A35070000;
endpackage

typedef enum logic [2:0] { ASYNC_CDC, SAME_CLOCK, SAME_CLOCK_BUFFER, SYNC_CDC } cd_mode;
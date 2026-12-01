`include "axi_typedef.svh"

package dpa_pkg; import axi_pkg::*;


// DPA PARAMETERS
localparam  N_LANES = 1;
localparam  ENABLE_CACHE = 0;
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
localparam ce_IdWidthToUncore   = ce_IdWidthCore + $clog2(3 * CORE_NUMBER);  // 1 + clog2(3*CORE_NUMBER) = 3 (each core exposes 3 channels)
localparam ce_IdWidthToPerifs   = ce_IdWidthToUncore + $clog2(CLUSTER_NUMBER); 
localparam ce_IdWidth_unif_dram = ce_IdWidthToUncore + $clog2(CLUSTER_NUMBER); 
localparam ce_UserWidth         = 1;

// Descriptor BRAM AXI ID width: the host + CEs mux in front of it
// (compute_logic_wrapper.sv desc_mux, DRAM_CH_NUMBER + 1 slave ports) prepends
// $clog2(DRAM_CH_NUMBER + 1) port-select bits to ce_IdWidthToUncore.
// desc_mem (rtl_bram in compute_logic_wrapper.sv) takes this ID width.
localparam int unsigned desc_bram_id_width = ce_IdWidthToUncore + $clog2(DRAM_CH_NUMBER + 1);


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

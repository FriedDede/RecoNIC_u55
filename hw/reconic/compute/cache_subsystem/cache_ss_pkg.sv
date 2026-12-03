
`include "axi_typedef.svh"


package cache_ss_pkg; 

    // cache size:
    localparam int unsigned CACHE_BLOCK_SIZE = 64;  // cache line; parametric (passed to the cache and dma_packet_writer)

    localparam int unsigned CACHE_SIZE       = 32 * 1024;
    // AXI to mem

    localparam int unsigned AddrWidth = 32;
    localparam int unsigned DataWidth = 512;
    localparam int unsigned IdWidth   = 3; // = dpa_pkg::ce_IdWidthToUncore (asserted in dpa_lane)
    localparam int unsigned UserWidth = 1;

    typedef logic [AddrWidth-1:0]   addr_t;
    typedef logic [DataWidth-1:0]   data_t;
    typedef logic [DataWidth/8-1:0] strb_t;
    typedef logic [IdWidth-1:0]     id_t;
    typedef logic [UserWidth-1:0]   user_t;

    `AXI_TYPEDEF_ALL(axi_cache, addr_t, id_t, data_t, strb_t, user_t)

endpackage
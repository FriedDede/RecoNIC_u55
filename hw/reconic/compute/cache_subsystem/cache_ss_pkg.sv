
`include "axi_typedef.svh"


package cache_ss_pkg; 

    // cache size:
    localparam int unsigned CACHE_BLOCK_SIZE = 128;  // cache line; parametric (passed to the cache and dma_packet_writer)

    localparam int unsigned CACHE_SIZE       = 64 * 1024;

    // associativity (doc/uarch_cache_ways.md): 1, 2, 4 or 8 ways of CACHE_SIZE / CACHE_WAYS each; 1 = direct mapped
`ifndef CACHE_WAYS_DEFAULT
`define CACHE_WAYS_DEFAULT 4
`endif
    localparam int unsigned CACHE_WAYS       = `CACHE_WAYS_DEFAULT;   // override at compile time: +define+CACHE_WAYS_DEFAULT=1

    localparam int unsigned CACHE_N_MSHR     = 16;  // misses in flight (fill credits, FRQ, write-back credits)
    localparam int unsigned CACHE_N_ROB      = 16;  // requests between lookup and execution
    // set index hash (doc/uarch_cache_v2.md §17): set = idx ^ fold(tag); 0 = plain addr[OB +: IB] indexing
`ifndef CACHE_INDEX_HASH_DEFAULT
`define CACHE_INDEX_HASH_DEFAULT 1
`endif
    localparam bit          CACHE_INDEX_HASH = 1'(`CACHE_INDEX_HASH_DEFAULT);   // override at compile time: +define+CACHE_INDEX_HASH_DEFAULT=0
    localparam int unsigned CACHE_MAX_IB     = 16;  // widest index supported by the functions below

    // fold(tag): XOR of the tag split into IB-bit chunks starting at tag bit 0 (last chunk zero padded).
    // tag is right aligned and zero extended; IB is a constant at every call site.
    function automatic logic [CACHE_MAX_IB-1:0] cache_fold_tag(input logic [31:0] tag, input int unsigned ib);
        logic [CACHE_MAX_IB-1:0] f;
        f = '0;
        for (int i = 0; i < 32; i++) begin
            f[i % ib] = f[i % ib] ^ tag[i];
        end
        return f;
    endfunction

    // hashed set of a line: idx ^ fold(tag) (CACHE_INDEX_HASH = 0: idx). Result bits above ib are 0.
    function automatic logic [CACHE_MAX_IB-1:0] cache_set_hash(input logic [31:0] tag, input logic [CACHE_MAX_IB-1:0] idx,
                                                               input int unsigned ib);
        logic [CACHE_MAX_IB-1:0] r;
        r = idx;
        if (CACHE_INDEX_HASH) r = idx ^ cache_fold_tag(tag, ib);
        return r;
    endfunction

    // the hash is an involution in idx for a fixed tag: the line's index bits are recovered from the set by the same function
    function automatic logic [CACHE_MAX_IB-1:0] cache_idx_unhash(input logic [31:0] tag, input logic [CACHE_MAX_IB-1:0] set_i,
                                                                 input int unsigned ib);
        return cache_set_hash(tag, set_i, ib);
    endfunction

    // AXI to mem

    localparam int unsigned AddrWidth = 32;
    localparam int unsigned DataWidth = 512;
    // = dpa_pkg::ce_IdWidthToUncore (asserted in dpa_lane / compute_logic_wrapper): same CE define ladder, one core
`ifdef CE_VEX
    localparam int unsigned IdWidth   = 1;
`elsif CE_MINI
    localparam int unsigned IdWidth   = 2;
`else
    localparam int unsigned IdWidth   = 3;
`endif
    localparam int unsigned UserWidth = 1;

    typedef logic [AddrWidth-1:0]   addr_t;
    typedef logic [DataWidth-1:0]   data_t;
    typedef logic [DataWidth/8-1:0] strb_t;
    typedef logic [IdWidth-1:0]     id_t;
    typedef logic [UserWidth-1:0]   user_t;

    `AXI_TYPEDEF_ALL(axi_cache, addr_t, id_t, data_t, strb_t, user_t)

endpackage
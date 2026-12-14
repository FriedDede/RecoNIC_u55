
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

`ifndef CACHE_N_MSHR_DEFAULT
`define CACHE_N_MSHR_DEFAULT 16
`endif
    localparam int unsigned CACHE_N_MSHR     = `CACHE_N_MSHR_DEFAULT;  // misses in flight (fill credits, FRQ, write-back credits); override: +define+CACHE_N_MSHR_DEFAULT=N
    localparam int unsigned CACHE_N_ROB      = 16;  // requests between lookup and execution
    // out-of-order scheduler (doc/uarch_cache_v3.md §0, §1): 1 = OOO (cache_sched_ooo), 0 = v2 in-order executor (cache_exec)
`ifndef CACHE_OOO_EN_DEFAULT
`define CACHE_OOO_EN_DEFAULT 1
`endif
    localparam bit          CACHE_OOO_EN       = 1'(`CACHE_OOO_EN_DEFAULT);     // override: +define+CACHE_OOO_EN_DEFAULT=0
`ifndef CACHE_N_MQ_DEFAULT
`define CACHE_N_MQ_DEFAULT 64
`endif
    localparam int unsigned CACHE_N_MQ         = `CACHE_N_MQ_DEFAULT;   // miss queue entries (power of two, <= 64); override: +define+CACHE_N_MQ_DEFAULT=N
`ifndef CACHE_N_HQ_DEFAULT
`define CACHE_N_HQ_DEFAULT 8
`endif
    localparam int unsigned CACHE_N_HQ         = `CACHE_N_HQ_DEFAULT;   // read-hit and write-hit queue entries (power of two)
`ifndef CACHE_N_WR_DEFAULT
`define CACHE_N_WR_DEFAULT 16
`endif
    localparam int unsigned CACHE_N_WR         = `CACHE_N_WR_DEFAULT;   // write admission credits = W-buffer line slots (power of two, < N_MQ)
`ifndef CACHE_BUF_BRAM_TH_DEFAULT
`define CACHE_BUF_BRAM_TH_DEFAULT 64
`endif
    localparam int unsigned CACHE_BUF_BRAM_TH  = `CACHE_BUF_BRAM_TH_DEFAULT;   // FB / WBD buffers deeper than this (beats) use BRAM (cache_bfifo)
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
`elsif CE_VEX2
    localparam int unsigned IdWidth   = 2;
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
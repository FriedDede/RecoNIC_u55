`timescale 1ns / 1ps

`include "axi_assign.svh"
`include "axi_typedef.svh"

// AXI_BUS wrapper around cache_subsystem: exposes the user-facing slave
// port and the backing-memory master port as AXI_BUS interfaces (instead
// of cache_subsystem's flattened Vivado-style ports). A cache_line_splitter
// in front cuts every client burst into children that stay inside one cache
// line; the backing-memory master is registered through an axi_cut before
// reaching m_axi_mem. The cache data array lives inside cache_subsystem.
module cache_axi_wrapper
    import axi_pkg::*;
#(
    parameter ADDR_WIDTH    = 32,
    parameter DATA_WIDTH    = 64,
    parameter ID_WIDTH      = 4,
    parameter MAX_BURST_LEN        = 16,

    parameter CACHE_SIZE           = cache_ss_pkg::CACHE_SIZE,
    parameter CACHE_BLOCK_SIZE     = cache_ss_pkg::CACHE_BLOCK_SIZE,
    parameter CACHE_WAYS           = cache_ss_pkg::CACHE_WAYS
    
)(
    input  logic aclk,
    input  logic aresetn,

    // ---------------------------------------------------------
    // SLAVE - user logic
    // ---------------------------------------------------------
    AXI_BUS.Slave  s_axi,

    // ---------------------------------------------------------
    // MASTER - backing memory
    // ---------------------------------------------------------
    AXI_BUS.Master m_axi_mem,

    input   logic                    invalid_valid,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_start,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_end,
    output  logic                    invalid_done
);

    localparam OFFSET_BITS = $clog2(CACHE_BLOCK_SIZE);
    localparam INDEX_BITS  = $clog2(CACHE_SIZE) - OFFSET_BITS - $clog2(CACHE_WAYS);   // sets = CACHE_SIZE / (line * ways)
    
    
    // ---------------------------------------------------------
    // cache_subsystem's backing-memory master, before the axi_cut to m_axi_mem
    // (1-bit user tied to 0, so it maps onto the split_* channel types)
    AXI_BUS #(
        .AXI_ADDR_WIDTH(ADDR_WIDTH),
        .AXI_DATA_WIDTH(DATA_WIDTH),
        .AXI_ID_WIDTH(ID_WIDTH),
        .AXI_USER_WIDTH(1)
    ) m_mem ();

    // AX attributes cache_subsystem does not drive
    assign m_mem.aw_lock   = 1'b0;
    assign m_mem.aw_cache  = '0;
    assign m_mem.aw_prot   = '0;
    assign m_mem.aw_qos    = '0;
    assign m_mem.aw_region = '0;
    assign m_mem.aw_atop   = '0;
    assign m_mem.ar_lock   = 1'b0;
    assign m_mem.ar_cache  = '0;
    assign m_mem.ar_prot   = '0;
    assign m_mem.ar_qos    = '0;
    assign m_mem.ar_region = '0;
    assign m_mem.aw_user   = '0;
    assign m_mem.w_user    = '0;
    assign m_mem.ar_user   = '0;

    // ---------------------------------------------------------
    // No burst reaching the cache may cross a cache line: cache_filter
    // looks up one tag per request. cache_line_splitter cuts full-size INCR
    // bursts at line boundaries and turns every other burst (narrow, FIXED,
    // WRAP) into single-beat requests; a request never leaves its line.
    // ---------------------------------------------------------
    typedef logic [ADDR_WIDTH-1:0]   split_addr_t;
    typedef logic [DATA_WIDTH-1:0]   split_data_t;
    typedef logic [DATA_WIDTH/8-1:0] split_strb_t;
    typedef logic [ID_WIDTH-1:0]     split_id_t;
    typedef logic                    split_user_t;
    `AXI_TYPEDEF_ALL(split, split_addr_t, split_id_t, split_data_t, split_strb_t, split_user_t)

    split_req_t  s_axi_req, split_req;
    split_resp_t s_axi_resp, split_resp;

    `AXI_ASSIGN_TO_REQ(s_axi_req, s_axi)
    `AXI_ASSIGN_FROM_RESP(s_axi, s_axi_resp)

    cache_line_splitter #(
        .ADDR_WIDTH  (ADDR_WIDTH),
        .DATA_WIDTH  (DATA_WIDTH),
        .ID_WIDTH    (ID_WIDTH),
        .LINE_BYTES  (CACHE_BLOCK_SIZE),
        .MAX_PARENTS (64),
        .OOO_EN      (cache_ss_pkg::CACHE_OOO_EN),
        .axi_req_t   (split_req_t),
        .axi_resp_t  (split_resp_t)
    ) i_line_splitter (
        .clk_i      (aclk),
        .rst_ni     (aresetn),
        .slv_req_i  (s_axi_req),
        .slv_resp_o (s_axi_resp),
        .mst_req_o  (split_req),
        .mst_resp_i (split_resp)
    );

    AXI_BUS #(
        .AXI_ADDR_WIDTH(ADDR_WIDTH),
        .AXI_DATA_WIDTH(DATA_WIDTH),
        .AXI_ID_WIDTH(ID_WIDTH),
        .AXI_USER_WIDTH(1)
    ) s_split ();

    `AXI_ASSIGN_FROM_REQ(s_split, split_req)
    `AXI_ASSIGN_TO_RESP(split_resp, s_split)

    initial begin
        assert (CACHE_BLOCK_SIZE >= DATA_WIDTH/8)
            else $fatal(1, "CACHE_BLOCK_SIZE (%0d) must be >= one data beat (%0d bytes)", CACHE_BLOCK_SIZE, DATA_WIDTH/8);
    end

    cache_subsystem #(
        .ADDR_WIDTH    (ADDR_WIDTH),
        .DATA_WIDTH    (DATA_WIDTH),
        .ID_WIDTH      (ID_WIDTH),
        .CACHE_SIZE    (CACHE_SIZE),
        .OFFSET_BITS   (OFFSET_BITS),
        .INDEX_BITS    (INDEX_BITS),
        .WAYS          (CACHE_WAYS),
        .MAX_BURST_LEN (MAX_BURST_LEN),
        .PAGE_SIZE     (CACHE_BLOCK_SIZE)
    ) cache_subsystem_instance (
        .aclk(aclk),
        .aresetn(aresetn),

        // user logic slave
        .s_axi_arid    (s_split.ar_id),
        .s_axi_araddr  (s_split.ar_addr),
        .s_axi_arlen   (s_split.ar_len),
        .s_axi_arsize  (s_split.ar_size),
        .s_axi_arburst (s_split.ar_burst),
        .s_axi_arvalid (s_split.ar_valid),
        .s_axi_arready (s_split.ar_ready),

        .s_axi_rid     (s_split.r_id),
        .s_axi_rdata   (s_split.r_data),
        .s_axi_rresp   (s_split.r_resp),
        .s_axi_rlast   (s_split.r_last),
        .s_axi_rvalid  (s_split.r_valid),
        .s_axi_rready  (s_split.r_ready),

        .s_axi_awid    (s_split.aw_id),
        .s_axi_awaddr  (s_split.aw_addr),
        .s_axi_awlen   (s_split.aw_len),
        .s_axi_awsize  (s_split.aw_size),
        .s_axi_awburst (s_split.aw_burst),
        .s_axi_awvalid (s_split.aw_valid),
        .s_axi_awready (s_split.aw_ready),

        .s_axi_wdata   (s_split.w_data),
        .s_axi_wstrb   (s_split.w_strb),
        .s_axi_wlast   (s_split.w_last),
        .s_axi_wvalid  (s_split.w_valid),
        .s_axi_wready  (s_split.w_ready),

        .s_axi_aruser  (s_split.ar_user),
        .s_axi_awuser  (s_split.aw_user),
        .s_axi_ruser   (s_split.r_user),
        .s_axi_buser   (s_split.b_user),

        .s_axi_bid     (s_split.b_id),
        .s_axi_bresp   (s_split.b_resp),
        .s_axi_bvalid  (s_split.b_valid),
        .s_axi_bready  (s_split.b_ready),

        // backing memory master -> m_mem, spill-registered onto m_axi_mem
        .m_axi_mem_arid    (m_mem.ar_id),
        .m_axi_mem_araddr  (m_mem.ar_addr),
        .m_axi_mem_arlen   (m_mem.ar_len),
        .m_axi_mem_arsize  (m_mem.ar_size),
        .m_axi_mem_arburst (m_mem.ar_burst),
        .m_axi_mem_arvalid (m_mem.ar_valid),
        .m_axi_mem_arready (m_mem.ar_ready),

        .m_axi_mem_rid     (m_mem.r_id),
        .m_axi_mem_rdata   (m_mem.r_data),
        .m_axi_mem_rresp   (m_mem.r_resp),
        .m_axi_mem_rvalid  (m_mem.r_valid),
        .m_axi_mem_rready  (m_mem.r_ready),
        .m_axi_mem_rlast   (m_mem.r_last),

        .m_axi_mem_awid    (m_mem.aw_id),
        .m_axi_mem_awaddr  (m_mem.aw_addr),
        .m_axi_mem_awlen   (m_mem.aw_len),
        .m_axi_mem_awsize  (m_mem.aw_size),
        .m_axi_mem_awburst (m_mem.aw_burst),
        .m_axi_mem_awvalid (m_mem.aw_valid),
        .m_axi_mem_awready (m_mem.aw_ready),

        .m_axi_mem_wdata   (m_mem.w_data),
        .m_axi_mem_wstrb   (m_mem.w_strb),
        .m_axi_mem_wlast   (m_mem.w_last),
        .m_axi_mem_wvalid  (m_mem.w_valid),
        .m_axi_mem_wready  (m_mem.w_ready),

        .m_axi_mem_bid     (m_mem.b_id),
        .m_axi_mem_bresp   (m_mem.b_resp),
        .m_axi_mem_bvalid  (m_mem.b_valid),
        .m_axi_mem_bready  (m_mem.b_ready),

        .invalid_valid,
        .invalid_address_start,
        .invalid_address_end,
        .invalid_done
    );

    // ---------------------------------------------------------
    // Spill register on every channel of the backing-memory master: breaks
    // the combinational paths between cache_subsystem and the memory side
    // ---------------------------------------------------------
    // Struct-based axi_cut: axi_cut_intf requires identical in/out widths,
    // while m_axi_mem has a narrower ID and no user bits. The narrowing
    // happens in the assigns below, as the direct port connection did (the
    // backing-memory IDs are constants that fit m_axi_mem).
    split_req_t  mem_cut_in_req,  mem_cut_out_req;
    split_resp_t mem_cut_in_resp, mem_cut_out_resp;

    `AXI_ASSIGN_TO_REQ(mem_cut_in_req, m_mem)
    `AXI_ASSIGN_FROM_RESP(m_mem, mem_cut_in_resp)

    axi_cut #(
        .Bypass     (1'b0),
        .aw_chan_t  (split_aw_chan_t),
        .w_chan_t   (split_w_chan_t),
        .b_chan_t   (split_b_chan_t),
        .ar_chan_t  (split_ar_chan_t),
        .r_chan_t   (split_r_chan_t),
        .axi_req_t  (split_req_t),
        .axi_resp_t (split_resp_t)
    ) i_mem_cut (
        .clk_i      (aclk),
        .rst_ni     (aresetn),
        .slv_req_i  (mem_cut_in_req),
        .slv_resp_o (mem_cut_in_resp),
        .mst_req_o  (mem_cut_out_req),
        .mst_resp_i (mem_cut_out_resp)
    );

    `AXI_ASSIGN_FROM_REQ(m_axi_mem, mem_cut_out_req)
    `AXI_ASSIGN_TO_RESP(mem_cut_out_resp, m_axi_mem)

endmodule

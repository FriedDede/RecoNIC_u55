`timescale 1ns / 1ps

module cache_filter #(
    parameter ADDR_WIDTH = 40,
    parameter DATA_WIDTH = 512, // Standard AXI width
    parameter ID_WIDTH   = 4,
    parameter OFFSET_BITS = 21,   // 2 MB cache line
    parameter INDEX_BITS  = 13   // 16GB HBM
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // ---------------------------------------------------------
    // Read request input
    // ---------------------------------------------------------

    input  logic [ID_WIDTH-1:0]     s_axi_arid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_araddr,
    input  logic [7:0]              s_axi_arlen,
    input  logic [2:0]              s_axi_arsize,
    input  logic [1:0]              s_axi_arburst,
    input  logic                    s_axi_arvalid,
    output logic                    s_axi_arready,

    output logic [ID_WIDTH-1:0]     s_axi_rid,
    output logic [DATA_WIDTH-1:0]   s_axi_rdata,
    output logic [1:0]              s_axi_rresp,
    output logic                    s_axi_rlast,
    output logic                    s_axi_rvalid,
    input  logic                    s_axi_rready,

    // ---------------------------------------------------------
    // Write request input
    // ---------------------------------------------------------
    input  logic [ID_WIDTH-1:0]     s_axi_awid,
    input  logic [ADDR_WIDTH-1:0]   s_axi_awaddr,
    input  logic [7:0]              s_axi_awlen,
    input  logic [2:0]              s_axi_awsize,
    input  logic [1:0]              s_axi_awburst,
    input  logic                    s_axi_awvalid,
    output logic                    s_axi_awready,

    input  logic [DATA_WIDTH-1:0]   s_axi_wdata,
    input  logic [DATA_WIDTH/8-1:0] s_axi_wstrb,
    input  logic                    s_axi_wlast,
    input  logic                    s_axi_wvalid,
    output logic                    s_axi_wready,

    output logic [ID_WIDTH-1:0]     s_axi_bid,
    output logic [1:0]              s_axi_bresp,
    output logic                    s_axi_bvalid,
    input  logic                    s_axi_bready,

    // ---------------------------------------------------------
    // Read forward to cache
    // ---------------------------------------------------------
    output logic [ID_WIDTH-1:0]                     m_cache_arid,
    output logic [(INDEX_BITS + OFFSET_BITS)-1:0]   m_cache_araddr,
    output logic [7:0]                              m_cache_arlen,
    output logic [2:0]                              m_cache_arsize,
    output logic [1:0]                              m_cache_arburst,
    output logic                                    m_cache_arvalid,
    input  logic                                    m_cache_arready,


    input   logic [ID_WIDTH-1:0]                    m_cache_rid,
    input   logic [DATA_WIDTH-1:0]                  m_cache_rdata,
    input   logic [1:0]                             m_cache_rresp,
    input   logic                                   m_cache_rlast,
    input   logic                                   m_cache_rvalid,
    output  logic                                   m_cache_rready,

    // ---------------------------------------------------------
    // Write forward to cache
    // ---------------------------------------------------------
    output logic [ID_WIDTH-1:0]     m_cache_awid,
    output logic [(INDEX_BITS + OFFSET_BITS)-1:0]   m_cache_awaddr,
    output logic [7:0]              m_cache_awlen,
    output logic [2:0]              m_cache_awsize,
    output logic [1:0]              m_cache_awburst,
    output logic                    m_cache_awvalid,
    input  logic                    m_cache_awready,

    output logic [DATA_WIDTH-1:0]   m_cache_wdata,
    output logic [DATA_WIDTH/8-1:0] m_cache_wstrb,
    output logic                    m_cache_wlast,
    output logic                    m_cache_wvalid,
    input  logic                    m_cache_wready,

    input  logic [ID_WIDTH-1:0]     m_cache_bid,
    input  logic [1:0]              m_cache_bresp,
    input  logic                    m_cache_bvalid,
    output logic                    m_cache_bready,


    // ---------------------------------------------------------
    // DMA like interface to page fetcher
    // ---------------------------------------------------------

    output  logic                    o_start_page_fetch,     
    output  logic [ADDR_WIDTH-1:0]   o_page_addr_fetch, 
    output  logic [ADDR_WIDTH-1:0]   o_cache_page_addr_fetch, 
    input   logic                    i_done_fetch,      
    input   logic                    i_idle_fetch,      


    // ---------------------------------------------------------
    // DMA like interface to page evicter
    // ---------------------------------------------------------
    output  logic                    o_start_page_evict,
    output  logic [ADDR_WIDTH-1:0]   o_page_addr_evict,
    output  logic [ADDR_WIDTH-1:0]   o_cache_page_addr_evict,
    input   logic                    i_done_evict,
    input   logic                    i_idle_evict,

    // ---------------------------------------------------------
    // Externally triggered cache invalidation
    // ---------------------------------------------------------
    input   logic                    invalid_valid,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_start,
    input   logic [ADDR_WIDTH-1:0]   invalid_address_end,
    output  logic                    invalid_done

);

    // ---------------------------------------------------------
    // Cache Parameters & Tag RAM
    // ---------------------------------------------------------
    
    localparam TAG_BITS    = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS; // 6 bits -> 40bit address
    localparam NUM_SETS    = 1 << INDEX_BITS; // 8192 sets

    // a page number is the address with the OFFSET_BITS byte-in-page bits
    // dropped, i.e. the {tag, index} pair straight out of a cache_tag_t
    localparam PAGE_BITS = TAG_BITS + INDEX_BITS;

    typedef struct packed {
        logic                valid;
        logic                dirty;
        logic [TAG_BITS-1:0] tag;
    } cache_tag_t;

    // Block RAM inference for Tags
    (* ram_style="block" *) cache_tag_t tag_ram [NUM_SETS-1:0];

    
    logic [OFFSET_BITS-1:0] read_req_offset , write_req_offset;
    logic [INDEX_BITS-1:0]  read_req_index , write_req_index;
    logic [TAG_BITS-1:0]    read_req_tag , write_req_tag;

    // TAG_WAIT: the tag RAM read has 2 cycles of latency (BRAM + output
    // register): the accept cycle issues the read, TAG_WAIT absorbs the extra
    // cycle. IDLE stays 0 (tb_dpa_lane compares r_state/w_state with 0).
    typedef enum logic [3:0] {
        IDLE           = 4'd0,
        CHECK_TAG      = 4'd1,

        EVICT_OLD_PAGE = 4'd2,
        WAIT_EVICT     = 4'd3,

        FETCH_PAGE     = 4'd4,
        WAIT_MEM       = 4'd5,

        ACCESS_CACHE   = 4'd6,
        WAIT_CACHE     = 4'd7,

        TAG_WAIT       = 4'd8
    } state_t;

    // READY stays 1 (tb_dpa_lane monitors tag_ram_state == 2'd1).
    // FLUSH_DRAIN: empties the flush read-modify-write pipeline before
    // invalid_done, so the last tag write has landed in the RAM.
    typedef enum logic [1:0] {
        RESET       = 2'd0,
        READY       = 2'd1,
        FLUSHING    = 2'd2,
        FLUSH_DRAIN = 2'd3
    } tag_ram_state_t;

    // tag ram reset fsm
    tag_ram_state_t tag_ram_state;
    logic [INDEX_BITS-1:0] tag_ram_reset_i;

    // tag ram flush (external invalidation) walk - steps through page
    // numbers (not tag ram entries), so only the pages actually covered by
    // [invalid_address_start, invalid_address_end] are ever visited
    logic [PAGE_BITS-1:0] flush_page, flush_page_end;
    logic                 invalid_done_reg;

    state_t r_state, r_next_state;
    state_t w_state, w_next_state;

    // AR/AW arbitration: both FSMs would otherwise accept a request in the
    // same cycle and run CHECK_TAG on the same tag RAM set concurrently (a
    // write hit racing a read miss that evicts/refills the same line).
    // Exactly one of them is granted; on a tie the one not served last wins.
    logic ar_grant, aw_grant;   // request granted this cycle (when its FSM accepts)
    logic prefer_w_q;           // 1: the read was served last, the write wins a tie

    // update tags
    logic r_update_tag, w_update_tag;
    logic r_invalid_tag, w_invalid_tag;
    logic w_tag_as_dirty;

    // Registers to latch request
    logic [ADDR_WIDTH-1:0] r_latched_addr, w_latched_addr;
    logic                  r_latched_addr_valid, w_latched_addr_valid;
    // burst attributes latched with the address: the slave AX channel is free
    // to present the next request once the handshake is done
    logic [ID_WIDTH-1:0]   r_latched_id,    w_latched_id;
    logic [7:0]            r_latched_len,   w_latched_len;
    logic [2:0]            r_latched_size,  w_latched_size;
    logic [1:0]            r_latched_burst, w_latched_burst;

    // Page mover issue: a mover is free when idle and no registered start is
    // still in flight to it (o_idle drops one cycle after the start is seen)
    logic evict_free, fetch_free;
    logic r_evict_go, w_evict_go, r_fetch_go, w_fetch_go;

    // Internal Hit/Miss signals
    logic read_is_hit, write_is_hit;
    cache_tag_t read_current_line, write_current_line;


    // READ Address Decoding
    assign read_req_offset = r_latched_addr[OFFSET_BITS -1 : 0];
    assign read_req_index  = r_latched_addr[(OFFSET_BITS + INDEX_BITS -1) : OFFSET_BITS];
    assign read_req_tag    = r_latched_addr[ADDR_WIDTH-1 : (OFFSET_BITS + INDEX_BITS) ];
    // WRITE Address Decoding
    assign write_req_offset = w_latched_addr[OFFSET_BITS -1 : 0];
    assign write_req_index  = w_latched_addr[(OFFSET_BITS + INDEX_BITS -1) : OFFSET_BITS];
    assign write_req_tag    = w_latched_addr[ADDR_WIDTH-1 : (OFFSET_BITS + INDEX_BITS) ];

// ---------------------------------------------------------
// TAG RAM UPDATE & RESET LOGIC
// ---------------------------------------------------------
    
    // page being flushed, split into its {tag, index} pair
    logic [TAG_BITS-1:0]   flush_tag;
    logic [INDEX_BITS-1:0] flush_index;
    assign {flush_tag, flush_index} = flush_page;

    // Tag RAM: inferred simple dual port BRAM. One write port fed by a
    // registered request (tag_wr_*_q: decided in cycle t, written at the end of
    // t+1) and one read port with 2 cycles of latency (tag_rd_q = BRAM output,
    // tag_rdata = output register). The write request is the only way into the
    // array: reset walk, flush and the FSM tag updates all go through it.
    logic                  tag_wr_en_q, tag_wr_en_d;
    logic [INDEX_BITS-1:0] tag_wr_addr_q, tag_wr_addr_d;
    cache_tag_t            tag_wr_data_q, tag_wr_data_d;
    logic [INDEX_BITS-1:0] tag_rd_addr;
    cache_tag_t            tag_rd_q, tag_rdata;

    // flush read-modify-write pipeline: page read at stage 0 (FLUSHING cycle),
    // tag_rdata at stage 2, write request decided at stage 2
    logic                  fl_v1_q, fl_v2_q;
    logic [TAG_BITS-1:0]   fl_tag1_q, fl_tag2_q;
    logic [INDEX_BITS-1:0] fl_idx1_q, fl_idx2_q;
    logic                  flush_hit;

    // Read address: the flush walk, else the AW or AR index (the one that
    // fires when the FSM accepts, see ar_grant/aw_grant). Equals the index of
    // the accepted request in the accept cycle; tag_rdata is valid 2 cycles
    // later (the accepting FSM sits in TAG_WAIT, then CHECK_TAG).
    always_comb begin : tag_rd_addr_mux
        if (tag_ram_state == FLUSHING)
            tag_rd_addr = flush_index;
        else if (s_axi_awvalid && (!s_axi_arvalid || prefer_w_q))
            tag_rd_addr = s_axi_awaddr[OFFSET_BITS +: INDEX_BITS];
        else
            tag_rd_addr = s_axi_araddr[OFFSET_BITS +: INDEX_BITS];
    end

    // BRAM template: write in one always_ff, read (2 stages, the second is
    // the BRAM output register) in another; no reset on the array
    always_ff @(posedge aclk) begin : tag_ram_wr
        if (tag_wr_en_q) tag_ram[tag_wr_addr_q] <= tag_wr_data_q;
    end

    always_ff @(posedge aclk) begin : tag_ram_rd
        tag_rd_q  <= tag_ram[tag_rd_addr];
        tag_rdata <= tag_rd_q;
    end

    assign flush_hit = tag_rdata.valid && (tag_rdata.tag == fl_tag2_q);

    // Write request, priority: reset walk, flush, then the FSM updates (the
    // two FSMs are never active together). Address and data are selected by
    // state, only the enable depends on the hit compare.
    always_comb begin : tag_wr_req
        tag_wr_addr_d = (w_state != IDLE) ? write_req_index : read_req_index;
        // CHECK_TAG miss: clear valid only, keep dirty and tag (eviction address)
        tag_wr_data_d = cache_tag_t'({1'b0, tag_rdata.dirty, tag_rdata.tag});
        if (tag_ram_state == RESET) begin
            tag_wr_addr_d = tag_ram_reset_i;
            tag_wr_data_d = '0;
        end else if (fl_v2_q) begin
            // flush: clear valid and dirty (invalidation drops the line: no later write-back)
            tag_wr_addr_d = fl_idx2_q;
            tag_wr_data_d = cache_tag_t'({1'b0, 1'b0, tag_rdata.tag});
        end else if (r_state == WAIT_MEM) begin
            tag_wr_data_d = cache_tag_t'({1'b1, 1'b0, read_req_tag});
        end else if (w_state == WAIT_MEM) begin
            tag_wr_data_d = cache_tag_t'({1'b1, 1'b0, write_req_tag});
        end else if (w_state == ACCESS_CACHE) begin
            // dirty update: entry is {valid, write_req_tag} here, write the full word
            tag_wr_data_d = cache_tag_t'({1'b1, 1'b1, write_req_tag});
        end

        tag_wr_en_d = (tag_ram_state == RESET) || (fl_v2_q && flush_hit) ||
                      r_invalid_tag || r_update_tag ||
                      w_invalid_tag || w_update_tag || w_tag_as_dirty;
    end

    always_ff @(posedge aclk) begin : tag_wr_req_en_reg
        if (!aresetn) tag_wr_en_q <= 1'b0;
        else          tag_wr_en_q <= tag_wr_en_d;
    end

    always_ff @(posedge aclk) begin : tag_wr_req_reg
        tag_wr_addr_q <= tag_wr_addr_d;
        tag_wr_data_q <= tag_wr_data_d;
    end

    always_ff @(posedge aclk) begin : flush_pipe_v
        if (!aresetn) begin
            fl_v1_q <= 1'b0;
            fl_v2_q <= 1'b0;
        end else begin
            fl_v1_q <= (tag_ram_state == FLUSHING);
            fl_v2_q <= fl_v1_q;
        end
    end

    always_ff @(posedge aclk) begin : flush_pipe_d
        fl_tag1_q <= flush_tag;
        fl_idx1_q <= flush_index;
        fl_tag2_q <= fl_tag1_q;
        fl_idx2_q <= fl_idx1_q;
    end

    // Tag RAM control: reset walk, external invalidation (flush) walk
    always_ff @(posedge aclk) begin : tag_update_logic
        if (!aresetn) begin
            tag_ram_state    <= RESET;
            tag_ram_reset_i  <= '0;
            flush_page       <= '0;
            invalid_done_reg <= 0;
        end else begin
            // invalid_done pulses for exactly one cycle - see FLUSHING below
            invalid_done_reg <= 0;

            case (tag_ram_state)
                RESET: begin
                    if (tag_ram_reset_i == NUM_SETS - 1) begin
                        tag_ram_state <= READY;
                    end else begin
                        tag_ram_reset_i <= tag_ram_reset_i + 1;
                    end
                end
                READY: begin
                    // Externally triggered invalidation. r_state/w_state are
                    // already held in IDLE (new AR/AW are blocked below
                    // whenever invalid_valid is asserted), so no in-flight
                    // r_update_tag/w_update_tag write is ever lost by
                    // tag_ram_state leaving READY. !invalid_done_reg: the
                    // requester only drops invalid_valid the cycle after it
                    // sees invalid_done, so don't re-trigger on that cycle.
                    if (invalid_valid && !invalid_done_reg && r_state == IDLE && w_state == IDLE) begin
                        logic [PAGE_BITS-1:0] start_page, end_page;
                        start_page = invalid_address_start[ADDR_WIDTH-1 -: PAGE_BITS];
                        end_page   = invalid_address_end[ADDR_WIDTH-1 -: PAGE_BITS];

                        if (start_page <= end_page) begin
                            flush_page     <= start_page;
                            flush_page_end <= end_page;
                            tag_ram_state  <= FLUSHING;
                        end else begin
                            // malformed range (start after end) - nothing to
                            // invalidate, just ack so the requester unblocks
                            invalid_done_reg <= 1;
                        end
                    end
                end

                FLUSHING: begin
                    // Step through page numbers (the {tag, index} pair) in
                    // [invalid_address_start, invalid_address_end] instead of
                    // every tag ram entry, so a narrow range finishes fast.
                    // The last page goes to FLUSH_DRAIN: invalid_done only
                    // after its read-modify-write has left the pipeline.
                    if (flush_page == flush_page_end) begin
                        tag_ram_state <= FLUSH_DRAIN;
                    end else begin
                        flush_page <= flush_page + 1;
                    end
                end

                FLUSH_DRAIN: begin
                    if (!fl_v1_q && !fl_v2_q) begin
                        tag_ram_state    <= READY;
                        invalid_done_reg <= 1;
                    end
                end

                default: begin

                end
            endcase
        end
    end

    assign invalid_done = invalid_done_reg;

// ------------------------------------------------------------------------------------------------------------------
// READ CACHE
// ------------------------------------------------------------------------------------------------------------------
    
    always_ff @(posedge aclk or negedge aresetn) begin : read_address_reg
        if (!aresetn) begin
            r_state <= IDLE;
            r_latched_addr_valid <= 0;
            r_latched_addr       <= '0;
            r_latched_id         <= '0;
            r_latched_len        <= '0;
            r_latched_size       <= '0;
            r_latched_burst      <= '0;
            // Resetting RAM usually requires loop or specialized reset, 
            // omitted here for synthesis efficiency (assume INVALID on startup)
        end else begin
            r_state <= r_next_state;
            
            // Latch Address on handshake
            if (s_axi_arvalid && s_axi_arready) begin
                r_latched_addr  <= s_axi_araddr;
                r_latched_id    <= s_axi_arid;
                r_latched_len   <= s_axi_arlen;
                r_latched_size  <= s_axi_arsize;
                r_latched_burst <= s_axi_arburst;
                r_latched_addr_valid <= 1;
            end
            
            // Clear latch when transaction done
            if (s_axi_rlast && s_axi_rvalid && s_axi_rready) begin
                r_latched_addr_valid <= 0;
            end
        end
    end : read_address_reg

    // The tag RAM read of the accepted request is in tag_rdata in CHECK_TAG;
    // keep the line for the eviction address of the page mover
    always_ff @(posedge aclk) begin : r_tag_read
        if (!aresetn) read_current_line <= '0;
        else if (r_state == CHECK_TAG) read_current_line <= tag_rdata;
    end

    // Hit Detection read (valid in CHECK_TAG)
    always_comb begin : r_tag_is_hit
        read_is_hit = (tag_rdata.valid && (tag_rdata.tag == read_req_tag));
    end

    assign ar_grant = !s_axi_awvalid || !prefer_w_q;
    assign aw_grant = !s_axi_arvalid ||  prefer_w_q;

    always_ff @(posedge aclk or negedge aresetn) begin : req_arb
        if (!aresetn) prefer_w_q <= 1'b0;
        else if (s_axi_arvalid && s_axi_arready) prefer_w_q <= 1'b1;
        else if (s_axi_awvalid && s_axi_awready) prefer_w_q <= 1'b0;
    end

    // read fsm
    always_comb begin : read_cache_fsm
        r_next_state = r_state;
        s_axi_arready = 0;
        r_invalid_tag = 0;
        r_update_tag = 0;

        case (r_state)

            // TODO: possible to combine IDLE and CHECK_TAG
            
            IDLE: begin
                // !invalid_valid also blocks accepting a new AR the very
                // cycle a flush is requested, closing the race against the
                // tag_ram_state READY->FLUSHING transition below.
                // !tag_wr_en_q: a tag write is still pending (only the first
                // READY cycle after the reset walk); the lookup would miss it.
                if (w_state == IDLE && tag_ram_state == READY && !invalid_valid && ar_grant && !tag_wr_en_q) begin
                    s_axi_arready = 1; // Ready to accept new address
                    if (s_axi_arvalid) begin
                        r_next_state = TAG_WAIT;
                    end else begin
                        r_next_state = IDLE;
                    end
                end
            end

            TAG_WAIT: begin
                // tag RAM read in flight (2 cycle latency)
                r_next_state = CHECK_TAG;
            end

            CHECK_TAG: begin
                // tag_rdata holds the tag RAM entry of the request
                if (read_is_hit) r_next_state = ACCESS_CACHE;
                else  begin
                    r_invalid_tag = 1;
                    if (tag_rdata.dirty) begin
                        r_next_state = EVICT_OLD_PAGE;
                    end else begin
                        r_next_state = FETCH_PAGE;
                    end
                end      
            end

            EVICT_OLD_PAGE : begin
                if (r_evict_go)
                    r_next_state = WAIT_EVICT;
            end

            WAIT_EVICT: begin
                if (i_done_evict)
                    r_next_state = FETCH_PAGE;
            end      

            FETCH_PAGE: begin
                // fecth a new page in cache
                if (r_fetch_go)
                    r_next_state = WAIT_MEM;
            end

            WAIT_MEM: begin
                if (i_done_fetch) begin
                    r_update_tag = 1;
                    r_next_state = ACCESS_CACHE;
                end
            end

            ACCESS_CACHE: begin
                // Wait for cache ar ready
                if (m_cache_arready)
                    r_next_state = WAIT_CACHE;
            end

            WAIT_CACHE: begin
                // Wait for Cache Master to finish transaction
                if (m_cache_rlast && m_cache_rvalid && m_cache_rready)
                    r_next_state = IDLE;
            end

            default: begin
                r_next_state = IDLE;
            end

        endcase
    end

// ------------------------------------------------------------------------------------------------------------------
// WRITE CACHE
// ------------------------------------------------------------------------------------------------------------------
    
    always_ff @(posedge aclk or negedge aresetn) begin : write_address_reg
        if (!aresetn) begin
            w_state <= IDLE;
            w_latched_addr_valid <= 0;
            w_latched_addr <= '0;
            w_latched_id    <= '0;
            w_latched_len   <= '0;
            w_latched_size  <= '0;
            w_latched_burst <= '0;
            // Resetting RAM usually requires loop or specialized reset, 
            // omitted here for synthesis efficiency (assume INVALID on startup)
        end else begin
            w_state <= w_next_state;
            
            // Latch Address on handshake
            if (s_axi_awvalid && s_axi_awready) begin
                w_latched_addr  <= s_axi_awaddr;
                w_latched_id    <= s_axi_awid;
                w_latched_len   <= s_axi_awlen;
                w_latched_size  <= s_axi_awsize;
                w_latched_burst <= s_axi_awburst;
                w_latched_addr_valid <= 1;
            end
            
            // Clear latch when transaction done
            if (s_axi_wlast && s_axi_wvalid && s_axi_wready) begin
                w_latched_addr_valid <= 0;
            end
        end
    end : write_address_reg

    always_ff @(posedge aclk) begin : w_tag_read
        if (!aresetn) write_current_line <= '0;
        else if (w_state == CHECK_TAG) write_current_line <= tag_rdata;
    end

    // Hit Detection write (valid in CHECK_TAG)
    always_comb begin : w_tag_is_hit
        write_is_hit = (tag_rdata.valid && (tag_rdata.tag == write_req_tag));
    end

    // write fsm
    always_comb begin : write_cache_fsm
        w_next_state = w_state;
        s_axi_awready = 0;
        w_invalid_tag = 0;
        w_update_tag = 0;
        w_tag_as_dirty = 0;

        case (w_state)
            IDLE: begin
                // see matching comment in the read fsm's IDLE state
                if (r_state == IDLE && tag_ram_state == READY && !invalid_valid && aw_grant && !tag_wr_en_q) begin
                    // Ready to accept new aw address
                    s_axi_awready = 1;
                    if (s_axi_awvalid) begin
                        w_next_state = TAG_WAIT;
                    end else begin
                        w_next_state = IDLE;
                    end
                end
            end

            TAG_WAIT: begin
                // tag RAM read in flight (2 cycle latency)
                w_next_state = CHECK_TAG;
            end

            CHECK_TAG: begin
                // tag_rdata holds the tag RAM entry of the request
                if (write_is_hit) w_next_state = ACCESS_CACHE;
                else  begin
                    w_invalid_tag = 1;
                    if (tag_rdata.dirty) begin
                        w_next_state = EVICT_OLD_PAGE;
                    end else begin
                        w_next_state = FETCH_PAGE;
                    end
                end      
            end

            EVICT_OLD_PAGE : begin
                // Stall if Read FSM is currently evicting
                if (w_evict_go)
                    w_next_state = WAIT_EVICT;
                else
                    w_next_state = EVICT_OLD_PAGE;
            end
        
            WAIT_EVICT: begin
                if (i_done_evict)
                    w_next_state = FETCH_PAGE;
            end 

            FETCH_PAGE: begin
                // Stall if Read FSM is currently fetching
                if (w_fetch_go)
                    w_next_state = WAIT_MEM;
                else 
                    w_next_state = FETCH_PAGE;
            end

            WAIT_MEM: begin
                w_update_tag = 1;
                if (i_done_fetch)
                    w_next_state = ACCESS_CACHE;
            end

            ACCESS_CACHE: begin
                // Wait for cache aw ready
                if (m_cache_awready) begin
                    w_tag_as_dirty = 1;
                    w_next_state = WAIT_CACHE;
                end
            end

            WAIT_CACHE: begin
                // Wait for Cache Master to finish transaction
                if (m_cache_bvalid && s_axi_bready)
                    w_next_state = IDLE;
            end

            default: begin
                w_next_state = IDLE;
            end

        endcase
    end

// ------------------------------------------------------------------------------------------------------------------
// PAGE MOVER
// ------------------------------------------------------------------------------------------------------------------

    // always start data movement form the base of the target page
    localparam [ADDR_WIDTH-1:0] PAGE_MASK = { {(ADDR_WIDTH-OFFSET_BITS){1'b1}}, {OFFSET_BITS{1'b0}} };

    assign evict_free = i_idle_evict && !o_start_page_evict;
    assign fetch_free = i_idle_fetch && !o_start_page_fetch;

    // read has precedence in page moving operations
    assign r_evict_go = (r_state == EVICT_OLD_PAGE) && evict_free;
    assign w_evict_go = (w_state == EVICT_OLD_PAGE) && evict_free &&
                        r_state != EVICT_OLD_PAGE && r_state != WAIT_EVICT;
    assign r_fetch_go = (r_state == FETCH_PAGE) && fetch_free;
    assign w_fetch_go = (w_state == FETCH_PAGE) && fetch_free &&
                        r_state != FETCH_PAGE && r_state != WAIT_MEM;

    // Registered page mover requests: start is a one-cycle pulse issued as
    // the FSM moves to WAIT_EVICT / WAIT_MEM, addresses are held after it
    always_ff @(posedge aclk or negedge aresetn) begin : page_mover_req
        if (!aresetn) begin
            o_start_page_evict      <= 0;
            o_start_page_fetch      <= 0;
            o_page_addr_evict       <= '0;
            o_page_addr_fetch       <= '0;
            o_cache_page_addr_evict <= '0;
            o_cache_page_addr_fetch <= '0;
        end else begin
            o_start_page_evict <= r_evict_go || w_evict_go;
            o_start_page_fetch <= r_fetch_go || w_fetch_go;

            if (r_evict_go) begin
                // retrieve memory location of cached page from tag memory
                o_page_addr_evict       <= {read_current_line.tag, read_req_index, {OFFSET_BITS{1'b0}}};
                o_cache_page_addr_evict <= '0;
                o_cache_page_addr_evict[OFFSET_BITS +: INDEX_BITS] <= read_req_index;
            end else if (w_evict_go) begin
                o_page_addr_evict       <= {write_current_line.tag, write_req_index, {OFFSET_BITS{1'b0}}};
                o_cache_page_addr_evict <= '0;
                o_cache_page_addr_evict[OFFSET_BITS +: INDEX_BITS] <= write_req_index;
            end

            if (r_fetch_go) begin
                o_page_addr_fetch       <= r_latched_addr & PAGE_MASK;
                o_cache_page_addr_fetch <= '0;
                o_cache_page_addr_fetch[OFFSET_BITS +: INDEX_BITS] <= read_req_index;
            end else if (w_fetch_go) begin
                o_page_addr_fetch       <= w_latched_addr & PAGE_MASK;
                o_cache_page_addr_fetch <= '0;
                o_cache_page_addr_fetch[OFFSET_BITS +: INDEX_BITS] <= write_req_index;
            end
        end
    end : page_mover_req

// ------------------------------------------------------------------------------------------------------------------
// Data Path Routing
// ------------------------------------------------------------------------------------------------------------------
    
// Read Data Path MUX (Return data to Slave)
    always_comb begin
    
        // READ
        // AR
        m_cache_araddr[0 +: OFFSET_BITS]          = read_req_offset;
        m_cache_araddr[OFFSET_BITS +: INDEX_BITS] = read_req_index ;
        m_cache_arvalid = 0;
        m_cache_arid    = r_latched_id;
        m_cache_arlen   = r_latched_len;
        m_cache_arsize  = r_latched_size;
        m_cache_arburst = r_latched_burst;
        // R
        m_cache_rready  = 0;
        s_axi_rdata     = m_cache_rdata;
        s_axi_rvalid    = 0;
        s_axi_rlast     = m_cache_rlast;
        s_axi_rid       = m_cache_rid;
        s_axi_rresp     = m_cache_rresp; 
        
        if (r_state == ACCESS_CACHE) begin
            // AR
            m_cache_arvalid = r_latched_addr_valid;   
        end else if (r_state == WAIT_CACHE) begin
            // R
            s_axi_rvalid = m_cache_rvalid;
            m_cache_rready = s_axi_rready;
        end 
    
        // WRITE
        // AW
        m_cache_awaddr[0 +: OFFSET_BITS]          = write_req_offset;
        m_cache_awaddr[OFFSET_BITS +: INDEX_BITS] = write_req_index ;
        m_cache_awvalid = 0;
        m_cache_awid    = w_latched_id;
        m_cache_awlen   = w_latched_len;
        m_cache_awsize  = w_latched_size;
        m_cache_awburst = w_latched_burst;
        // W
        m_cache_wdata = s_axi_wdata;
        m_cache_wstrb = s_axi_wstrb;
        m_cache_wlast = s_axi_wlast;
        m_cache_wvalid = 0;
        s_axi_wready   = 0;
        // B
        s_axi_bid  = m_cache_bid;
        s_axi_bresp  = m_cache_bresp;
        m_cache_bready = 0;
        s_axi_bvalid   = 0;
            
        if (w_state == ACCESS_CACHE) begin
            // AW
            m_cache_awvalid = w_latched_addr_valid;
            // W is forwarded alongside AW: AXI forbids waiting for AWREADY
            // before asserting WVALID (and axi_to_mem in cache_bram only
            // accepts AW together with the first W beat)
            s_axi_wready   = m_cache_wready;
            m_cache_wvalid = s_axi_wvalid;

        end else if (w_state == WAIT_CACHE) begin
            // W
            s_axi_wready = m_cache_wready;
            m_cache_wvalid = s_axi_wvalid;
            // B
            s_axi_bvalid = m_cache_bvalid;
            m_cache_bready = s_axi_bready;
        end
    
    end

`ifndef SYNTHESIS
// ------------------------------------------------------------------------------------------------------------------
// Simulation-only checks
// ------------------------------------------------------------------------------------------------------------------

    initial begin
        // flush read-modify-write: same index again after >= 4 pages (the write lands 3 cycles after the read)
        assert (NUM_SETS >= 4) else $error("cache_filter: NUM_SETS=%0d < 4 breaks the flush pipeline", NUM_SETS);
    end

    // Shadow tag array with the previous immediate-write semantics (tag
    // update visible the cycle after the FSM/flush decision, flush compare in
    // place). tag_rdata must equal the shadow entry when the FSM looks at it.
    cache_tag_t sh_ram [NUM_SETS-1:0];

    always @(posedge aclk) begin : shadow_tag_ram
        case (tag_ram_state)
            RESET: begin
                sh_ram[tag_ram_reset_i] <= '0;
            end
            READY: begin
                if (r_invalid_tag) sh_ram[read_req_index].valid <= 0;
                if (r_update_tag) begin
                    sh_ram[read_req_index].tag   <= read_req_tag;
                    sh_ram[read_req_index].valid <= 1;
                    sh_ram[read_req_index].dirty <= 0;
                end
                if (w_invalid_tag) sh_ram[write_req_index].valid <= 0;
                if (w_update_tag) begin
                    sh_ram[write_req_index].tag   <= write_req_tag;
                    sh_ram[write_req_index].valid <= 1;
                    sh_ram[write_req_index].dirty <= 0;
                end
                if (w_tag_as_dirty) sh_ram[write_req_index].dirty <= 1;
            end
            FLUSHING: begin
                if (sh_ram[flush_index].valid && sh_ram[flush_index].tag == flush_tag) begin
                    sh_ram[flush_index].valid <= 0;
                    sh_ram[flush_index].dirty <= 0;
                end
            end
            default: ;
        endcase
    end

    always @(posedge aclk) begin : shadow_check
        if (aresetn) begin
            if (r_state == CHECK_TAG && tag_rdata !== sh_ram[read_req_index])
                $error("cache_filter: AR lookup idx %0d: tag_rdata %h != shadow %h", read_req_index, tag_rdata, sh_ram[read_req_index]);
            if (w_state == CHECK_TAG && tag_rdata !== sh_ram[write_req_index])
                $error("cache_filter: AW lookup idx %0d: tag_rdata %h != shadow %h", write_req_index, tag_rdata, sh_ram[write_req_index]);
        end
    end

    logic ar_fire, aw_fire;
    assign ar_fire = s_axi_arvalid && s_axi_arready;
    assign aw_fire = s_axi_awvalid && s_axi_awready;

    // no lookup while a tag write is pending (no bypass in the tag RAM path)
    a_no_accept_wr_pending: assert property (@(posedge aclk) disable iff (!aresetn)
        (ar_fire || aw_fire) |-> !tag_wr_en_q);
    // AR and AW are never accepted in the same cycle
    a_no_dual_accept: assert property (@(posedge aclk) disable iff (!aresetn)
        !(ar_fire && aw_fire));
    // the two FSMs are never active together
    a_fsm_excl: assert property (@(posedge aclk) disable iff (!aresetn)
        $onehot0({r_state != IDLE, w_state != IDLE}));
    // the read address mux follows the accepted request
    a_rd_addr_ar: assert property (@(posedge aclk) disable iff (!aresetn)
        ar_fire |-> (tag_rd_addr == s_axi_araddr[OFFSET_BITS +: INDEX_BITS]));
    a_rd_addr_aw: assert property (@(posedge aclk) disable iff (!aresetn)
        aw_fire |-> (tag_rd_addr == s_axi_awaddr[OFFSET_BITS +: INDEX_BITS]));
`endif

endmodule

`timescale 1ns / 1ps

module tb_cache_filter();

    // ---------------------------------------------------------
    // Parameters
    // We override INDEX_BITS to 6 (64 sets) instead of 13 (8192 sets)
    // ---------------------------------------------------------
    parameter ADDR_WIDTH  = 34;
    parameter DATA_WIDTH  = 512;
    parameter ID_WIDTH    = 4;
    parameter OFFSET_BITS = 21;
    parameter INDEX_BITS  = 9;  

    // ---------------------------------------------------------
    // Signals
    // ---------------------------------------------------------
    logic aclk = 0;
    logic aresetn = 0;

    // CPU AXI Interface (Slave port on filter)
    logic [ID_WIDTH-1:0]     s_axi_arid, s_axi_awid, s_axi_rid, s_axi_bid;
    logic [ADDR_WIDTH-1:0]   s_axi_araddr, s_axi_awaddr;
    logic [7:0]              s_axi_arlen, s_axi_awlen;
    logic [2:0]              s_axi_arsize, s_axi_awsize;
    logic [1:0]              s_axi_arburst, s_axi_awburst, s_axi_rresp, s_axi_bresp;
    logic                    s_axi_arvalid, s_axi_arready, s_axi_awvalid, s_axi_awready;
    logic [DATA_WIDTH-1:0]   s_axi_wdata, s_axi_rdata;
    logic [DATA_WIDTH/8-1:0] s_axi_wstrb;
    logic                    s_axi_wlast, s_axi_wvalid, s_axi_wready;
    logic                    s_axi_rlast, s_axi_rvalid, s_axi_rready;
    logic                    s_axi_bvalid, s_axi_bready;

    // Cache AXI Interface (Master port on filter)
    logic [ID_WIDTH-1:0]     m_cache_arid, m_cache_awid, m_cache_rid, m_cache_bid;
    logic [(INDEX_BITS+OFFSET_BITS)-1:0] m_cache_araddr, m_cache_awaddr;
    logic [7:0]              m_cache_arlen, m_cache_awlen;
    logic [2:0]              m_cache_arsize, m_cache_awsize;
    logic [1:0]              m_cache_arburst, m_cache_awburst, m_cache_rresp, m_cache_bresp;
    logic                    m_cache_arvalid, m_cache_arready, m_cache_awvalid, m_cache_awready;
    logic [DATA_WIDTH-1:0]   m_cache_wdata, m_cache_rdata;
    logic [DATA_WIDTH/8-1:0] m_cache_wstrb;
    logic                    m_cache_wlast, m_cache_wvalid, m_cache_wready;
    logic                    m_cache_rlast, m_cache_rvalid, m_cache_rready;
    logic                    m_cache_bvalid, m_cache_bready;

    // DMA Mover Interfaces
    logic o_start_page_fetch, i_done_fetch, i_idle_fetch;
    logic [ADDR_WIDTH-1:0] o_page_addr_fetch, o_cache_page_addr_fetch;
    logic o_start_page_evict, i_done_evict, i_idle_evict;
    logic [ADDR_WIDTH-1:0] o_page_addr_evict, o_cache_page_addr_evict;

    // External Invalidation Interface
    logic invalid_valid, invalid_done;
    logic [ADDR_WIDTH-1:0] invalid_address_start, invalid_address_end;

    // ---------------------------------------------------------
    // Clock & Reset
    // ---------------------------------------------------------
    always #5 aclk = ~aclk;

    initial begin
        aresetn = 0;
        #50 aresetn = 1;
    end

    // ---------------------------------------------------------
    // DUT Instantiation
    // ---------------------------------------------------------
    cache_filter #(
        .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH),
        .OFFSET_BITS(OFFSET_BITS), .INDEX_BITS(INDEX_BITS)
    ) dut (.*); // SystemVerilog wildcard connect for exact matching names

    // ---------------------------------------------------------
    // Mock DMA Movers
    // ---------------------------------------------------------
    initial begin
        i_idle_fetch = 1; 
        i_done_fetch = 0;
        forever begin
            @(posedge aclk);
            if (o_start_page_fetch) begin
                i_idle_fetch <= 0;
                $display("[%0t] MOCK DMA: Started Fetching Page from 0x%0h to Cache 0x%0h", $time, o_page_addr_fetch, o_cache_page_addr_fetch);
                repeat(10) @(posedge aclk); // Simulate delay
                i_done_fetch <= 1;
                $display("[%0t] MOCK DMA: Finished Fetching", $time);
                @(posedge aclk);
                i_done_fetch <= 0;
                i_idle_fetch <= 1;
            end
        end
    end

    initial begin
        i_idle_evict = 1; 
        i_done_evict = 0;
        forever begin
            @(posedge aclk);
            if (o_start_page_evict) begin
                i_idle_evict <= 0;
                $display("[%0t] MOCK DMA: Started Evicting Cache 0x%0h to Page 0x%0h", $time, o_cache_page_addr_evict, o_page_addr_evict);
                repeat(10) @(posedge aclk); // Simulate delay
                i_done_evict <= 1;
                $display("[%0t] MOCK DMA: Finished Eviction", $time);
                @(posedge aclk);
                i_done_evict <= 0;
                i_idle_evict <= 1;
            end
        end
    end

    // ---------------------------------------------------------
    // Mock Cache Memory
    // ---------------------------------------------------------
    initial begin
        m_cache_arready = 0; 
        m_cache_rvalid = 0; 
        m_cache_rlast = 0; 
        m_cache_rdata = 0;

        forever begin
            @(posedge aclk);
            m_cache_arready <= 1; // Always accept address
            if (m_cache_arvalid && m_cache_arready) begin
                m_cache_arready <= 0;
                @(posedge aclk); // 1 cycle cache latency
                m_cache_rvalid <= 1;
                m_cache_rlast  <= 1; // Single beat for simplicity
                m_cache_rdata  <= 64'hDEADBEEF_CAFEF00D;
                @(posedge aclk);
                while (!m_cache_rready) @(posedge aclk);
                m_cache_rvalid <= 0;
                m_cache_rlast  <= 0;
            end
        end
    end

    initial begin
        m_cache_awready = 0; 
        m_cache_wready = 0; 
        m_cache_bvalid = 0;

        forever begin
            @(posedge aclk);
            m_cache_awready <= 1; 
            m_cache_wready <= 1;
            
            if (m_cache_wvalid && m_cache_wlast) begin
                @(posedge aclk);
                m_cache_bvalid <= 1;
                @(posedge aclk);
                while (!m_cache_bready) @(posedge aclk);
                m_cache_bvalid <= 0;
            end
        end
    end

    // ---------------------------------------------------------
    // Checking: page mover activity and a verdict
    // ---------------------------------------------------------
    localparam NUM_SETS = 1 << INDEX_BITS;
    localparam TAG_BITS = ADDR_WIDTH - OFFSET_BITS - INDEX_BITS;

    int n_fetch = 0, n_evict = 0, err_cnt = 0;
    int f_snap, e_snap;

    always @(posedge aclk) begin
        if (o_start_page_fetch) n_fetch++;
        if (o_start_page_evict) n_evict++;
    end

    task automatic snap();
        f_snap = n_fetch; e_snap = n_evict;
    endtask

    // fetches / evictions started since snap()
    task automatic expect_mv(input string what, input int df, input int de);
        if (n_fetch - f_snap != df || n_evict - e_snap != de) begin
            err_cnt++;
            $display("[%0t] CHECK FAILED: %s: fetches %0d (exp %0d), evictions %0d (exp %0d)",
                     $time, what, n_fetch - f_snap, df, n_evict - e_snap, de);
        end else
            $display("[%0t] CHECK ok: %s (fetch +%0d, evict +%0d)", $time, what, df, de);
    endtask

    // watchdog
    initial begin
        #20ms;
        $display("TEST FAILED: watchdog");
        $fatal(1, "watchdog");
    end

    // ---------------------------------------------------------
    // BFM Tasks for CPU Request Generation
    // ---------------------------------------------------------
    task cpu_read(input [ADDR_WIDTH-1:0] addr);
        $display("[%0t] CPU: Initiating READ to 0x%0h", $time, addr);
        // Address Phase
        s_axi_araddr  <= addr;
        s_axi_arlen   <= 0; // 1 beat
        s_axi_arvalid <= 1;
        @(posedge aclk);
        while (!s_axi_arready) @(posedge aclk);
        s_axi_arvalid <= 0;

        // Data Phase
        s_axi_rready <= 1;
        @(posedge aclk);
        while (!s_axi_rvalid) @(posedge aclk);
        s_axi_rready <= 0;
        $display("[%0t] CPU: READ Complete. Data: 0x%0h", $time, s_axi_rdata);
    endtask

    task cpu_write(input [ADDR_WIDTH-1:0] addr, input [DATA_WIDTH-1:0] data);
        $display("[%0t] CPU: Initiating WRITE to 0x%0h", $time, addr);
        // Address Phase
        s_axi_awaddr  <= addr;
        s_axi_awlen   <= 0;
        s_axi_awvalid <= 1;
        
        // Data Phase
        s_axi_wdata  <= data;
        s_axi_wlast  <= 1;
        s_axi_wvalid <= 1;
        
        @(posedge aclk);
        while (!s_axi_awready) @(posedge aclk);
        s_axi_awvalid <= 0;
        
        while (!s_axi_wready) @(posedge aclk);
        s_axi_wvalid <= 0;
        s_axi_wlast  <= 0;

        // Resp Phase
        s_axi_bready <= 1;
        @(posedge aclk);
        while (!s_axi_bvalid) @(posedge aclk);
        s_axi_bready <= 0;
        $display("[%0t] CPU: WRITE Complete.", $time);
    endtask

    task cpu_invalidate(input [ADDR_WIDTH-1:0] addr_start, input [ADDR_WIDTH-1:0] addr_end);
        $display("[%0t] CPU: Requesting Invalidate [0x%0h : 0x%0h]", $time, addr_start, addr_end);
        invalid_address_start <= addr_start;
        invalid_address_end   <= addr_end;
        invalid_valid <= 1;
        @(posedge aclk);
        while (!invalid_done) @(posedge aclk);
        invalid_valid <= 0;
        $display("[%0t] CPU: Invalidate Done.", $time);
    endtask

    // ---------------------------------------------------------
    // Main Stimulus
    // ---------------------------------------------------------
    initial begin
        // Init Inputs
        s_axi_arvalid = 0;
        s_axi_awvalid = 0;
        s_axi_wvalid = 0;
        s_axi_rready = 0;
        s_axi_bready = 0;
        invalid_valid = 0;

        // 1. Wait for Reset and Tag RAM Init
        wait(aresetn == 1);
        $display("[%0t] Reset lifted. Waiting for Tag RAM init...", $time);
        // Wait long enough for INDEX_BITS=6 (64 states) to initialize
        repeat(100) @(posedge aclk); 
        $display("[%0t] Setup Complete. Beginning tests.", $time);

        // Define Test Addresses
        // Tag (4 bits), Index (9 bits), Offset (21 bits)
        // Addr 1: Tag=1, Index=1, Offset=0  -> 40'h00_0820_0000
        // Addr 2: Tag=1, Index=1, Offset=8  -> 40'h00_0820_0008
        // Addr 3: Tag=2, Index=1, Offset=0  -> 40'h00_1020_0000
        
        // TEST 1: Read Miss (Clean) -> Triggers Fetch
        $display("\n--- TEST 1: Read Miss (Clean Line) ---");
        snap();
        cpu_read(40'h00_0820_0000); 
        expect_mv("TEST 1 clean miss", 1, 0);

        // TEST 2: Read Hit -> Goes directly to Cache
        $display("\n--- TEST 2: Read Hit ---");
        snap();
        cpu_read(40'h00_0820_0008);
        expect_mv("TEST 2 read hit", 0, 0);

        // TEST 3: Write Hit -> Goes directly to cache, marks dirty
        $display("\n--- TEST 3: Write Hit (Marking Dirty) ---");
        cpu_write(40'h00_0820_0000, 512'h11223344_55667788);

        // TEST 4: Read Miss (Dirty) -> Triggers Evict, then Fetch
        $display("\n--- TEST 4: Read Miss (Dirty Line) ---");
        snap();
        cpu_read(40'h01_0820_0000); // Same Index (1), New Tag (2)
        expect_mv("TEST 4 dirty miss", 1, 1);

        // TEST 5: Mutual Exclusion (Race Condition)
        $display("\n--- TEST 5: Mutual Exclusion (Simultaneous Read/Write Miss) ---");
        // Tag 3 and Tag 4, both hitting Index 2
        fork
            cpu_read(40'h00_1840_0000); // Thread A: Read
            cpu_write(40'h00_2040_0000, 512'h99999999); // Thread B: Write
        join

        // Addresses below are built by field concatenation
        // {tag[TAG_BITS-1:0], index[INDEX_BITS-1:0], offset[OFFSET_BITS-1:0]}
        // instead of hand-computed hex literals, and use indices/tags untouched
        // by TESTs 1-5 above, so these tests don't depend on the cache state
        // those left behind.

        // TEST 6: External Invalidation - range covering a cached line
        $display("\n--- TEST 6: External Invalidation (Range Hits Cached Line) ---");
        cpu_read({4'd5, 9'd50, 21'd0});  // Miss -> Fetch. Caches Tag=5 @ Index=50
        cpu_read({4'd5, 9'd50, 21'd8});  // Expect HIT (same line, no new fetch above)
        // Invalidate a multi-page range [Index=49..51, Tag=5] covering Index=50
        cpu_invalidate({4'd5, 9'd49, 21'd0}, {4'd5, 9'd51, 21'd0});
        $display("[%0t] Expect a MISS/Fetch below - line was invalidated", $time);
        snap();
        cpu_read({4'd5, 9'd50, 21'd0});
        expect_mv("TEST 6 read after invalidation", 1, 0);

        // TEST 7: External Invalidation - index collision, tag mismatch
        $display("\n--- TEST 7: External Invalidation (Tag Mismatch Not Invalidated) ---");
        cpu_read({4'd7, 9'd60, 21'd0});  // Miss -> Fetch. Caches Tag=7 @ Index=60
        // Same index but a different tag (8) - must NOT touch the Tag=7 entry
        cpu_invalidate({4'd8, 9'd60, 21'd0}, {4'd8, 9'd60, 21'd0});
        $display("[%0t] Expect a HIT below - Index=60 still holds Tag=7", $time);
        snap();
        cpu_read({4'd7, 9'd60, 21'd0});
        expect_mv("TEST 7 tag mismatch not invalidated", 0, 0);

        // TEST 8: External Invalidation - malformed range (start after end)
        $display("\n--- TEST 8: External Invalidation (Malformed Range Guard) ---");
        cpu_read({4'd9, 9'd70, 21'd0});  // Miss -> Fetch. Caches Tag=9 @ Index=70
        // Range is backwards (start page > end page); the guard must reject
        // it immediately (no NUM_SETS/PAGE_BITS-wide wraparound stall) and
        // leave the tag ram untouched
        cpu_invalidate({4'd9, 9'd71, 21'd0}, {4'd9, 9'd69, 21'd0});
        $display("[%0t] Expect a HIT below - malformed range must be a no-op", $time);
        snap();
        cpu_read({4'd9, 9'd70, 21'd0});
        expect_mv("TEST 8 malformed range", 0, 0);

        // TEST 9 (a): stale valid+dirty tag in the last set survives into a reset. The reset walk reaches it last; an
        // AR to it, valid from the first cycle after the reset release, must miss (clean miss: no eviction of the stale line).
        $display("\n--- TEST 9: stale tag in set NUM_SETS-1 across a reset ---");
        dut.tag_ram[NUM_SETS-1].valid = 1'b1;
        dut.tag_ram[NUM_SETS-1].dirty = 1'b1;
        dut.tag_ram[NUM_SETS-1].tag   = TAG_BITS'(6);
        @(posedge aclk); aresetn = 0;
        repeat (5) @(posedge aclk);
        aresetn = 1;
        snap();
        cpu_read({TAG_BITS'(6), INDEX_BITS'(NUM_SETS-1), {OFFSET_BITS{1'b0}}});
        expect_mv("TEST 9 stale tag cleared by the reset walk", 1, 0);

        // TEST 10 (b): write hit, then an AR to the same set with another tag right after: the dirty update of the write
        // must be visible to the lookup (eviction)
        $display("\n--- TEST 10: write hit then read of the same set, other tag ---");
        cpu_write({4'd1, 9'd300, 21'd0}, 512'h1);               // miss -> fetch, line dirty
        snap();
        cpu_write({4'd1, 9'd300, 21'd8}, 512'h2);               // hit, dirty update
        cpu_read ({4'd2, 9'd300, 21'd0});                        // back to back: must evict the dirty line, then fetch
        expect_mv("TEST 10 write hit + read other tag", 1, 1);

        // TEST 11 (c): flush range wrapping past NUM_SETS (index 100 is visited by the first page and by the last one),
        // with dirty lines at both pages of that index (one at a time) and just around it. A dirty line dropped by
        // the invalidation must not be written back later.
        $display("\n--- TEST 11: flush range wrapping past NUM_SETS, dirty lines at both pages of one index ---");
        for (int run = 0; run < 2; run++) begin
            // run 0: dirty line {tag 4, idx 100} (page visited last), run 1: {tag 3, idx 100} (page visited first)
            cpu_write({(run == 0) ? 4'd4 : 4'd3, 9'd100, 21'd0}, 512'h10);
            cpu_write({4'd3, 9'd101, 21'd0}, 512'h11);          // in range, first pass
            cpu_write({4'd4, 9'd99,  21'd0}, 512'h12);          // in range, second pass
            cpu_write({4'd5, 9'd200, 21'd0}, 512'h13);          // outside the range
            snap();
            cpu_invalidate({4'd3, 9'd100, 21'd0}, {4'd4, 9'd100, 21'd0});
            // the three covered lines are gone and clean (no eviction), the outside one is still there
            cpu_read({(run == 0) ? 4'd4 : 4'd3, 9'd100, 21'd0});
            cpu_read({4'd3, 9'd101, 21'd0});
            cpu_read({4'd4, 9'd99,  21'd0});
            expect_mv($sformatf("TEST 11 run %0d covered lines invalidated, no write-back", run), 3, 0);
            snap();
            cpu_read({4'd5, 9'd200, 21'd0});
            expect_mv($sformatf("TEST 11 run %0d line outside the range kept", run), 0, 0);
        end

        $display("\n[%0t] ALL TESTS COMPLETED, %0d check errors.", $time, err_cnt);
        if (err_cnt == 0) $display("TEST PASSED"); else $display("TEST FAILED");
        $finish;
    end

endmodule
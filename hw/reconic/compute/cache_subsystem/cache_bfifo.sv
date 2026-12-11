`timescale 1ns / 1ps

// BRAM FWFT FIFO for the wide fill and write-back buffers (OOO mode, depth > CACHE_BUF_BRAM_TH; doc §9).
//   - storage: ring of DEPTH entries in xpm_memory_sdpram (read latency 2, as cache_data_ram)
//   - an entry is read the cycle after its push edge (issue); its data is 2 cycles later and goes into a
//     3-entry output buffer ob_q (head = ob_q[0])
//   - issue condition keeps outstanding = ob_cnt + in-flight <= 3 after the edge (outstanding - pop <= 2 before it)
//   - count (entries stored: ring + in flight + output buffer) and full are registered and exact
//   - head valid 3 edges after the push edge when the FIFO was empty (cache_fifo: 1)
//   - push_valid only while !full; pop only while head_valid (as cache_fifo)
module cache_bfifo #(
    parameter int unsigned WIDTH = 8,
    parameter int unsigned DEPTH = 64,                      // >= 4
    localparam int unsigned L_CW = $clog2(DEPTH + 1),
    localparam int unsigned L_PW = $clog2(DEPTH)
)(
    input  logic             aclk,
    input  logic             aresetn,

    input  logic             push_valid,
    input  logic [WIDTH-1:0] push_data,
    output logic             full,

    output logic             head_valid,
    output logic [WIDTH-1:0] head_data,
    input  logic             pop,

    output logic [L_CW-1:0]  count,
    output logic [L_CW-1:0]  count_next
);

    // ---------------------------------------------------------
    // Storage (BRAM, read latency 2)
    // ---------------------------------------------------------
    logic [L_PW-1:0]   wr_ptr_q, rd_ptr_q;
    logic [WIDTH-1:0]  doutb;

    xpm_memory_sdpram #(
        .ADDR_WIDTH_A        (L_PW),
        .ADDR_WIDTH_B        (L_PW),
        .AUTO_SLEEP_TIME     (0),
        .BYTE_WRITE_WIDTH_A  (WIDTH),
        .CASCADE_HEIGHT      (0),
        .CLOCKING_MODE       ("common_clock"),
        .ECC_MODE            ("no_ecc"),
        .MEMORY_INIT_FILE    ("none"),
        .MEMORY_INIT_PARAM   ("0"),
        .MEMORY_OPTIMIZATION ("true"),
        .MEMORY_PRIMITIVE    ("block"),
        .MEMORY_SIZE         (WIDTH * DEPTH),
        .MESSAGE_CONTROL     (0),
        .READ_DATA_WIDTH_B   (WIDTH),
        .READ_LATENCY_B      (2),
        .READ_RESET_VALUE_B  ("0"),
        .RST_MODE_A          ("SYNC"),
        .RST_MODE_B          ("SYNC"),
        .SIM_ASSERT_CHK      (0),
        .USE_EMBEDDED_CONSTRAINT (0),
        .USE_MEM_INIT        (1),
        .USE_MEM_INIT_MMI    (0),
        .WAKEUP_TIME         ("disable_sleep"),
        .WRITE_DATA_WIDTH_A  (WIDTH),
        .WRITE_MODE_B        ("no_change"),
        .WRITE_PROTECT       (1)
    ) xpm_memory_sdpram_inst (
        .dbiterrb       (),
        .doutb          (doutb),
        .sbiterrb       (),
        .addra          (wr_ptr_q),
        .addrb          (rd_ptr_q),
        .clka           (aclk),
        .clkb           (aclk),
        .dina           (push_data),
        .ena            (1'b1),
        .enb            (1'b1),
        .injectdbiterra (1'b0),
        .injectsbiterra (1'b0),
        .regceb         (1'b1),
        .rstb           (1'b0),
        .sleep          (1'b0),
        .wea            (push_valid)
    );

    // ---------------------------------------------------------
    // Control
    // ---------------------------------------------------------
    logic [L_CW-1:0] mem_avail_q;          // entries in the ring not yet read
    logic [1:0]      v_q;                  // v_q[0]: read issued last cycle; v_q[1]: issued two cycles ago (doutb valid)
    logic [1:0]      ob_cnt_q;             // output buffer entries (0..3)
    logic [L_CW-1:0] count_q;
    logic            full_q;
    logic [WIDTH-1:0] ob_q [3];
    logic [WIDTH-1:0] ob_nx [3];
    logic            issue, arrive;
    logic [1:0]      outstanding, ob_nx_cnt;
    logic            pop_i;

    assign pop_i       = pop;
    assign outstanding = ob_cnt_q + {1'b0, v_q[0]} + {1'b0, v_q[1]};
    assign issue       = (mem_avail_q != '0) && ((outstanding - {1'b0, pop_i}) <= 2'd2);
    assign arrive      = v_q[1];

    always_comb begin : count_nxt
        count_next = count_q;
        if (push_valid && !pop_i) count_next = count_q + L_CW'(1);
        if (!push_valid && pop_i) count_next = count_q - L_CW'(1);
    end

    always_ff @(posedge aclk) begin : ctrl
        if (!aresetn) begin
            wr_ptr_q    <= '0;
            rd_ptr_q    <= '0;
            mem_avail_q <= '0;
            v_q         <= '0;
            ob_cnt_q    <= '0;
            count_q     <= '0;
            full_q      <= 1'b0;
        end else begin
            if (push_valid) wr_ptr_q <= (wr_ptr_q == L_PW'(DEPTH - 1)) ? '0 : wr_ptr_q + L_PW'(1);
            if (issue)      rd_ptr_q <= (rd_ptr_q == L_PW'(DEPTH - 1)) ? '0 : rd_ptr_q + L_PW'(1);
            mem_avail_q <= mem_avail_q + L_CW'(push_valid) - L_CW'(issue);
            v_q         <= {v_q[0], issue};
            ob_cnt_q    <= ob_nx_cnt;
            count_q     <= count_next;
            full_q      <= (count_next == L_CW'(DEPTH));
        end
    end

    // output buffer: pop shifts, arrival is appended at the first free slot
    always_comb begin : ob_next
        for (int i = 0; i < 2; i++) ob_nx[i] = pop_i ? ob_q[i+1] : ob_q[i];
        ob_nx[2] = ob_q[2];
        ob_nx_cnt = ob_cnt_q - 2'(pop_i);
        if (arrive) begin
            ob_nx[ob_nx_cnt] = doutb;
            ob_nx_cnt = ob_nx_cnt + 2'd1;
        end
    end

    always_ff @(posedge aclk) begin : ob_data
        for (int i = 0; i < 3; i++) ob_q[i] <= ob_nx[i];
    end

    assign full       = full_q;
    assign head_valid = (ob_cnt_q != 2'd0);
    assign head_data  = ob_q[0];
    assign count      = count_q;

`ifndef SYNTHESIS
    a_no_push_full:  assert property (@(posedge aclk) disable iff (!aresetn) push_valid |-> !full_q);
    a_no_pop_empty:  assert property (@(posedge aclk) disable iff (!aresetn) pop |-> head_valid);
    a_outstanding:   assert property (@(posedge aclk) disable iff (!aresetn) (outstanding <= 2'd3));
    a_count_bound:   assert property (@(posedge aclk) disable iff (!aresetn) (count_q <= L_CW'(DEPTH)));
`endif

endmodule

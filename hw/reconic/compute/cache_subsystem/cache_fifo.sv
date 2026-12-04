`timescale 1ns / 1ps

// First-word-fall-through FIFO with a registered head, LUTRAM body.
//   - push_valid must only be asserted while full is 0 (the caller owns the handshake)
//   - pop must only be asserted while head_valid is 1
//   - full is registered (exact: set when the entry count after this cycle equals DEPTH)
//   - capacity is DEPTH entries (the head register is a copy of the oldest entry)
//   - a push into an empty FIFO shows at the head the next cycle; a pop loads the next head in the same edge
//   - the body and the head data are not reset
module cache_fifo #(
    parameter int unsigned WIDTH = 8,
    parameter int unsigned DEPTH = 4,                       // >= 2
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

    output logic [L_CW-1:0]  count,        // entries stored (head included)
    output logic [L_CW-1:0]  count_next    // entries after this cycle (combinational)
);

    (* ram_style = "distributed" *) logic [WIDTH-1:0] mem [DEPTH];

    logic [L_PW-1:0] wr_ptr_q;      // next slot to write
    logic [L_PW-1:0] nxt_ptr_q;     // slot after the head's
    logic [L_CW-1:0] count_q;
    logic            full_q;
    logic            head_v_q;
    logic [WIDTH-1:0] head_q;
    logic            has_next;
    logic            load_head;

    assign has_next  = (count_q >= L_CW'(2));
    assign load_head = !head_v_q || pop;

    always_comb begin : count_nxt
        count_next = count_q;
        if (push_valid && !pop) count_next = count_q + L_CW'(1);
        if (!push_valid && pop) count_next = count_q - L_CW'(1);
    end

    always_ff @(posedge aclk) begin : ctrl
        if (!aresetn) begin
            wr_ptr_q  <= '0;
            nxt_ptr_q <= L_PW'(1);
            count_q   <= '0;
            full_q    <= 1'b0;
            head_v_q  <= 1'b0;
        end else begin
            count_q <= count_next;
            full_q  <= (count_next == L_CW'(DEPTH));
            if (push_valid) wr_ptr_q  <= (wr_ptr_q  == L_PW'(DEPTH - 1)) ? '0 : wr_ptr_q + L_PW'(1);
            if (pop)        nxt_ptr_q <= (nxt_ptr_q == L_PW'(DEPTH - 1)) ? '0 : nxt_ptr_q + L_PW'(1);
            if (load_head)  head_v_q  <= has_next || push_valid;
        end
    end

    always_ff @(posedge aclk) begin : body
        if (push_valid) mem[wr_ptr_q] <= push_data;
    end

    always_ff @(posedge aclk) begin : head_data_reg
        if (load_head) head_q <= has_next ? mem[nxt_ptr_q] : push_data;
    end

    assign full       = full_q;
    assign head_valid = head_v_q;
    assign head_data  = head_q;
    assign count      = count_q;

`ifndef SYNTHESIS
    a_no_push_full: assert property (@(posedge aclk) disable iff (!aresetn) push_valid |-> !full_q);
    a_no_pop_empty: assert property (@(posedge aclk) disable iff (!aresetn) pop |-> head_v_q);
`endif

endmodule

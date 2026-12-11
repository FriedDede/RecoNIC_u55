`timescale 1ns / 1ps

// In-order queue of the OOO scheduler (doc/uarch_cache_v3.md §7.1): FWFT with a registered head, LUTRAM body.
//   - push_v only while !full; pop only while head_v
//   - full and empty are registered and exact
//   - head_idx: body slot of the head; wr_idx: slot the next push writes; tail_idx: slot of the last push
//   - a push into an empty queue shows at the head the next cycle; a pop loads the next head in the same edge
//   - the body and the head register are not reset
module cache_oq #(
    parameter int unsigned WIDTH = 8,
    parameter int unsigned DEPTH = 8,                       // power of two, >= 2
    localparam int unsigned L_CW = $clog2(DEPTH + 1),
    localparam int unsigned L_PW = $clog2(DEPTH)
)(
    input  logic               aclk,
    input  logic               aresetn,

    input  logic               push_v,
    input  logic [WIDTH-1:0]   push_d,
    input  logic               pop,

    output logic               head_v,
    output logic [WIDTH-1:0]   head_d,
    output logic [L_PW-1:0]    head_idx,
    output logic [L_PW-1:0]    wr_idx,
    output logic [L_PW-1:0]    tail_idx,
    output logic               full,
    output logic               empty,
    output logic [L_CW-1:0]    count
);

    (* ram_style = "distributed" *) logic [WIDTH-1:0] mem [DEPTH];

    logic [L_PW-1:0] wr_ptr_q, rd_ptr_q, tail_q;
    logic [L_CW-1:0] cnt_q, cnt_d;
    logic            full_q, head_v_q;
    logic [WIDTH-1:0] head_q;
    logic            has_next, load_head;

    assign has_next  = (cnt_q >= L_CW'(2));
    assign load_head = !head_v_q || pop;

    always_comb begin : count_nxt
        cnt_d = cnt_q;
        if (push_v && !pop) cnt_d = cnt_q + L_CW'(1);
        if (!push_v && pop) cnt_d = cnt_q - L_CW'(1);
    end

    always_ff @(posedge aclk) begin : ctrl
        if (!aresetn) begin
            wr_ptr_q <= '0;
            rd_ptr_q <= '0;
            cnt_q    <= '0;
            full_q   <= 1'b0;
            head_v_q <= 1'b0;
        end else begin
            cnt_q  <= cnt_d;
            full_q <= (cnt_d == L_CW'(DEPTH));
            if (push_v) wr_ptr_q <= wr_ptr_q + L_PW'(1);
            if (pop)    rd_ptr_q <= rd_ptr_q + L_PW'(1);
            if (load_head) head_v_q <= has_next || push_v;
        end
    end

    always_ff @(posedge aclk) begin : body
        if (push_v) mem[wr_ptr_q] <= push_d;
        if (push_v) tail_q <= wr_ptr_q;
    end

    always_ff @(posedge aclk) begin : head_reg
        if (load_head) head_q <= has_next ? mem[rd_ptr_q + L_PW'(1)] : push_d;
    end

    assign head_v   = head_v_q;
    assign head_d   = head_q;
    assign head_idx = rd_ptr_q;
    assign wr_idx   = wr_ptr_q;
    assign tail_idx = tail_q;
    assign full     = full_q;
    assign empty    = !head_v_q;
    assign count    = cnt_q;

`ifndef SYNTHESIS
    a_oq_no_push_full: assert property (@(posedge aclk) disable iff (!aresetn) push_v |-> !full_q);
    a_oq_no_pop_empty: assert property (@(posedge aclk) disable iff (!aresetn) pop |-> head_v_q);
`endif

endmodule

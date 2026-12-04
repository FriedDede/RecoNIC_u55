`timescale 1ns / 1ps

// W buffer of the cache: all W beats of a burst are buffered before its AW is looked up.
//   - W FIFO: D_W beats x (wdata + wstrb), LUTRAM, registered FWFT head, wready = !full
//   - winfo FIFO: one bit per complete burst, all_full = every strobe of every beat set
//   - burst_avail: at least one complete burst is buffered (registered, exact after a pop)
//   - the filter pops winfo once per accepted write; cache_exec pops the W FIFO per written beat
module cache_wbuf #(
    parameter int unsigned DATA_WIDTH = 512,
    parameter int unsigned D_W        = 64
)(
    input  logic                    aclk,
    input  logic                    aresetn,

    // client W channel
    input  logic [DATA_WIDTH-1:0]   s_axi_wdata,
    input  logic [DATA_WIDTH/8-1:0] s_axi_wstrb,
    input  logic                    s_axi_wlast,
    input  logic                    s_axi_wvalid,
    output logic                    s_axi_wready,

    // filter (S0)
    output logic                    burst_avail,
    output logic                    burst_full_head,
    input  logic                    burst_pop,

    // executor
    output logic                    w_valid,
    output logic [DATA_WIDTH-1:0]   w_data,
    output logic [DATA_WIDTH/8-1:0] w_strb,
    input  logic                    w_pop
);

    localparam int unsigned L_WW = DATA_WIDTH + DATA_WIDTH / 8;

    logic            wfifo_full, wfifo_hv;
    logic [L_WW-1:0] wfifo_head;
    logic            winfo_full, winfo_hv, winfo_head;
    logic [$clog2(D_W+1)-1:0] winfo_cnt, winfo_cnt_nxt;
    logic            w_hs;
    logic            acc_all_q;          // AND of all strobes of the burst so far
    logic            acc_all_d;
    logic            burst_avail_q;

    assign s_axi_wready = !wfifo_full && !winfo_full;
    assign w_hs         = s_axi_wvalid && s_axi_wready;
    assign acc_all_d    = acc_all_q && (&s_axi_wstrb);

    cache_fifo #(.WIDTH(L_WW), .DEPTH(D_W)) w_fifo_inst (
        .aclk, .aresetn,
        .push_valid(w_hs), .push_data({s_axi_wstrb, s_axi_wdata}), .full(wfifo_full),
        .head_valid(wfifo_hv), .head_data(wfifo_head), .pop(w_pop),
        .count(), .count_next()
    );

    cache_fifo #(.WIDTH(1), .DEPTH(D_W)) winfo_fifo_inst (
        .aclk, .aresetn,
        .push_valid(w_hs && s_axi_wlast), .push_data(acc_all_d), .full(winfo_full),
        .head_valid(winfo_hv), .head_data(winfo_head), .pop(burst_pop),
        .count(winfo_cnt), .count_next(winfo_cnt_nxt)
    );

    always_ff @(posedge aclk) begin : burst_state
        if (!aresetn) begin
            acc_all_q     <= 1'b1;
            burst_avail_q <= 1'b0;
        end else begin
            if (w_hs) acc_all_q <= s_axi_wlast ? 1'b1 : acc_all_d;
            burst_avail_q <= (winfo_cnt_nxt != '0);
        end
    end

    assign burst_avail     = burst_avail_q;
    assign burst_full_head = winfo_head;
    assign w_valid         = wfifo_hv;
    assign {w_strb, w_data} = wfifo_head;

`ifndef SYNTHESIS
    a_burst_pop_avail: assert property (@(posedge aclk) disable iff (!aresetn) burst_pop |-> burst_avail_q && winfo_hv);
`endif

endmodule

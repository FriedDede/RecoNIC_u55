`timescale 1ns / 1ps

// W buffer of the cache: all W beats of a burst are buffered before its AW is looked up.
//   - W FIFO: D_W beats x (wdata + wstrb), LUTRAM, registered FWFT head, wready = !full
//   - winfo FIFO: one bit per complete burst, all_full = every strobe of every beat set
//   - burst_avail: at least one complete burst is buffered (registered, exact after a pop)
//   - the filter pops winfo once per accepted write; cache_exec pops the W FIFO per written beat
module cache_wbuf #(
    parameter int unsigned DATA_WIDTH = 512,
    parameter int unsigned D_W        = 64,
    parameter bit          OOO_EN     = 1'b0,             // 1: per-slot W buffer (doc/uarch_cache_v3.md §4)
    parameter int unsigned BPL        = 1,                // beats per line (OOO slot size)
    parameter int unsigned SLOT_W     = 1,                // slot index width (OOO), = clog2(N_WR)
    parameter int unsigned BBW        = 1                 // beat index width (OOO), = cache_ooo_pkg::f_bb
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
    input  logic                    w_pop,

    // OOO only (tied off in v2): slot of the burst at the winfo head, per-slot read, slot release
    output logic [SLOT_W-1:0]       burst_slot,
    input  logic [SLOT_W-1:0]       rd_slot,
    input  logic [BBW-1:0]          rd_beat,
    output logic [DATA_WIDTH-1:0]   rd_data,
    output logic [DATA_WIDTH/8-1:0] rd_strb,
    input  logic                    slot_free,
    input  logic [SLOT_W-1:0]       slot_free_id
);

    generate
    if (OOO_EN) begin : gen_ooo
    // ---------------------------------------------------------
        // OOO: per-slot W buffer. A slot holds one child burst (<= BPL beats); the W lane has no ID, so the
        // k-th complete burst is the k-th AW. winfo carries {slot, all_full} per complete burst.
        // ---------------------------------------------------------
        localparam int unsigned L_NS  = D_W / BPL;                       // slots (= N_WR)
        localparam int unsigned L_MW  = DATA_WIDTH + DATA_WIDTH / 8;
        localparam int unsigned L_MA  = $clog2(L_NS * BPL) > 0 ? $clog2(L_NS * BPL) : 1;
        localparam int unsigned L_CNTW = $clog2(BPL + 1);
    
        (* ram_style = "distributed" *) logic [L_MW-1:0] smem [L_NS * BPL];
        logic [L_NS-1:0]       slot_busy_q, slot_set, slot_clr, slot_busy_nx;
        logic                  inprog_q;                 // a child burst is being written
        logic [SLOT_W-1:0]     wslot_q, alloc_slot, cur_slot;
        logic                  alloc_ok;
        logic [L_CNTW-1:0]     wcnt_q;
        logic                  w_hs_o, all_full_d;
        logic                  acc_all_o_q;
        logic [SLOT_W:0]       winfo_in;
        logic [SLOT_W:0]       winfo_out;
        logic                  winfo_full_o, winfo_hv_o;
        logic [$clog2(L_NS+1)-1:0] winfo_cnt_o, winfo_cnt_nxt_o;
        logic                  burst_avail_o_q;
        logic [L_MA-1:0]       wr_addr, rd_addr;
        logic [L_MW-1:0]       rd_word;
    
        always_comb begin : alloc_lowest_free
            alloc_slot = '0;
            alloc_ok   = 1'b0;
            for (int s = L_NS - 1; s >= 0; s--) begin
                if (!slot_busy_q[s]) begin
                    alloc_slot = SLOT_W'(s);
                    alloc_ok   = 1'b1;
                end
            end
        end
    
        assign cur_slot = inprog_q ? wslot_q : alloc_slot;
        assign s_axi_wready = inprog_q || alloc_ok;
        assign w_hs_o       = s_axi_wvalid && s_axi_wready;
        assign all_full_d   = acc_all_o_q && (&s_axi_wstrb);
    
        always_ff @(posedge aclk) begin : ooo_w_state
            if (!aresetn) begin
                inprog_q    <= 1'b0;
                wcnt_q      <= '0;
                wslot_q     <= '0;
                acc_all_o_q <= 1'b1;
            end else if (w_hs_o) begin
                if (!inprog_q) wslot_q <= alloc_slot;
                wcnt_q      <= s_axi_wlast ? '0 : (wcnt_q + L_CNTW'(1));
                inprog_q    <= !s_axi_wlast;
                acc_all_o_q <= s_axi_wlast ? 1'b1 : all_full_d;
            end
        end
    
        assign wr_addr = L_MA'(cur_slot) * L_MA'(BPL) + L_MA'(wcnt_q);
    
        always_ff @(posedge aclk) begin : ooo_w_mem
            if (w_hs_o) smem[wr_addr] <= {s_axi_wstrb, s_axi_wdata};
        end
    
        assign rd_addr = L_MA'(rd_slot) * L_MA'(BPL) + L_MA'(rd_beat);
        assign rd_word = smem[rd_addr];
        assign rd_data = rd_word[DATA_WIDTH-1:0];
        assign rd_strb = rd_word[L_MW-1 -: DATA_WIDTH/8];
    
        // slot busy: set at the first beat of a child (allocation), cleared at the last W read (slot_free)
        always_comb begin : slot_sets
            slot_set = '0;
            slot_clr = '0;
            if (w_hs_o && !inprog_q) slot_set[alloc_slot] = 1'b1;
            if (slot_free)           slot_clr[slot_free_id] = 1'b1;
            slot_busy_nx = (slot_busy_q | slot_set) & ~slot_clr;
        end
    
        always_ff @(posedge aclk) begin : ooo_busy
            if (!aresetn) slot_busy_q <= '0;
            else          slot_busy_q <= slot_busy_nx;
        end
    
        assign winfo_in = {cur_slot, all_full_d};
    
        cache_fifo #(.WIDTH(SLOT_W + 1), .DEPTH(L_NS)) winfo_ooo_inst (
            .aclk, .aresetn,
            .push_valid(w_hs_o && s_axi_wlast), .push_data(winfo_in), .full(winfo_full_o),
            .head_valid(winfo_hv_o), .head_data(winfo_out), .pop(burst_pop),
            .count(winfo_cnt_o), .count_next(winfo_cnt_nxt_o)
        );
    
        always_ff @(posedge aclk) begin : ooo_burst_state
            if (!aresetn) burst_avail_o_q <= 1'b0;
            else          burst_avail_o_q <= (winfo_cnt_nxt_o != '0);
        end
    
        assign burst_slot      = winfo_out[SLOT_W:1];
        assign burst_full_head = winfo_out[0];
        assign burst_avail     = burst_avail_o_q;
        assign w_valid         = 1'b0;
        assign w_data          = '0;
        assign w_strb          = '0;
        end else begin : gen_v2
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

    end
    endgenerate

`ifndef SYNTHESIS
    a_burst_pop_avail: assert property (@(posedge aclk) disable iff (!aresetn) burst_pop |-> burst_avail);
`endif

endmodule

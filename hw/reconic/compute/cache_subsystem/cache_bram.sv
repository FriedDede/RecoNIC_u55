`timescale 1ns / 1ps

`include "axi_assign.svh"
`include "axi_typedef.svh"

// AXI4 slave backed by a single-cycle-latency inferred Block RAM.
// The AXI protocol handling (bursts, IDs, responses) is delegated to
// axi_to_mem_intf (open-nic-shell/src/axi_pulp/src/axi_to_mem.sv); this
// module only has to implement the plain memory array behind it.
module rtl_bram #(
    parameter ADDR_WIDTH       = 40,  // width of the connected AXI_BUS address
    parameter CACHE_ADDR_WIDTH = 34,  // OFFSET_BITS + INDEX_BITS: the only
                                       // address bits actually backed by
                                       // storage. Bits above this (the cache
                                       // filter's tag) are never driven
                                       // non-zero by cache_filter/page_mover
                                       // and are ignored here.
    parameter DATA_WIDTH       = 512,
    parameter ID_WIDTH         = 4,
    parameter int unsigned CLR_WORDS = 0  // > 0: after reset, words 0..CLR_WORDS-1 are zeroed
                                           // (CLR_WORDS cycles) and the memory port stalls
                                           // (mem_gnt = 0) until done. 0: nothing generated.
)(
    input  logic aclk,
    input  logic aresetn,

    AXI_BUS.Slave slv
);

    localparam int BANK_BYTES    = DATA_WIDTH/8;
    localparam int BANK_ADDR_LSB = $clog2(BANK_BYTES);
    localparam int NUM_WORDS     = 1 << (CACHE_ADDR_WIDTH - BANK_ADDR_LSB);

    localparam int unsigned L_CLR_IDX_W = (CLR_WORDS > 1) ? $clog2(CLR_WORDS) : 1;

    logic                  mem_req, mem_gnt, mem_we, mem_rvalid;
    logic                  clr_busy_q;                 // clear walk running (always 0 if CLR_WORDS = 0)
    logic [L_CLR_IDX_W-1:0] clr_idx_q;
    logic [ADDR_WIDTH-1:0] mem_addr;
    logic [DATA_WIDTH-1:0] mem_wdata, mem_rdata;
    logic [BANK_BYTES-1:0] mem_strb;

    axi_to_mem_intf #(
        .ADDR_WIDTH (ADDR_WIDTH),
        .DATA_WIDTH (DATA_WIDTH),
        .ID_WIDTH   (ID_WIDTH),
        .USER_WIDTH (1),
        .NUM_BANKS  (1),
        .BUF_DEPTH  (1)  // matches the 1-cycle read latency of the BRAM below
    ) axi_to_mem_instance (
        .clk_i        (aclk),
        .rst_ni       (aresetn),
        .busy_o       (),
        .slv          (slv),
        .mem_req_o    (mem_req),
        .mem_gnt_i    (mem_gnt),
        .mem_addr_o   (mem_addr),
        .mem_wdata_o  (mem_wdata),
        .mem_strb_o   (mem_strb),
        .mem_atop_o   (),
        .mem_we_o     (mem_we),
        .mem_rvalid_i (mem_rvalid),
        .mem_rdata_i  (mem_rdata)
    );

    // A plain single-port BRAM never stalls a request, except while the
    // clear walk owns the port (CLR_WORDS > 0).
    assign mem_gnt = !clr_busy_q;

    if (CLR_WORDS > 0) begin : gen_clr
        // From reset release, zero words 0..CLR_WORDS-1 one per cycle through
        // the single memory port; requests are stalled (not lost) meanwhile.
        always_ff @(posedge aclk) begin
            if (!aresetn) begin
                clr_busy_q <= 1'b1;
                clr_idx_q  <= '0;
            end else if (clr_busy_q) begin
                if (clr_idx_q == L_CLR_IDX_W'(CLR_WORDS - 1)) clr_busy_q <= 1'b0;
                else                                          clr_idx_q  <= clr_idx_q + 1'b1;
            end
        end
    end else begin : gen_no_clr
        assign clr_busy_q = 1'b0;
        assign clr_idx_q  = '0;
    end

    // Zero at power-up, as the FPGA block RAM (Vivado maps it to the BRAM init
    // values). Without it the simulation reads X until the first write: the
    // compute engine firmware polls the desc_mem status word before the host
    // writes it, and an X status is taken as a start command. A declaration
    // initializer, not an initial block: mem is driven only by the always_ff.
    (* ram_style = "block" *) logic [DATA_WIDTH-1:0] mem [NUM_WORDS-1:0] = '{default: '0};
    logic [CACHE_ADDR_WIDTH-BANK_ADDR_LSB-1:0] mem_word_addr;
    assign mem_word_addr = clr_busy_q ? (CACHE_ADDR_WIDTH-BANK_ADDR_LSB)'(clr_idx_q)
                                      : mem_addr[CACHE_ADDR_WIDTH-1:BANK_ADDR_LSB];

    // port operations: the clear walk writes zero with all strobes; an AXI
    // request is only an operation when granted
    logic                  axi_we, axi_re;
    logic [DATA_WIDTH-1:0] port_wdata;
    logic [BANK_BYTES-1:0] port_strb;
    assign axi_we     = mem_req && mem_gnt && mem_we;
    assign axi_re     = mem_req && mem_gnt && !mem_we;
    assign port_wdata = clr_busy_q ? '0 : mem_wdata;
    assign port_strb  = clr_busy_q ? '1 : mem_strb;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            mem_rvalid <= 1'b0;
        end else begin
            // a granted request completes next cycle
            mem_rvalid <= mem_req && mem_gnt;
        end
    end

    // Storage and read port: no reset, so the array maps to block RAM with
    // aresetn out of its enables (axi_to_mem issues no request in reset)
    always_ff @(posedge aclk) begin
        if (clr_busy_q || axi_we) begin
            for (int i = 0; i < BANK_BYTES; i++) begin
                if (port_strb[i]) mem[mem_word_addr][8*i +: 8] <= port_wdata[8*i +: 8];
            end
        end else if (axi_re) begin
            mem_rdata <= mem[mem_word_addr];
        end
    end

`ifndef SYNTHESIS
    // a response only follows a granted request
    a_rvalid_after_gnt: assert property (@(posedge aclk) disable iff (!aresetn)
        mem_rvalid |-> $past(mem_req && mem_gnt));

    // the clear walk leaves the words zero
    if (CLR_WORDS > 0) begin : gen_clr_chk
        always @(posedge aclk) begin
            if (aresetn && $fell(clr_busy_q)) begin
                for (int w = 0; w < CLR_WORDS; w++)
                    assert (mem[w] == '0) else $error("rtl_bram: mem[%0d] = %h after the clear walk", w, mem[w]);
            end
        end
    end
`endif

endmodule

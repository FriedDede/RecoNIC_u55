`timescale 1ns/1ps
`include "axi_assign.svh"
`include "axi_typedef.svh"
`include "hbm_axi.svh"

module dpa_wrapper
  import axi_pkg::*;
  import dpa_pkg::*;
  import metadata_pkg::*;
# (
  parameter int unsigned N_LANES = dpa_pkg::N_LANES,
  parameter AXIL_ADDR_WIDTH  = 12,
  parameter AXIL_DATA_WIDTH  = 32,
  parameter AXIS_DATA_WIDTH  = 512,
  parameter AXIS_KEEP_WIDTH  = 64
) (
  // register control interface
  input         s_axil_awvalid,
  input  [31:0] s_axil_awaddr,
  output        s_axil_awready,
  input         s_axil_wvalid,
  input  [31:0] s_axil_wdata,
  output        s_axil_wready,
  output        s_axil_bvalid,
  output  [1:0] s_axil_bresp,
  input         s_axil_bready,
  input         s_axil_arvalid,
  input  [31:0] s_axil_araddr,
  output        s_axil_arready,
  output        s_axil_rvalid,
  output [31:0] s_axil_rdata,
  output  [1:0] s_axil_rresp,
  input         s_axil_rready,
  
   // master AXI interface for device memory access
  AXI_BUS.Master m_axi_dram [N_LANES -1 : 0],

  // packet stream from the RX pipeline (axis_aclk), tuser_size = packet bytes (first beat)
  input                          s_axis_rx_tvalid,
  input  [AXIS_DATA_WIDTH-1:0]   s_axis_rx_tdata,
  input  [AXIS_KEEP_WIDTH-1:0]   s_axis_rx_tkeep,
  input                          s_axis_rx_tlast,
  input  [15:0]                  s_axis_rx_tuser_size,
  output                         s_axis_rx_tready,

  // packet stream to the TX path (axis_aclk)
  output                         m_axis_tx_tvalid,
  output [AXIS_DATA_WIDTH-1:0]   m_axis_tx_tdata,
  output [AXIS_KEEP_WIDTH-1:0]   m_axis_tx_tkeep,
  output                         m_axis_tx_tlast,
  output [15:0]                  m_axis_tx_tuser_size,
  input                          m_axis_tx_tready,
 
  input          axil_aclk,
  input          axil_rstn,
  input          axis_aclk,
  input          axis_rstn
);

// -----------------------------------------------------------------------------------------------------------------------------------------
// AXIL ROUTING: host -> lanes
// reconic_address_map subtracts the CL base (BAR2 0x410000), so s_axil_*addr is the offset in the CL
// space. The crossbar forwards a 64 KB window here (offsets 0x0000-0xFFFF). Each lane owns a 4 KB
// window (dpa_pkg::DESC_MEM_ADDR_WIDTH):
//   lane i : offset [i * 0x1000, i * 0x1000 + 0xFFF]  ->  BAR2 0x410000 + i * 0x1000
// The window index (offset >> DESC_MEM_ADDR_WIDTH) picks the demux port; offsets past the last lane go
// to port N_LANES, which answers DECERR. Lanes see only the in-window offset, starting at 0.
// -----------------------------------------------------------------------------------------------------------------------------------------

localparam int unsigned LANE_W     = dpa_pkg::DESC_MEM_ADDR_WIDTH;
localparam int unsigned N_DEMUX    = N_LANES + 1;          // lanes + DECERR port
localparam int unsigned DEMUX_SEL_W = $clog2(N_DEMUX);
localparam int unsigned ERR_PORT   = N_LANES;

typedef logic [DEMUX_SEL_W-1:0] demux_sel_t;

function automatic demux_sel_t lane_sel(input logic [31:0] offset);
  logic [31-LANE_W:0] idx;
  idx = offset[31:LANE_W];
  return (idx < N_LANES) ? demux_sel_t'(idx) : demux_sel_t'(ERR_PORT);
endfunction

demux_sel_t slv_aw_select_i, slv_ar_select_i;
assign slv_aw_select_i = lane_sel(s_axil_awaddr);
assign slv_ar_select_i = lane_sel(s_axil_araddr);

AXI_LITE #(
  .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth ),
  .AXI_DATA_WIDTH ( AXIL_DATA_WIDTH       )
) axil_ctrl_in();

AXI_LITE #(
  .AXI_ADDR_WIDTH ( dpa_pkg::ce_AddrWidth ),
  .AXI_DATA_WIDTH ( AXIL_DATA_WIDTH       )
) axil_ctrl [N_DEMUX-1:0]();

// flat s_axil ports -> AXI_LITE interface, window index cleared
assign axil_ctrl_in.aw_addr  = dpa_pkg::ce_AddrWidth'(s_axil_awaddr[LANE_W-1:0]);
assign axil_ctrl_in.aw_prot  = '0;
assign axil_ctrl_in.aw_valid = s_axil_awvalid;
assign s_axil_awready        = axil_ctrl_in.aw_ready;

assign axil_ctrl_in.w_data   = s_axil_wdata;
assign axil_ctrl_in.w_strb   = '1; // s_axil carries no wstrb: full-word writes
assign axil_ctrl_in.w_valid  = s_axil_wvalid;
assign s_axil_wready         = axil_ctrl_in.w_ready;

assign s_axil_bresp          = axil_ctrl_in.b_resp;
assign s_axil_bvalid         = axil_ctrl_in.b_valid;
assign axil_ctrl_in.b_ready  = s_axil_bready;

assign axil_ctrl_in.ar_addr  = dpa_pkg::ce_AddrWidth'(s_axil_araddr[LANE_W-1:0]);
assign axil_ctrl_in.ar_prot  = '0;
assign axil_ctrl_in.ar_valid = s_axil_arvalid;
assign s_axil_arready        = axil_ctrl_in.ar_ready;

assign s_axil_rdata          = axil_ctrl_in.r_data;
assign s_axil_rresp          = axil_ctrl_in.r_resp;
assign s_axil_rvalid         = axil_ctrl_in.r_valid;
assign axil_ctrl_in.r_ready  = s_axil_rready;

// select comes straight from the s_axil address, which AXI keeps stable while *valid is high
axi_lite_demux_intf #(
    .AxiAddrWidth   ( dpa_pkg::ce_AddrWidth ),
    .AxiDataWidth   ( AXIL_DATA_WIDTH       ),
    .NoMstPorts     ( N_DEMUX               ),
    .MaxTrans       ( 2                     )  // default 0 trips the demux assertion
) axi_lite_demux_intf_instance (
    .clk_i           ( axil_aclk       ),
    .rst_ni          ( axil_rstn       ),
    .test_i          ( 1'b0            ),
    .slv_aw_select_i ( slv_aw_select_i ),
    .slv_ar_select_i ( slv_ar_select_i ),
    .slv             ( axil_ctrl_in    ),
    .mst             ( axil_ctrl       )
);

// DECERR responder for offsets past the last lane
logic err_aw_q, err_w_q, err_b_q, err_r_q;

assign axil_ctrl[ERR_PORT].aw_ready = ~err_aw_q & ~err_b_q;
assign axil_ctrl[ERR_PORT].w_ready  = ~err_w_q  & ~err_b_q;
assign axil_ctrl[ERR_PORT].b_valid  = err_b_q;
assign axil_ctrl[ERR_PORT].b_resp   = axi_pkg::RESP_DECERR;
assign axil_ctrl[ERR_PORT].ar_ready = ~err_r_q;
assign axil_ctrl[ERR_PORT].r_valid  = err_r_q;
assign axil_ctrl[ERR_PORT].r_data   = '0;
assign axil_ctrl[ERR_PORT].r_resp   = axi_pkg::RESP_DECERR;

always_ff @(posedge axil_aclk or negedge axil_rstn) begin
  if (!axil_rstn) begin
    err_aw_q <= 1'b0;
    err_w_q  <= 1'b0;
    err_b_q  <= 1'b0;
    err_r_q  <= 1'b0;
  end else begin
    if (axil_ctrl[ERR_PORT].aw_valid && axil_ctrl[ERR_PORT].aw_ready) err_aw_q <= 1'b1;
    if (axil_ctrl[ERR_PORT].w_valid  && axil_ctrl[ERR_PORT].w_ready)  err_w_q  <= 1'b1;
    if (err_aw_q && err_w_q) begin
      err_aw_q <= 1'b0;
      err_w_q  <= 1'b0;
      err_b_q  <= 1'b1;
    end
    if (err_b_q && axil_ctrl[ERR_PORT].b_ready) err_b_q <= 1'b0;

    if (axil_ctrl[ERR_PORT].ar_valid && axil_ctrl[ERR_PORT].ar_ready) err_r_q <= 1'b1;
    if (err_r_q && axil_ctrl[ERR_PORT].r_ready)                       err_r_q <= 1'b0;
  end
end

initial begin
  assert (N_LANES >= 1 && N_LANES <= dpa_pkg::MAX_LANES)
    else $fatal(1, "dpa_wrapper: N_LANES=%0d, must be 1..%0d (64 KB CL window, 4 KB per lane)",
                N_LANES, dpa_pkg::MAX_LANES);
  assert (N_LANES <= dpa_pkg::MAX_HBM_LANES)
    else $fatal(1, "dpa_wrapper: N_LANES=%0d, at most %0d for now (one 2 GB HBM block per lane, first stack only)",
                N_LANES, dpa_pkg::MAX_HBM_LANES);
end

// per-lane stream, metadata and reset handshakes (router / arbiter side)
logic                       lane_rst_done [N_LANES];
logic                       rx_tvalid     [N_LANES];
logic [AXIS_DATA_WIDTH-1:0] rx_tdata      [N_LANES];
logic [AXIS_KEEP_WIDTH-1:0] rx_tkeep      [N_LANES];
logic                       rx_tlast      [N_LANES];
logic                       rx_tready     [N_LANES];
st_metadata                 md            [N_LANES];
logic                       md_valid      [N_LANES];
logic                       md_ready      [N_LANES];
logic                       tx_tvalid     [N_LANES];
logic [AXIS_DATA_WIDTH-1:0] tx_tdata      [N_LANES];
logic [AXIS_KEEP_WIDTH-1:0] tx_tkeep      [N_LANES];
logic                       tx_tlast      [N_LANES];
logic [15:0]                tx_tuser_size [N_LANES];
logic                       tx_tready     [N_LANES];

initial begin
  assert (AXIS_DATA_WIDTH == 512 && AXIS_KEEP_WIDTH == 64)
    else $fatal(1, "dpa_wrapper: AXIS_DATA_WIDTH=%0d / AXIS_KEEP_WIDTH=%0d, must be 512 / 64", AXIS_DATA_WIDTH, AXIS_KEEP_WIDTH);
end

dpa_rx_router #(
  .N_LANES         (N_LANES),
  .AXIS_DATA_WIDTH (AXIS_DATA_WIDTH),
  .AXIS_KEEP_WIDTH (AXIS_KEEP_WIDTH)
) rx_router_inst (
  .aclk              (axis_aclk),
  .aresetn           (axis_rstn),

  .s_axis_tvalid     (s_axis_rx_tvalid),
  .s_axis_tdata      (s_axis_rx_tdata),
  .s_axis_tkeep      (s_axis_rx_tkeep),
  .s_axis_tlast      (s_axis_rx_tlast),
  .s_axis_tuser_size (s_axis_rx_tuser_size),
  .s_axis_tready     (s_axis_rx_tready),

  .lane_rst_done     (lane_rst_done),

  .m_axis_tvalid     (rx_tvalid),
  .m_axis_tdata      (rx_tdata),
  .m_axis_tkeep      (rx_tkeep),
  .m_axis_tlast      (rx_tlast),
  .m_axis_tready     (rx_tready),

  .m_metadata        (md),
  .m_metadata_valid  (md_valid),
  .m_metadata_ready  (md_ready)
);

dpa_tx_arbiter #(
  .N_LANES         (N_LANES),
  .AXIS_DATA_WIDTH (AXIS_DATA_WIDTH),
  .AXIS_KEEP_WIDTH (AXIS_KEEP_WIDTH)
) tx_arbiter_inst (
  .aclk              (axis_aclk),
  .aresetn           (axis_rstn),

  .s_axis_tvalid     (tx_tvalid),
  .s_axis_tlast      (tx_tlast),
  .s_axis_tdata      (tx_tdata),
  .s_axis_tkeep      (tx_tkeep),
  .s_axis_tuser_size (tx_tuser_size),
  .s_axis_tready     (tx_tready),

  .m_axis_tvalid     (m_axis_tx_tvalid),
  .m_axis_tlast      (m_axis_tx_tlast),
  .m_axis_tready     (m_axis_tx_tready),
  .m_axis_tdata      (m_axis_tx_tdata),
  .m_axis_tkeep      (m_axis_tx_tkeep),
  .m_axis_tuser_size (m_axis_tx_tuser_size)
);

for (genvar i = 0; i < N_LANES; i++) begin : gen_lane
    dpa_lane #(
        .AXIL_ADDR_WIDTH(AXIL_ADDR_WIDTH),
        .AXIL_DATA_WIDTH(AXIL_DATA_WIDTH),
        .AXIS_DATA_WIDTH(AXIS_DATA_WIDTH),
        .AXIS_KEEP_WIDTH(AXIS_KEEP_WIDTH),
        .ENABLE_CACHE(dpa_pkg::ENABLE_CACHE),
        .LANE_ID(i)
    ) dpa_lane_instance (

        .s_axil_ctrl    (axil_ctrl[i]),
        .m_axim_dram    (m_axi_dram[i]),

        .s_axis_rx_tvalid     (rx_tvalid[i]),
        .s_axis_rx_tdata      (rx_tdata[i]),
        .s_axis_rx_tkeep      (rx_tkeep[i]),
        .s_axis_rx_tlast      (rx_tlast[i]),
        .s_axis_rx_tready     (rx_tready[i]),
        .metadata_in          (md[i]),
        .metadata_in_valid    (md_valid[i]),
        .metadata_in_ready    (md_ready[i]),

        .m_axis_tx_tvalid     (tx_tvalid[i]),
        .m_axis_tx_tdata      (tx_tdata[i]),
        .m_axis_tx_tkeep      (tx_tkeep[i]),
        .m_axis_tx_tlast      (tx_tlast[i]),
        .m_axis_tx_tuser_size (tx_tuser_size[i]),
        .m_axis_tx_tready     (tx_tready[i]),

        .lane_rst_done        (lane_rst_done[i]),

        .axil_aclk      (axil_aclk),
        .axil_rstn      (axil_rstn),
        .axis_aclk      (axis_aclk),
        .axis_rstn      (axis_rstn)
    );

end: gen_lane

endmodule : dpa_wrapper
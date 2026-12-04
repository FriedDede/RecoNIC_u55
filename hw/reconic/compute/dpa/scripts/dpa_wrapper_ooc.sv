// OOC implementation top (scripts/run_dpa_ooc_impl.sh): dpa_wrapper with the m_axi_dram AXI_BUS array flattened into plain
// ports, AXI_BUS parameters as in open_nic_shell.sv (64-bit address, cache_ss_pkg data/user widths, dpa_pkg::DramIdWidth). No logic.
module dpa_wrapper_ooc
  import dpa_pkg::*;
#(
  localparam int unsigned NL = dpa_pkg::N_LANES,
  localparam int unsigned AW = 64,
  localparam int unsigned DW = cache_ss_pkg::DataWidth,
  localparam int unsigned IW = dpa_pkg::DramIdWidth,
  localparam int unsigned UW = cache_ss_pkg::UserWidth
) (
  input         s_axil_awvalid, input [31:0] s_axil_awaddr, output s_axil_awready,
  input         s_axil_wvalid,  input [31:0] s_axil_wdata,  output s_axil_wready,
  output        s_axil_bvalid,  output [1:0] s_axil_bresp,  input  s_axil_bready,
  input         s_axil_arvalid, input [31:0] s_axil_araddr, output s_axil_arready,
  output        s_axil_rvalid,  output [31:0] s_axil_rdata, output [1:0] s_axil_rresp, input s_axil_rready,
  // m_axi_dram, flattened
  output [NL-1:0][IW-1:0] aw_id, output [NL-1:0][AW-1:0] aw_addr, output [NL-1:0][7:0] aw_len,
  output [NL-1:0][2:0] aw_size, output [NL-1:0][1:0] aw_burst, output [NL-1:0] aw_lock,
  output [NL-1:0][3:0] aw_cache, output [NL-1:0][2:0] aw_prot, output [NL-1:0][3:0] aw_qos,
  output [NL-1:0][3:0] aw_region, output [NL-1:0][5:0] aw_atop, output [NL-1:0][UW-1:0] aw_user,
  output [NL-1:0] aw_valid, input [NL-1:0] aw_ready,
  output [NL-1:0][DW-1:0] w_data, output [NL-1:0][DW/8-1:0] w_strb, output [NL-1:0] w_last,
  output [NL-1:0][UW-1:0] w_user, output [NL-1:0] w_valid, input [NL-1:0] w_ready,
  input [NL-1:0][IW-1:0] b_id, input [NL-1:0][1:0] b_resp, input [NL-1:0][UW-1:0] b_user,
  input [NL-1:0] b_valid, output [NL-1:0] b_ready,
  output [NL-1:0][IW-1:0] ar_id, output [NL-1:0][AW-1:0] ar_addr, output [NL-1:0][7:0] ar_len,
  output [NL-1:0][2:0] ar_size, output [NL-1:0][1:0] ar_burst, output [NL-1:0] ar_lock,
  output [NL-1:0][3:0] ar_cache, output [NL-1:0][2:0] ar_prot, output [NL-1:0][3:0] ar_qos,
  output [NL-1:0][3:0] ar_region, output [NL-1:0][UW-1:0] ar_user,
  output [NL-1:0] ar_valid, input [NL-1:0] ar_ready,
  input [NL-1:0][IW-1:0] r_id, input [NL-1:0][DW-1:0] r_data, input [NL-1:0][1:0] r_resp,
  input [NL-1:0] r_last, input [NL-1:0][UW-1:0] r_user, input [NL-1:0] r_valid, output [NL-1:0] r_ready,
  input          s_axis_rx_tvalid, input [511:0] s_axis_rx_tdata, input [63:0] s_axis_rx_tkeep,
  input          s_axis_rx_tlast,  input [15:0] s_axis_rx_tuser_size, output s_axis_rx_tready,
  output         m_axis_tx_tvalid, output [511:0] m_axis_tx_tdata, output [63:0] m_axis_tx_tkeep,
  output         m_axis_tx_tlast,  output [15:0] m_axis_tx_tuser_size, input m_axis_tx_tready,
  input axil_aclk, input axil_rstn, input axis_aclk, input axis_rstn
);
  AXI_BUS #(.AXI_ADDR_WIDTH(AW), .AXI_DATA_WIDTH(DW), .AXI_ID_WIDTH(IW), .AXI_USER_WIDTH(UW)) dram [NL-1:0] ();
  for (genvar i = 0; i < NL; i++) begin : g_l
    assign aw_id[i] = dram[i].aw_id;  assign aw_addr[i] = dram[i].aw_addr; assign aw_len[i] = dram[i].aw_len;
    assign aw_size[i] = dram[i].aw_size; assign aw_burst[i] = dram[i].aw_burst; assign aw_lock[i] = dram[i].aw_lock;
    assign aw_cache[i] = dram[i].aw_cache; assign aw_prot[i] = dram[i].aw_prot; assign aw_qos[i] = dram[i].aw_qos;
    assign aw_region[i] = dram[i].aw_region; assign aw_atop[i] = dram[i].aw_atop; assign aw_user[i] = dram[i].aw_user;
    assign aw_valid[i] = dram[i].aw_valid; assign dram[i].aw_ready = aw_ready[i];
    assign w_data[i] = dram[i].w_data; assign w_strb[i] = dram[i].w_strb; assign w_last[i] = dram[i].w_last;
    assign w_user[i] = dram[i].w_user; assign w_valid[i] = dram[i].w_valid; assign dram[i].w_ready = w_ready[i];
    assign dram[i].b_id = b_id[i]; assign dram[i].b_resp = b_resp[i]; assign dram[i].b_user = b_user[i];
    assign dram[i].b_valid = b_valid[i]; assign b_ready[i] = dram[i].b_ready;
    assign ar_id[i] = dram[i].ar_id;  assign ar_addr[i] = dram[i].ar_addr; assign ar_len[i] = dram[i].ar_len;
    assign ar_size[i] = dram[i].ar_size; assign ar_burst[i] = dram[i].ar_burst; assign ar_lock[i] = dram[i].ar_lock;
    assign ar_cache[i] = dram[i].ar_cache; assign ar_prot[i] = dram[i].ar_prot; assign ar_qos[i] = dram[i].ar_qos;
    assign ar_region[i] = dram[i].ar_region; assign ar_user[i] = dram[i].ar_user;
    assign ar_valid[i] = dram[i].ar_valid; assign dram[i].ar_ready = ar_ready[i];
    assign dram[i].r_id = r_id[i]; assign dram[i].r_data = r_data[i]; assign dram[i].r_resp = r_resp[i];
    assign dram[i].r_last = r_last[i]; assign dram[i].r_user = r_user[i]; assign dram[i].r_valid = r_valid[i];
    assign r_ready[i] = dram[i].r_ready;
  end
  dpa_wrapper #(.AXIL_ADDR_WIDTH(12), .AXIL_DATA_WIDTH(32), .AXIS_DATA_WIDTH(512), .AXIS_KEEP_WIDTH(64)) i_dpa (.m_axi_dram(dram), .*);
endmodule

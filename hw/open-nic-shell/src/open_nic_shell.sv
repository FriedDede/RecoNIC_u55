// *************************************************************************
//
// Copyright 2023 Xilinx, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
// *************************************************************************
`include "open_nic_shell_macros.vh"
`timescale 1ns/1ps
module open_nic_shell #(
  parameter [31:0] BUILD_TIMESTAMP = 32'h01010000,
  parameter int    MIN_PKT_LEN     = 64,
  parameter int    MAX_PKT_LEN     = 1518,
  parameter int    USE_PHYS_FUNC   = 1,
  parameter int    NUM_PHYS_FUNC   = 1,
  parameter int    NUM_QUEUE       = 512,
  parameter int    NUM_CMAC_PORT   = 1
) (
`ifdef __synthesis__
`ifdef __au280__
  output                         hbm_cattrip, // Fix the CATTRIP issue for AU280 custom flow
`elsif __au50__
  output                         hbm_cattrip,
`elsif __au55c__
  output                         hbm_cattrip,
`endif

  input                   [15:0] pcie_rxp,
  input                   [15:0] pcie_rxn,
  output                  [15:0] pcie_txp,
  output                  [15:0] pcie_txn,
  input                          pcie_refclk_p,
  input                          pcie_refclk_n,
  input                          pcie_rstn,

`ifdef __au55c__
  input                    [3:0] satellite_gpio,
  input                          uart_rx,
  output                         uart_tx,
  input                 HBM_ref_clk_p   ,
  input                 HBM_ref_clk_n   ,
`elsif
  output                  [16:0] c0_ddr4_adr,
  output                   [1:0] c0_ddr4_ba,
  output                   [0:0] c0_ddr4_cke,
  output                   [0:0] c0_ddr4_cs_n,
  inout                   [71:0] c0_ddr4_dq,
  output                         c0_ddr4_parity,
  output                   [1:0] c0_ddr4_bg,
  inout                   [17:0] c0_ddr4_dqs_c,
  inout                   [17:0] c0_ddr4_dqs_t,
  output                   [0:0] c0_ddr4_odt,
  output                         c0_ddr4_act_n,
  output                   [0:0] c0_ddr4_ck_c,
  output                   [0:0] c0_ddr4_ck_t,
  input                          c0_sys_clk_p,
  input                          c0_sys_clk_n,
  output                         c0_ddr4_reset_n,
`endif

  input    [4*NUM_CMAC_PORT-1:0] qsfp_rxp,
  input    [4*NUM_CMAC_PORT-1:0] qsfp_rxn,
  output   [4*NUM_CMAC_PORT-1:0] qsfp_txp,
  output   [4*NUM_CMAC_PORT-1:0] qsfp_txn,
  input      [NUM_CMAC_PORT-1:0] qsfp_refclk_p,
  input      [NUM_CMAC_PORT-1:0] qsfp_refclk_n
`else // !`ifdef __synthesis__
  input                          s_axil_sim_awvalid,
  input                   [31:0] s_axil_sim_awaddr,
  output                         s_axil_sim_awready,
  input                          s_axil_sim_wvalid,
  input                   [31:0] s_axil_sim_wdata,
  output                         s_axil_sim_wready,
  output                         s_axil_sim_bvalid,
  output                   [1:0] s_axil_sim_bresp,
  input                          s_axil_sim_bready,
  input                          s_axil_sim_arvalid,
  input                   [31:0] s_axil_sim_araddr,
  output                         s_axil_sim_arready,
  output                         s_axil_sim_rvalid,
  output                  [31:0] s_axil_sim_rdata,
  output                   [1:0] s_axil_sim_rresp,
  input                          s_axil_sim_rready,

  input                          s_axis_qdma_h2c_sim_tvalid,
  input                  [511:0] s_axis_qdma_h2c_sim_tdata,
  input                   [31:0] s_axis_qdma_h2c_sim_tcrc,
  input                          s_axis_qdma_h2c_sim_tlast,
  input                   [10:0] s_axis_qdma_h2c_sim_tuser_qid,
  input                    [2:0] s_axis_qdma_h2c_sim_tuser_port_id,
  input                          s_axis_qdma_h2c_sim_tuser_err,
  input                   [31:0] s_axis_qdma_h2c_sim_tuser_mdata,
  input                    [5:0] s_axis_qdma_h2c_sim_tuser_mty,
  input                          s_axis_qdma_h2c_sim_tuser_zero_byte,
  output                         s_axis_qdma_h2c_sim_tready,

  output                         m_axis_qdma_c2h_sim_tvalid,
  output                 [511:0] m_axis_qdma_c2h_sim_tdata,
  output                  [31:0] m_axis_qdma_c2h_sim_tcrc,
  output                         m_axis_qdma_c2h_sim_tlast,
  output                         m_axis_qdma_c2h_sim_ctrl_marker,
  output                   [2:0] m_axis_qdma_c2h_sim_ctrl_port_id,
  output                   [6:0] m_axis_qdma_c2h_sim_ctrl_ecc,
  output                  [15:0] m_axis_qdma_c2h_sim_ctrl_len,
  output                  [10:0] m_axis_qdma_c2h_sim_ctrl_qid,
  output                         m_axis_qdma_c2h_sim_ctrl_has_cmpt,
  output                   [5:0] m_axis_qdma_c2h_sim_mty,
  input                          m_axis_qdma_c2h_sim_tready,

  output                         m_axis_qdma_cpl_sim_tvalid,
  output                 [511:0] m_axis_qdma_cpl_sim_tdata,
  output                   [1:0] m_axis_qdma_cpl_sim_size,
  output                  [15:0] m_axis_qdma_cpl_sim_dpar,
  output                  [10:0] m_axis_qdma_cpl_sim_ctrl_qid,
  output                   [1:0] m_axis_qdma_cpl_sim_ctrl_cmpt_type,
  output                  [15:0] m_axis_qdma_cpl_sim_ctrl_wait_pld_pkt_id,
  output                   [2:0] m_axis_qdma_cpl_sim_ctrl_port_id,
  output                         m_axis_qdma_cpl_sim_ctrl_marker,
  output                         m_axis_qdma_cpl_sim_ctrl_user_trig,
  output                   [2:0] m_axis_qdma_cpl_sim_ctrl_col_idx,
  output                   [2:0] m_axis_qdma_cpl_sim_ctrl_err_idx,
  output                         m_axis_qdma_cpl_sim_ctrl_no_wrb_marker,
  input                          m_axis_qdma_cpl_sim_tready,

  output     [NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tvalid,
  output [512*NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tdata,
  output  [64*NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tkeep,
  output     [NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tlast,
  output     [NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tuser_err,
  input      [NUM_CMAC_PORT-1:0] m_axis_cmac_tx_sim_tready,

  input      [NUM_CMAC_PORT-1:0] s_axis_cmac_rx_sim_tvalid,
  input  [512*NUM_CMAC_PORT-1:0] s_axis_cmac_rx_sim_tdata,
  input   [64*NUM_CMAC_PORT-1:0] s_axis_cmac_rx_sim_tkeep,
  input      [NUM_CMAC_PORT-1:0] s_axis_cmac_rx_sim_tlast,
  input      [NUM_CMAC_PORT-1:0] s_axis_cmac_rx_sim_tuser_err,

  input                          powerup_rstn
`endif
);

  // Parameter DRC
  initial begin
    if (MIN_PKT_LEN > 256 || MIN_PKT_LEN < 64) begin
      $fatal("[%m] Minimum packet length should be within the range [64, 256]");
    end
    if (MAX_PKT_LEN > 9600 || MAX_PKT_LEN < 256) begin
      $fatal("[%m] Maximum packet length should be within the range [256, 9600]");
    end
    if (USE_PHYS_FUNC) begin
      if (NUM_QUEUE > 2048 || NUM_QUEUE < 1) begin
        $fatal("[%m] Number of queues should be within the range [1, 2048]");
      end
      if ((NUM_QUEUE & (NUM_QUEUE - 1)) != 0) begin
        $fatal("[%m] Number of queues should be 2^n");
      end
      if (NUM_PHYS_FUNC > 4 || NUM_PHYS_FUNC < 1) begin
        $fatal("[%m] Number of physical functions should be within the range [1, 4]");
      end
    end
    if (NUM_CMAC_PORT > 2 || NUM_CMAC_PORT < 1) begin
      $fatal("[%m] Number of CMACs should be within the range [1, 2]");
    end
  end

`ifdef __synthesis__
  logic         powerup_rstn;
  logic         pcie_user_lnk_up;
  logic         pcie_phy_ready;

  // BAR2-mapped master AXI-Lite feeding into system configuration block
  logic         axil_pcie_awvalid;
  logic  [31:0] axil_pcie_awaddr;
  logic         axil_pcie_awready;
  logic         axil_pcie_wvalid;
  logic  [31:0] axil_pcie_wdata;
  logic         axil_pcie_wready;
  logic         axil_pcie_bvalid;
  logic   [1:0] axil_pcie_bresp;
  logic         axil_pcie_bready;
  logic         axil_pcie_arvalid;
  logic  [31:0] axil_pcie_araddr;
  logic         axil_pcie_arready;
  logic         axil_pcie_rvalid;
  logic  [31:0] axil_pcie_rdata;
  logic   [1:0] axil_pcie_rresp;
  logic         axil_pcie_rready;

  IBUF pcie_rstn_ibuf_inst (.I(pcie_rstn), .O(pcie_rstn_int));

`ifdef __au280__
  // Fix the CATTRIP issue for AU280 custom flow
  //
  // This pin must be tied to 0; otherwise the board might be unrecoverable
  // after programming
  OBUF hbm_cattrip_obuf_inst (.I(1'b0), .O(hbm_cattrip));
  logic ref_clk_100mhz;

`elsif __au50__
  // Same for AU50
  OBUF hbm_cattrip_obuf_inst (.I(1'b0), .O(hbm_cattrip));
  logic ref_clk_100mhz;

`elsif __au55c__
// Same for AU55C
  OBUF hbm_cattrip_obuf_inst (.I(1'b0), .O(hbm_cattrip));
  logic ref_clk_100mhz;

`endif

`ifdef __zynq_family__
  zynq_usplus_ps zynq_usplus_ps_inst ();
`endif
`endif

  logic                         axil_qdma_awvalid;
  logic                  [31:0] axil_qdma_awaddr;
  logic                         axil_qdma_awready;
  logic                         axil_qdma_wvalid;
  logic                  [31:0] axil_qdma_wdata;
  logic                         axil_qdma_wready;
  logic                         axil_qdma_bvalid;
  logic                   [1:0] axil_qdma_bresp;
  logic                         axil_qdma_bready;
  logic                         axil_qdma_arvalid;
  logic                  [31:0] axil_qdma_araddr;
  logic                         axil_qdma_arready;
  logic                         axil_qdma_rvalid;
  logic                  [31:0] axil_qdma_rdata;
  logic                   [1:0] axil_qdma_rresp;
  logic                         axil_qdma_rready;

  logic                         axi_qdma_mm_awready;
  logic                         axi_qdma_mm_wready;
  logic                   [3:0] axi_qdma_mm_bid;
  logic                   [1:0] axi_qdma_mm_bresp;
  logic                         axi_qdma_mm_bvalid;
  logic                         axi_qdma_mm_arready;
  logic                   [3:0] axi_qdma_mm_rid;
  logic                 [511:0] axi_qdma_mm_rdata;
  logic                   [1:0] axi_qdma_mm_rresp;
  logic                         axi_qdma_mm_rlast;
  logic                         axi_qdma_mm_rvalid;
  logic                   [3:0] axi_qdma_mm_awid;
  logic                  [63:0] axi_qdma_mm_awaddr;
  logic                  [31:0] axi_qdma_mm_awuser;
  logic                   [7:0] axi_qdma_mm_awlen;
  logic                   [2:0] axi_qdma_mm_awsize;
  logic                   [1:0] axi_qdma_mm_awburst;
  logic                   [2:0] axi_qdma_mm_awprot;
  logic                         axi_qdma_mm_awvalid;
  logic                         axi_qdma_mm_awlock;
  logic                   [3:0] axi_qdma_mm_awcache;
  logic                 [511:0] axi_qdma_mm_wdata;
  logic                  [63:0] axi_qdma_mm_wuser;
  logic                  [63:0] axi_qdma_mm_wstrb;
  logic                         axi_qdma_mm_wlast;
  logic                         axi_qdma_mm_wvalid;
  logic                         axi_qdma_mm_bready;
  logic                   [3:0] axi_qdma_mm_arid;
  logic                  [63:0] axi_qdma_mm_araddr;
  logic                  [31:0] axi_qdma_mm_aruser;
  logic                   [7:0] axi_qdma_mm_arlen;
  logic                   [2:0] axi_qdma_mm_arsize;
  logic                   [1:0] axi_qdma_mm_arburst;
  logic                   [2:0] axi_qdma_mm_arprot;
  logic                         axi_qdma_mm_arvalid;
  logic                         axi_qdma_mm_arlock;
  logic                   [3:0] axi_qdma_mm_arcache;
  logic                         axi_qdma_mm_rready;

  // QDMA control/status register interface
  logic                         qdma_csr_prog_done;
  logic                  [31:0] axil_qdma_csr_awaddr;
  logic                         axil_qdma_csr_awvalid;
  logic                         axil_qdma_csr_awready;
  logic                  [31:0] axil_qdma_csr_wdata;
  logic                         axil_qdma_csr_wvalid;
  logic                         axil_qdma_csr_wready;
  logic                         axil_qdma_csr_bvalid;
  logic                   [1:0] axil_qdma_csr_bresp;
  logic                         axil_qdma_csr_bready;
  logic                  [31:0] axil_qdma_csr_araddr;
  logic                         axil_qdma_csr_arvalid;
  logic                         axil_qdma_csr_arready;
  logic                  [31:0] axil_qdma_csr_rdata;
  logic                   [1:0] axil_qdma_csr_rresp;
  logic                         axil_qdma_csr_rvalid;
  logic                         axil_qdma_csr_rready;

  logic     [NUM_CMAC_PORT-1:0] axil_adap_awvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_adap_awaddr;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_awready;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_wvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_adap_wdata;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_wready;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_bvalid;
  logic   [2*NUM_CMAC_PORT-1:0] axil_adap_bresp;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_bready;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_arvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_adap_araddr;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_arready;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_rvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_adap_rdata;
  logic   [2*NUM_CMAC_PORT-1:0] axil_adap_rresp;
  logic     [NUM_CMAC_PORT-1:0] axil_adap_rready;

  logic     [NUM_CMAC_PORT-1:0] axil_cmac_awvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_cmac_awaddr;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_awready;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_wvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_cmac_wdata;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_wready;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_bvalid;
  logic   [2*NUM_CMAC_PORT-1:0] axil_cmac_bresp;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_bready;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_arvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_cmac_araddr;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_arready;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_rvalid;
  logic  [32*NUM_CMAC_PORT-1:0] axil_cmac_rdata;
  logic   [2*NUM_CMAC_PORT-1:0] axil_cmac_rresp;
  logic     [NUM_CMAC_PORT-1:0] axil_cmac_rready;

  // AXIL interface to the RDMA engine
  logic                         axil_rdma_awvalid;
  logic                  [31:0] axil_rdma_awaddr;
  logic                         axil_rdma_awready;
  logic                         axil_rdma_wvalid;
  logic                  [31:0] axil_rdma_wdata;
  logic                         axil_rdma_wready;
  logic                         axil_rdma_bvalid;
  logic                   [1:0] axil_rdma_bresp;
  logic                         axil_rdma_bready;
  logic                         axil_rdma_arvalid;
  logic                  [31:0] axil_rdma_araddr;
  logic                         axil_rdma_arready;
  logic                         axil_rdma_rvalid;
  logic                  [31:0] axil_rdma_rdata;
  logic                   [1:0] axil_rdma_rresp;
  logic                         axil_rdma_rready;

  logic                         axil_box0_awvalid;
  logic                  [31:0] axil_box0_awaddr;
  logic                         axil_box0_awready;
  logic                         axil_box0_wvalid;
  logic                  [31:0] axil_box0_wdata;
  logic                         axil_box0_wready;
  logic                         axil_box0_bvalid;
  logic                   [1:0] axil_box0_bresp;
  logic                         axil_box0_bready;
  logic                         axil_box0_arvalid;
  logic                  [31:0] axil_box0_araddr;
  logic                         axil_box0_arready;
  logic                         axil_box0_rvalid;
  logic                  [31:0] axil_box0_rdata;
  logic                   [1:0] axil_box0_rresp;
  logic                         axil_box0_rready;

  logic                         axil_box1_awvalid;
  logic                  [31:0] axil_box1_awaddr;
  logic                         axil_box1_awready;
  logic                         axil_box1_wvalid;
  logic                  [31:0] axil_box1_wdata;
  logic                         axil_box1_wready;
  logic                         axil_box1_bvalid;
  logic                   [1:0] axil_box1_bresp;
  logic                         axil_box1_bready;
  logic                         axil_box1_arvalid;
  logic                  [31:0] axil_box1_araddr;
  logic                         axil_box1_arready;
  logic                         axil_box1_rvalid;
  logic                  [31:0] axil_box1_rdata;
  logic                   [1:0] axil_box1_rresp;
  logic                         axil_box1_rready;

  // QDMA subsystem interfaces to the box running at 250MHz
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tvalid;
  logic [512*NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tdata;
  logic  [64*NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tkeep;
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tlast;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tuser_size;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tuser_src;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tuser_dst;
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_h2c_tready;
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tvalid;
  logic [512*NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tdata;
  logic  [64*NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tkeep;
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tlast;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tuser_size;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tuser_src;
  logic  [16*NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tuser_dst;
  logic     [NUM_PHYS_FUNC-1:0] axis_qdma_c2h_tready;

  // Packet adapter interfaces to the box running at 250MHz
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tlast;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tuser_size;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tuser_src;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tuser_dst;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_250mhz_tready;

  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tlast;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tuser_size;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tuser_src;
  logic  [16*NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tuser_dst;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_250mhz_tready;

  // Packet adapter interfaces to the box running at 322MHz
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tlast;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tuser_err;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_tx_322mhz_tready;

  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_322mhz_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_adap_rx_322mhz_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_adap_rx_322mhz_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_322mhz_tlast;
  logic     [NUM_CMAC_PORT-1:0] axis_adap_rx_322mhz_tuser_err;

  // CMAC subsystem interfaces to the box running at 322MHz
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_tx_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_cmac_tx_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_cmac_tx_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_tx_tlast;
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_tx_tuser_err;
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_tx_tready;

  logic     [NUM_CMAC_PORT-1:0] axis_cmac_rx_tvalid;
  logic [512*NUM_CMAC_PORT-1:0] axis_cmac_rx_tdata;
  logic  [64*NUM_CMAC_PORT-1:0] axis_cmac_rx_tkeep;
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_rx_tlast;
  logic     [NUM_CMAC_PORT-1:0] axis_cmac_rx_tuser_err;

  // RDMA TX interface (including roce and non-roce packets) to CMAC TX path
  logic [511:0] rdma_merged_tx_axis_tdata;
  logic  [63:0] rdma_merged_tx_axis_tkeep;
  logic         rdma_merged_tx_axis_tvalid;
  logic         rdma_merged_tx_axis_tlast;
  logic         rdma_merged_tx_axis_tready;

  // RDMA RX interface from CMAC RX, no rx backpressure
  logic [511:0] cmac2rdma_roce_axis_tdata;
  logic  [63:0] cmac2rdma_roce_axis_tkeep;
  logic         cmac2rdma_roce_axis_tvalid;
  logic         cmac2rdma_roce_axis_tlast;
  logic         cmac2rdma_roce_axis_tuser;
  logic         cmac2rdma_roce_axis_tready;

  // invalidate or immediate data from roce IETH/IMMDT header
  logic  [63:0] rdma2user_ieth_immdt_axis_tdata;
  logic         rdma2user_ieth_immdt_axis_tlast;
  logic         rdma2user_ieth_immdt_axis_tvalid;
  logic         rdma2user_ieth_immdt_axis_trdy;

  // Send WQE completion queue doorbell
  logic         resp_hndler_o_send_cq_db_cnt_valid;
  logic   [9:0] resp_hndler_o_send_cq_db_addr;
  logic  [31:0] resp_hndler_o_send_cq_db_cnt;
  logic         resp_hndler_i_send_cq_db_rdy;

  // Send WQE producer index doorbell
  logic  [15:0] i_qp_sq_pidb_hndshk;
  logic  [31:0] i_qp_sq_pidb_wr_addr_hndshk;
  logic         i_qp_sq_pidb_wr_valid_hndshk;
  logic         o_qp_sq_pidb_wr_rdy;

  // RDMA-Send consumer index doorbell
  logic  [15:0] i_qp_rq_cidb_hndshk;
  logic  [31:0] i_qp_rq_cidb_wr_addr_hndshk;
  logic         i_qp_rq_cidb_wr_valid_hndshk;
  logic         o_qp_rq_cidb_wr_rdy;

  // RDMA-Send producer index doorbell
  logic  [31:0] rx_pkt_hndler_o_rq_db_data;
  logic   [9:0] rx_pkt_hndler_o_rq_db_addr;
  logic         rx_pkt_hndler_o_rq_db_data_valid;
  logic         rx_pkt_hndler_i_rq_db_rdy;

  logic         rdma_intr;

  // RDMA AXI MM interface used to store payload from RDMA MAD, Send or Write operation
  logic           axi_rdma_send_write_payload_awid;
  logic  [63 : 0] axi_rdma_send_write_payload_awaddr;
  logic  [31 : 0] axi_rdma_send_write_payload_awuser;
  logic   [3 : 0] axi_rdma_send_write_payload_awqos;
  logic   [7 : 0] axi_rdma_send_write_payload_awlen;
  logic   [2 : 0] axi_rdma_send_write_payload_awsize;
  logic   [1 : 0] axi_rdma_send_write_payload_awburst;
  logic   [3 : 0] axi_rdma_send_write_payload_awcache;
  logic   [2 : 0] axi_rdma_send_write_payload_awprot;
  logic           axi_rdma_send_write_payload_awvalid;
  logic           axi_rdma_send_write_payload_awready;
  logic [511 : 0] axi_rdma_send_write_payload_wdata;
  logic  [63 : 0] axi_rdma_send_write_payload_wstrb;
  logic           axi_rdma_send_write_payload_wlast;
  logic           axi_rdma_send_write_payload_wvalid;
  logic           axi_rdma_send_write_payload_wready;
  logic           axi_rdma_send_write_payload_awlock;
  logic           axi_rdma_send_write_payload_bid;
  logic   [1 : 0] axi_rdma_send_write_payload_bresp;
  logic           axi_rdma_send_write_payload_bvalid;
  logic           axi_rdma_send_write_payload_bready;
  logic           axi_rdma_send_write_payload_arid;
  logic  [63 : 0] axi_rdma_send_write_payload_araddr;
  logic   [7 : 0] axi_rdma_send_write_payload_arlen;
  logic   [2 : 0] axi_rdma_send_write_payload_arsize;
  logic   [1 : 0] axi_rdma_send_write_payload_arburst;
  logic   [3 : 0] axi_rdma_send_write_payload_arcache;
  logic   [2 : 0] axi_rdma_send_write_payload_arprot;
  logic           axi_rdma_send_write_payload_arvalid;
  logic           axi_rdma_send_write_payload_arready;
  logic           axi_rdma_send_write_payload_rid;
  logic [511 : 0] axi_rdma_send_write_payload_rdata;
  logic   [1 : 0] axi_rdma_send_write_payload_rresp;
  logic           axi_rdma_send_write_payload_rlast;
  logic           axi_rdma_send_write_payload_rvalid;
  logic           axi_rdma_send_write_payload_rready;
  logic           axi_rdma_send_write_payload_arlock;
  logic     [3:0] axi_rdma_send_write_payload_arqos;

  // RDMA AXI MM interface used to store payload from RDMA Read response operation
  logic           axi_rdma_rsp_payload_awid;
  logic  [63 : 0] axi_rdma_rsp_payload_awaddr;
  logic   [3 : 0] axi_rdma_rsp_payload_awqos;
  logic   [7 : 0] axi_rdma_rsp_payload_awlen;
  logic   [2 : 0] axi_rdma_rsp_payload_awsize;
  logic   [1 : 0] axi_rdma_rsp_payload_awburst;
  logic   [3 : 0] axi_rdma_rsp_payload_awcache;
  logic   [2 : 0] axi_rdma_rsp_payload_awprot;
  logic           axi_rdma_rsp_payload_awvalid;
  logic           axi_rdma_rsp_payload_awready;
  logic [511 : 0] axi_rdma_rsp_payload_wdata;
  logic  [63 : 0] axi_rdma_rsp_payload_wstrb;
  logic           axi_rdma_rsp_payload_wlast;
  logic           axi_rdma_rsp_payload_wvalid;
  logic           axi_rdma_rsp_payload_wready;
  logic           axi_rdma_rsp_payload_awlock;
  logic           axi_rdma_rsp_payload_bid;
  logic   [1 : 0] axi_rdma_rsp_payload_bresp;
  logic           axi_rdma_rsp_payload_bvalid;
  logic           axi_rdma_rsp_payload_bready;
  logic           axi_rdma_rsp_payload_arid;
  logic  [63 : 0] axi_rdma_rsp_payload_araddr;
  logic   [7 : 0] axi_rdma_rsp_payload_arlen;
  logic   [2 : 0] axi_rdma_rsp_payload_arsize;
  logic   [1 : 0] axi_rdma_rsp_payload_arburst;
  logic   [3 : 0] axi_rdma_rsp_payload_arcache;
  logic   [2 : 0] axi_rdma_rsp_payload_arprot;
  logic           axi_rdma_rsp_payload_arvalid;
  logic           axi_rdma_rsp_payload_arready;
  logic           axi_rdma_rsp_payload_rid;
  logic [511 : 0] axi_rdma_rsp_payload_rdata;
  logic   [1 : 0] axi_rdma_rsp_payload_rresp;
  logic           axi_rdma_rsp_payload_rlast;
  logic           axi_rdma_rsp_payload_rvalid;
  logic           axi_rdma_rsp_payload_rready;
  logic           axi_rdma_rsp_payload_arlock;
  logic   [3 : 0] axi_rdma_rsp_payload_arqos;

  // RDMA AXI MM interface used to get wqe from system memory
  logic           axi_rdma_get_wqe_awid;
  logic  [63 : 0] axi_rdma_get_wqe_awaddr;
  logic   [3 : 0] axi_rdma_get_wqe_awqos;
  logic   [7 : 0] axi_rdma_get_wqe_awlen;
  logic   [2 : 0] axi_rdma_get_wqe_awsize;
  logic   [1 : 0] axi_rdma_get_wqe_awburst;
  logic   [3 : 0] axi_rdma_get_wqe_awcache;
  logic   [2 : 0] axi_rdma_get_wqe_awprot;
  logic           axi_rdma_get_wqe_awvalid;
  logic           axi_rdma_get_wqe_awready;
  logic [511 : 0] axi_rdma_get_wqe_wdata;
  logic  [63 : 0] axi_rdma_get_wqe_wstrb;
  logic           axi_rdma_get_wqe_wlast;
  logic           axi_rdma_get_wqe_wvalid;
  logic           axi_rdma_get_wqe_wready;
  logic           axi_rdma_get_wqe_awlock;
  logic           axi_rdma_get_wqe_bid;
  logic   [1 : 0] axi_rdma_get_wqe_bresp;
  logic           axi_rdma_get_wqe_bvalid;
  logic           axi_rdma_get_wqe_bready;
  logic           axi_rdma_get_wqe_arid;
  logic  [63 : 0] axi_rdma_get_wqe_araddr;
  logic   [7 : 0] axi_rdma_get_wqe_arlen;
  logic   [2 : 0] axi_rdma_get_wqe_arsize;
  logic   [1 : 0] axi_rdma_get_wqe_arburst;
  logic   [3 : 0] axi_rdma_get_wqe_arcache;
  logic   [2 : 0] axi_rdma_get_wqe_arprot;
  logic           axi_rdma_get_wqe_arvalid;
  logic           axi_rdma_get_wqe_arready;
  logic           axi_rdma_get_wqe_rid;
  logic [511 : 0] axi_rdma_get_wqe_rdata;
  logic   [1 : 0] axi_rdma_get_wqe_rresp;
  logic           axi_rdma_get_wqe_rlast;
  logic           axi_rdma_get_wqe_rvalid;
  logic           axi_rdma_get_wqe_rready;
  logic           axi_rdma_get_wqe_arlock;
  logic   [3 : 0] axi_rdma_get_wqe_arqos;

  // RDMA AXI MM interface used to get payload from system memory
  logic           axi_rdma_get_payload_awid;
  logic  [63 : 0] axi_rdma_get_payload_awaddr;
  logic   [3 : 0] axi_rdma_get_payload_awqos;
  logic   [7 : 0] axi_rdma_get_payload_awlen;
  logic   [2 : 0] axi_rdma_get_payload_awsize;
  logic   [1 : 0] axi_rdma_get_payload_awburst;
  logic   [3 : 0] axi_rdma_get_payload_awcache;
  logic   [2 : 0] axi_rdma_get_payload_awprot;
  logic           axi_rdma_get_payload_awvalid;
  logic           axi_rdma_get_payload_awready;
  logic [511 : 0] axi_rdma_get_payload_wdata;
  logic  [63 : 0] axi_rdma_get_payload_wstrb;
  logic           axi_rdma_get_payload_wlast;
  logic           axi_rdma_get_payload_wvalid;
  logic           axi_rdma_get_payload_wready;
  logic           axi_rdma_get_payload_awlock;
  logic           axi_rdma_get_payload_bid;
  logic   [1 : 0] axi_rdma_get_payload_bresp;
  logic           axi_rdma_get_payload_bvalid;
  logic           axi_rdma_get_payload_bready;
  logic           axi_rdma_get_payload_arid;
  logic  [63 : 0] axi_rdma_get_payload_araddr;
  logic   [7 : 0] axi_rdma_get_payload_arlen;
  logic   [2 : 0] axi_rdma_get_payload_arsize;
  logic   [1 : 0] axi_rdma_get_payload_arburst;
  logic   [3 : 0] axi_rdma_get_payload_arcache;
  logic   [2 : 0] axi_rdma_get_payload_arprot;
  logic           axi_rdma_get_payload_arvalid;
  logic           axi_rdma_get_payload_arready;
  logic           axi_rdma_get_payload_rid;
  logic [511 : 0] axi_rdma_get_payload_rdata;
  logic   [1 : 0] axi_rdma_get_payload_rresp;
  logic           axi_rdma_get_payload_rlast;
  logic           axi_rdma_get_payload_rvalid;
  logic           axi_rdma_get_payload_rready;
  logic           axi_rdma_get_payload_arlock;
  logic   [3 : 0] axi_rdma_get_payload_arqos;

  // RDMA AXI MM interface used to update rdma completion to system memory
  logic           axi_rdma_completion_awid;
  logic  [63 : 0] axi_rdma_completion_awaddr;
  logic   [3 : 0] axi_rdma_completion_awqos;
  logic   [7 : 0] axi_rdma_completion_awlen;
  logic   [2 : 0] axi_rdma_completion_awsize;
  logic   [1 : 0] axi_rdma_completion_awburst;
  logic   [3 : 0] axi_rdma_completion_awcache;
  logic   [2 : 0] axi_rdma_completion_awprot;
  logic           axi_rdma_completion_awvalid;
  logic           axi_rdma_completion_awready;
  logic [511 : 0] axi_rdma_completion_wdata;
  logic  [63 : 0] axi_rdma_completion_wstrb;
  logic           axi_rdma_completion_wlast;
  logic           axi_rdma_completion_wvalid;
  logic           axi_rdma_completion_wready;
  logic           axi_rdma_completion_awlock;
  logic           axi_rdma_completion_bid;
  logic   [1 : 0] axi_rdma_completion_bresp;
  logic           axi_rdma_completion_bvalid;
  logic           axi_rdma_completion_bready;
  logic           axi_rdma_completion_arid;
  logic  [63 : 0] axi_rdma_completion_araddr;
  logic   [7 : 0] axi_rdma_completion_arlen;
  logic   [2 : 0] axi_rdma_completion_arsize;
  logic   [1 : 0] axi_rdma_completion_arburst;
  logic   [3 : 0] axi_rdma_completion_arcache;
  logic   [2 : 0] axi_rdma_completion_arprot;
  logic           axi_rdma_completion_arvalid;
  logic           axi_rdma_completion_arready;
  logic           axi_rdma_completion_rid;
  logic [511 : 0] axi_rdma_completion_rdata;
  logic   [1 : 0] axi_rdma_completion_rresp;
  logic           axi_rdma_completion_rlast;
  logic           axi_rdma_completion_rvalid;
  logic           axi_rdma_completion_rready;
  logic           axi_rdma_completion_arlock;
  logic   [3 : 0] axi_rdma_completion_arqos;

  // AXI MM interface used to access the system memory (s_axib_* of the QDMA IP)
  logic   [2 : 0] axi_sys_mem_awid;
  logic  [63 : 0] axi_sys_mem_awaddr;
  logic   [7 : 0] axi_sys_mem_awlen;
  logic   [2 : 0] axi_sys_mem_awsize;
  logic   [1 : 0] axi_sys_mem_awburst;
  logic           axi_sys_mem_awlock;
  logic   [3 : 0] axi_sys_mem_awqos;
  logic   [3 : 0] axi_sys_mem_awregion;
  logic   [3 : 0] axi_sys_mem_awcache;
  logic   [2 : 0] axi_sys_mem_awprot;
  logic           axi_sys_mem_awvalid;
  logic           axi_sys_mem_awready;
  logic [511 : 0] axi_sys_mem_wdata;
  logic  [63 : 0] axi_sys_mem_wstrb;
  logic           axi_sys_mem_wlast;
  logic           axi_sys_mem_wvalid;
  logic           axi_sys_mem_wready;
  logic   [3 : 0] axi_sys_mem_bid;
  logic   [1 : 0] axi_sys_mem_bresp;
  logic           axi_sys_mem_bvalid;
  logic           axi_sys_mem_bready;
  logic   [2 : 0] axi_sys_mem_arid;
  logic  [63 : 0] axi_sys_mem_araddr;
  logic   [7 : 0] axi_sys_mem_arlen;
  logic   [2 : 0] axi_sys_mem_arsize;
  logic   [1 : 0] axi_sys_mem_arburst;
  logic           axi_sys_mem_arlock;
  logic   [3 : 0] axi_sys_mem_arqos;
  logic   [3 : 0] axi_sys_mem_arregion;
  logic   [3 : 0] axi_sys_mem_arcache;
  logic   [2 : 0] axi_sys_mem_arprot;
  logic           axi_sys_mem_arvalid;
  logic           axi_sys_mem_arready;
  logic   [3 : 0] axi_sys_mem_rid;
  logic [511 : 0] axi_sys_mem_rdata;
  logic   [1 : 0] axi_sys_mem_rresp;
  logic           axi_sys_mem_rlast;
  logic           axi_sys_mem_rvalid;
  logic           axi_sys_mem_rready;
  logic  [63 : 0] axi_sys_mem_wuser;
  logic  [63 : 0] axi_sys_mem_ruser;
  logic  [11 : 0] axi_sys_mem_awuser;
  logic  [11 : 0] axi_sys_mem_aruser;

  //AXI interface between system mem crossbar and device mem crossbar
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_awid;
  logic  [63 : 0] axi_from_sys_to_dev_crossbar_awaddr;
  //logic  [31 : 0] axi_from_sys_to_dev_crossbar_awuser;
  logic   [3 : 0] axi_from_sys_to_dev_crossbar_awqos;
  logic   [7 : 0] axi_from_sys_to_dev_crossbar_awlen;
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_awsize;
  logic   [1 : 0] axi_from_sys_to_dev_crossbar_awburst;
  logic   [3 : 0] axi_from_sys_to_dev_crossbar_awcache;
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_awprot;
  logic           axi_from_sys_to_dev_crossbar_awvalid;
  logic           axi_from_sys_to_dev_crossbar_awready;
  logic [511 : 0] axi_from_sys_to_dev_crossbar_wdata;
  logic  [63 : 0] axi_from_sys_to_dev_crossbar_wstrb;
  logic           axi_from_sys_to_dev_crossbar_wlast;
  logic           axi_from_sys_to_dev_crossbar_wvalid;
  logic           axi_from_sys_to_dev_crossbar_wready;
  logic           axi_from_sys_to_dev_crossbar_awlock;
  logic   [4 : 0] axi_from_sys_to_dev_crossbar_bid;
  logic   [1 : 0] axi_from_sys_to_dev_crossbar_bresp;
  logic           axi_from_sys_to_dev_crossbar_bvalid;
  logic           axi_from_sys_to_dev_crossbar_bready;
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_arid;
  logic  [63 : 0] axi_from_sys_to_dev_crossbar_araddr;
  logic   [7 : 0] axi_from_sys_to_dev_crossbar_arlen;
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_arsize;
  logic   [1 : 0] axi_from_sys_to_dev_crossbar_arburst;
  logic   [3 : 0] axi_from_sys_to_dev_crossbar_arcache;
  logic   [2 : 0] axi_from_sys_to_dev_crossbar_arprot;
  logic           axi_from_sys_to_dev_crossbar_arvalid;
  logic           axi_from_sys_to_dev_crossbar_arready;
  logic   [4 : 0] axi_from_sys_to_dev_crossbar_rid;
  logic [511 : 0] axi_from_sys_to_dev_crossbar_rdata;
  logic   [1 : 0] axi_from_sys_to_dev_crossbar_rresp;
  logic           axi_from_sys_to_dev_crossbar_rlast;
  logic           axi_from_sys_to_dev_crossbar_rvalid;
  logic           axi_from_sys_to_dev_crossbar_rready;
  logic           axi_from_sys_to_dev_crossbar_arlock;
  logic   [3 : 0] axi_from_sys_to_dev_crossbar_arqos;

  logic                  [31:0] shell_rstn;
  logic                  [31:0] shell_rst_done;
  logic                         qdma_rstn;
  logic                         qdma_rst_done;
  logic     [NUM_CMAC_PORT-1:0] adap_rstn;
  logic     [NUM_CMAC_PORT-1:0] adap_rst_done;
  logic     [NUM_CMAC_PORT-1:0] cmac_rstn;
  logic     [NUM_CMAC_PORT-1:0] cmac_rst_done;
  logic                         rdma_rstn;
  logic                         rdma_rst_done;

  logic                  [31:0] user_rstn;
  logic                  [31:0] user_rst_done;
  logic                  [15:0] user_250mhz_rstn;
  logic                  [15:0] user_250mhz_rst_done;
  logic                   [7:0] user_322mhz_rstn;
  logic                   [7:0] user_322mhz_rst_done;
  logic                         box_250mhz_rstn;
  logic                         box_250mhz_rst_done;
  logic                         box_322mhz_rstn;
  logic                         box_322mhz_rst_done;

  logic                         axil_aclk;
  logic                         axis_aclk;
  logic     [NUM_CMAC_PORT-1:0] cmac_clk;

  // DPA lanes -> HBM: one AXI4 bus per lane (64-bit address from dpa_lane i_dram_remap)
  AXI_BUS #(
    .AXI_ADDR_WIDTH (64),
    .AXI_DATA_WIDTH (cache_ss_pkg::DataWidth),
    .AXI_ID_WIDTH   (dpa_pkg::DramIdWidth),
    .AXI_USER_WIDTH (cache_ss_pkg::UserWidth)
  ) axim_dpa_to_dram[dpa_pkg::N_LANES-1:0]();

  // Unused reset pairs must have their "reset_done" tied to 1
  // First 4-bit for QDMA subsystem
  assign qdma_rstn           = shell_rstn[0];
  assign shell_rst_done[0]   = qdma_rst_done;
  assign rdma_rstn           = shell_rstn[1];
  assign shell_rst_done[1]   = rdma_rst_done;
  assign shell_rst_done[2]   = qdma_csr_prog_done;
  assign shell_rst_done[3]   = 1'b1;
  //assign shell_rst_done[3:2] = 2'b11;

  // For each CMAC port, use the subsequent 4-bit: bit 0 for CMAC subsystem and
  // bit 1 for the corresponding adapter
  generate for (genvar i = 0; i < NUM_CMAC_PORT; i++) begin: cmac_rst
    assign {adap_rstn[i], cmac_rstn[i]} = {shell_rstn[(i+1)*4+1], shell_rstn[(i+1)*4]};
    assign shell_rst_done[(i+1)*4 +: 4] = {2'b11, adap_rst_done[i], cmac_rst_done[i]};
  end: cmac_rst
  endgenerate

  generate for (genvar i = (NUM_CMAC_PORT+1)*4; i < 32; i++) begin: unused_rst
    assign shell_rst_done[i] = 1'b1;
  end: unused_rst
  endgenerate

  // The box running at 250MHz takes 16+1 user reset pairs, with the extra one
  // used by the box itself.  Similarly, the box running at 322MHz takes 8+1
  // pairs.  The mapping is as follows.
  //
  // | 31    | 30    | 29 ... 24 | 23 ... 16 | 15 ... 0 |
  // ----------------------------------------------------
  // | b@250 | b@322 | Reserved  | user@322  | user@250 |
  assign user_250mhz_rstn     = user_rstn[15:0];
  assign user_rst_done[15:0]  = user_250mhz_rst_done;
  assign user_322mhz_rstn     = user_rstn[23:16];
  assign user_rst_done[23:16] = user_322mhz_rst_done;

  assign box_250mhz_rstn      = user_rstn[31];
  assign user_rst_done[31]    = box_250mhz_rst_done;
  assign box_322mhz_rstn      = user_rstn[30];
  assign user_rst_done[30]    = box_322mhz_rst_done;

  // Unused pairs must have their rst_done signals tied to 1
  assign user_rst_done[29:24] = {6{1'b1}};

// -----------------------------------------------------------------------------------------------------------------------------------------
// QDMA Interface ( Host 2 card & Card 2 Host via PCIe)
// -----------------------------------------------------------------------------------------------------------------------------------------

  qdma_subsystem #(
    .MIN_PKT_LEN   (MIN_PKT_LEN),
    .MAX_PKT_LEN   (MAX_PKT_LEN),
    .USE_PHYS_FUNC (USE_PHYS_FUNC),
    .NUM_PHYS_FUNC (NUM_PHYS_FUNC),
    .NUM_QUEUE     (NUM_QUEUE)
  ) qdma_subsystem_inst (
    .s_axil_awvalid                       (axil_qdma_awvalid),
    .s_axil_awaddr                        (axil_qdma_awaddr),
    .s_axil_awready                       (axil_qdma_awready),
    .s_axil_wvalid                        (axil_qdma_wvalid),
    .s_axil_wdata                         (axil_qdma_wdata),
    .s_axil_wready                        (axil_qdma_wready),
    .s_axil_bvalid                        (axil_qdma_bvalid),
    .s_axil_bresp                         (axil_qdma_bresp),
    .s_axil_bready                        (axil_qdma_bready),
    .s_axil_arvalid                       (axil_qdma_arvalid),
    .s_axil_araddr                        (axil_qdma_araddr),
    .s_axil_arready                       (axil_qdma_arready),
    .s_axil_rvalid                        (axil_qdma_rvalid),
    .s_axil_rdata                         (axil_qdma_rdata),
    .s_axil_rresp                         (axil_qdma_rresp),
    .s_axil_rready                        (axil_qdma_rready),

    .m_axis_h2c_tvalid                    (axis_qdma_h2c_tvalid),
    .m_axis_h2c_tdata                     (axis_qdma_h2c_tdata),
    .m_axis_h2c_tkeep                     (axis_qdma_h2c_tkeep),
    .m_axis_h2c_tlast                     (axis_qdma_h2c_tlast),
    .m_axis_h2c_tuser_size                (axis_qdma_h2c_tuser_size),
    .m_axis_h2c_tuser_src                 (axis_qdma_h2c_tuser_src),
    .m_axis_h2c_tuser_dst                 (axis_qdma_h2c_tuser_dst),
    .m_axis_h2c_tready                    (axis_qdma_h2c_tready),

    .s_axis_c2h_tvalid                    (axis_qdma_c2h_tvalid),
    .s_axis_c2h_tdata                     (axis_qdma_c2h_tdata),
    .s_axis_c2h_tkeep                     (axis_qdma_c2h_tkeep),
    .s_axis_c2h_tlast                     (axis_qdma_c2h_tlast),
    .s_axis_c2h_tuser_size                (axis_qdma_c2h_tuser_size),
    .s_axis_c2h_tuser_src                 (axis_qdma_c2h_tuser_src),
    .s_axis_c2h_tuser_dst                 (axis_qdma_c2h_tuser_dst),
    .s_axis_c2h_tready                    (axis_qdma_c2h_tready),

    // QDMA DMA Engine - AXI MM interface
    .m_axi_awready                        (axi_qdma_mm_awready),
    .m_axi_wready                         (axi_qdma_mm_wready),
    .m_axi_bid                            (axi_qdma_mm_bid),
    .m_axi_bresp                          (axi_qdma_mm_bresp),
    .m_axi_bvalid                         (axi_qdma_mm_bvalid),
    .m_axi_arready                        (axi_qdma_mm_arready),
    .m_axi_rid                            (axi_qdma_mm_rid),
    .m_axi_rdata                          (axi_qdma_mm_rdata),
    .m_axi_rresp                          (axi_qdma_mm_rresp),
    .m_axi_rlast                          (axi_qdma_mm_rlast),
    .m_axi_rvalid                         (axi_qdma_mm_rvalid),
    .m_axi_awid                           (axi_qdma_mm_awid),
    .m_axi_awaddr                         (axi_qdma_mm_awaddr),
    .m_axi_awuser                         (axi_qdma_mm_awuser),
    .m_axi_awlen                          (axi_qdma_mm_awlen),
    .m_axi_awsize                         (axi_qdma_mm_awsize),
    .m_axi_awburst                        (axi_qdma_mm_awburst),
    .m_axi_awprot                         (axi_qdma_mm_awprot),
    .m_axi_awvalid                        (axi_qdma_mm_awvalid),
    .m_axi_awlock                         (axi_qdma_mm_awlock),
    .m_axi_awcache                        (axi_qdma_mm_awcache),
    .m_axi_wdata                          (axi_qdma_mm_wdata),
    .m_axi_wuser                          (axi_qdma_mm_wuser),
    .m_axi_wstrb                          (axi_qdma_mm_wstrb),
    .m_axi_wlast                          (axi_qdma_mm_wlast),
    .m_axi_wvalid                         (axi_qdma_mm_wvalid),
    .m_axi_bready                         (axi_qdma_mm_bready),
    .m_axi_arid                           (axi_qdma_mm_arid),
    .m_axi_araddr                         (axi_qdma_mm_araddr),
    .m_axi_aruser                         (axi_qdma_mm_aruser),
    .m_axi_arlen                          (axi_qdma_mm_arlen),
    .m_axi_arsize                         (axi_qdma_mm_arsize),
    .m_axi_arburst                        (axi_qdma_mm_arburst),
    .m_axi_arprot                         (axi_qdma_mm_arprot),
    .m_axi_arvalid                        (axi_qdma_mm_arvalid),
    .m_axi_arlock                         (axi_qdma_mm_arlock),
    .m_axi_arcache                        (axi_qdma_mm_arcache),
    .m_axi_rready                         (axi_qdma_mm_rready),

`ifdef __synthesis__
    .pcie_rxp                             (pcie_rxp),
    .pcie_rxn                             (pcie_rxn),
    .pcie_txp                             (pcie_txp),
    .pcie_txn                             (pcie_txn),

    .m_axil_pcie_awvalid                  (axil_pcie_awvalid),
    .m_axil_pcie_awaddr                   (axil_pcie_awaddr),
    .m_axil_pcie_awready                  (axil_pcie_awready),
    .m_axil_pcie_wvalid                   (axil_pcie_wvalid),
    .m_axil_pcie_wdata                    (axil_pcie_wdata),
    .m_axil_pcie_wready                   (axil_pcie_wready),
    .m_axil_pcie_bvalid                   (axil_pcie_bvalid),
    .m_axil_pcie_bresp                    (axil_pcie_bresp),
    .m_axil_pcie_bready                   (axil_pcie_bready),
    .m_axil_pcie_arvalid                  (axil_pcie_arvalid),
    .m_axil_pcie_araddr                   (axil_pcie_araddr),
    .m_axil_pcie_arready                  (axil_pcie_arready),
    .m_axil_pcie_rvalid                   (axil_pcie_rvalid),
    .m_axil_pcie_rdata                    (axil_pcie_rdata),
    .m_axil_pcie_rresp                    (axil_pcie_rresp),
    .m_axil_pcie_rready                   (axil_pcie_rready),

    .pcie_refclk_p                        (pcie_refclk_p),
    .pcie_refclk_n                        (pcie_refclk_n),
    .pcie_rstn                            (pcie_rstn_int),
    .user_lnk_up                          (pcie_user_lnk_up),
    .phy_ready                            (pcie_phy_ready),
    .powerup_rstn                         (powerup_rstn),
`else // !`ifdef __synthesis__
    .s_axis_qdma_h2c_tvalid               (s_axis_qdma_h2c_sim_tvalid),
    .s_axis_qdma_h2c_tdata                (s_axis_qdma_h2c_sim_tdata),
    .s_axis_qdma_h2c_tcrc                 (s_axis_qdma_h2c_sim_tcrc),
    .s_axis_qdma_h2c_tlast                (s_axis_qdma_h2c_sim_tlast),
    .s_axis_qdma_h2c_tuser_qid            (s_axis_qdma_h2c_sim_tuser_qid),
    .s_axis_qdma_h2c_tuser_port_id        (s_axis_qdma_h2c_sim_tuser_port_id),
    .s_axis_qdma_h2c_tuser_err            (s_axis_qdma_h2c_sim_tuser_err),
    .s_axis_qdma_h2c_tuser_mdata          (s_axis_qdma_h2c_sim_tuser_mdata),
    .s_axis_qdma_h2c_tuser_mty            (s_axis_qdma_h2c_sim_tuser_mty),
    .s_axis_qdma_h2c_tuser_zero_byte      (s_axis_qdma_h2c_sim_tuser_zero_byte),
    .s_axis_qdma_h2c_tready               (s_axis_qdma_h2c_sim_tready),

    .m_axis_qdma_c2h_tvalid               (m_axis_qdma_c2h_sim_tvalid),
    .m_axis_qdma_c2h_tdata                (m_axis_qdma_c2h_sim_tdata),
    .m_axis_qdma_c2h_tcrc                 (m_axis_qdma_c2h_sim_tcrc),
    .m_axis_qdma_c2h_tlast                (m_axis_qdma_c2h_sim_tlast),
    .m_axis_qdma_c2h_ctrl_marker          (m_axis_qdma_c2h_sim_ctrl_marker),
    .m_axis_qdma_c2h_ctrl_port_id         (m_axis_qdma_c2h_sim_ctrl_port_id),
    .m_axis_qdma_c2h_ctrl_ecc             (m_axis_qdma_c2h_sim_ctrl_ecc),
    .m_axis_qdma_c2h_ctrl_len             (m_axis_qdma_c2h_sim_ctrl_len),
    .m_axis_qdma_c2h_ctrl_qid             (m_axis_qdma_c2h_sim_ctrl_qid),
    .m_axis_qdma_c2h_ctrl_has_cmpt        (m_axis_qdma_c2h_sim_ctrl_has_cmpt),
    .m_axis_qdma_c2h_mty                  (m_axis_qdma_c2h_sim_mty),
    .m_axis_qdma_c2h_tready               (m_axis_qdma_c2h_sim_tready),

    .m_axis_qdma_cpl_tvalid               (m_axis_qdma_cpl_sim_tvalid),
    .m_axis_qdma_cpl_tdata                (m_axis_qdma_cpl_sim_tdata),
    .m_axis_qdma_cpl_size                 (m_axis_qdma_cpl_sim_size),
    .m_axis_qdma_cpl_dpar                 (m_axis_qdma_cpl_sim_dpar),
    .m_axis_qdma_cpl_ctrl_qid             (m_axis_qdma_cpl_sim_ctrl_qid),
    .m_axis_qdma_cpl_ctrl_cmpt_type       (m_axis_qdma_cpl_sim_ctrl_cmpt_type),
    .m_axis_qdma_cpl_ctrl_wait_pld_pkt_id (m_axis_qdma_cpl_sim_ctrl_wait_pld_pkt_id),
    .m_axis_qdma_cpl_ctrl_port_id         (m_axis_qdma_cpl_sim_ctrl_port_id),
    .m_axis_qdma_cpl_ctrl_marker          (m_axis_qdma_cpl_sim_ctrl_marker),
    .m_axis_qdma_cpl_ctrl_user_trig       (m_axis_qdma_cpl_sim_ctrl_user_trig),
    .m_axis_qdma_cpl_ctrl_col_idx         (m_axis_qdma_cpl_sim_ctrl_col_idx),
    .m_axis_qdma_cpl_ctrl_err_idx         (m_axis_qdma_cpl_sim_ctrl_err_idx),
    .m_axis_qdma_cpl_ctrl_no_wrb_marker   (m_axis_qdma_cpl_sim_ctrl_no_wrb_marker),
    .m_axis_qdma_cpl_tready               (m_axis_qdma_cpl_sim_tready),
`endif

    .s_csr_prog_done                      (qdma_csr_prog_done),
    .s_axil_csr_awaddr                    (axil_qdma_csr_awaddr),
    .s_axil_csr_awprot                    (3'd0),
    .s_axil_csr_awvalid                   (axil_qdma_csr_awvalid),
    .s_axil_csr_awready                   (axil_qdma_csr_awready),
    .s_axil_csr_wdata                     (axil_qdma_csr_wdata),
    .s_axil_csr_wstrb                     (4'hf),
    .s_axil_csr_wvalid                    (axil_qdma_csr_wvalid),
    .s_axil_csr_wready                    (axil_qdma_csr_wready),
    .s_axil_csr_bvalid                    (axil_qdma_csr_bvalid),
    .s_axil_csr_bresp                     (axil_qdma_csr_bresp),
    .s_axil_csr_bready                    (axil_qdma_csr_bready),
    .s_axil_csr_araddr                    (axil_qdma_csr_araddr),
    .s_axil_csr_arprot                    (3'd0),
    .s_axil_csr_arvalid                   (axil_qdma_csr_arvalid),
    .s_axil_csr_arready                   (axil_qdma_csr_arready),
    .s_axil_csr_rdata                     (axil_qdma_csr_rdata),
    .s_axil_csr_rresp                     (axil_qdma_csr_rresp),
    .s_axil_csr_rvalid                    (axil_qdma_csr_rvalid),
    .s_axil_csr_rready                    (axil_qdma_csr_rready),

    .s_axib_awid                          ({1'd0,axi_sys_mem_awid}),
    .s_axib_awaddr                        (axi_sys_mem_awaddr),
    .s_axib_awregion                      (axi_sys_mem_awregion),
    .s_axib_awlen                         (axi_sys_mem_awlen),
    .s_axib_awsize                        (axi_sys_mem_awsize),
    .s_axib_awburst                       (axi_sys_mem_awburst),
    .s_axib_awvalid                       (axi_sys_mem_awvalid),
    .s_axib_wdata                         (axi_sys_mem_wdata),
    .s_axib_wstrb                         (axi_sys_mem_wstrb),
    .s_axib_wlast                         (axi_sys_mem_wlast),
    .s_axib_wvalid                        (axi_sys_mem_wvalid),
    .s_axib_wuser                         (axi_sys_mem_wuser),
    .s_axib_ruser                         (axi_sys_mem_ruser),
    .s_axib_bready                        (axi_sys_mem_bready),
    .s_axib_arid                          ({1'd0,axi_sys_mem_arid}),
    .s_axib_araddr                        (axi_sys_mem_araddr),
    .s_axib_aruser                        (axi_sys_mem_aruser),
    .s_axib_awuser                        (axi_sys_mem_awuser),
    .s_axib_arregion                      (axi_sys_mem_arregion),
    .s_axib_arlen                         (axi_sys_mem_arlen),
    .s_axib_arsize                        (axi_sys_mem_arsize),
    .s_axib_arburst                       (axi_sys_mem_arburst),
    .s_axib_arvalid                       (axi_sys_mem_arvalid),
    .s_axib_rready                        (axi_sys_mem_rready),
    .s_axib_awready                       (axi_sys_mem_awready),
    .s_axib_wready                        (axi_sys_mem_wready),
    .s_axib_bid                           (axi_sys_mem_bid),
    .s_axib_bresp                         (axi_sys_mem_bresp),
    .s_axib_bvalid                        (axi_sys_mem_bvalid),
    .s_axib_arready                       (axi_sys_mem_arready),
    .s_axib_rid                           (axi_sys_mem_rid),
    .s_axib_rdata                         (axi_sys_mem_rdata),
    .s_axib_rresp                         (axi_sys_mem_rresp),
    .s_axib_rlast                         (axi_sys_mem_rlast),
    .s_axib_rvalid                        (axi_sys_mem_rvalid),

    .mod_rstn                             (qdma_rstn),
    .mod_rst_done                         (qdma_rst_done),
    `ifdef __au55n__
    .ref_clk_100mhz                       (ref_clk_100mhz),
    `elsif __au55c__
    .ref_clk_100mhz                       (ref_clk_100mhz),
    `elsif __au50__
    .ref_clk_100mhz                       (ref_clk_100mhz),
    `elsif __au280__
    .ref_clk_100mhz                       (ref_clk_100mhz),        
    `endif

    .axil_aclk                            (axil_aclk),
    .axis_aclk                            (axis_aclk)
  );

// -----------------------------------------------------------------------------------------------------------------------------------------
// AXIL system configuration and router
// -----------------------------------------------------------------------------------------------------------------------------------------

  system_config #(
    .BUILD_TIMESTAMP (BUILD_TIMESTAMP),
    .NUM_CMAC_PORT   (NUM_CMAC_PORT)
  ) system_config_inst (
`ifdef __synthesis__
    .s_axil_awvalid      (axil_pcie_awvalid),
    .s_axil_awaddr       (axil_pcie_awaddr),
    .s_axil_awready      (axil_pcie_awready),
    .s_axil_wvalid       (axil_pcie_wvalid),
    .s_axil_wdata        (axil_pcie_wdata),
    .s_axil_wready       (axil_pcie_wready),
    .s_axil_bvalid       (axil_pcie_bvalid),
    .s_axil_bresp        (axil_pcie_bresp),
    .s_axil_bready       (axil_pcie_bready),
    .s_axil_arvalid      (axil_pcie_arvalid),
    .s_axil_araddr       (axil_pcie_araddr),
    .s_axil_arready      (axil_pcie_arready),
    .s_axil_rvalid       (axil_pcie_rvalid),
    .s_axil_rdata        (axil_pcie_rdata),
    .s_axil_rresp        (axil_pcie_rresp),
    .s_axil_rready       (axil_pcie_rready),
`else // !`ifdef __synthesis__
    .s_axil_awvalid      (s_axil_sim_awvalid),
    .s_axil_awaddr       (s_axil_sim_awaddr),
    .s_axil_awready      (s_axil_sim_awready),
    .s_axil_wvalid       (s_axil_sim_wvalid),
    .s_axil_wdata        (s_axil_sim_wdata),
    .s_axil_wready       (s_axil_sim_wready),
    .s_axil_bvalid       (s_axil_sim_bvalid),
    .s_axil_bresp        (s_axil_sim_bresp),
    .s_axil_bready       (s_axil_sim_bready),
    .s_axil_arvalid      (s_axil_sim_arvalid),
    .s_axil_araddr       (s_axil_sim_araddr),
    .s_axil_arready      (s_axil_sim_arready),
    .s_axil_rvalid       (s_axil_sim_rvalid),
    .s_axil_rdata        (s_axil_sim_rdata),
    .s_axil_rresp        (s_axil_sim_rresp),
    .s_axil_rready       (s_axil_sim_rready),
`endif

    .m_axil_qdma_awvalid (axil_qdma_awvalid),
    .m_axil_qdma_awaddr  (axil_qdma_awaddr),
    .m_axil_qdma_awready (axil_qdma_awready),
    .m_axil_qdma_wvalid  (axil_qdma_wvalid),
    .m_axil_qdma_wdata   (axil_qdma_wdata),
    .m_axil_qdma_wready  (axil_qdma_wready),
    .m_axil_qdma_bvalid  (axil_qdma_bvalid),
    .m_axil_qdma_bresp   (axil_qdma_bresp),
    .m_axil_qdma_bready  (axil_qdma_bready),
    .m_axil_qdma_arvalid (axil_qdma_arvalid),
    .m_axil_qdma_araddr  (axil_qdma_araddr),
    .m_axil_qdma_arready (axil_qdma_arready),
    .m_axil_qdma_rvalid  (axil_qdma_rvalid),
    .m_axil_qdma_rdata   (axil_qdma_rdata),
    .m_axil_qdma_rresp   (axil_qdma_rresp),
    .m_axil_qdma_rready  (axil_qdma_rready),

    .m_axil_qdma_csr_awaddr (axil_qdma_csr_awaddr),
    .m_axil_qdma_csr_awvalid(axil_qdma_csr_awvalid),
    // Only allowed to program axil csr interface when qdma_csr_prog_done is 1'b1
    .m_axil_qdma_csr_awready(axil_qdma_csr_awready && qdma_csr_prog_done),
    .m_axil_qdma_csr_wdata  (axil_qdma_csr_wdata),
    .m_axil_qdma_csr_wvalid (axil_qdma_csr_wvalid),
    .m_axil_qdma_csr_wready (axil_qdma_csr_wready),
    .m_axil_qdma_csr_bvalid (axil_qdma_csr_bvalid),
    .m_axil_qdma_csr_bresp  (axil_qdma_csr_bresp),
    .m_axil_qdma_csr_bready (axil_qdma_csr_bready),
    .m_axil_qdma_csr_araddr (axil_qdma_csr_araddr),
    .m_axil_qdma_csr_arvalid(axil_qdma_csr_arvalid),
    .m_axil_qdma_csr_arready(axil_qdma_csr_arready),
    .m_axil_qdma_csr_rdata  (axil_qdma_csr_rdata),
    .m_axil_qdma_csr_rresp  (axil_qdma_csr_rresp),
    .m_axil_qdma_csr_rvalid (axil_qdma_csr_rvalid),
    .m_axil_qdma_csr_rready (axil_qdma_csr_rready),

    .m_axil_adap_awvalid (axil_adap_awvalid),
    .m_axil_adap_awaddr  (axil_adap_awaddr),
    .m_axil_adap_awready (axil_adap_awready),
    .m_axil_adap_wvalid  (axil_adap_wvalid),
    .m_axil_adap_wdata   (axil_adap_wdata),
    .m_axil_adap_wready  (axil_adap_wready),
    .m_axil_adap_bvalid  (axil_adap_bvalid),
    .m_axil_adap_bresp   (axil_adap_bresp),
    .m_axil_adap_bready  (axil_adap_bready),
    .m_axil_adap_arvalid (axil_adap_arvalid),
    .m_axil_adap_araddr  (axil_adap_araddr),
    .m_axil_adap_arready (axil_adap_arready),
    .m_axil_adap_rvalid  (axil_adap_rvalid),
    .m_axil_adap_rdata   (axil_adap_rdata),
    .m_axil_adap_rresp   (axil_adap_rresp),
    .m_axil_adap_rready  (axil_adap_rready),

    .m_axil_cmac_awvalid (axil_cmac_awvalid),
    .m_axil_cmac_awaddr  (axil_cmac_awaddr),
    .m_axil_cmac_awready (axil_cmac_awready),
    .m_axil_cmac_wvalid  (axil_cmac_wvalid),
    .m_axil_cmac_wdata   (axil_cmac_wdata),
    .m_axil_cmac_wready  (axil_cmac_wready),
    .m_axil_cmac_bvalid  (axil_cmac_bvalid),
    .m_axil_cmac_bresp   (axil_cmac_bresp),
    .m_axil_cmac_bready  (axil_cmac_bready),
    .m_axil_cmac_arvalid (axil_cmac_arvalid),
    .m_axil_cmac_araddr  (axil_cmac_araddr),
    .m_axil_cmac_arready (axil_cmac_arready),
    .m_axil_cmac_rvalid  (axil_cmac_rvalid),
    .m_axil_cmac_rdata   (axil_cmac_rdata),
    .m_axil_cmac_rresp   (axil_cmac_rresp),
    .m_axil_cmac_rready  (axil_cmac_rready),

    .m_axil_rdma_awvalid (axil_rdma_awvalid),
    .m_axil_rdma_awaddr  (axil_rdma_awaddr),
    .m_axil_rdma_awready (axil_rdma_awready),
    .m_axil_rdma_wvalid  (axil_rdma_wvalid),
    .m_axil_rdma_wdata   (axil_rdma_wdata),
    .m_axil_rdma_wready  (axil_rdma_wready),
    .m_axil_rdma_bvalid  (axil_rdma_bvalid),
    .m_axil_rdma_bresp   (axil_rdma_bresp),
    .m_axil_rdma_bready  (axil_rdma_bready),
    .m_axil_rdma_arvalid (axil_rdma_arvalid),
    .m_axil_rdma_araddr  (axil_rdma_araddr),
    .m_axil_rdma_arready (axil_rdma_arready),
    .m_axil_rdma_rvalid  (axil_rdma_rvalid),
    .m_axil_rdma_rdata   (axil_rdma_rdata),
    .m_axil_rdma_rresp   (axil_rdma_rresp),
    .m_axil_rdma_rready  (axil_rdma_rready),

    .m_axil_box0_awvalid (axil_box0_awvalid),
    .m_axil_box0_awaddr  (axil_box0_awaddr),
    .m_axil_box0_awready (axil_box0_awready),
    .m_axil_box0_wvalid  (axil_box0_wvalid),
    .m_axil_box0_wdata   (axil_box0_wdata),
    .m_axil_box0_wready  (axil_box0_wready),
    .m_axil_box0_bvalid  (axil_box0_bvalid),
    .m_axil_box0_bresp   (axil_box0_bresp),
    .m_axil_box0_bready  (axil_box0_bready),
    .m_axil_box0_arvalid (axil_box0_arvalid),
    .m_axil_box0_araddr  (axil_box0_araddr),
    .m_axil_box0_arready (axil_box0_arready),
    .m_axil_box0_rvalid  (axil_box0_rvalid),
    .m_axil_box0_rdata   (axil_box0_rdata),
    .m_axil_box0_rresp   (axil_box0_rresp),
    .m_axil_box0_rready  (axil_box0_rready),

    .m_axil_box1_awvalid (axil_box1_awvalid),
    .m_axil_box1_awaddr  (axil_box1_awaddr),
    .m_axil_box1_awready (axil_box1_awready),
    .m_axil_box1_wvalid  (axil_box1_wvalid),
    .m_axil_box1_wdata   (axil_box1_wdata),
    .m_axil_box1_wready  (axil_box1_wready),
    .m_axil_box1_bvalid  (axil_box1_bvalid),
    .m_axil_box1_bresp   (axil_box1_bresp),
    .m_axil_box1_bready  (axil_box1_bready),
    .m_axil_box1_arvalid (axil_box1_arvalid),
    .m_axil_box1_araddr  (axil_box1_araddr),
    .m_axil_box1_arready (axil_box1_arready),
    .m_axil_box1_rvalid  (axil_box1_rvalid),
    .m_axil_box1_rdata   (axil_box1_rdata),
    .m_axil_box1_rresp   (axil_box1_rresp),
    .m_axil_box1_rready  (axil_box1_rready),

    .shell_rstn          (shell_rstn),
    .shell_rst_done      (shell_rst_done),
    .user_rstn           (user_rstn),
    .user_rst_done       (user_rst_done),

    .aclk                (axil_aclk),
    .aresetn             (powerup_rstn)
  );

// -----------------------------------------------------------------------------------------------------------------------------------------
// RDMA ROCEv2 core (ERNIC)
// -----------------------------------------------------------------------------------------------------------------------------------------

  // TODO: retry buffer and hardware handshaking are not supported at the moment
  rdma_subsystem_wrapper rdma_subsystem_inst (
    // AXIL interface for RDMA control register
    .s_axil_awaddr    (axil_rdma_awaddr),
    .s_axil_awvalid   (axil_rdma_awvalid),
    .s_axil_awready   (axil_rdma_awready),
    .s_axil_wdata     (axil_rdma_wdata),
    .s_axil_wstrb     (4'hf),
    .s_axil_wvalid    (axil_rdma_wvalid),
    .s_axil_wready    (axil_rdma_wready),
    .s_axil_araddr    (axil_rdma_araddr),
    .s_axil_arvalid   (axil_rdma_arvalid),
    .s_axil_arready   (axil_rdma_arready),
    .s_axil_rdata     (axil_rdma_rdata),
    .s_axil_rvalid    (axil_rdma_rvalid),
    .s_axil_rresp     (axil_rdma_rresp),
    .s_axil_rready    (axil_rdma_rready),
    .s_axil_bresp     (axil_rdma_bresp),
    .s_axil_bvalid    (axil_rdma_bvalid),
    .s_axil_bready    (axil_rdma_bready),

    // RDMA TX interface (including roce and non-roce packets) to CMAC TX path
    .m_axis_merged_tx_tdata  (rdma_merged_tx_axis_tdata),
    .m_axis_merged_tx_tkeep  (rdma_merged_tx_axis_tkeep),
    .m_axis_merged_tx_tvalid (rdma_merged_tx_axis_tvalid),
    .m_axis_merged_tx_tlast  (rdma_merged_tx_axis_tlast),
    .m_axis_merged_tx_tready (rdma_merged_tx_axis_tready),

    // Non-RDMA packets straight from QDMA H2C (PF0), merged with RoCE TX in the core
    .s_qdma2rdma_non_roce_axis_tdata    (axis_qdma_h2c_tdata[511:0]),
    .s_qdma2rdma_non_roce_axis_tkeep    (axis_qdma_h2c_tkeep[63:0]),
    .s_qdma2rdma_non_roce_axis_tvalid   (axis_qdma_h2c_tvalid[0]),
    .s_qdma2rdma_non_roce_axis_tlast    (axis_qdma_h2c_tlast[0]),
    .s_qdma2rdma_non_roce_axis_tready   (axis_qdma_h2c_tready[0]),

    // RDMA RX interface from CMAC RX, no rx backpressure
    .s_cmac2rdma_roce_axis_tdata        (cmac2rdma_roce_axis_tdata),
    .s_cmac2rdma_roce_axis_tkeep        (cmac2rdma_roce_axis_tkeep),
    .s_cmac2rdma_roce_axis_tvalid       (cmac2rdma_roce_axis_tvalid),
    .s_cmac2rdma_roce_axis_tlast        (cmac2rdma_roce_axis_tlast),
    .s_cmac2rdma_roce_axis_tuser        (cmac2rdma_roce_axis_tuser),

    // Non-RDMA packets from CMAC RX bypassing RDMA, no rx backpressure
    .s_cmac2rdma_non_roce_axis_tdata    (512'd0),
    .s_cmac2rdma_non_roce_axis_tkeep    (64'd0),
    .s_cmac2rdma_non_roce_axis_tvalid   (1'b0),
    .s_cmac2rdma_non_roce_axis_tlast    (1'b0),
    .s_cmac2rdma_non_roce_axis_tuser    (1'b0),

    // Non-RDMA packets bypassing RDMA to QDMA RX
    .m_rdma2qdma_non_roce_axis_tdata    (),
    .m_rdma2qdma_non_roce_axis_tkeep    (),
    .m_rdma2qdma_non_roce_axis_tvalid   (),
    .m_rdma2qdma_non_roce_axis_tlast    (),
    .m_rdma2qdma_non_roce_axis_tready   (1'b1),

    // invalidate or immediate data from roce IETH/IMMDT header
    .m_rdma2user_ieth_immdt_axis_tdata  (rdma2user_ieth_immdt_axis_tdata),
    .m_rdma2user_ieth_immdt_axis_tlast  (rdma2user_ieth_immdt_axis_tlast),
    .m_rdma2user_ieth_immdt_axis_tvalid (rdma2user_ieth_immdt_axis_tvalid),
    .m_rdma2user_ieth_immdt_axis_trdy   (rdma2user_ieth_immdt_axis_trdy),

    // RDMA AXI MM interface used to store payload from RDMA MAD, Send or Write operation
    .m_axi_rdma_send_write_payload_store_awid    (axi_rdma_send_write_payload_awid),
    .m_axi_rdma_send_write_payload_store_awaddr  (axi_rdma_send_write_payload_awaddr),
    .m_axi_rdma_send_write_payload_store_awuser  (axi_rdma_send_write_payload_awuser),
    .m_axi_rdma_send_write_payload_store_awlen   (axi_rdma_send_write_payload_awlen),
    .m_axi_rdma_send_write_payload_store_awsize  (axi_rdma_send_write_payload_awsize),
    .m_axi_rdma_send_write_payload_store_awburst (axi_rdma_send_write_payload_awburst),
    .m_axi_rdma_send_write_payload_store_awcache (axi_rdma_send_write_payload_awcache),
    .m_axi_rdma_send_write_payload_store_awprot  (axi_rdma_send_write_payload_awprot),
    .m_axi_rdma_send_write_payload_store_awvalid (axi_rdma_send_write_payload_awvalid),
    .m_axi_rdma_send_write_payload_store_awready (axi_rdma_send_write_payload_awready),
    .m_axi_rdma_send_write_payload_store_wdata   (axi_rdma_send_write_payload_wdata),
    .m_axi_rdma_send_write_payload_store_wstrb   (axi_rdma_send_write_payload_wstrb),
    .m_axi_rdma_send_write_payload_store_wlast   (axi_rdma_send_write_payload_wlast),
    .m_axi_rdma_send_write_payload_store_wvalid  (axi_rdma_send_write_payload_wvalid),
    .m_axi_rdma_send_write_payload_store_wready  (axi_rdma_send_write_payload_wready),
    .m_axi_rdma_send_write_payload_store_awlock  (axi_rdma_send_write_payload_awlock),
    .m_axi_rdma_send_write_payload_store_bid     (axi_rdma_send_write_payload_bid),
    .m_axi_rdma_send_write_payload_store_bresp   (axi_rdma_send_write_payload_bresp),
    .m_axi_rdma_send_write_payload_store_bvalid  (axi_rdma_send_write_payload_bvalid),
    .m_axi_rdma_send_write_payload_store_bready  (axi_rdma_send_write_payload_bready),
    .m_axi_rdma_send_write_payload_store_arid    (axi_rdma_send_write_payload_arid),
    .m_axi_rdma_send_write_payload_store_araddr  (axi_rdma_send_write_payload_araddr),
    .m_axi_rdma_send_write_payload_store_arlen   (axi_rdma_send_write_payload_arlen),
    .m_axi_rdma_send_write_payload_store_arsize  (axi_rdma_send_write_payload_arsize),
    .m_axi_rdma_send_write_payload_store_arburst (axi_rdma_send_write_payload_arburst),
    .m_axi_rdma_send_write_payload_store_arcache (axi_rdma_send_write_payload_arcache),
    .m_axi_rdma_send_write_payload_store_arprot  (axi_rdma_send_write_payload_arprot),
    .m_axi_rdma_send_write_payload_store_arvalid (axi_rdma_send_write_payload_arvalid),
    .m_axi_rdma_send_write_payload_store_arready (axi_rdma_send_write_payload_arready),
    .m_axi_rdma_send_write_payload_store_rid     (axi_rdma_send_write_payload_rid),
    .m_axi_rdma_send_write_payload_store_rdata   (axi_rdma_send_write_payload_rdata),
    .m_axi_rdma_send_write_payload_store_rresp   (axi_rdma_send_write_payload_rresp),
    .m_axi_rdma_send_write_payload_store_rlast   (axi_rdma_send_write_payload_rlast),
    .m_axi_rdma_send_write_payload_store_rvalid  (axi_rdma_send_write_payload_rvalid),
    .m_axi_rdma_send_write_payload_store_rready  (axi_rdma_send_write_payload_rready),
    .m_axi_rdma_send_write_payload_store_arlock  (axi_rdma_send_write_payload_arlock),

    // RDMA AXI MM interface used to store payload from RDMA Read response operation
    .m_axi_rdma_rsp_payload_awid          (axi_rdma_rsp_payload_awid),
    .m_axi_rdma_rsp_payload_awaddr        (axi_rdma_rsp_payload_awaddr),
    .m_axi_rdma_rsp_payload_awlen         (axi_rdma_rsp_payload_awlen),
    .m_axi_rdma_rsp_payload_awsize        (axi_rdma_rsp_payload_awsize),
    .m_axi_rdma_rsp_payload_awburst       (axi_rdma_rsp_payload_awburst),
    .m_axi_rdma_rsp_payload_awcache       (axi_rdma_rsp_payload_awcache),
    .m_axi_rdma_rsp_payload_awprot        (axi_rdma_rsp_payload_awprot),
    .m_axi_rdma_rsp_payload_awvalid       (axi_rdma_rsp_payload_awvalid),
    .m_axi_rdma_rsp_payload_awready       (axi_rdma_rsp_payload_awready),
    .m_axi_rdma_rsp_payload_wdata         (axi_rdma_rsp_payload_wdata),
    .m_axi_rdma_rsp_payload_wstrb         (axi_rdma_rsp_payload_wstrb),
    .m_axi_rdma_rsp_payload_wlast         (axi_rdma_rsp_payload_wlast),
    .m_axi_rdma_rsp_payload_wvalid        (axi_rdma_rsp_payload_wvalid),
    .m_axi_rdma_rsp_payload_wready        (axi_rdma_rsp_payload_wready),
    .m_axi_rdma_rsp_payload_awlock        (axi_rdma_rsp_payload_awlock),
    .m_axi_rdma_rsp_payload_bid           (axi_rdma_rsp_payload_bid),
    .m_axi_rdma_rsp_payload_bresp         (axi_rdma_rsp_payload_bresp),
    .m_axi_rdma_rsp_payload_bvalid        (axi_rdma_rsp_payload_bvalid),
    .m_axi_rdma_rsp_payload_bready        (axi_rdma_rsp_payload_bready),
    .m_axi_rdma_rsp_payload_arid          (axi_rdma_rsp_payload_arid),
    .m_axi_rdma_rsp_payload_araddr        (axi_rdma_rsp_payload_araddr),
    .m_axi_rdma_rsp_payload_arlen         (axi_rdma_rsp_payload_arlen),
    .m_axi_rdma_rsp_payload_arsize        (axi_rdma_rsp_payload_arsize),
    .m_axi_rdma_rsp_payload_arburst       (axi_rdma_rsp_payload_arburst),
    .m_axi_rdma_rsp_payload_arcache       (axi_rdma_rsp_payload_arcache),
    .m_axi_rdma_rsp_payload_arprot        (axi_rdma_rsp_payload_arprot),
    .m_axi_rdma_rsp_payload_arvalid       (axi_rdma_rsp_payload_arvalid),
    .m_axi_rdma_rsp_payload_arready       (axi_rdma_rsp_payload_arready),
    .m_axi_rdma_rsp_payload_rid           (axi_rdma_rsp_payload_rid),
    .m_axi_rdma_rsp_payload_rdata         (axi_rdma_rsp_payload_rdata),
    .m_axi_rdma_rsp_payload_rresp         (axi_rdma_rsp_payload_rresp),
    .m_axi_rdma_rsp_payload_rlast         (axi_rdma_rsp_payload_rlast),
    .m_axi_rdma_rsp_payload_rvalid        (axi_rdma_rsp_payload_rvalid),
    .m_axi_rdma_rsp_payload_rready        (axi_rdma_rsp_payload_rready),
    .m_axi_rdma_rsp_payload_arlock        (axi_rdma_rsp_payload_arlock),

    // RDMA AXI MM interface used to fetch WQE entries in the senq queue from DDR by the QP manager
    .m_axi_qp_get_wqe_awid                (axi_rdma_get_wqe_awid),
    .m_axi_qp_get_wqe_awaddr              (axi_rdma_get_wqe_awaddr),
    .m_axi_qp_get_wqe_awlen               (axi_rdma_get_wqe_awlen),
    .m_axi_qp_get_wqe_awsize              (axi_rdma_get_wqe_awsize),
    .m_axi_qp_get_wqe_awburst             (axi_rdma_get_wqe_awburst),
    .m_axi_qp_get_wqe_awcache             (axi_rdma_get_wqe_awcache),
    .m_axi_qp_get_wqe_awprot              (axi_rdma_get_wqe_awprot),
    .m_axi_qp_get_wqe_awvalid             (axi_rdma_get_wqe_awvalid),
    .m_axi_qp_get_wqe_awready             (axi_rdma_get_wqe_awready),
    .m_axi_qp_get_wqe_wdata               (axi_rdma_get_wqe_wdata),
    .m_axi_qp_get_wqe_wstrb               (axi_rdma_get_wqe_wstrb),
    .m_axi_qp_get_wqe_wlast               (axi_rdma_get_wqe_wlast),
    .m_axi_qp_get_wqe_wvalid              (axi_rdma_get_wqe_wvalid),
    .m_axi_qp_get_wqe_wready              (axi_rdma_get_wqe_wready),
    .m_axi_qp_get_wqe_awlock              (axi_rdma_get_wqe_awlock),
    .m_axi_qp_get_wqe_bid                 (axi_rdma_get_wqe_bid),
    .m_axi_qp_get_wqe_bresp               (axi_rdma_get_wqe_bresp),
    .m_axi_qp_get_wqe_bvalid              (axi_rdma_get_wqe_bvalid),
    .m_axi_qp_get_wqe_bready              (axi_rdma_get_wqe_bready),
    .m_axi_qp_get_wqe_arid                (axi_rdma_get_wqe_arid),
    .m_axi_qp_get_wqe_araddr              (axi_rdma_get_wqe_araddr),
    .m_axi_qp_get_wqe_arlen               (axi_rdma_get_wqe_arlen),
    .m_axi_qp_get_wqe_arsize              (axi_rdma_get_wqe_arsize),
    .m_axi_qp_get_wqe_arburst             (axi_rdma_get_wqe_arburst),
    .m_axi_qp_get_wqe_arcache             (axi_rdma_get_wqe_arcache),
    .m_axi_qp_get_wqe_arprot              (axi_rdma_get_wqe_arprot),
    .m_axi_qp_get_wqe_arvalid             (axi_rdma_get_wqe_arvalid),
    .m_axi_qp_get_wqe_arready             (axi_rdma_get_wqe_arready),
    .m_axi_qp_get_wqe_rid                 (axi_rdma_get_wqe_rid),
    .m_axi_qp_get_wqe_rdata               (axi_rdma_get_wqe_rdata),
    .m_axi_qp_get_wqe_rresp               (axi_rdma_get_wqe_rresp),
    .m_axi_qp_get_wqe_rlast               (axi_rdma_get_wqe_rlast),
    .m_axi_qp_get_wqe_rvalid              (axi_rdma_get_wqe_rvalid),
    .m_axi_qp_get_wqe_rready              (axi_rdma_get_wqe_rready),
    .m_axi_qp_get_wqe_arlock              (axi_rdma_get_wqe_arlock),

    // TODO: In the current implementation, we do not consider retry buffer
    // RDMA AXI MM interface used to store payload of an outgoing RDMA write packet to a retry buffer
    .m_axi_payload_to_retry_buf_awid     (),
    .m_axi_payload_to_retry_buf_awaddr   (),
    .m_axi_payload_to_retry_buf_awlen    (),
    .m_axi_payload_to_retry_buf_awsize   (),
    .m_axi_payload_to_retry_buf_awburst  (),
    .m_axi_payload_to_retry_buf_awcache  (),
    .m_axi_payload_to_retry_buf_awprot   (),
    .m_axi_payload_to_retry_buf_awvalid  (),
    .m_axi_payload_to_retry_buf_awready  (1'b1),
    .m_axi_payload_to_retry_buf_wdata    (),
    .m_axi_payload_to_retry_buf_wstrb    (),
    .m_axi_payload_to_retry_buf_wlast    (),
    .m_axi_payload_to_retry_buf_wvalid   (),
    .m_axi_payload_to_retry_buf_wready   (1'b1),
    .m_axi_payload_to_retry_buf_awlock   (),
    .m_axi_payload_to_retry_buf_bid      (1'b0),
    .m_axi_payload_to_retry_buf_bresp    (2'd0),
    .m_axi_payload_to_retry_buf_bvalid   (1'b0),
    .m_axi_payload_to_retry_buf_bready   (),
    .m_axi_payload_to_retry_buf_arid     (),
    .m_axi_payload_to_retry_buf_araddr   (),
    .m_axi_payload_to_retry_buf_arlen    (),
    .m_axi_payload_to_retry_buf_arsize   (),
    .m_axi_payload_to_retry_buf_arburst  (),
    .m_axi_payload_to_retry_buf_arcache  (),
    .m_axi_payload_to_retry_buf_arprot   (),
    .m_axi_payload_to_retry_buf_arvalid  (),
    .m_axi_payload_to_retry_buf_arready  (1'b1),
    .m_axi_payload_to_retry_buf_rid      (1'b0),
    .m_axi_payload_to_retry_buf_rdata    (512'd0),
    .m_axi_payload_to_retry_buf_rresp    (2'd0),
    .m_axi_payload_to_retry_buf_rlast    (1'b0),
    .m_axi_payload_to_retry_buf_rvalid   (1'b0),
    .m_axi_payload_to_retry_buf_rready   (),
    .m_axi_payload_to_retry_buf_arlock   (),

    // RDMA AXI MM interface used to get payload of an outgoing RDMA send/write and read response packets
    .m_axi_pktgen_get_payload_awid       (axi_rdma_get_payload_awid),
    .m_axi_pktgen_get_payload_awaddr     (axi_rdma_get_payload_awaddr),
    .m_axi_pktgen_get_payload_awlen      (axi_rdma_get_payload_awlen),
    .m_axi_pktgen_get_payload_awsize     (axi_rdma_get_payload_awsize),
    .m_axi_pktgen_get_payload_awburst    (axi_rdma_get_payload_awburst),
    .m_axi_pktgen_get_payload_awcache    (axi_rdma_get_payload_awcache),
    .m_axi_pktgen_get_payload_awprot     (axi_rdma_get_payload_awprot),
    .m_axi_pktgen_get_payload_awvalid    (axi_rdma_get_payload_awvalid),
    .m_axi_pktgen_get_payload_awready    (axi_rdma_get_payload_awready),
    .m_axi_pktgen_get_payload_wdata      (axi_rdma_get_payload_wdata),
    .m_axi_pktgen_get_payload_wstrb      (axi_rdma_get_payload_wstrb),
    .m_axi_pktgen_get_payload_wlast      (axi_rdma_get_payload_wlast),
    .m_axi_pktgen_get_payload_wvalid     (axi_rdma_get_payload_wvalid),
    .m_axi_pktgen_get_payload_wready     (axi_rdma_get_payload_wready),
    .m_axi_pktgen_get_payload_awlock     (axi_rdma_get_payload_awlock),
    .m_axi_pktgen_get_payload_bid        (axi_rdma_get_payload_bid),
    .m_axi_pktgen_get_payload_bresp      (axi_rdma_get_payload_bresp),
    .m_axi_pktgen_get_payload_bvalid     (axi_rdma_get_payload_bvalid),
    .m_axi_pktgen_get_payload_bready     (axi_rdma_get_payload_bready),
    .m_axi_pktgen_get_payload_arid       (axi_rdma_get_payload_arid),
    .m_axi_pktgen_get_payload_araddr     (axi_rdma_get_payload_araddr),
    .m_axi_pktgen_get_payload_arlen      (axi_rdma_get_payload_arlen),
    .m_axi_pktgen_get_payload_arsize     (axi_rdma_get_payload_arsize),
    .m_axi_pktgen_get_payload_arburst    (axi_rdma_get_payload_arburst),
    .m_axi_pktgen_get_payload_arcache    (axi_rdma_get_payload_arcache),
    .m_axi_pktgen_get_payload_arprot     (axi_rdma_get_payload_arprot),
    .m_axi_pktgen_get_payload_arvalid    (axi_rdma_get_payload_arvalid),
    .m_axi_pktgen_get_payload_arready    (axi_rdma_get_payload_arready),
    .m_axi_pktgen_get_payload_rid        (axi_rdma_get_payload_rid),
    .m_axi_pktgen_get_payload_rdata      (axi_rdma_get_payload_rdata),
    .m_axi_pktgen_get_payload_rresp      (axi_rdma_get_payload_rresp),
    .m_axi_pktgen_get_payload_rlast      (axi_rdma_get_payload_rlast),
    .m_axi_pktgen_get_payload_rvalid     (axi_rdma_get_payload_rvalid),
    .m_axi_pktgen_get_payload_rready     (axi_rdma_get_payload_rready),
    .m_axi_pktgen_get_payload_arlock     (axi_rdma_get_payload_arlock),

    // RDMA AXI MM interface used to write completion entries to a completion queue in the DDR
    .m_axi_write_completion_awid         (axi_rdma_completion_awid),
    .m_axi_write_completion_awaddr       (axi_rdma_completion_awaddr),
    .m_axi_write_completion_awlen        (axi_rdma_completion_awlen),
    .m_axi_write_completion_awsize       (axi_rdma_completion_awsize),
    .m_axi_write_completion_awburst      (axi_rdma_completion_awburst),
    .m_axi_write_completion_awcache      (axi_rdma_completion_awcache),
    .m_axi_write_completion_awprot       (axi_rdma_completion_awprot),
    .m_axi_write_completion_awvalid      (axi_rdma_completion_awvalid),
    .m_axi_write_completion_awready      (axi_rdma_completion_awready),
    .m_axi_write_completion_wdata        (axi_rdma_completion_wdata),
    .m_axi_write_completion_wstrb        (axi_rdma_completion_wstrb),
    .m_axi_write_completion_wlast        (axi_rdma_completion_wlast),
    .m_axi_write_completion_wvalid       (axi_rdma_completion_wvalid),
    .m_axi_write_completion_wready       (axi_rdma_completion_wready),
    .m_axi_write_completion_awlock       (axi_rdma_completion_awlock),
    .m_axi_write_completion_bid          (axi_rdma_completion_bid),
    .m_axi_write_completion_bresp        (axi_rdma_completion_bresp),
    .m_axi_write_completion_bvalid       (axi_rdma_completion_bvalid),
    .m_axi_write_completion_bready       (axi_rdma_completion_bready),
    .m_axi_write_completion_arid         (axi_rdma_completion_arid),
    .m_axi_write_completion_araddr       (axi_rdma_completion_araddr),
    .m_axi_write_completion_arlen        (axi_rdma_completion_arlen),
    .m_axi_write_completion_arsize       (axi_rdma_completion_arsize),
    .m_axi_write_completion_arburst      (axi_rdma_completion_arburst),
    .m_axi_write_completion_arcache      (axi_rdma_completion_arcache),
    .m_axi_write_completion_arprot       (axi_rdma_completion_arprot),
    .m_axi_write_completion_arvalid      (axi_rdma_completion_arvalid),
    .m_axi_write_completion_arready      (axi_rdma_completion_arready),
    .m_axi_write_completion_rid          (axi_rdma_completion_rid),
    .m_axi_write_completion_rdata        (axi_rdma_completion_rdata),
    .m_axi_write_completion_rresp        (axi_rdma_completion_rresp),
    .m_axi_write_completion_rlast        (axi_rdma_completion_rlast),
    .m_axi_write_completion_rvalid       (axi_rdma_completion_rvalid),
    .m_axi_write_completion_rready       (axi_rdma_completion_rready),
    .m_axi_write_completion_arlock       (axi_rdma_completion_arlock),

    // TODO: In the current implementation, we do not consider hardware handshaking from user logic
    // HW handshaking from user logic: Send WQE completion queue doorbell
    .resp_hndler_o_send_cq_db_cnt_valid(resp_hndler_o_send_cq_db_cnt_valid),
    .resp_hndler_o_send_cq_db_addr     (resp_hndler_o_send_cq_db_addr),
    .resp_hndler_o_send_cq_db_cnt      (resp_hndler_o_send_cq_db_cnt),
    .resp_hndler_i_send_cq_db_rdy      (resp_hndler_i_send_cq_db_rdy),

    // HW handshaking from user logic: Send WQE producer index doorbell
    .i_qp_sq_pidb_hndshk               (i_qp_sq_pidb_hndshk),
    .i_qp_sq_pidb_wr_addr_hndshk       (i_qp_sq_pidb_wr_addr_hndshk),
    .i_qp_sq_pidb_wr_valid_hndshk      (i_qp_sq_pidb_wr_valid_hndshk),
    .o_qp_sq_pidb_wr_rdy               (o_qp_sq_pidb_wr_rdy),

    // HW handshaking from user logic: RDMA-Send consumer index doorbell
    .i_qp_rq_cidb_hndshk               (i_qp_rq_cidb_hndshk),
    .i_qp_rq_cidb_wr_addr_hndshk       (i_qp_rq_cidb_wr_addr_hndshk),
    .i_qp_rq_cidb_wr_valid_hndshk      (i_qp_rq_cidb_wr_valid_hndshk),
    .o_qp_rq_cidb_wr_rdy               (o_qp_rq_cidb_wr_rdy),

    // HW handshaking from user logic: RDMA-Send producer index doorbell
    .rx_pkt_hndler_o_rq_db_data        (rx_pkt_hndler_o_rq_db_data),
    .rx_pkt_hndler_o_rq_db_addr        (rx_pkt_hndler_o_rq_db_addr),
    .rx_pkt_hndler_o_rq_db_data_valid  (rx_pkt_hndler_o_rq_db_data_valid),
    .rx_pkt_hndler_i_rq_db_rdy         (rx_pkt_hndler_i_rq_db_rdy),

    .rnic_intr    (rdma_intr),

    .mod_rstn     (rdma_rstn),
    .mod_rst_done (rdma_rst_done),
    .rdma_resetn_done (),
    .axil_clk     (axil_aclk),
    .axis_clk     (axis_aclk)
  );

  axi_5to2_interconnect_to_sys_mem axi_interconnect_to_sys_mem_inst(
    .s_axi_rdma_get_wqe_awid               (axi_rdma_get_wqe_awid),
    .s_axi_rdma_get_wqe_awaddr             (axi_rdma_get_wqe_awaddr),
    .s_axi_rdma_get_wqe_awqos              (axi_rdma_get_wqe_awqos),
    .s_axi_rdma_get_wqe_awlen              (axi_rdma_get_wqe_awlen),
    .s_axi_rdma_get_wqe_awsize             (axi_rdma_get_wqe_awsize),
    .s_axi_rdma_get_wqe_awburst            (axi_rdma_get_wqe_awburst),
    .s_axi_rdma_get_wqe_awcache            (axi_rdma_get_wqe_awcache),
    .s_axi_rdma_get_wqe_awprot             (axi_rdma_get_wqe_awprot),
    .s_axi_rdma_get_wqe_awvalid            (axi_rdma_get_wqe_awvalid),
    .s_axi_rdma_get_wqe_awready            (axi_rdma_get_wqe_awready),
    .s_axi_rdma_get_wqe_wdata              (axi_rdma_get_wqe_wdata),
    .s_axi_rdma_get_wqe_wstrb              (axi_rdma_get_wqe_wstrb),
    .s_axi_rdma_get_wqe_wlast              (axi_rdma_get_wqe_wlast),
    .s_axi_rdma_get_wqe_wvalid             (axi_rdma_get_wqe_wvalid),
    .s_axi_rdma_get_wqe_wready             (axi_rdma_get_wqe_wready),
    .s_axi_rdma_get_wqe_awlock             (axi_rdma_get_wqe_awlock),
    .s_axi_rdma_get_wqe_bid                (axi_rdma_get_wqe_bid),
    .s_axi_rdma_get_wqe_bresp              (axi_rdma_get_wqe_bresp),
    .s_axi_rdma_get_wqe_bvalid             (axi_rdma_get_wqe_bvalid),
    .s_axi_rdma_get_wqe_bready             (axi_rdma_get_wqe_bready),
    .s_axi_rdma_get_wqe_arid               (axi_rdma_get_wqe_arid),
    .s_axi_rdma_get_wqe_araddr             (axi_rdma_get_wqe_araddr),
    .s_axi_rdma_get_wqe_arlen              (axi_rdma_get_wqe_arlen),
    .s_axi_rdma_get_wqe_arsize             (axi_rdma_get_wqe_arsize),
    .s_axi_rdma_get_wqe_arburst            (axi_rdma_get_wqe_arburst),
    .s_axi_rdma_get_wqe_arcache            (axi_rdma_get_wqe_arcache),
    .s_axi_rdma_get_wqe_arprot             (axi_rdma_get_wqe_arprot),
    .s_axi_rdma_get_wqe_arvalid            (axi_rdma_get_wqe_arvalid),
    .s_axi_rdma_get_wqe_arready            (axi_rdma_get_wqe_arready),
    .s_axi_rdma_get_wqe_rid                (axi_rdma_get_wqe_rid),
    .s_axi_rdma_get_wqe_rdata              (axi_rdma_get_wqe_rdata),
    .s_axi_rdma_get_wqe_rresp              (axi_rdma_get_wqe_rresp),
    .s_axi_rdma_get_wqe_rlast              (axi_rdma_get_wqe_rlast),
    .s_axi_rdma_get_wqe_rvalid             (axi_rdma_get_wqe_rvalid),
    .s_axi_rdma_get_wqe_rready             (axi_rdma_get_wqe_rready),
    .s_axi_rdma_get_wqe_arlock             (axi_rdma_get_wqe_arlock),
    .s_axi_rdma_get_wqe_arqos              (axi_rdma_get_wqe_arqos),

    .s_axi_rdma_get_payload_awid           (axi_rdma_get_payload_awid),
    .s_axi_rdma_get_payload_awaddr         (axi_rdma_get_payload_awaddr),
    .s_axi_rdma_get_payload_awqos          (axi_rdma_get_payload_awqos),
    .s_axi_rdma_get_payload_awlen          (axi_rdma_get_payload_awlen),
    .s_axi_rdma_get_payload_awsize         (axi_rdma_get_payload_awsize),
    .s_axi_rdma_get_payload_awburst        (axi_rdma_get_payload_awburst),
    .s_axi_rdma_get_payload_awcache        (axi_rdma_get_payload_awcache),
    .s_axi_rdma_get_payload_awprot         (axi_rdma_get_payload_awprot),
    .s_axi_rdma_get_payload_awvalid        (axi_rdma_get_payload_awvalid),
    .s_axi_rdma_get_payload_awready        (axi_rdma_get_payload_awready),
    .s_axi_rdma_get_payload_wdata          (axi_rdma_get_payload_wdata),
    .s_axi_rdma_get_payload_wstrb          (axi_rdma_get_payload_wstrb),
    .s_axi_rdma_get_payload_wlast          (axi_rdma_get_payload_wlast),
    .s_axi_rdma_get_payload_wvalid         (axi_rdma_get_payload_wvalid),
    .s_axi_rdma_get_payload_wready         (axi_rdma_get_payload_wready),
    .s_axi_rdma_get_payload_awlock         (axi_rdma_get_payload_awlock),
    .s_axi_rdma_get_payload_bid            (axi_rdma_get_payload_bid),
    .s_axi_rdma_get_payload_bresp          (axi_rdma_get_payload_bresp),
    .s_axi_rdma_get_payload_bvalid         (axi_rdma_get_payload_bvalid),
    .s_axi_rdma_get_payload_bready         (axi_rdma_get_payload_bready),
    .s_axi_rdma_get_payload_arid           (axi_rdma_get_payload_arid),
    .s_axi_rdma_get_payload_araddr         (axi_rdma_get_payload_araddr),
    .s_axi_rdma_get_payload_arlen          (axi_rdma_get_payload_arlen),
    .s_axi_rdma_get_payload_arsize         (axi_rdma_get_payload_arsize),
    .s_axi_rdma_get_payload_arburst        (axi_rdma_get_payload_arburst),
    .s_axi_rdma_get_payload_arcache        (axi_rdma_get_payload_arcache),
    .s_axi_rdma_get_payload_arprot         (axi_rdma_get_payload_arprot),
    .s_axi_rdma_get_payload_arvalid        (axi_rdma_get_payload_arvalid),
    .s_axi_rdma_get_payload_arready        (axi_rdma_get_payload_arready),
    .s_axi_rdma_get_payload_rid            (axi_rdma_get_payload_rid),
    .s_axi_rdma_get_payload_rdata          (axi_rdma_get_payload_rdata),
    .s_axi_rdma_get_payload_rresp          (axi_rdma_get_payload_rresp),
    .s_axi_rdma_get_payload_rlast          (axi_rdma_get_payload_rlast),
    .s_axi_rdma_get_payload_rvalid         (axi_rdma_get_payload_rvalid),
    .s_axi_rdma_get_payload_rready         (axi_rdma_get_payload_rready),
    .s_axi_rdma_get_payload_arlock         (axi_rdma_get_payload_arlock),
    .s_axi_rdma_get_payload_arqos          (axi_rdma_get_payload_arqos),

    .s_axi_rdma_completion_awid            (axi_rdma_completion_awid),
    .s_axi_rdma_completion_awaddr          (axi_rdma_completion_awaddr),
    .s_axi_rdma_completion_awqos           (axi_rdma_completion_awqos),
    .s_axi_rdma_completion_awlen           (axi_rdma_completion_awlen),
    .s_axi_rdma_completion_awsize          (axi_rdma_completion_awsize),
    .s_axi_rdma_completion_awburst         (axi_rdma_completion_awburst),
    .s_axi_rdma_completion_awcache         (axi_rdma_completion_awcache),
    .s_axi_rdma_completion_awprot          (axi_rdma_completion_awprot),
    .s_axi_rdma_completion_awvalid         (axi_rdma_completion_awvalid),
    .s_axi_rdma_completion_awready         (axi_rdma_completion_awready),
    .s_axi_rdma_completion_wdata           (axi_rdma_completion_wdata),
    .s_axi_rdma_completion_wstrb           (axi_rdma_completion_wstrb),
    .s_axi_rdma_completion_wlast           (axi_rdma_completion_wlast),
    .s_axi_rdma_completion_wvalid          (axi_rdma_completion_wvalid),
    .s_axi_rdma_completion_wready          (axi_rdma_completion_wready),
    .s_axi_rdma_completion_awlock          (axi_rdma_completion_awlock),
    .s_axi_rdma_completion_bid             (axi_rdma_completion_bid),
    .s_axi_rdma_completion_bresp           (axi_rdma_completion_bresp),
    .s_axi_rdma_completion_bvalid          (axi_rdma_completion_bvalid),
    .s_axi_rdma_completion_bready          (axi_rdma_completion_bready),
    .s_axi_rdma_completion_arid            (axi_rdma_completion_arid),
    .s_axi_rdma_completion_araddr          (axi_rdma_completion_araddr),
    .s_axi_rdma_completion_arlen           (axi_rdma_completion_arlen),
    .s_axi_rdma_completion_arsize          (axi_rdma_completion_arsize),
    .s_axi_rdma_completion_arburst         (axi_rdma_completion_arburst),
    .s_axi_rdma_completion_arcache         (axi_rdma_completion_arcache),
    .s_axi_rdma_completion_arprot          (axi_rdma_completion_arprot),
    .s_axi_rdma_completion_arvalid         (axi_rdma_completion_arvalid),
    .s_axi_rdma_completion_arready         (axi_rdma_completion_arready),
    .s_axi_rdma_completion_rid             (axi_rdma_completion_rid),
    .s_axi_rdma_completion_rdata           (axi_rdma_completion_rdata),
    .s_axi_rdma_completion_rresp           (axi_rdma_completion_rresp),
    .s_axi_rdma_completion_rlast           (axi_rdma_completion_rlast),
    .s_axi_rdma_completion_rvalid          (axi_rdma_completion_rvalid),
    .s_axi_rdma_completion_rready          (axi_rdma_completion_rready),
    .s_axi_rdma_completion_arlock          (axi_rdma_completion_arlock),
    .s_axi_rdma_completion_arqos           (axi_rdma_completion_arqos),

    .s_axi_rdma_send_write_payload_awid    (axi_rdma_send_write_payload_awid),
    .s_axi_rdma_send_write_payload_awaddr  (axi_rdma_send_write_payload_awaddr),
    .s_axi_rdma_send_write_payload_awqos   (axi_rdma_send_write_payload_awqos),
    .s_axi_rdma_send_write_payload_awlen   (axi_rdma_send_write_payload_awlen),
    .s_axi_rdma_send_write_payload_awsize  (axi_rdma_send_write_payload_awsize),
    .s_axi_rdma_send_write_payload_awburst (axi_rdma_send_write_payload_awburst),
    .s_axi_rdma_send_write_payload_awcache (axi_rdma_send_write_payload_awcache),
    .s_axi_rdma_send_write_payload_awprot  (axi_rdma_send_write_payload_awprot),
    .s_axi_rdma_send_write_payload_awvalid (axi_rdma_send_write_payload_awvalid),
    .s_axi_rdma_send_write_payload_awready (axi_rdma_send_write_payload_awready),
    .s_axi_rdma_send_write_payload_wdata   (axi_rdma_send_write_payload_wdata),
    .s_axi_rdma_send_write_payload_wstrb   (axi_rdma_send_write_payload_wstrb),
    .s_axi_rdma_send_write_payload_wlast   (axi_rdma_send_write_payload_wlast),
    .s_axi_rdma_send_write_payload_wvalid  (axi_rdma_send_write_payload_wvalid),
    .s_axi_rdma_send_write_payload_wready  (axi_rdma_send_write_payload_wready),
    .s_axi_rdma_send_write_payload_awlock  (axi_rdma_send_write_payload_awlock),
    .s_axi_rdma_send_write_payload_bid     (axi_rdma_send_write_payload_bid),
    .s_axi_rdma_send_write_payload_bresp   (axi_rdma_send_write_payload_bresp),
    .s_axi_rdma_send_write_payload_bvalid  (axi_rdma_send_write_payload_bvalid),
    .s_axi_rdma_send_write_payload_bready  (axi_rdma_send_write_payload_bready),
    .s_axi_rdma_send_write_payload_arid    (axi_rdma_send_write_payload_arid),
    .s_axi_rdma_send_write_payload_araddr  (axi_rdma_send_write_payload_araddr),
    .s_axi_rdma_send_write_payload_arlen   (axi_rdma_send_write_payload_arlen),
    .s_axi_rdma_send_write_payload_arsize  (axi_rdma_send_write_payload_arsize),
    .s_axi_rdma_send_write_payload_arburst (axi_rdma_send_write_payload_arburst),
    .s_axi_rdma_send_write_payload_arcache (axi_rdma_send_write_payload_arcache),
    .s_axi_rdma_send_write_payload_arprot  (axi_rdma_send_write_payload_arprot),
    .s_axi_rdma_send_write_payload_arvalid (axi_rdma_send_write_payload_arvalid),
    .s_axi_rdma_send_write_payload_arready (axi_rdma_send_write_payload_arready),
    .s_axi_rdma_send_write_payload_rid     (axi_rdma_send_write_payload_rid),
    .s_axi_rdma_send_write_payload_rdata   (axi_rdma_send_write_payload_rdata),
    .s_axi_rdma_send_write_payload_rresp   (axi_rdma_send_write_payload_rresp),
    .s_axi_rdma_send_write_payload_rlast   (axi_rdma_send_write_payload_rlast),
    .s_axi_rdma_send_write_payload_rvalid  (axi_rdma_send_write_payload_rvalid),
    .s_axi_rdma_send_write_payload_rready  (axi_rdma_send_write_payload_rready),
    .s_axi_rdma_send_write_payload_arlock  (axi_rdma_send_write_payload_arlock),
    .s_axi_rdma_send_write_payload_arqos   (axi_rdma_send_write_payload_arqos),

    .s_axi_rdma_rsp_payload_awid           (axi_rdma_rsp_payload_awid),
    .s_axi_rdma_rsp_payload_awaddr         (axi_rdma_rsp_payload_awaddr),
    .s_axi_rdma_rsp_payload_awqos          (axi_rdma_rsp_payload_awqos),
    .s_axi_rdma_rsp_payload_awlen          (axi_rdma_rsp_payload_awlen),
    .s_axi_rdma_rsp_payload_awsize         (axi_rdma_rsp_payload_awsize),
    .s_axi_rdma_rsp_payload_awburst        (axi_rdma_rsp_payload_awburst),
    .s_axi_rdma_rsp_payload_awcache        (axi_rdma_rsp_payload_awcache),
    .s_axi_rdma_rsp_payload_awprot         (axi_rdma_rsp_payload_awprot),
    .s_axi_rdma_rsp_payload_awvalid        (axi_rdma_rsp_payload_awvalid),
    .s_axi_rdma_rsp_payload_awready        (axi_rdma_rsp_payload_awready),
    .s_axi_rdma_rsp_payload_wdata          (axi_rdma_rsp_payload_wdata),
    .s_axi_rdma_rsp_payload_wstrb          (axi_rdma_rsp_payload_wstrb),
    .s_axi_rdma_rsp_payload_wlast          (axi_rdma_rsp_payload_wlast),
    .s_axi_rdma_rsp_payload_wvalid         (axi_rdma_rsp_payload_wvalid),
    .s_axi_rdma_rsp_payload_wready         (axi_rdma_rsp_payload_wready),
    .s_axi_rdma_rsp_payload_awlock         (axi_rdma_rsp_payload_awlock),
    .s_axi_rdma_rsp_payload_bid            (axi_rdma_rsp_payload_bid),
    .s_axi_rdma_rsp_payload_bresp          (axi_rdma_rsp_payload_bresp),
    .s_axi_rdma_rsp_payload_bvalid         (axi_rdma_rsp_payload_bvalid),
    .s_axi_rdma_rsp_payload_bready         (axi_rdma_rsp_payload_bready),
    .s_axi_rdma_rsp_payload_arid           (axi_rdma_rsp_payload_arid),
    .s_axi_rdma_rsp_payload_araddr         (axi_rdma_rsp_payload_araddr),
    .s_axi_rdma_rsp_payload_arlen          (axi_rdma_rsp_payload_arlen),
    .s_axi_rdma_rsp_payload_arsize         (axi_rdma_rsp_payload_arsize),
    .s_axi_rdma_rsp_payload_arburst        (axi_rdma_rsp_payload_arburst),
    .s_axi_rdma_rsp_payload_arcache        (axi_rdma_rsp_payload_arcache),
    .s_axi_rdma_rsp_payload_arprot         (axi_rdma_rsp_payload_arprot),
    .s_axi_rdma_rsp_payload_arvalid        (axi_rdma_rsp_payload_arvalid),
    .s_axi_rdma_rsp_payload_arready        (axi_rdma_rsp_payload_arready),
    .s_axi_rdma_rsp_payload_rid            (axi_rdma_rsp_payload_rid),
    .s_axi_rdma_rsp_payload_rdata          (axi_rdma_rsp_payload_rdata),
    .s_axi_rdma_rsp_payload_rresp          (axi_rdma_rsp_payload_rresp),
    .s_axi_rdma_rsp_payload_rlast          (axi_rdma_rsp_payload_rlast),
    .s_axi_rdma_rsp_payload_rvalid         (axi_rdma_rsp_payload_rvalid),
    .s_axi_rdma_rsp_payload_rready         (axi_rdma_rsp_payload_rready),
    .s_axi_rdma_rsp_payload_arlock         (axi_rdma_rsp_payload_arlock),
    .s_axi_rdma_rsp_payload_arqos          (axi_rdma_rsp_payload_arqos),

    .m_axi_sys_mem_awaddr                  (axi_sys_mem_awaddr),
    .m_axi_sys_mem_awprot                  (axi_sys_mem_awprot),
    .m_axi_sys_mem_awvalid                 (axi_sys_mem_awvalid),
    .m_axi_sys_mem_awready                 (axi_sys_mem_awready),
    .m_axi_sys_mem_awsize                  (axi_sys_mem_awsize),
    .m_axi_sys_mem_awburst                 (axi_sys_mem_awburst),
    .m_axi_sys_mem_awcache                 (axi_sys_mem_awcache),
    .m_axi_sys_mem_awlen                   (axi_sys_mem_awlen),
    .m_axi_sys_mem_awlock                  (axi_sys_mem_awlock),
    .m_axi_sys_mem_awqos                   (axi_sys_mem_awqos),
    .m_axi_sys_mem_awregion                (axi_sys_mem_awregion),
    .m_axi_sys_mem_awid                    (axi_sys_mem_awid),
    .m_axi_sys_mem_wdata                   (axi_sys_mem_wdata),
    .m_axi_sys_mem_wstrb                   (axi_sys_mem_wstrb),
    .m_axi_sys_mem_wvalid                  (axi_sys_mem_wvalid),
    .m_axi_sys_mem_wready                  (axi_sys_mem_wready),
    .m_axi_sys_mem_wlast                   (axi_sys_mem_wlast),
    .m_axi_sys_mem_bresp                   (axi_sys_mem_bresp),
    .m_axi_sys_mem_bvalid                  (axi_sys_mem_bvalid),
    .m_axi_sys_mem_bready                  (axi_sys_mem_bready),
    .m_axi_sys_mem_bid                     (axi_sys_mem_bid[2:0]),
    .m_axi_sys_mem_araddr                  (axi_sys_mem_araddr),
    .m_axi_sys_mem_arprot                  (axi_sys_mem_arprot),
    .m_axi_sys_mem_arvalid                 (axi_sys_mem_arvalid),
    .m_axi_sys_mem_arready                 (axi_sys_mem_arready),
    .m_axi_sys_mem_arsize                  (axi_sys_mem_arsize),
    .m_axi_sys_mem_arburst                 (axi_sys_mem_arburst),
    .m_axi_sys_mem_arcache                 (axi_sys_mem_arcache),
    .m_axi_sys_mem_arlock                  (axi_sys_mem_arlock),
    .m_axi_sys_mem_arlen                   (axi_sys_mem_arlen),
    .m_axi_sys_mem_arqos                   (axi_sys_mem_arqos),
    .m_axi_sys_mem_arregion                (axi_sys_mem_arregion),
    .m_axi_sys_mem_arid                    (axi_sys_mem_arid),
    .m_axi_sys_mem_rdata                   (axi_sys_mem_rdata),
    .m_axi_sys_mem_rresp                   (axi_sys_mem_rresp),
    .m_axi_sys_mem_rvalid                  (axi_sys_mem_rvalid),
    .m_axi_sys_mem_rready                  (axi_sys_mem_rready),
    .m_axi_sys_mem_rlast                   (axi_sys_mem_rlast),
    .m_axi_sys_mem_rid                     (axi_sys_mem_rid[2:0]),

    .m_axi_sys_to_dev_crossbar_awaddr      (axi_from_sys_to_dev_crossbar_awaddr),
    .m_axi_sys_to_dev_crossbar_awprot      (axi_from_sys_to_dev_crossbar_awprot),
    .m_axi_sys_to_dev_crossbar_awvalid     (axi_from_sys_to_dev_crossbar_awvalid),
    .m_axi_sys_to_dev_crossbar_awready     (axi_from_sys_to_dev_crossbar_awready),
    .m_axi_sys_to_dev_crossbar_awsize      (axi_from_sys_to_dev_crossbar_awsize),
    .m_axi_sys_to_dev_crossbar_awburst     (axi_from_sys_to_dev_crossbar_awburst),
    .m_axi_sys_to_dev_crossbar_awcache     (axi_from_sys_to_dev_crossbar_awcache),
    .m_axi_sys_to_dev_crossbar_awlen       (axi_from_sys_to_dev_crossbar_awlen),
    .m_axi_sys_to_dev_crossbar_awlock      (axi_from_sys_to_dev_crossbar_awlock),
    .m_axi_sys_to_dev_crossbar_awqos       (axi_from_sys_to_dev_crossbar_awqos),
    .m_axi_sys_to_dev_crossbar_awregion    (axi_from_sys_to_dev_crossbar_awregion),
    .m_axi_sys_to_dev_crossbar_awid        (axi_from_sys_to_dev_crossbar_awid),
    .m_axi_sys_to_dev_crossbar_wdata       (axi_from_sys_to_dev_crossbar_wdata),
    .m_axi_sys_to_dev_crossbar_wstrb       (axi_from_sys_to_dev_crossbar_wstrb),
    .m_axi_sys_to_dev_crossbar_wvalid      (axi_from_sys_to_dev_crossbar_wvalid),
    .m_axi_sys_to_dev_crossbar_wready      (axi_from_sys_to_dev_crossbar_wready),
    .m_axi_sys_to_dev_crossbar_wlast       (axi_from_sys_to_dev_crossbar_wlast),
    .m_axi_sys_to_dev_crossbar_bresp       (axi_from_sys_to_dev_crossbar_bresp),
    .m_axi_sys_to_dev_crossbar_bvalid      (axi_from_sys_to_dev_crossbar_bvalid),
    .m_axi_sys_to_dev_crossbar_bready      (axi_from_sys_to_dev_crossbar_bready),
    .m_axi_sys_to_dev_crossbar_bid         (axi_from_sys_to_dev_crossbar_bid[2:0]),
    .m_axi_sys_to_dev_crossbar_araddr      (axi_from_sys_to_dev_crossbar_araddr),
    .m_axi_sys_to_dev_crossbar_arprot      (axi_from_sys_to_dev_crossbar_arprot),
    .m_axi_sys_to_dev_crossbar_arvalid     (axi_from_sys_to_dev_crossbar_arvalid),
    .m_axi_sys_to_dev_crossbar_arready     (axi_from_sys_to_dev_crossbar_arready),
    .m_axi_sys_to_dev_crossbar_arsize      (axi_from_sys_to_dev_crossbar_arsize),
    .m_axi_sys_to_dev_crossbar_arburst     (axi_from_sys_to_dev_crossbar_arburst),
    .m_axi_sys_to_dev_crossbar_arcache     (axi_from_sys_to_dev_crossbar_arcache),
    .m_axi_sys_to_dev_crossbar_arlock      (axi_from_sys_to_dev_crossbar_arlock),
    .m_axi_sys_to_dev_crossbar_arlen       (axi_from_sys_to_dev_crossbar_arlen),
    .m_axi_sys_to_dev_crossbar_arqos       (axi_from_sys_to_dev_crossbar_arqos),
    .m_axi_sys_to_dev_crossbar_arregion    (axi_from_sys_to_dev_crossbar_arregion),
    .m_axi_sys_to_dev_crossbar_arid        (axi_from_sys_to_dev_crossbar_arid),
    .m_axi_sys_to_dev_crossbar_rdata       (axi_from_sys_to_dev_crossbar_rdata),
    .m_axi_sys_to_dev_crossbar_rresp       (axi_from_sys_to_dev_crossbar_rresp),
    .m_axi_sys_to_dev_crossbar_rvalid      (axi_from_sys_to_dev_crossbar_rvalid),
    .m_axi_sys_to_dev_crossbar_rready      (axi_from_sys_to_dev_crossbar_rready),
    .m_axi_sys_to_dev_crossbar_rlast       (axi_from_sys_to_dev_crossbar_rlast),
    .m_axi_sys_to_dev_crossbar_rid         (axi_from_sys_to_dev_crossbar_rid[2:0]),

    .axis_aclk                             (axis_aclk),
    .axis_arestn                           (qdma_rstn)
);

  assign axi_rdma_send_write_payload_awqos = 16'd0;
  assign axi_rdma_send_write_payload_arqos = 16'd0;
  assign axi_rdma_rsp_payload_awqos = 4'd0;
  assign axi_rdma_rsp_payload_arqos = 4'd0;
  assign axi_qdma_mm_awqos  = 4'd0;
  assign axi_qdma_mm_arqos  = 4'd0;

  assign axi_rdma_get_wqe_awqos     = 4'd0;
  assign axi_rdma_get_wqe_arqos     = 4'd0;
  assign axi_rdma_get_payload_awqos = 4'd0;
  assign axi_rdma_get_payload_arqos = 4'd0;
  assign axi_rdma_completion_awqos  = 4'd0;
  assign axi_rdma_completion_arqos  = 4'd0;

  assign cmac2rdma_roce_axis_tready = 1'b1;
  assign cmac2rdma_roce_axis_tuser  = 1'b1;

  assign axi_sys_mem_wuser  = 64'd0;
  assign axi_sys_mem_aruser = 12'd0;
  assign axi_sys_mem_awuser = 12'd0;

// -----------------------------------------------------------------------------------------------------------------------------------------
// USER LOGIC BOXES
// -----------------------------------------------------------------------------------------------------------------------------------------

// 250Mhz clock domain box, contains:
// Menshen RMT pipeline
// Packet parser and filter (splits ROCEv2 and non-ROCEv2 packets)
// DPA RISC-V Compute cluster
  box_250mhz #(
    .MIN_PKT_LEN   (MIN_PKT_LEN),
    .MAX_PKT_LEN   (MAX_PKT_LEN),
    .USE_PHYS_FUNC (USE_PHYS_FUNC),
    .NUM_PHYS_FUNC (NUM_PHYS_FUNC),
    .NUM_CMAC_PORT (NUM_CMAC_PORT)
  ) box_250mhz_inst (
    .s_axil_awvalid                   (axil_box0_awvalid),
    .s_axil_awaddr                    (axil_box0_awaddr),
    .s_axil_awready                   (axil_box0_awready),
    .s_axil_wvalid                    (axil_box0_wvalid),
    .s_axil_wdata                     (axil_box0_wdata),
    .s_axil_wready                    (axil_box0_wready),
    .s_axil_bvalid                    (axil_box0_bvalid),
    .s_axil_bresp                     (axil_box0_bresp),
    .s_axil_bready                    (axil_box0_bready),
    .s_axil_arvalid                   (axil_box0_arvalid),
    .s_axil_araddr                    (axil_box0_araddr),
    .s_axil_arready                   (axil_box0_arready),
    .s_axil_rvalid                    (axil_box0_rvalid),
    .s_axil_rdata                     (axil_box0_rdata),
    .s_axil_rresp                     (axil_box0_rresp),
    .s_axil_rready                    (axil_box0_rready),


    // From CMAC ADAPTER RX (ALL packets)
    .s_axis_adap_rx_250mhz_tvalid     (axis_adap_rx_250mhz_tvalid),
    .s_axis_adap_rx_250mhz_tdata      (axis_adap_rx_250mhz_tdata),
    .s_axis_adap_rx_250mhz_tkeep      (axis_adap_rx_250mhz_tkeep),
    .s_axis_adap_rx_250mhz_tlast      (axis_adap_rx_250mhz_tlast),
    .s_axis_adap_rx_250mhz_tuser_size (axis_adap_rx_250mhz_tuser_size),
    .s_axis_adap_rx_250mhz_tuser_src  (axis_adap_rx_250mhz_tuser_src),
    .s_axis_adap_rx_250mhz_tuser_dst  (axis_adap_rx_250mhz_tuser_dst),
    .s_axis_adap_rx_250mhz_tready     (axis_adap_rx_250mhz_tready),

    // To QDMA RX (NON-ROCE packets)
    .m_axis_qdma_c2h_tvalid           (axis_qdma_c2h_tvalid),
    .m_axis_qdma_c2h_tdata            (axis_qdma_c2h_tdata),
    .m_axis_qdma_c2h_tkeep            (axis_qdma_c2h_tkeep),
    .m_axis_qdma_c2h_tlast            (axis_qdma_c2h_tlast),
    .m_axis_qdma_c2h_tuser_size       (axis_qdma_c2h_tuser_size),
    .m_axis_qdma_c2h_tuser_src        (axis_qdma_c2h_tuser_src),
    .m_axis_qdma_c2h_tuser_dst        (axis_qdma_c2h_tuser_dst),
    .m_axis_qdma_c2h_tready           (axis_qdma_c2h_tready),

    // To RDMA CORE RX (ROCE packets)
    .m_axis_user2rdma_roce_from_cmac_rx_tvalid (cmac2rdma_roce_axis_tvalid),
    .m_axis_user2rdma_roce_from_cmac_rx_tdata  (cmac2rdma_roce_axis_tdata),
    .m_axis_user2rdma_roce_from_cmac_rx_tkeep  (cmac2rdma_roce_axis_tkeep),
    .m_axis_user2rdma_roce_from_cmac_rx_tlast  (cmac2rdma_roce_axis_tlast),
    .m_axis_user2rdma_roce_from_cmac_rx_tready (cmac2rdma_roce_axis_tready),

    // From RDMA CORE TX MERGER (ALL packets)
    .s_axis_merged_tx_tvalid                   (rdma_merged_tx_axis_tvalid),
    .s_axis_merged_tx_tdata                    (rdma_merged_tx_axis_tdata),
    .s_axis_merged_tx_tkeep                    (rdma_merged_tx_axis_tkeep),
    .s_axis_merged_tx_tlast                    (rdma_merged_tx_axis_tlast),
    .s_axis_merged_tx_tready                   (rdma_merged_tx_axis_tready),

    // To CMAC ADAPTER TX (ALL packets)
    .m_axis_adap_tx_250mhz_tvalid     (axis_adap_tx_250mhz_tvalid),
    .m_axis_adap_tx_250mhz_tdata      (axis_adap_tx_250mhz_tdata),
    .m_axis_adap_tx_250mhz_tkeep      (axis_adap_tx_250mhz_tkeep),
    .m_axis_adap_tx_250mhz_tlast      (axis_adap_tx_250mhz_tlast),
    .m_axis_adap_tx_250mhz_tuser_size (axis_adap_tx_250mhz_tuser_size),
    .m_axis_adap_tx_250mhz_tuser_src  (axis_adap_tx_250mhz_tuser_src),
    .m_axis_adap_tx_250mhz_tuser_dst  (axis_adap_tx_250mhz_tuser_dst),
    .m_axis_adap_tx_250mhz_tready     (axis_adap_tx_250mhz_tready),

    // ieth or immdt data from rdma packets
    .s_axis_rdma2user_ieth_immdt_tdata         (rdma2user_ieth_immdt_axis_tdata),
    .s_axis_rdma2user_ieth_immdt_tlast         (rdma2user_ieth_immdt_axis_tlast),
    .s_axis_rdma2user_ieth_immdt_tvalid        (rdma2user_ieth_immdt_axis_tvalid),
    .s_axis_rdma2user_ieth_immdt_trdy          (rdma2user_ieth_immdt_axis_trdy),

    // HW handshaking from user logic: Send WQE completion queue doorbell
    .s_resp_hndler_i_send_cq_db_cnt_valid(resp_hndler_o_send_cq_db_cnt_valid),
    .s_resp_hndler_i_send_cq_db_addr     (resp_hndler_o_send_cq_db_addr),
    .s_resp_hndler_i_send_cq_db_cnt      (resp_hndler_o_send_cq_db_cnt),
    .s_resp_hndler_o_send_cq_db_rdy      (resp_hndler_i_send_cq_db_rdy),

    // HW handshaking from user logic: Send WQE producer index doorbell
    .m_o_qp_sq_pidb_hndshk               (i_qp_sq_pidb_hndshk),
    .m_o_qp_sq_pidb_wr_addr_hndshk       (i_qp_sq_pidb_wr_addr_hndshk),
    .m_o_qp_sq_pidb_wr_valid_hndshk      (i_qp_sq_pidb_wr_valid_hndshk),
    .m_i_qp_sq_pidb_wr_rdy               (o_qp_sq_pidb_wr_rdy),

    // HW handshaking from user logic: RDMA-Send consumer index doorbell
    .m_o_qp_rq_cidb_hndshk               (i_qp_rq_cidb_hndshk),
    .m_o_qp_rq_cidb_wr_addr_hndshk       (i_qp_rq_cidb_wr_addr_hndshk),
    .m_o_qp_rq_cidb_wr_valid_hndshk      (i_qp_rq_cidb_wr_valid_hndshk),
    .m_i_qp_rq_cidb_wr_rdy               (o_qp_rq_cidb_wr_rdy),

    // HW handshaking from user logic: RDMA-Send producer index doorbell
    .s_rx_pkt_hndler_i_rq_db_data        (rx_pkt_hndler_o_rq_db_data),
    .s_rx_pkt_hndler_i_rq_db_addr        (rx_pkt_hndler_o_rq_db_addr),
    .s_rx_pkt_hndler_i_rq_db_data_valid  (rx_pkt_hndler_o_rq_db_data_valid),
    .s_rx_pkt_hndler_o_rq_db_rdy         (rx_pkt_hndler_i_rq_db_rdy),

    // AXI interface from the Compute Logic
    .m_axi_dram   (axim_dpa_to_dram),

    .mod_rstn     (user_250mhz_rstn),
    .mod_rst_done (user_250mhz_rst_done),

    .box_rstn     (box_250mhz_rstn),
    .box_rst_done (box_250mhz_rst_done),

    .axil_aclk    (axil_aclk),
    .axis_aclk    (axis_aclk)
  );

// 322Mhz clock domain box, empty
  box_322mhz #(
    .MIN_PKT_LEN   (MIN_PKT_LEN),
    .MAX_PKT_LEN   (MAX_PKT_LEN),
    .NUM_CMAC_PORT (NUM_CMAC_PORT)
  ) box_322mhz_inst (
    .s_axil_awvalid                  (axil_box1_awvalid),
    .s_axil_awaddr                   (axil_box1_awaddr),
    .s_axil_awready                  (axil_box1_awready),
    .s_axil_wvalid                   (axil_box1_wvalid),
    .s_axil_wdata                    (axil_box1_wdata),
    .s_axil_wready                   (axil_box1_wready),
    .s_axil_bvalid                   (axil_box1_bvalid),
    .s_axil_bresp                    (axil_box1_bresp),
    .s_axil_bready                   (axil_box1_bready),
    .s_axil_arvalid                  (axil_box1_arvalid),
    .s_axil_araddr                   (axil_box1_araddr),
    .s_axil_arready                  (axil_box1_arready),
    .s_axil_rvalid                   (axil_box1_rvalid),
    .s_axil_rdata                    (axil_box1_rdata),
    .s_axil_rresp                    (axil_box1_rresp),
    .s_axil_rready                   (axil_box1_rready),

    .s_axis_adap_tx_322mhz_tvalid    (axis_adap_tx_322mhz_tvalid),
    .s_axis_adap_tx_322mhz_tdata     (axis_adap_tx_322mhz_tdata),
    .s_axis_adap_tx_322mhz_tkeep     (axis_adap_tx_322mhz_tkeep),
    .s_axis_adap_tx_322mhz_tlast     (axis_adap_tx_322mhz_tlast),
    .s_axis_adap_tx_322mhz_tuser_err (axis_adap_tx_322mhz_tuser_err),
    .s_axis_adap_tx_322mhz_tready    (axis_adap_tx_322mhz_tready),

    .m_axis_adap_rx_322mhz_tvalid    (axis_adap_rx_322mhz_tvalid),
    .m_axis_adap_rx_322mhz_tdata     (axis_adap_rx_322mhz_tdata),
    .m_axis_adap_rx_322mhz_tkeep     (axis_adap_rx_322mhz_tkeep),
    .m_axis_adap_rx_322mhz_tlast     (axis_adap_rx_322mhz_tlast),
    .m_axis_adap_rx_322mhz_tuser_err (axis_adap_rx_322mhz_tuser_err),

    .m_axis_cmac_tx_tvalid           (axis_cmac_tx_tvalid),
    .m_axis_cmac_tx_tdata            (axis_cmac_tx_tdata),
    .m_axis_cmac_tx_tkeep            (axis_cmac_tx_tkeep),
    .m_axis_cmac_tx_tlast            (axis_cmac_tx_tlast),
    .m_axis_cmac_tx_tuser_err        (axis_cmac_tx_tuser_err),
    .m_axis_cmac_tx_tready           (axis_cmac_tx_tready),

    .s_axis_cmac_rx_tvalid           (axis_cmac_rx_tvalid),
    .s_axis_cmac_rx_tdata            (axis_cmac_rx_tdata),
    .s_axis_cmac_rx_tkeep            (axis_cmac_rx_tkeep),
    .s_axis_cmac_rx_tlast            (axis_cmac_rx_tlast),
    .s_axis_cmac_rx_tuser_err        (axis_cmac_rx_tuser_err),

    .mod_rstn                        (user_322mhz_rstn),
    .mod_rst_done                    (user_322mhz_rst_done),

    .box_rstn                        (box_322mhz_rstn),
    .box_rst_done                    (box_322mhz_rst_done),

    .axil_aclk                       (axil_aclk),
    .cmac_clk                        (cmac_clk)
  );

// -----------------------------------------------------------------------------------------------------------------------------------------
// PACKET ADAPTER and CMAC
// -----------------------------------------------------------------------------------------------------------------------------------------

// note that the 322Mhz box actually sits between the cmac and the adapter in the datapath
  generate for (genvar i = 0; i < NUM_CMAC_PORT; i++) begin: cmac_port
    packet_adapter #(
      .CMAC_ID     (i),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
    ) packet_adapter_inst (
      .s_axil_awvalid       (axil_adap_awvalid[i]),
      .s_axil_awaddr        (axil_adap_awaddr[`getvec(32, i)]),
      .s_axil_awready       (axil_adap_awready[i]),
      .s_axil_wvalid        (axil_adap_wvalid[i]),
      .s_axil_wdata         (axil_adap_wdata[`getvec(32, i)]),
      .s_axil_wready        (axil_adap_wready[i]),
      .s_axil_bvalid        (axil_adap_bvalid[i]),
      .s_axil_bresp         (axil_adap_bresp[`getvec(2, i)]),
      .s_axil_bready        (axil_adap_bready[i]),
      .s_axil_arvalid       (axil_adap_arvalid[i]),
      .s_axil_araddr        (axil_adap_araddr[`getvec(32, i)]),
      .s_axil_arready       (axil_adap_arready[i]),
      .s_axil_rvalid        (axil_adap_rvalid[i]),
      .s_axil_rdata         (axil_adap_rdata[`getvec(32, i)]),
      .s_axil_rresp         (axil_adap_rresp[`getvec(2, i)]),
      .s_axil_rready        (axil_adap_rready[i]),

      .s_axis_tx_tvalid     (axis_adap_tx_250mhz_tvalid[i]),
      .s_axis_tx_tdata      (axis_adap_tx_250mhz_tdata[`getvec(512, i)]),
      .s_axis_tx_tkeep      (axis_adap_tx_250mhz_tkeep[`getvec(64, i)]),
      .s_axis_tx_tlast      (axis_adap_tx_250mhz_tlast[i]),
      .s_axis_tx_tuser_size (axis_adap_tx_250mhz_tuser_size[`getvec(16, i)]),
      .s_axis_tx_tuser_src  (axis_adap_tx_250mhz_tuser_src[`getvec(16, i)]),
      .s_axis_tx_tuser_dst  (axis_adap_tx_250mhz_tuser_dst[`getvec(16, i)]),
      .s_axis_tx_tready     (axis_adap_tx_250mhz_tready[i]),

      .m_axis_rx_tvalid     (axis_adap_rx_250mhz_tvalid[i]),
      .m_axis_rx_tdata      (axis_adap_rx_250mhz_tdata[`getvec(512, i)]),
      .m_axis_rx_tkeep      (axis_adap_rx_250mhz_tkeep[`getvec(64, i)]),
      .m_axis_rx_tlast      (axis_adap_rx_250mhz_tlast[i]),
      .m_axis_rx_tuser_size (axis_adap_rx_250mhz_tuser_size[`getvec(16, i)]),
      .m_axis_rx_tuser_src  (axis_adap_rx_250mhz_tuser_src[`getvec(16, i)]),
      .m_axis_rx_tuser_dst  (axis_adap_rx_250mhz_tuser_dst[`getvec(16, i)]),
      .m_axis_rx_tready     (axis_adap_rx_250mhz_tready[i]),

      .m_axis_tx_tvalid     (axis_adap_tx_322mhz_tvalid[i]),
      .m_axis_tx_tdata      (axis_adap_tx_322mhz_tdata[`getvec(512, i)]),
      .m_axis_tx_tkeep      (axis_adap_tx_322mhz_tkeep[`getvec(64, i)]),
      .m_axis_tx_tlast      (axis_adap_tx_322mhz_tlast[i]),
      .m_axis_tx_tuser_err  (axis_adap_tx_322mhz_tuser_err[i]),
      .m_axis_tx_tready     (axis_adap_tx_322mhz_tready[i]),

      .s_axis_rx_tvalid     (axis_adap_rx_322mhz_tvalid[i]),
      .s_axis_rx_tdata      (axis_adap_rx_322mhz_tdata[`getvec(512, i)]),
      .s_axis_rx_tkeep      (axis_adap_rx_322mhz_tkeep[`getvec(64, i)]),
      .s_axis_rx_tlast      (axis_adap_rx_322mhz_tlast[i]),
      .s_axis_rx_tuser_err  (axis_adap_rx_322mhz_tuser_err[i]),

      .mod_rstn             (adap_rstn[i]),
      .mod_rst_done         (adap_rst_done[i]),

      .axil_aclk            (axil_aclk),
      .axis_aclk            (axis_aclk),
      .cmac_clk             (cmac_clk[i])
    );

    cmac_subsystem #(
      .CMAC_ID     (i),
      .MIN_PKT_LEN (MIN_PKT_LEN),
      .MAX_PKT_LEN (MAX_PKT_LEN)
      ) cmac_subsystem_inst (
      .s_axil_awvalid               (axil_cmac_awvalid[i]),
      .s_axil_awaddr                (axil_cmac_awaddr[`getvec(32, i)]),
      .s_axil_awready               (axil_cmac_awready[i]),
      .s_axil_wvalid                (axil_cmac_wvalid[i]),
      .s_axil_wdata                 (axil_cmac_wdata[`getvec(32, i)]),
      .s_axil_wready                (axil_cmac_wready[i]),
      .s_axil_bvalid                (axil_cmac_bvalid[i]),
      .s_axil_bresp                 (axil_cmac_bresp[`getvec(2, i)]),
      .s_axil_bready                (axil_cmac_bready[i]),
      .s_axil_arvalid               (axil_cmac_arvalid[i]),
      .s_axil_araddr                (axil_cmac_araddr[`getvec(32, i)]),
      .s_axil_arready               (axil_cmac_arready[i]),
      .s_axil_rvalid                (axil_cmac_rvalid[i]),
      .s_axil_rdata                 (axil_cmac_rdata[`getvec(32, i)]),
      .s_axil_rresp                 (axil_cmac_rresp[`getvec(2, i)]),
      .s_axil_rready                (axil_cmac_rready[i]),

      .s_axis_cmac_tx_tvalid        (axis_cmac_tx_tvalid[i]),
      .s_axis_cmac_tx_tdata         (axis_cmac_tx_tdata[`getvec(512, i)]),
      .s_axis_cmac_tx_tkeep         (axis_cmac_tx_tkeep[`getvec(64, i)]),
      .s_axis_cmac_tx_tlast         (axis_cmac_tx_tlast[i]),
      .s_axis_cmac_tx_tuser_err     (axis_cmac_tx_tuser_err[i]),
      .s_axis_cmac_tx_tready        (axis_cmac_tx_tready[i]),

      .m_axis_cmac_rx_tvalid        (axis_cmac_rx_tvalid[i]),
      .m_axis_cmac_rx_tdata         (axis_cmac_rx_tdata[`getvec(512, i)]),
      .m_axis_cmac_rx_tkeep         (axis_cmac_rx_tkeep[`getvec(64, i)]),
      .m_axis_cmac_rx_tlast         (axis_cmac_rx_tlast[i]),
      .m_axis_cmac_rx_tuser_err     (axis_cmac_rx_tuser_err[i]),

`ifdef __synthesis__
      .gt_rxp                       (qsfp_rxp[`getvec(4, i)]),
      .gt_rxn                       (qsfp_rxn[`getvec(4, i)]),
      .gt_txp                       (qsfp_txp[`getvec(4, i)]),
      .gt_txn                       (qsfp_txn[`getvec(4, i)]),
      .gt_refclk_p                  (qsfp_refclk_p[i]),
      .gt_refclk_n                  (qsfp_refclk_n[i]),

      .cmac_clk                     (cmac_clk[i]),
`else
      .m_axis_cmac_tx_sim_tvalid    (m_axis_cmac_tx_sim_tvalid[i]),
      .m_axis_cmac_tx_sim_tdata     (m_axis_cmac_tx_sim_tdata[`getvec(512, i)]),
      .m_axis_cmac_tx_sim_tkeep     (m_axis_cmac_tx_sim_tkeep[`getvec(64, i)]),
      .m_axis_cmac_tx_sim_tlast     (m_axis_cmac_tx_sim_tlast[i]),
      .m_axis_cmac_tx_sim_tuser_err (m_axis_cmac_tx_sim_tuser_err[i]),
      .m_axis_cmac_tx_sim_tready    (m_axis_cmac_tx_sim_tready[i]),

      .s_axis_cmac_rx_sim_tvalid    (s_axis_cmac_rx_sim_tvalid[i]),
      .s_axis_cmac_rx_sim_tdata     (s_axis_cmac_rx_sim_tdata[`getvec(512, i)]),
      .s_axis_cmac_rx_sim_tkeep     (s_axis_cmac_rx_sim_tkeep[`getvec(64, i)]),
      .s_axis_cmac_rx_sim_tlast     (s_axis_cmac_rx_sim_tlast[i]),
      .s_axis_cmac_rx_sim_tuser_err (s_axis_cmac_rx_sim_tuser_err[i]),

      .cmac_clk                     (cmac_clk[i]),
`endif

      .mod_rstn                     (cmac_rstn[i]),
      .mod_rst_done                 (cmac_rst_done[i]),
      .axil_aclk                    (axil_aclk)
    );
  end: cmac_port
  endgenerate

// -----------------------------------------------------------------------------------------------------------------------------------------
// MEMORY INTERFACES
// -----------------------------------------------------------------------------------------------------------------------------------------

`ifdef __au55c__

IBUFDS hbm_ref_clk (
    .I(HBM_ref_clk_p), 
    .IB(HBM_ref_clk_n),
    .O(REF_CLK)
    );
BUFG hbm_ref_clk_bufg (
    .I(REF_CLK), 
    .O(HBM_REF_CLK)
    );
  
// HBM block design (mem_ctrl/au55c/vivado_ip/hbm_multichannel.tcl): 6 AXI4 ports at axis_aclk,
// each with its own SmartConnect + RAMA + HBM SAXI, all reaching the whole 16 GB:
//   QDMA_AXI    - QDMA MM (host)
//   SYS2DEV_AXI - system -> device crossbar (RDMA core)
//   DPA_i_AXI   - DPA lane i (lanes >= dpa_pkg::N_LANES are tied off)
// Port IDs are 5 bits, addresses 34 bits (16 GB): narrower IDs are zero-extended, the address is
// the device memory offset.
localparam int unsigned HBM_DPA_PORTS = 4; // DPA_0..3_AXI in hbm_multichannel.tcl

logic [4:0] hbm_qdma_bid, hbm_qdma_rid;
assign axi_qdma_mm_bid = hbm_qdma_bid[3:0];
assign axi_qdma_mm_rid = hbm_qdma_rid[3:0];

initial begin
  assert (HBM_DPA_PORTS == dpa_pkg::MAX_HBM_LANES)
    else $fatal(1, "open_nic_shell: HBM block design has %0d DPA ports, dpa_pkg::MAX_HBM_LANES=%0d", HBM_DPA_PORTS, dpa_pkg::MAX_HBM_LANES);
  assert (dpa_pkg::N_LANES <= HBM_DPA_PORTS)
    else $fatal(1, "open_nic_shell: N_LANES=%0d, the HBM block design has %0d DPA ports", dpa_pkg::N_LANES, HBM_DPA_PORTS);
end

logic   [4:0] hbm_dpa_awid    [HBM_DPA_PORTS];
logic  [33:0] hbm_dpa_awaddr  [HBM_DPA_PORTS];
logic   [7:0] hbm_dpa_awlen   [HBM_DPA_PORTS];
logic   [2:0] hbm_dpa_awsize  [HBM_DPA_PORTS];
logic   [1:0] hbm_dpa_awburst [HBM_DPA_PORTS];
logic         hbm_dpa_awlock  [HBM_DPA_PORTS];
logic   [3:0] hbm_dpa_awcache [HBM_DPA_PORTS];
logic   [2:0] hbm_dpa_awprot  [HBM_DPA_PORTS];
logic   [3:0] hbm_dpa_awqos   [HBM_DPA_PORTS];
logic         hbm_dpa_awvalid [HBM_DPA_PORTS];
logic         hbm_dpa_awready [HBM_DPA_PORTS];
logic [511:0] hbm_dpa_wdata   [HBM_DPA_PORTS];
logic  [63:0] hbm_dpa_wstrb   [HBM_DPA_PORTS];
logic         hbm_dpa_wlast   [HBM_DPA_PORTS];
logic         hbm_dpa_wvalid  [HBM_DPA_PORTS];
logic         hbm_dpa_wready  [HBM_DPA_PORTS];
logic   [4:0] hbm_dpa_bid     [HBM_DPA_PORTS];
logic   [1:0] hbm_dpa_bresp   [HBM_DPA_PORTS];
logic         hbm_dpa_bvalid  [HBM_DPA_PORTS];
logic         hbm_dpa_bready  [HBM_DPA_PORTS];
logic   [4:0] hbm_dpa_arid    [HBM_DPA_PORTS];
logic  [33:0] hbm_dpa_araddr  [HBM_DPA_PORTS];
logic   [7:0] hbm_dpa_arlen   [HBM_DPA_PORTS];
logic   [2:0] hbm_dpa_arsize  [HBM_DPA_PORTS];
logic   [1:0] hbm_dpa_arburst [HBM_DPA_PORTS];
logic         hbm_dpa_arlock  [HBM_DPA_PORTS];
logic   [3:0] hbm_dpa_arcache [HBM_DPA_PORTS];
logic   [2:0] hbm_dpa_arprot  [HBM_DPA_PORTS];
logic   [3:0] hbm_dpa_arqos   [HBM_DPA_PORTS];
logic         hbm_dpa_arvalid [HBM_DPA_PORTS];
logic         hbm_dpa_arready [HBM_DPA_PORTS];
logic   [4:0] hbm_dpa_rid     [HBM_DPA_PORTS];
logic [511:0] hbm_dpa_rdata   [HBM_DPA_PORTS];
logic   [1:0] hbm_dpa_rresp   [HBM_DPA_PORTS];
logic         hbm_dpa_rlast   [HBM_DPA_PORTS];
logic         hbm_dpa_rvalid  [HBM_DPA_PORTS];
logic         hbm_dpa_rready  [HBM_DPA_PORTS];

for (genvar i = 0; i < HBM_DPA_PORTS; i++) begin : gen_hbm_dpa
  if (i < dpa_pkg::N_LANES) begin : gen_lane
    assign hbm_dpa_awid[i]    = 5'(axim_dpa_to_dram[i].aw_id);
    assign hbm_dpa_awaddr[i]  = axim_dpa_to_dram[i].aw_addr[33:0];
    assign hbm_dpa_awlen[i]   = axim_dpa_to_dram[i].aw_len;
    assign hbm_dpa_awsize[i]  = axim_dpa_to_dram[i].aw_size;
    assign hbm_dpa_awburst[i] = axim_dpa_to_dram[i].aw_burst;
    assign hbm_dpa_awlock[i]  = axim_dpa_to_dram[i].aw_lock;
    assign hbm_dpa_awcache[i] = axim_dpa_to_dram[i].aw_cache;
    assign hbm_dpa_awprot[i]  = axim_dpa_to_dram[i].aw_prot;
    assign hbm_dpa_awqos[i]   = axim_dpa_to_dram[i].aw_qos;
    assign hbm_dpa_awvalid[i] = axim_dpa_to_dram[i].aw_valid;
    assign axim_dpa_to_dram[i].aw_ready = hbm_dpa_awready[i];

    assign hbm_dpa_wdata[i]   = axim_dpa_to_dram[i].w_data;
    assign hbm_dpa_wstrb[i]   = axim_dpa_to_dram[i].w_strb;
    assign hbm_dpa_wlast[i]   = axim_dpa_to_dram[i].w_last;
    assign hbm_dpa_wvalid[i]  = axim_dpa_to_dram[i].w_valid;
    assign axim_dpa_to_dram[i].w_ready = hbm_dpa_wready[i];

    assign axim_dpa_to_dram[i].b_id    = hbm_dpa_bid[i][dpa_pkg::DramIdWidth-1:0];
    assign axim_dpa_to_dram[i].b_resp  = hbm_dpa_bresp[i];
    assign axim_dpa_to_dram[i].b_user  = '0;
    assign axim_dpa_to_dram[i].b_valid = hbm_dpa_bvalid[i];
    assign hbm_dpa_bready[i]  = axim_dpa_to_dram[i].b_ready;

    assign hbm_dpa_arid[i]    = 5'(axim_dpa_to_dram[i].ar_id);
    assign hbm_dpa_araddr[i]  = axim_dpa_to_dram[i].ar_addr[33:0];
    assign hbm_dpa_arlen[i]   = axim_dpa_to_dram[i].ar_len;
    assign hbm_dpa_arsize[i]  = axim_dpa_to_dram[i].ar_size;
    assign hbm_dpa_arburst[i] = axim_dpa_to_dram[i].ar_burst;
    assign hbm_dpa_arlock[i]  = axim_dpa_to_dram[i].ar_lock;
    assign hbm_dpa_arcache[i] = axim_dpa_to_dram[i].ar_cache;
    assign hbm_dpa_arprot[i]  = axim_dpa_to_dram[i].ar_prot;
    assign hbm_dpa_arqos[i]   = axim_dpa_to_dram[i].ar_qos;
    assign hbm_dpa_arvalid[i] = axim_dpa_to_dram[i].ar_valid;
    assign axim_dpa_to_dram[i].ar_ready = hbm_dpa_arready[i];

    assign axim_dpa_to_dram[i].r_id    = hbm_dpa_rid[i][dpa_pkg::DramIdWidth-1:0];
    assign axim_dpa_to_dram[i].r_data  = hbm_dpa_rdata[i];
    assign axim_dpa_to_dram[i].r_resp  = hbm_dpa_rresp[i];
    assign axim_dpa_to_dram[i].r_last  = hbm_dpa_rlast[i];
    assign axim_dpa_to_dram[i].r_user  = '0;
    assign axim_dpa_to_dram[i].r_valid = hbm_dpa_rvalid[i];
    assign hbm_dpa_rready[i]  = axim_dpa_to_dram[i].r_ready;
  end else begin : gen_unused
    assign hbm_dpa_awid[i]    = '0;
    assign hbm_dpa_awaddr[i]  = '0;
    assign hbm_dpa_awlen[i]   = '0;
    assign hbm_dpa_awsize[i]  = '0;
    assign hbm_dpa_awburst[i] = '0;
    assign hbm_dpa_awlock[i]  = '0;
    assign hbm_dpa_awcache[i] = '0;
    assign hbm_dpa_awprot[i]  = '0;
    assign hbm_dpa_awqos[i]   = '0;
    assign hbm_dpa_awvalid[i] = 1'b0;
    assign hbm_dpa_wdata[i]   = '0;
    assign hbm_dpa_wstrb[i]   = '0;
    assign hbm_dpa_wlast[i]   = 1'b0;
    assign hbm_dpa_wvalid[i]  = 1'b0;
    assign hbm_dpa_bready[i]  = 1'b1;
    assign hbm_dpa_arid[i]    = '0;
    assign hbm_dpa_araddr[i]  = '0;
    assign hbm_dpa_arlen[i]   = '0;
    assign hbm_dpa_arsize[i]  = '0;
    assign hbm_dpa_arburst[i] = '0;
    assign hbm_dpa_arlock[i]  = '0;
    assign hbm_dpa_arcache[i] = '0;
    assign hbm_dpa_arprot[i]  = '0;
    assign hbm_dpa_arqos[i]   = '0;
    assign hbm_dpa_arvalid[i] = 1'b0;
    assign hbm_dpa_rready[i]  = 1'b1;
  end
end

hbm_interface_wrapper hbm_inst (
  // ch 0: QDMA MM
  .QDMA_AXI_awid       ({1'b0, axi_qdma_mm_awid}),
  .QDMA_AXI_awaddr     (axi_qdma_mm_awaddr[33:0]),
  .QDMA_AXI_awlen      (axi_qdma_mm_awlen),
  .QDMA_AXI_awsize     (axi_qdma_mm_awsize),
  .QDMA_AXI_awburst    (axi_qdma_mm_awburst),
  .QDMA_AXI_awlock     (axi_qdma_mm_awlock),
  .QDMA_AXI_awcache    (axi_qdma_mm_awcache),
  .QDMA_AXI_awprot     (axi_qdma_mm_awprot),
  .QDMA_AXI_awqos      (axi_qdma_mm_awqos),
  .QDMA_AXI_awvalid    (axi_qdma_mm_awvalid),
  .QDMA_AXI_awready    (axi_qdma_mm_awready),
  .QDMA_AXI_wdata      (axi_qdma_mm_wdata),
  .QDMA_AXI_wstrb      (axi_qdma_mm_wstrb),
  .QDMA_AXI_wlast      (axi_qdma_mm_wlast),
  .QDMA_AXI_wvalid     (axi_qdma_mm_wvalid),
  .QDMA_AXI_wready     (axi_qdma_mm_wready),
  .QDMA_AXI_bid        (hbm_qdma_bid),
  .QDMA_AXI_bresp      (axi_qdma_mm_bresp),
  .QDMA_AXI_bvalid     (axi_qdma_mm_bvalid),
  .QDMA_AXI_bready     (axi_qdma_mm_bready),
  .QDMA_AXI_arid       ({1'b0, axi_qdma_mm_arid}),
  .QDMA_AXI_araddr     (axi_qdma_mm_araddr[33:0]),
  .QDMA_AXI_arlen      (axi_qdma_mm_arlen),
  .QDMA_AXI_arsize     (axi_qdma_mm_arsize),
  .QDMA_AXI_arburst    (axi_qdma_mm_arburst),
  .QDMA_AXI_arlock     (axi_qdma_mm_arlock),
  .QDMA_AXI_arcache    (axi_qdma_mm_arcache),
  .QDMA_AXI_arprot     (axi_qdma_mm_arprot),
  .QDMA_AXI_arqos      (axi_qdma_mm_arqos),
  .QDMA_AXI_arvalid    (axi_qdma_mm_arvalid),
  .QDMA_AXI_arready    (axi_qdma_mm_arready),
  .QDMA_AXI_rid        (hbm_qdma_rid),
  .QDMA_AXI_rdata      (axi_qdma_mm_rdata),
  .QDMA_AXI_rresp      (axi_qdma_mm_rresp),
  .QDMA_AXI_rlast      (axi_qdma_mm_rlast),
  .QDMA_AXI_rvalid     (axi_qdma_mm_rvalid),
  .QDMA_AXI_rready     (axi_qdma_mm_rready),

  // ch 1: system -> device crossbar (RDMA core)
  .SYS2DEV_AXI_awid    ({2'b0, axi_from_sys_to_dev_crossbar_awid}),
  .SYS2DEV_AXI_awaddr  (axi_from_sys_to_dev_crossbar_awaddr[33:0]),
  .SYS2DEV_AXI_awlen   (axi_from_sys_to_dev_crossbar_awlen),
  .SYS2DEV_AXI_awsize  (axi_from_sys_to_dev_crossbar_awsize),
  .SYS2DEV_AXI_awburst (axi_from_sys_to_dev_crossbar_awburst),
  .SYS2DEV_AXI_awlock  (axi_from_sys_to_dev_crossbar_awlock),
  .SYS2DEV_AXI_awcache (axi_from_sys_to_dev_crossbar_awcache),
  .SYS2DEV_AXI_awprot  (axi_from_sys_to_dev_crossbar_awprot),
  .SYS2DEV_AXI_awqos   (axi_from_sys_to_dev_crossbar_awqos),
  .SYS2DEV_AXI_awvalid (axi_from_sys_to_dev_crossbar_awvalid),
  .SYS2DEV_AXI_awready (axi_from_sys_to_dev_crossbar_awready),
  .SYS2DEV_AXI_wdata   (axi_from_sys_to_dev_crossbar_wdata),
  .SYS2DEV_AXI_wstrb   (axi_from_sys_to_dev_crossbar_wstrb),
  .SYS2DEV_AXI_wlast   (axi_from_sys_to_dev_crossbar_wlast),
  .SYS2DEV_AXI_wvalid  (axi_from_sys_to_dev_crossbar_wvalid),
  .SYS2DEV_AXI_wready  (axi_from_sys_to_dev_crossbar_wready),
  .SYS2DEV_AXI_bid     (axi_from_sys_to_dev_crossbar_bid),
  .SYS2DEV_AXI_bresp   (axi_from_sys_to_dev_crossbar_bresp),
  .SYS2DEV_AXI_bvalid  (axi_from_sys_to_dev_crossbar_bvalid),
  .SYS2DEV_AXI_bready  (axi_from_sys_to_dev_crossbar_bready),
  .SYS2DEV_AXI_arid    ({2'b0, axi_from_sys_to_dev_crossbar_arid}),
  .SYS2DEV_AXI_araddr  (axi_from_sys_to_dev_crossbar_araddr[33:0]),
  .SYS2DEV_AXI_arlen   (axi_from_sys_to_dev_crossbar_arlen),
  .SYS2DEV_AXI_arsize  (axi_from_sys_to_dev_crossbar_arsize),
  .SYS2DEV_AXI_arburst (axi_from_sys_to_dev_crossbar_arburst),
  .SYS2DEV_AXI_arlock  (axi_from_sys_to_dev_crossbar_arlock),
  .SYS2DEV_AXI_arcache (axi_from_sys_to_dev_crossbar_arcache),
  .SYS2DEV_AXI_arprot  (axi_from_sys_to_dev_crossbar_arprot),
  .SYS2DEV_AXI_arqos   (axi_from_sys_to_dev_crossbar_arqos),
  .SYS2DEV_AXI_arvalid (axi_from_sys_to_dev_crossbar_arvalid),
  .SYS2DEV_AXI_arready (axi_from_sys_to_dev_crossbar_arready),
  .SYS2DEV_AXI_rid     (axi_from_sys_to_dev_crossbar_rid),
  .SYS2DEV_AXI_rdata   (axi_from_sys_to_dev_crossbar_rdata),
  .SYS2DEV_AXI_rresp   (axi_from_sys_to_dev_crossbar_rresp),
  .SYS2DEV_AXI_rlast   (axi_from_sys_to_dev_crossbar_rlast),
  .SYS2DEV_AXI_rvalid  (axi_from_sys_to_dev_crossbar_rvalid),
  .SYS2DEV_AXI_rready  (axi_from_sys_to_dev_crossbar_rready),

  // ch 2: DPA lane 0
  .DPA_0_AXI_awid     (hbm_dpa_awid[0]),
  .DPA_0_AXI_awaddr   (hbm_dpa_awaddr[0]),
  .DPA_0_AXI_awlen    (hbm_dpa_awlen[0]),
  .DPA_0_AXI_awsize   (hbm_dpa_awsize[0]),
  .DPA_0_AXI_awburst  (hbm_dpa_awburst[0]),
  .DPA_0_AXI_awlock   (hbm_dpa_awlock[0]),
  .DPA_0_AXI_awcache  (hbm_dpa_awcache[0]),
  .DPA_0_AXI_awprot   (hbm_dpa_awprot[0]),
  .DPA_0_AXI_awqos    (hbm_dpa_awqos[0]),
  .DPA_0_AXI_awvalid  (hbm_dpa_awvalid[0]),
  .DPA_0_AXI_awready  (hbm_dpa_awready[0]),
  .DPA_0_AXI_wdata    (hbm_dpa_wdata[0]),
  .DPA_0_AXI_wstrb    (hbm_dpa_wstrb[0]),
  .DPA_0_AXI_wlast    (hbm_dpa_wlast[0]),
  .DPA_0_AXI_wvalid   (hbm_dpa_wvalid[0]),
  .DPA_0_AXI_wready   (hbm_dpa_wready[0]),
  .DPA_0_AXI_bid      (hbm_dpa_bid[0]),
  .DPA_0_AXI_bresp    (hbm_dpa_bresp[0]),
  .DPA_0_AXI_bvalid   (hbm_dpa_bvalid[0]),
  .DPA_0_AXI_bready   (hbm_dpa_bready[0]),
  .DPA_0_AXI_arid     (hbm_dpa_arid[0]),
  .DPA_0_AXI_araddr   (hbm_dpa_araddr[0]),
  .DPA_0_AXI_arlen    (hbm_dpa_arlen[0]),
  .DPA_0_AXI_arsize   (hbm_dpa_arsize[0]),
  .DPA_0_AXI_arburst  (hbm_dpa_arburst[0]),
  .DPA_0_AXI_arlock   (hbm_dpa_arlock[0]),
  .DPA_0_AXI_arcache  (hbm_dpa_arcache[0]),
  .DPA_0_AXI_arprot   (hbm_dpa_arprot[0]),
  .DPA_0_AXI_arqos    (hbm_dpa_arqos[0]),
  .DPA_0_AXI_arvalid  (hbm_dpa_arvalid[0]),
  .DPA_0_AXI_arready  (hbm_dpa_arready[0]),
  .DPA_0_AXI_rid      (hbm_dpa_rid[0]),
  .DPA_0_AXI_rdata    (hbm_dpa_rdata[0]),
  .DPA_0_AXI_rresp    (hbm_dpa_rresp[0]),
  .DPA_0_AXI_rlast    (hbm_dpa_rlast[0]),
  .DPA_0_AXI_rvalid   (hbm_dpa_rvalid[0]),
  .DPA_0_AXI_rready   (hbm_dpa_rready[0]),

  // ch 3: DPA lane 1
  .DPA_1_AXI_awid     (hbm_dpa_awid[1]),
  .DPA_1_AXI_awaddr   (hbm_dpa_awaddr[1]),
  .DPA_1_AXI_awlen    (hbm_dpa_awlen[1]),
  .DPA_1_AXI_awsize   (hbm_dpa_awsize[1]),
  .DPA_1_AXI_awburst  (hbm_dpa_awburst[1]),
  .DPA_1_AXI_awlock   (hbm_dpa_awlock[1]),
  .DPA_1_AXI_awcache  (hbm_dpa_awcache[1]),
  .DPA_1_AXI_awprot   (hbm_dpa_awprot[1]),
  .DPA_1_AXI_awqos    (hbm_dpa_awqos[1]),
  .DPA_1_AXI_awvalid  (hbm_dpa_awvalid[1]),
  .DPA_1_AXI_awready  (hbm_dpa_awready[1]),
  .DPA_1_AXI_wdata    (hbm_dpa_wdata[1]),
  .DPA_1_AXI_wstrb    (hbm_dpa_wstrb[1]),
  .DPA_1_AXI_wlast    (hbm_dpa_wlast[1]),
  .DPA_1_AXI_wvalid   (hbm_dpa_wvalid[1]),
  .DPA_1_AXI_wready   (hbm_dpa_wready[1]),
  .DPA_1_AXI_bid      (hbm_dpa_bid[1]),
  .DPA_1_AXI_bresp    (hbm_dpa_bresp[1]),
  .DPA_1_AXI_bvalid   (hbm_dpa_bvalid[1]),
  .DPA_1_AXI_bready   (hbm_dpa_bready[1]),
  .DPA_1_AXI_arid     (hbm_dpa_arid[1]),
  .DPA_1_AXI_araddr   (hbm_dpa_araddr[1]),
  .DPA_1_AXI_arlen    (hbm_dpa_arlen[1]),
  .DPA_1_AXI_arsize   (hbm_dpa_arsize[1]),
  .DPA_1_AXI_arburst  (hbm_dpa_arburst[1]),
  .DPA_1_AXI_arlock   (hbm_dpa_arlock[1]),
  .DPA_1_AXI_arcache  (hbm_dpa_arcache[1]),
  .DPA_1_AXI_arprot   (hbm_dpa_arprot[1]),
  .DPA_1_AXI_arqos    (hbm_dpa_arqos[1]),
  .DPA_1_AXI_arvalid  (hbm_dpa_arvalid[1]),
  .DPA_1_AXI_arready  (hbm_dpa_arready[1]),
  .DPA_1_AXI_rid      (hbm_dpa_rid[1]),
  .DPA_1_AXI_rdata    (hbm_dpa_rdata[1]),
  .DPA_1_AXI_rresp    (hbm_dpa_rresp[1]),
  .DPA_1_AXI_rlast    (hbm_dpa_rlast[1]),
  .DPA_1_AXI_rvalid   (hbm_dpa_rvalid[1]),
  .DPA_1_AXI_rready   (hbm_dpa_rready[1]),

  // ch 4: DPA lane 2
  .DPA_2_AXI_awid     (hbm_dpa_awid[2]),
  .DPA_2_AXI_awaddr   (hbm_dpa_awaddr[2]),
  .DPA_2_AXI_awlen    (hbm_dpa_awlen[2]),
  .DPA_2_AXI_awsize   (hbm_dpa_awsize[2]),
  .DPA_2_AXI_awburst  (hbm_dpa_awburst[2]),
  .DPA_2_AXI_awlock   (hbm_dpa_awlock[2]),
  .DPA_2_AXI_awcache  (hbm_dpa_awcache[2]),
  .DPA_2_AXI_awprot   (hbm_dpa_awprot[2]),
  .DPA_2_AXI_awqos    (hbm_dpa_awqos[2]),
  .DPA_2_AXI_awvalid  (hbm_dpa_awvalid[2]),
  .DPA_2_AXI_awready  (hbm_dpa_awready[2]),
  .DPA_2_AXI_wdata    (hbm_dpa_wdata[2]),
  .DPA_2_AXI_wstrb    (hbm_dpa_wstrb[2]),
  .DPA_2_AXI_wlast    (hbm_dpa_wlast[2]),
  .DPA_2_AXI_wvalid   (hbm_dpa_wvalid[2]),
  .DPA_2_AXI_wready   (hbm_dpa_wready[2]),
  .DPA_2_AXI_bid      (hbm_dpa_bid[2]),
  .DPA_2_AXI_bresp    (hbm_dpa_bresp[2]),
  .DPA_2_AXI_bvalid   (hbm_dpa_bvalid[2]),
  .DPA_2_AXI_bready   (hbm_dpa_bready[2]),
  .DPA_2_AXI_arid     (hbm_dpa_arid[2]),
  .DPA_2_AXI_araddr   (hbm_dpa_araddr[2]),
  .DPA_2_AXI_arlen    (hbm_dpa_arlen[2]),
  .DPA_2_AXI_arsize   (hbm_dpa_arsize[2]),
  .DPA_2_AXI_arburst  (hbm_dpa_arburst[2]),
  .DPA_2_AXI_arlock   (hbm_dpa_arlock[2]),
  .DPA_2_AXI_arcache  (hbm_dpa_arcache[2]),
  .DPA_2_AXI_arprot   (hbm_dpa_arprot[2]),
  .DPA_2_AXI_arqos    (hbm_dpa_arqos[2]),
  .DPA_2_AXI_arvalid  (hbm_dpa_arvalid[2]),
  .DPA_2_AXI_arready  (hbm_dpa_arready[2]),
  .DPA_2_AXI_rid      (hbm_dpa_rid[2]),
  .DPA_2_AXI_rdata    (hbm_dpa_rdata[2]),
  .DPA_2_AXI_rresp    (hbm_dpa_rresp[2]),
  .DPA_2_AXI_rlast    (hbm_dpa_rlast[2]),
  .DPA_2_AXI_rvalid   (hbm_dpa_rvalid[2]),
  .DPA_2_AXI_rready   (hbm_dpa_rready[2]),

  // ch 5: DPA lane 3
  .DPA_3_AXI_awid     (hbm_dpa_awid[3]),
  .DPA_3_AXI_awaddr   (hbm_dpa_awaddr[3]),
  .DPA_3_AXI_awlen    (hbm_dpa_awlen[3]),
  .DPA_3_AXI_awsize   (hbm_dpa_awsize[3]),
  .DPA_3_AXI_awburst  (hbm_dpa_awburst[3]),
  .DPA_3_AXI_awlock   (hbm_dpa_awlock[3]),
  .DPA_3_AXI_awcache  (hbm_dpa_awcache[3]),
  .DPA_3_AXI_awprot   (hbm_dpa_awprot[3]),
  .DPA_3_AXI_awqos    (hbm_dpa_awqos[3]),
  .DPA_3_AXI_awvalid  (hbm_dpa_awvalid[3]),
  .DPA_3_AXI_awready  (hbm_dpa_awready[3]),
  .DPA_3_AXI_wdata    (hbm_dpa_wdata[3]),
  .DPA_3_AXI_wstrb    (hbm_dpa_wstrb[3]),
  .DPA_3_AXI_wlast    (hbm_dpa_wlast[3]),
  .DPA_3_AXI_wvalid   (hbm_dpa_wvalid[3]),
  .DPA_3_AXI_wready   (hbm_dpa_wready[3]),
  .DPA_3_AXI_bid      (hbm_dpa_bid[3]),
  .DPA_3_AXI_bresp    (hbm_dpa_bresp[3]),
  .DPA_3_AXI_bvalid   (hbm_dpa_bvalid[3]),
  .DPA_3_AXI_bready   (hbm_dpa_bready[3]),
  .DPA_3_AXI_arid     (hbm_dpa_arid[3]),
  .DPA_3_AXI_araddr   (hbm_dpa_araddr[3]),
  .DPA_3_AXI_arlen    (hbm_dpa_arlen[3]),
  .DPA_3_AXI_arsize   (hbm_dpa_arsize[3]),
  .DPA_3_AXI_arburst  (hbm_dpa_arburst[3]),
  .DPA_3_AXI_arlock   (hbm_dpa_arlock[3]),
  .DPA_3_AXI_arcache  (hbm_dpa_arcache[3]),
  .DPA_3_AXI_arprot   (hbm_dpa_arprot[3]),
  .DPA_3_AXI_arqos    (hbm_dpa_arqos[3]),
  .DPA_3_AXI_arvalid  (hbm_dpa_arvalid[3]),
  .DPA_3_AXI_arready  (hbm_dpa_arready[3]),
  .DPA_3_AXI_rid      (hbm_dpa_rid[3]),
  .DPA_3_AXI_rdata    (hbm_dpa_rdata[3]),
  .DPA_3_AXI_rresp    (hbm_dpa_rresp[3]),
  .DPA_3_AXI_rlast    (hbm_dpa_rlast[3]),
  .DPA_3_AXI_rvalid   (hbm_dpa_rvalid[3]),
  .DPA_3_AXI_rready   (hbm_dpa_rready[3]),

  .axi_clk             (axis_aclk),
  .aresetn_0           (powerup_rstn),
  .HBM_REF_CLK_0_0     (HBM_REF_CLK),
  .apb_complete_0_0    (),
  .apb_complete_1_0    (),
  .hbm_cattrip_0       (),
  .hbm_cattrip_1       (),
  .hbm_temp_0          (),
  .hbm_temp_1          (),
  .hbm_clk_locked      ()
);

`endif

endmodule: open_nic_shell
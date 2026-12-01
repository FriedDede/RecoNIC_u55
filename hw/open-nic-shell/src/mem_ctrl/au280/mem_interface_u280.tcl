################################################################
# Block design mem_interface_u280 (Alveo U280): keys in the 8 GB HBM, values in the 2 x 16 GB DDR4.
# Spec: memory_interface/u280_port_doc/u280_port_spec.md (B1-B7). Hand-written, not a write_bd_tcl export.
#
# Same ports as hbm_interface (hbm_multichannel.tcl) plus the DDR4 ones:
#   S00..S03_AXI_0   key ports, 128-bit, 34-bit address, HBM only (SmartConnect 250->450 + RAMA)
#   DM_0..3_AXI_0    value ports, 512-bit, 36-bit address, DDR4 only (SmartConnect 5:2)
#   QDMA_AXI         host port, 512-bit, 36-bit address: SmartConnect 1:2 -> HBM (SAXI_16) and DDR4
#   ddr4_sdram_c0/c1 DDR4 RDIMM interfaces, sysclk0/1 their 100 MHz reference clocks (board presets)
#   ddr4_calib_complete_0/1  MIG init_calib_complete (ui clock domains)
# Global address map (36-bit, same for every master that reaches the target):
#   HBM      0x0_0000_0000 + 8 GB  (32 x 256 MB pseudo channels)
#   DDR4 c0  0x8_0000_0000 + 16 GB
#   DDR4 c1  0xC_0000_0000 + 16 GB
# Value base = max(KEY_MEMORY_SIZE, DATA_MEMORY_SIZE) (kvs_pkg), so DM byte address = {1, value index, 10'b0}.
#
# Clocks: axi_clk 250 MHz (all slave ports), HBM_REF_CLK_0_0 100 MHz (board sysclk3) -> clk_wiz_0 ->
# HBM ref/APB 100 MHz + HBM AXI 450 MHz, DDR4 c0/c1 ui_clk 300 MHz each (from sysclk0/1).
# Resets: aresetn_0 is the PCIe-level reset (kvs_subsystem_mt axi_rstn_reg), not the KVS soft reset, so
# the MIGs recalibrate only on a PCIe reset.
################################################################

# Vivado 2024.2 dropped the U280 part: the U280 build uses 2023.2 (same IP versions as 2024.2 for every
# IP used here). 2024.2 is accepted too, for a VU37P-based test of the script.
if { [lsearch -exact {2023.2 2024.2} [version -short]] < 0 } {
  catch {common::send_gid_msg -ssname BD::TCL -id 2041 -severity "ERROR" "mem_interface_u280.tcl: Vivado 2023.2 expected, running [version -short]"}
  return 1
}

set design_name mem_interface_u280

# AXI-MM slave port with the hbm_interface properties
proc _mi_slave_port {name data_w addr_w user_w burst outstanding} {
  set p [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 $name]
  set_property -dict [list \
    CONFIG.ADDR_WIDTH $addr_w CONFIG.DATA_WIDTH $data_w CONFIG.ID_WIDTH {4} \
    CONFIG.ARUSER_WIDTH $user_w CONFIG.AWUSER_WIDTH $user_w CONFIG.WUSER_WIDTH [expr {2 * $user_w}] \
    CONFIG.BUSER_WIDTH {0} CONFIG.RUSER_WIDTH {0} CONFIG.RUSER_BITS_PER_BYTE {0} CONFIG.WUSER_BITS_PER_BYTE {0} \
    CONFIG.FREQ_HZ {250000000} CONFIG.PROTOCOL {AXI4} CONFIG.READ_WRITE_MODE {READ_WRITE} \
    CONFIG.HAS_BRESP {1} CONFIG.HAS_BURST {1} CONFIG.HAS_CACHE {1} CONFIG.HAS_LOCK {1} CONFIG.HAS_PROT {1} \
    CONFIG.HAS_QOS {1} CONFIG.HAS_REGION {1} CONFIG.HAS_RRESP {1} CONFIG.HAS_WSTRB {1} \
    CONFIG.MAX_BURST_LENGTH $burst CONFIG.NUM_READ_OUTSTANDING $outstanding CONFIG.NUM_WRITE_OUTSTANDING $outstanding \
    CONFIG.NUM_READ_THREADS {1} CONFIG.NUM_WRITE_THREADS {1} CONFIG.SUPPORTS_NARROW_BURST {1} \
  ] $p
  return $p
}

# 1-bit inline logic (2024.2: inline_hdl ilvector_logic; older: util_vector_logic)
proc _mi_logic {name op} {
  if {[llength [get_ipdefs -quiet -all xilinx.com:inline_hdl:ilvector_logic:*]]} {
    set c [create_bd_cell -type inline_hdl -vlnv xilinx.com:inline_hdl:ilvector_logic:1.0 $name]
  } else {
    set c [create_bd_cell -type ip -vlnv xilinx.com:ip:util_vector_logic:2.0 $name]
  }
  set_property -dict [list CONFIG.C_OPERATION $op CONFIG.C_SIZE {1}] $c
  return $c
}

proc create_mem_interface_u280 {} {
  variable design_name
  create_bd_design $design_name
  current_bd_design $design_name

  # ---------------------------------------------------------------- ports
  foreach i {0 1 2 3} { _mi_slave_port S0${i}_AXI_0  128 34 0 64 64 }
  foreach i {0 1 2 3} { _mi_slave_port DM_${i}_AXI_0 512 36 0 64 64 }
  _mi_slave_port QDMA_AXI 512 36 32 256 16

  create_bd_port -dir I -type clk -freq_hz 100000000 HBM_REF_CLK_0_0
  set axi_clk [create_bd_port -dir I -type clk -freq_hz 250000000 axi_clk]
  set_property -dict [list \
    CONFIG.ASSOCIATED_BUSIF {QDMA_AXI:S00_AXI_0:S01_AXI_0:S02_AXI_0:S03_AXI_0:DM_0_AXI_0:DM_1_AXI_0:DM_2_AXI_0:DM_3_AXI_0} \
    CONFIG.ASSOCIATED_RESET {aresetn_0} \
  ] $axi_clk
  create_bd_port -dir I -type rst aresetn_0
  create_bd_port -dir O apb_complete_0_0
  create_bd_port -dir O apb_complete_1_0
  # HBM health for kvs_dbg_regs (APB clock) and the 450 MHz clock lock, as in hbm_interface
  create_bd_port -dir O hbm_cattrip_0
  create_bd_port -dir O hbm_cattrip_1
  create_bd_port -dir O -from 6 -to 0 hbm_temp_0
  create_bd_port -dir O -from 6 -to 0 hbm_temp_1
  create_bd_port -dir O hbm_clk_locked
  create_bd_port -dir O ddr4_calib_complete_0
  create_bd_port -dir O ddr4_calib_complete_1

  # ---------------------------------------------------------------- HBM (keys + host)
  set hbm_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:hbm:1.0 hbm_0]
  # Same configuration as hbm_interface (U55C) except: 8 GB density, only the key ports
  # (SAXI_02/05/10/13) and the host port (SAXI_16) enabled, stack-1 clock reference on AXI_16.
  set_property -dict [list \
    CONFIG.USER_APB_EN {false} \
    CONFIG.USER_AXI_CLK_FREQ {250} \
    CONFIG.USER_AXI_INPUT_CLK_FREQ {250} \
    CONFIG.USER_AXI_INPUT_CLK_NS {4.000} \
    CONFIG.USER_AXI_INPUT_CLK_PS {4000} \
    CONFIG.USER_AXI_INPUT_CLK_XDC {4.000} \
    CONFIG.USER_CLK_SEL_LIST0 {AXI_05_ACLK} \
    CONFIG.USER_CLK_SEL_LIST1 {AXI_16_ACLK} \
    CONFIG.USER_HBM_CP_1 {6} \
    CONFIG.USER_HBM_DENSITY {8GB} \
    CONFIG.USER_HBM_FBDIV_1 {36} \
    CONFIG.USER_HBM_HEX_CP_RES_1 {0x0000A600} \
    CONFIG.USER_HBM_HEX_FBDIV_CLKOUTDIV_1 {0x00000902} \
    CONFIG.USER_HBM_HEX_LOCK_FB_REF_DLY_1 {0x00001f1f} \
    CONFIG.USER_HBM_LOCK_FB_DLY_1 {31} \
    CONFIG.USER_HBM_LOCK_REF_DLY_1 {31} \
    CONFIG.USER_HBM_RES_1 {10} \
    CONFIG.USER_HBM_STACK {2} \
    CONFIG.USER_MC0_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC0_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC0_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC0_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC10_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC10_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC10_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC10_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC11_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC11_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC11_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC11_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC12_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC12_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC12_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC12_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC13_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC13_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC13_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC13_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC14_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC14_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC14_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC14_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC15_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC15_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC15_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC15_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC1_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC1_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC1_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC1_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC2_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC2_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC2_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC2_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC3_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC3_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC3_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC3_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC4_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC4_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC4_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC4_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC5_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC5_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC5_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC5_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC6_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC6_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC6_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC6_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC7_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC7_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC7_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC7_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC8_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC8_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC8_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC8_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC9_Q_AGE_LIMIT {0x7F} \
    CONFIG.USER_MC9_REORDER_QUEUE_EN {true} \
    CONFIG.USER_MC9_TEMP_CTRL_SELF_REF_INTVL {false} \
    CONFIG.USER_MC9_TRAFFIC_OPTION {Random} \
    CONFIG.USER_MC_ENABLE_01 {TRUE} \
    CONFIG.USER_MC_ENABLE_02 {TRUE} \
    CONFIG.USER_MC_ENABLE_03 {TRUE} \
    CONFIG.USER_MC_ENABLE_04 {TRUE} \
    CONFIG.USER_MC_ENABLE_05 {TRUE} \
    CONFIG.USER_MC_ENABLE_06 {TRUE} \
    CONFIG.USER_MC_ENABLE_07 {TRUE} \
    CONFIG.USER_MC_ENABLE_08 {TRUE} \
    CONFIG.USER_MC_ENABLE_09 {TRUE} \
    CONFIG.USER_MC_ENABLE_10 {TRUE} \
    CONFIG.USER_MC_ENABLE_11 {TRUE} \
    CONFIG.USER_MC_ENABLE_12 {TRUE} \
    CONFIG.USER_MC_ENABLE_13 {TRUE} \
    CONFIG.USER_MC_ENABLE_14 {TRUE} \
    CONFIG.USER_MC_ENABLE_15 {TRUE} \
    CONFIG.USER_MC_ENABLE_APB_01 {TRUE} \
    CONFIG.USER_PHY_ENABLE_08 {TRUE} \
    CONFIG.USER_PHY_ENABLE_09 {TRUE} \
    CONFIG.USER_PHY_ENABLE_10 {TRUE} \
    CONFIG.USER_PHY_ENABLE_11 {TRUE} \
    CONFIG.USER_PHY_ENABLE_12 {TRUE} \
    CONFIG.USER_PHY_ENABLE_13 {TRUE} \
    CONFIG.USER_PHY_ENABLE_14 {TRUE} \
    CONFIG.USER_PHY_ENABLE_15 {TRUE} \
    CONFIG.USER_SAXI_00 {false} \
    CONFIG.USER_SAXI_01 {false} \
    CONFIG.USER_SAXI_02 {true} \
    CONFIG.USER_SAXI_03 {false} \
    CONFIG.USER_SAXI_04 {false} \
    CONFIG.USER_SAXI_05 {true} \
    CONFIG.USER_SAXI_06 {false} \
    CONFIG.USER_SAXI_07 {false} \
    CONFIG.USER_SAXI_08 {false} \
    CONFIG.USER_SAXI_09 {false} \
    CONFIG.USER_SAXI_10 {true} \
    CONFIG.USER_SAXI_11 {false} \
    CONFIG.USER_SAXI_12 {false} \
    CONFIG.USER_SAXI_13 {true} \
    CONFIG.USER_SAXI_14 {false} \
    CONFIG.USER_SAXI_15 {false} \
    CONFIG.USER_SAXI_16 {true} \
    CONFIG.USER_SAXI_17 {false} \
    CONFIG.USER_SAXI_18 {false} \
    CONFIG.USER_SAXI_19 {false} \
    CONFIG.USER_SAXI_20 {false} \
    CONFIG.USER_SAXI_21 {false} \
    CONFIG.USER_SAXI_22 {false} \
    CONFIG.USER_SAXI_23 {false} \
    CONFIG.USER_SAXI_24 {false} \
    CONFIG.USER_SAXI_25 {false} \
    CONFIG.USER_SAXI_26 {false} \
    CONFIG.USER_SAXI_27 {false} \
    CONFIG.USER_SAXI_28 {false} \
    CONFIG.USER_SAXI_29 {false} \
    CONFIG.USER_SAXI_30 {false} \
    CONFIG.USER_SAXI_31 {false} \
    CONFIG.USER_SWITCH_ENABLE_00 {TRUE} \
    CONFIG.USER_SWITCH_ENABLE_01 {TRUE} \
  ] $hbm_0
  set dbg_core [expr {[info exists ::debug_core] && $::debug_core}]
  set_property CONFIG.USER_XSDB_INTF_EN [expr {$dbg_core ? "TRUE" : "FALSE"}] $hbm_0

  # 100 MHz HBM ref/APB clock and 450 MHz HBM AXI clock (same as hbm_interface)
  set clk_wiz_0 [create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0]
  set_property -dict [list \
    CONFIG.PRIM_SOURCE {No_buffer} CONFIG.PRIM_IN_FREQ {100.000} \
    CONFIG.CLKOUT2_USED {true} CONFIG.NUM_OUT_CLKS {2} \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ {100.000} CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {450.000} \
    CONFIG.CLK_OUT1_PORT {apb_clk} CONFIG.CLK_OUT2_PORT {axi_clk} \
    CONFIG.RESET_PORT {resetn} CONFIG.RESET_TYPE {ACTIVE_LOW} CONFIG.USE_LOCKED {true} \
    CONFIG.USE_RESET {true} CONFIG.FEEDBACK_SOURCE {FDBK_AUTO} CONFIG.PRIMITIVE {Auto} \
    CONFIG.AUTO_PRIMITIVE {PLL} CONFIG.OPTIMIZE_CLOCKING_STRUCTURE_EN {true} \
  ] $clk_wiz_0
  # Explicit PLL settings (same as hbm_interface): constr/au280 relies on clk_wiz_0/inst/plle4_adv_inst
  set_property -dict [list CONFIG.MMCM_DIVCLK_DIVIDE {1} CONFIG.MMCM_CLKFBOUT_MULT_F {9} \
    CONFIG.MMCM_CLKOUT0_DIVIDE_F {9} CONFIG.MMCM_CLKOUT1_DIVIDE {2}] $clk_wiz_0

  # proc_sys_reset_0: APB (100 MHz); _1: HBM AXI (450 MHz); _2: 250 MHz SmartConnects on the HBM side
  foreach r {proc_sys_reset_0 proc_sys_reset_1 proc_sys_reset_2} {
    create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 $r
  }

  # Key ports: SmartConnect 250 -> 450 MHz, RAMA, HBM port (stack 0, as on U55C)
  set key_hbm_port {02 05 10 13}
  foreach i {0 1 2 3} {
    set sc [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_key_$i]
    set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {2} \
      CONFIG.ADVANCED_PROPERTIES {   __view__ { clocking { SW0 { ASSOCIATED_CLK aclk1 } } }  }] $sc
    set rama [create_bd_cell -type ip -vlnv xilinx.com:ip:rama:1.1 rama_$i]
    set p [lindex $key_hbm_port $i]
    connect_bd_intf_net [get_bd_intf_ports S0${i}_AXI_0] [get_bd_intf_pins $sc/S00_AXI]
    connect_bd_intf_net [get_bd_intf_pins $sc/M00_AXI] [get_bd_intf_pins $rama/s_axi]
    connect_bd_intf_net [get_bd_intf_pins $rama/m_axi] [get_bd_intf_pins hbm_0/SAXI_${p}]
  }

  # ---------------------------------------------------------------- host path: 1:2 split
  set sc_qdma [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_qdma_split]
  set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {1}] $sc_qdma
  # M00 -> HBM: SmartConnect 250 -> 450 MHz into SAXI_16 (stack 1), as hbm_interface smartconnect_1
  set sc_qhbm [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_qdma_hbm]
  set_property -dict [list CONFIG.NUM_SI {1} CONFIG.NUM_MI {1} CONFIG.NUM_CLKS {2}] $sc_qhbm
  connect_bd_intf_net -intf_net QDMA_AXI_net [get_bd_intf_ports QDMA_AXI] [get_bd_intf_pins $sc_qdma/S00_AXI]
  connect_bd_intf_net [get_bd_intf_pins $sc_qdma/M00_AXI] [get_bd_intf_pins $sc_qhbm/S00_AXI]
  # Register slice (450 MHz) between the SmartConnect and SAXI_16: the first U280 implementation missed
  # timing by 4 ps on sc_qdma_hbm (AXI3 splitter, 5 LUT levels, 77% route) -> HBM port. All channels full
  # (CONFIG 1); costs one cycle per channel on host accesses only.
  set rs_qhbm [create_bd_cell -type ip -vlnv xilinx.com:ip:axi_register_slice:2.1 rs_qdma_hbm]
  set_property -dict [list CONFIG.REG_AW {1} CONFIG.REG_AR {1} CONFIG.REG_W {1} CONFIG.REG_R {1} CONFIG.REG_B {1}] $rs_qhbm
  connect_bd_intf_net [get_bd_intf_pins $sc_qhbm/M00_AXI] [get_bd_intf_pins $rs_qhbm/S_AXI]
  connect_bd_intf_net [get_bd_intf_pins $rs_qhbm/M_AXI] [get_bd_intf_pins hbm_0/SAXI_16]

  # ---------------------------------------------------------------- DDR4 (values + host)
  foreach c {0 1} {
    set mig [create_bd_cell -type ip -vlnv xilinx.com:ip:ddr4:2.2 ddr4_$c]
    # Board presets: DDR4-2400 RDIMM MTA18ASF2G72PZ-2G3, 72-bit ECC, 512-bit AXI, 100 MHz sysclk$c
    set_property -dict [list \
      CONFIG.C0_DDR4_BOARD_INTERFACE ddr4_sdram_c$c \
      CONFIG.C0_CLOCK_BOARD_INTERFACE sysclk$c \
    ] $mig
    set_property -dict [list \
      CONFIG.C0.DDR4_AxiSelection {true} \
      CONFIG.C0.DDR4_AxiDataWidth {512} \
      CONFIG.C0.DDR4_AxiArbitrationScheme {RD_PRI_REG} \
      CONFIG.ADDN_UI_CLKOUT1_FREQ_HZ {None} \
    ] $mig
    # DDR4 pins and the 100 MHz reference clock: board interface ports ddr4_sdram_c$c and sysclk$c
    # (the board flow constrains their pins)
    apply_board_connection -board_interface ddr4_sdram_c$c -ip_intf ddr4_$c/C0_DDR4 -diagram $design_name
    apply_board_connection -board_interface sysclk$c -ip_intf ddr4_$c/C0_SYS_CLK -diagram $design_name
    # ECC control/status registers (AXI-Lite, ui clock): required by validation with ECC on and not
    # removable. Brought out as ddr4_ctrl_c$c and tied off in kvs_subsystem_mt (unused).
    set ctrl [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 ddr4_ctrl_c$c]
    set_property -dict [list CONFIG.PROTOCOL {AXI4LITE} CONFIG.ADDR_WIDTH {32} CONFIG.DATA_WIDTH {32} \
      CONFIG.FREQ_HZ [get_property CONFIG.FREQ_HZ [get_bd_pins $mig/c0_ddr4_ui_clk]]] $ctrl
    connect_bd_intf_net $ctrl [get_bd_intf_pins $mig/C0_DDR4_S_AXI_CTRL]
    # ui clock (300 MHz) out: clock of ddr4_ctrl_c$c
    set uck [create_bd_port -dir O -type clk ddr4_ui_clk_c$c]
    set_property CONFIG.ASSOCIATED_BUSIF ddr4_ctrl_c$c $uck
    connect_bd_net [get_bd_pins $mig/c0_ddr4_ui_clk] $uck
    # AXI-side reset: from the MIG ui reset, released after calibration
    set r [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_ddr4_$c]
    connect_bd_net [get_bd_pins $mig/c0_ddr4_ui_clk]          [get_bd_pins $r/slowest_sync_clk]
    connect_bd_net [get_bd_pins $mig/c0_ddr4_ui_clk_sync_rst] [get_bd_pins $r/ext_reset_in]
    connect_bd_net [get_bd_pins $mig/c0_init_calib_complete]  [get_bd_pins $r/dcm_locked] \
                   [get_bd_ports ddr4_calib_complete_$c]
    connect_bd_net [get_bd_pins $r/peripheral_aresetn]        [get_bd_pins $mig/c0_ddr4_aresetn]
  }
  # MIG system reset (active high, asynchronous): the inverted PCIe-level reset
  _mi_logic ddr4_sys_rst_inv not
  connect_bd_net [get_bd_ports aresetn_0] [get_bd_pins ddr4_sys_rst_inv/Op1]
  connect_bd_net [get_bd_pins ddr4_sys_rst_inv/Res] [get_bd_pins ddr4_0/sys_rst] [get_bd_pins ddr4_1/sys_rst]

  # 5:2 SmartConnect: S00..S03 = DM_0..3, S04 = host branch; M00 = DDR4 c0, M01 = DDR4 c1
  # aclk = axi_clk (slave side), aclk1 = c0 ui_clk, aclk2 = c1 ui_clk
  set sc_ddr [create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 sc_ddr4]
  set_property -dict [list CONFIG.NUM_SI {5} CONFIG.NUM_MI {2} CONFIG.NUM_CLKS {3}] $sc_ddr
  foreach i {0 1 2 3} {
    connect_bd_intf_net [get_bd_intf_ports DM_${i}_AXI_0] [get_bd_intf_pins $sc_ddr/S0${i}_AXI]
  }
  connect_bd_intf_net [get_bd_intf_pins $sc_qdma/M01_AXI] [get_bd_intf_pins $sc_ddr/S04_AXI]
  connect_bd_intf_net [get_bd_intf_pins $sc_ddr/M00_AXI] [get_bd_intf_pins ddr4_0/C0_DDR4_S_AXI]
  connect_bd_intf_net [get_bd_intf_pins $sc_ddr/M01_AXI] [get_bd_intf_pins ddr4_1/C0_DDR4_S_AXI]
  # Interconnect reset (axi_clk): released once the PCIe reset is gone and both MIGs are calibrated.
  # The calibration AND (ui clock domains) goes to aux_reset_in, which proc_sys_reset synchronizes:
  # dcm_locked is sampled by a single unsynchronized flop (proc_sys_reset_v5_0 lpf_int), fine for a
  # PLL LOCKED but not for a signal from another clock domain. Both inputs only rise once after
  # reset and fall together on sys_rst, so the AND cannot glitch.
  set r [create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_ddr4_ic]
  set_property CONFIG.C_AUX_RESET_HIGH {0} $r
  _mi_logic ddr4_calib_and and
  connect_bd_net [get_bd_pins ddr4_0/c0_init_calib_complete] [get_bd_pins ddr4_calib_and/Op1]
  connect_bd_net [get_bd_pins ddr4_1/c0_init_calib_complete] [get_bd_pins ddr4_calib_and/Op2]
  connect_bd_net [get_bd_pins ddr4_calib_and/Res] [get_bd_pins $r/aux_reset_in]
  connect_bd_net [get_bd_ports aresetn_0] [get_bd_pins $r/ext_reset_in]
  connect_bd_net [get_bd_ports axi_clk] [get_bd_pins $r/slowest_sync_clk]
  connect_bd_net [get_bd_pins $r/interconnect_aresetn] [get_bd_pins $sc_ddr/aresetn]
  connect_bd_net [get_bd_ports axi_clk]               [get_bd_pins $sc_ddr/aclk]
  connect_bd_net [get_bd_pins ddr4_0/c0_ddr4_ui_clk]  [get_bd_pins $sc_ddr/aclk1]
  connect_bd_net [get_bd_pins ddr4_1/c0_ddr4_ui_clk]  [get_bd_pins $sc_ddr/aclk2]

  # ---------------------------------------------------------------- HBM clocks and resets
  connect_bd_net [get_bd_ports HBM_REF_CLK_0_0] [get_bd_pins clk_wiz_0/clk_in1]
  connect_bd_net [get_bd_ports aresetn_0] [get_bd_pins clk_wiz_0/resetn] \
    [get_bd_pins proc_sys_reset_0/ext_reset_in] [get_bd_pins proc_sys_reset_1/ext_reset_in] \
    [get_bd_pins proc_sys_reset_2/ext_reset_in]
  connect_bd_net [get_bd_pins clk_wiz_0/apb_clk] [get_bd_pins hbm_0/APB_0_PCLK] [get_bd_pins hbm_0/APB_1_PCLK] \
    [get_bd_pins hbm_0/HBM_REF_CLK_0] [get_bd_pins hbm_0/HBM_REF_CLK_1] [get_bd_pins proc_sys_reset_0/slowest_sync_clk]
  set hbm_axi_ports {02 05 10 13 16}
  set clk450 [list [get_bd_pins clk_wiz_0/axi_clk] [get_bd_pins proc_sys_reset_1/slowest_sync_clk] \
    [get_bd_pins sc_qdma_hbm/aclk1] [get_bd_pins rs_qdma_hbm/aclk]]
  set rst450 [list [get_bd_pins proc_sys_reset_1/peripheral_aresetn] [get_bd_pins rs_qdma_hbm/aresetn]]
  foreach p $hbm_axi_ports {
    lappend clk450 [get_bd_pins hbm_0/AXI_${p}_ACLK]
    lappend rst450 [get_bd_pins hbm_0/AXI_${p}_ARESET_N]
  }
  foreach i {0 1 2 3} {
    lappend clk450 [get_bd_pins sc_key_$i/aclk1] [get_bd_pins rama_$i/axi_aclk]
    lappend rst450 [get_bd_pins rama_$i/axi_aresetn]
  }
  connect_bd_net {*}$clk450
  connect_bd_net {*}$rst450
  # 250 MHz side of the HBM-path SmartConnects and the 1:2 split; their reset waits for the 450 MHz lock
  set clk250 [list [get_bd_ports axi_clk] [get_bd_pins proc_sys_reset_2/slowest_sync_clk] \
    [get_bd_pins sc_qdma_split/aclk] [get_bd_pins sc_qdma_hbm/aclk]]
  set rst250 [list [get_bd_pins proc_sys_reset_2/interconnect_aresetn] \
    [get_bd_pins sc_qdma_split/aresetn] [get_bd_pins sc_qdma_hbm/aresetn]]
  foreach i {0 1 2 3} {
    lappend clk250 [get_bd_pins sc_key_$i/aclk]
    lappend rst250 [get_bd_pins sc_key_$i/aresetn]
  }
  connect_bd_net {*}$clk250
  connect_bd_net {*}$rst250
  connect_bd_net [get_bd_pins clk_wiz_0/locked] [get_bd_pins proc_sys_reset_0/dcm_locked] \
    [get_bd_pins proc_sys_reset_1/dcm_locked] [get_bd_pins proc_sys_reset_2/dcm_locked] [get_bd_ports hbm_clk_locked]
  connect_bd_net [get_bd_pins proc_sys_reset_0/peripheral_aresetn] \
    [get_bd_pins hbm_0/APB_0_PRESET_N] [get_bd_pins hbm_0/APB_1_PRESET_N]
  connect_bd_net [get_bd_pins hbm_0/apb_complete_0] [get_bd_ports apb_complete_0_0]
  connect_bd_net [get_bd_pins hbm_0/apb_complete_1] [get_bd_ports apb_complete_1_0]
  connect_bd_net [get_bd_pins hbm_0/DRAM_0_STAT_CATTRIP] [get_bd_ports hbm_cattrip_0]
  connect_bd_net [get_bd_pins hbm_0/DRAM_1_STAT_CATTRIP] [get_bd_ports hbm_cattrip_1]
  connect_bd_net [get_bd_pins hbm_0/DRAM_0_STAT_TEMP]    [get_bd_ports hbm_temp_0]
  connect_bd_net [get_bd_pins hbm_0/DRAM_1_STAT_TEMP]    [get_bd_ports hbm_temp_1]

  # ---------------------------------------------------------------- address map
  # HBM: pseudo channel n at n x its range (256 MB on the 8 GB device), seen by key ports and the host
  set hbm_masters [list S00_AXI_0 S01_AXI_0 S02_AXI_0 S03_AXI_0 QDMA_AXI]
  set hbm_ports   [list 02 05 10 13 16]
  foreach m $hbm_masters p $hbm_ports {
    foreach seg [get_bd_addr_segs hbm_0/SAXI_${p}/HBM_MEM*] {
      regexp {HBM_MEM(\d+)$} $seg -> n
      set range [get_property RANGE $seg]
      assign_bd_address -target_address_space [get_bd_addr_spaces $m] \
        -offset [format 0x%09X [expr {[scan $n %d] * $range}]] -range $range $seg -force
    }
  }
  # DDR4: c0 at 0x8_0000_0000, c1 at 0xC_0000_0000 (16 GB each), seen by the DM ports and the host
  foreach m {DM_0_AXI_0 DM_1_AXI_0 DM_2_AXI_0 DM_3_AXI_0 QDMA_AXI} {
    assign_bd_address -target_address_space [get_bd_addr_spaces $m] -offset 0x800000000 -range 16G \
      [get_bd_addr_segs ddr4_0/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -force
    assign_bd_address -target_address_space [get_bd_addr_spaces $m] -offset 0xC00000000 -range 16G \
      [get_bd_addr_segs ddr4_1/C0_DDR4_MEMORY_MAP/C0_DDR4_ADDRESS_BLOCK] -force
  }

  # ECC control registers (tied off outside)
  foreach c {0 1} {
    assign_bd_address -target_address_space [get_bd_addr_spaces ddr4_ctrl_c$c] -offset 0x00000000 \
      [get_bd_addr_segs ddr4_$c/C0_DDR4_MEMORY_MAP_CTRL/C0_REG] -force
  }

  # ---------------------------------------------------------------- host path debug (-debug_qdma 1)
  if {[info exists ::debug_qdma] && $::debug_qdma} {
    set ila [create_bd_cell -type ip -vlnv xilinx.com:ip:system_ila:1.1 system_ila_qdma]
    set_property -dict [list CONFIG.C_MON_TYPE {INTERFACE} CONFIG.C_NUM_MONITOR_SLOTS {1} \
      CONFIG.C_SLOT_0_INTF_TYPE {xilinx.com:interface:aximm_rtl:1.0} CONFIG.C_DATA_DEPTH {2048} \
      CONFIG.C_INPUT_PIPE_STAGES {2} CONFIG.C_SLOT_0_AXI_W_SEL_DATA {0}] $ila
    connect_bd_intf_net -intf_net [get_bd_intf_nets QDMA_AXI_net] [get_bd_intf_ports QDMA_AXI] \
      [get_bd_intf_pins $ila/SLOT_0_AXI]
    connect_bd_net [get_bd_ports axi_clk] [get_bd_pins $ila/clk]
    connect_bd_net [get_bd_pins proc_sys_reset_2/interconnect_aresetn] [get_bd_pins $ila/resetn]
    puts "INFO: \[mem_interface_u280\] -debug_qdma: System ILA on the QDMA_AXI path"
  }

  validate_bd_design
  save_bd_design
}

create_mem_interface_u280


################################################################
# This is a generated script based on design: hbm_interface
#
# Though there are limitations about the generated script,
# the main purpose of this utility is to make learning
# IP Integrator Tcl commands easier.
################################################################

namespace eval _tcl {
proc get_script_folder {} {
   set script_path [file normalize [info script]]
   set script_folder [file dirname $script_path]
   return $script_folder
}
}
variable script_folder
set script_folder [_tcl::get_script_folder]

################################################################
# Check if script is running in correct Vivado version.
################################################################
set scripts_vivado_version 2024.2
set current_vivado_version [version -short]

if { [string first $scripts_vivado_version $current_vivado_version] == -1 } {
   puts ""
   if { [string compare $scripts_vivado_version $current_vivado_version] > 0 } {
      catch {common::send_gid_msg -ssname BD::TCL -id 2042 -severity "ERROR" " This script was generated using Vivado <$scripts_vivado_version> and is being run in <$current_vivado_version> of Vivado. Sourcing the script failed since it was created with a future version of Vivado."}

   } else {
     catch {common::send_gid_msg -ssname BD::TCL -id 2041 -severity "ERROR" "This script was generated using Vivado <$scripts_vivado_version> and is being run in <$current_vivado_version> of Vivado. Please run the script in Vivado <$scripts_vivado_version> then open the design in Vivado <$current_vivado_version>. Upgrade the design by running \"Tools => Report => Report IP Status...\", then run write_bd_tcl to create an updated script."}

   }

   return 1
}

################################################################
# START
################################################################

# To test this script, run the following commands from Vivado Tcl console:
# source hbm_interface_script.tcl

# If there is no project opened, this script will create a
# project, but make sure you do not have an existing project
# <./myproj/project_1.xpr> in the current working folder.

set list_projs [get_projects -quiet]
if { $list_projs eq "" } {
   create_project project_1 myproj -part xcu55c-fsvh2892-2L-e
   set_property BOARD_PART xilinx.com:au55c:part0:1.0 [current_project]
}


# CHANGE DESIGN NAME HERE
variable design_name
set design_name hbm_interface

# If you do not already have an existing IP Integrator design open,
# you can create a design using the following command:
#    create_bd_design $design_name

# Creating design if needed
set errMsg ""
set nRet 0

set cur_design [current_bd_design -quiet]
set list_cells [get_bd_cells -quiet]

if { ${design_name} eq "" } {
   # USE CASES:
   #    1) Design_name not set

   set errMsg "Please set the variable <design_name> to a non-empty value."
   set nRet 1

} elseif { ${cur_design} ne "" && ${list_cells} eq "" } {
   # USE CASES:
   #    2): Current design opened AND is empty AND names same.
   #    3): Current design opened AND is empty AND names diff; design_name NOT in project.
   #    4): Current design opened AND is empty AND names diff; design_name exists in project.

   if { $cur_design ne $design_name } {
      common::send_gid_msg -ssname BD::TCL -id 2001 -severity "INFO" "Changing value of <design_name> from <$design_name> to <$cur_design> since current design is empty."
      set design_name [get_property NAME $cur_design]
   }
   common::send_gid_msg -ssname BD::TCL -id 2002 -severity "INFO" "Constructing design in IPI design <$cur_design>..."

} elseif { ${cur_design} ne "" && $list_cells ne "" && $cur_design eq $design_name } {
   # USE CASES:
   #    5) Current design opened AND has components AND same names.

   set errMsg "Design <$design_name> already exists in your project, please set the variable <design_name> to another value."
   set nRet 1
} elseif { [get_files -quiet ${design_name}.bd] ne "" } {
   # USE CASES: 
   #    6) Current opened design, has components, but diff names, design_name exists in project.
   #    7) No opened design, design_name exists in project.

   set errMsg "Design <$design_name> already exists in your project, please set the variable <design_name> to another value."
   set nRet 2

} else {
   # USE CASES:
   #    8) No opened design, design_name not in project.
   #    9) Current opened design, has components, but diff names, design_name not in project.

   common::send_gid_msg -ssname BD::TCL -id 2003 -severity "INFO" "Currently there is no design <$design_name> in project, so creating one..."

   create_bd_design $design_name

   common::send_gid_msg -ssname BD::TCL -id 2004 -severity "INFO" "Making design <$design_name> as current_bd_design."
   current_bd_design $design_name

}

common::send_gid_msg -ssname BD::TCL -id 2005 -severity "INFO" "Currently the variable <design_name> is equal to \"$design_name\"."

if { $nRet != 0 } {
   catch {common::send_gid_msg -ssname BD::TCL -id 2006 -severity "ERROR" $errMsg}
   return $nRet
}

set bCheckIPsPassed 1
##################################################################
# CHECK IPs
##################################################################
set bCheckIPs 1
if { $bCheckIPs == 1 } {
   set list_check_ips "\ 
xilinx.com:ip:hbm:1.0\
xilinx.com:ip:clk_wiz:6.0\
xilinx.com:ip:proc_sys_reset:5.0\
xilinx.com:ip:smartconnect:1.0\
xilinx.com:ip:rama:1.1\
"

   set list_ips_missing ""
   common::send_gid_msg -ssname BD::TCL -id 2011 -severity "INFO" "Checking if the following IPs exist in the project's IP catalog: $list_check_ips ."

   foreach ip_vlnv $list_check_ips {
      set ip_obj [get_ipdefs -all $ip_vlnv]
      if { $ip_obj eq "" } {
         lappend list_ips_missing $ip_vlnv
      }
   }

   if { $list_ips_missing ne "" } {
      catch {common::send_gid_msg -ssname BD::TCL -id 2012 -severity "ERROR" "The following IPs are not found in the IP Catalog:\n  $list_ips_missing\n\nResolution: Please add the repository containing the IP(s) to the project." }
      set bCheckIPsPassed 0
   }

}

if { $bCheckIPsPassed != 1 } {
  common::send_gid_msg -ssname BD::TCL -id 2023 -severity "WARNING" "Will not continue with creation of design due to the error(s) above."
  return 3
}

##################################################################
# DESIGN PROCs
##################################################################



# Procedure to create entire design; Provide argument to make
# procedure reusable. If parentCell is "", will use root.
proc create_root_design { parentCell } {

  variable script_folder
  variable design_name

  if { $parentCell eq "" } {
     set parentCell [get_bd_cells /]
  }

  # Get object for parentCell
  set parentObj [get_bd_cells $parentCell]
  if { $parentObj == "" } {
     catch {common::send_gid_msg -ssname BD::TCL -id 2090 -severity "ERROR" "Unable to find parent cell <$parentCell>!"}
     return
  }

  # Make sure parentObj is hier blk
  set parentType [get_property TYPE $parentObj]
  if { $parentType ne "hier" } {
     catch {common::send_gid_msg -ssname BD::TCL -id 2091 -severity "ERROR" "Parent <$parentObj> has TYPE = <$parentType>. Expected to be <hier>."}
     return
  }

  # Save current instance; Restore later
  set oldCurInst [current_bd_instance .]

  # Set parent object as current
  current_bd_instance $parentObj


  # -------------------------------------------------------------------------------------------
  # HBM channels: 6 AXI4 slave ports (512 bit, 250 MHz axi_clk), each one
  #   port -> SmartConnect (250 -> 450 MHz, 512 -> 256 bit) -> RAMA -> its own HBM SAXI
  # The HBM global addressing switch is on: every port reaches all 32 pseudo channels
  # (0x0_0000_0000 - 0x3_FFFF_FFFF, 16 GB). Each channel uses a different HBM mini-switch,
  # 3 per stack, so the channels do not share a switch.
  #   ch | port         | source                         | HBM SAXI
  #    0 | QDMA_AXI     | QDMA MM (host)                 | 00 (stack 0)
  #    1 | SYS2DEV_AXI  | system -> device (RDMA core)   | 16 (stack 1)
  #    2 | DPA_0_AXI    | DPA lane 0                     | 04 (stack 0)
  #    3 | DPA_1_AXI    | DPA lane 1                     | 20 (stack 1)
  #    4 | DPA_2_AXI    | DPA lane 2                     | 08 (stack 0)
  #    5 | DPA_3_AXI    | DPA lane 3                     | 24 (stack 1)
  # -------------------------------------------------------------------------------------------
  set hbm_channels {
    {QDMA_AXI    00}
    {SYS2DEV_AXI 16}
    {DPA_0_AXI   04}
    {DPA_1_AXI   20}
    {DPA_2_AXI   08}
    {DPA_3_AXI   24}
  }

  # Create interface ports
  foreach ch $hbm_channels {
    lassign $ch port saxi
    set intf [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 $port ]
    set_property -dict [ list \
     CONFIG.ADDR_WIDTH {34} \
     CONFIG.ARUSER_WIDTH {0} \
     CONFIG.AWUSER_WIDTH {0} \
     CONFIG.BUSER_WIDTH {0} \
     CONFIG.DATA_WIDTH {512} \
     CONFIG.FREQ_HZ {250000000} \
     CONFIG.HAS_BRESP {1} \
     CONFIG.HAS_BURST {1} \
     CONFIG.HAS_CACHE {1} \
     CONFIG.HAS_LOCK {1} \
     CONFIG.HAS_PROT {1} \
     CONFIG.HAS_QOS {1} \
     CONFIG.HAS_REGION {0} \
     CONFIG.HAS_RRESP {1} \
     CONFIG.HAS_WSTRB {1} \
     CONFIG.ID_WIDTH {5} \
     CONFIG.MAX_BURST_LENGTH {256} \
     CONFIG.NUM_READ_OUTSTANDING {32} \
     CONFIG.NUM_READ_THREADS {1} \
     CONFIG.NUM_WRITE_OUTSTANDING {32} \
     CONFIG.NUM_WRITE_THREADS {1} \
     CONFIG.PROTOCOL {AXI4} \
     CONFIG.READ_WRITE_MODE {READ_WRITE} \
     CONFIG.RUSER_BITS_PER_BYTE {0} \
     CONFIG.RUSER_WIDTH {0} \
     CONFIG.SUPPORTS_NARROW_BURST {1} \
     CONFIG.WUSER_BITS_PER_BYTE {0} \
     CONFIG.WUSER_WIDTH {0} \
     ] $intf
  }

  # Create ports
  set HBM_REF_CLK_0_0 [ create_bd_port -dir I -type clk -freq_hz 100000000 HBM_REF_CLK_0_0 ]
  set axi_clk [ create_bd_port -dir I -type clk -freq_hz 250000000 axi_clk ]
  set busifs {}
  foreach ch $hbm_channels { lappend busifs [lindex $ch 0] }
  set_property -dict [ list \
   CONFIG.ASSOCIATED_BUSIF [join $busifs ":"] \
   CONFIG.ASSOCIATED_RESET {aresetn_0} \
 ] $axi_clk
  set aresetn_0 [ create_bd_port -dir I -type rst aresetn_0 ]
  set apb_complete_0_0 [ create_bd_port -dir O apb_complete_0_0 ]
  set apb_complete_1_0 [ create_bd_port -dir O apb_complete_1_0 ]
  # HBM health for kvs_dbg_regs: per-stack catastrophic temperature trip and temperature (APB clock)
  # and the 450 MHz clock lock
  create_bd_port -dir O hbm_cattrip_0
  create_bd_port -dir O hbm_cattrip_1
  create_bd_port -dir O -from 6 -to 0 hbm_temp_0
  create_bd_port -dir O -from 6 -to 0 hbm_temp_1
  create_bd_port -dir O hbm_clk_locked

  # Create instance: hbm_0, and set properties
  set hbm_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:hbm:1.0 hbm_0 ]
  set_property -dict [list \
    CONFIG.USER_APB_EN {false} \
    CONFIG.USER_AXI_CLK_FREQ {250} \
    CONFIG.USER_AXI_INPUT_CLK_FREQ {250} \
    CONFIG.USER_AXI_INPUT_CLK_NS {4.000} \
    CONFIG.USER_AXI_INPUT_CLK_PS {4000} \
    CONFIG.USER_AXI_INPUT_CLK_XDC {4.000} \
    CONFIG.USER_CLK_SEL_LIST0 {AXI_00_ACLK} \
    CONFIG.USER_CLK_SEL_LIST1 {AXI_16_ACLK} \
    CONFIG.USER_HBM_CP_1 {6} \
    CONFIG.USER_HBM_DENSITY {16GB} \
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
    CONFIG.USER_SAXI_00 {true} \
    CONFIG.USER_SAXI_01 {false} \
    CONFIG.USER_SAXI_02 {false} \
    CONFIG.USER_SAXI_03 {false} \
    CONFIG.USER_SAXI_04 {true} \
    CONFIG.USER_SAXI_05 {false} \
    CONFIG.USER_SAXI_06 {false} \
    CONFIG.USER_SAXI_07 {false} \
    CONFIG.USER_SAXI_08 {true} \
    CONFIG.USER_SAXI_09 {false} \
    CONFIG.USER_SAXI_10 {false} \
    CONFIG.USER_SAXI_11 {false} \
    CONFIG.USER_SAXI_12 {false} \
    CONFIG.USER_SAXI_13 {false} \
    CONFIG.USER_SAXI_14 {false} \
    CONFIG.USER_SAXI_15 {false} \
    CONFIG.USER_SAXI_16 {true} \
    CONFIG.USER_SAXI_17 {false} \
    CONFIG.USER_SAXI_18 {false} \
    CONFIG.USER_SAXI_19 {false} \
    CONFIG.USER_SAXI_20 {true} \
    CONFIG.USER_SAXI_21 {false} \
    CONFIG.USER_SAXI_22 {false} \
    CONFIG.USER_SAXI_23 {false} \
    CONFIG.USER_SAXI_24 {true} \
    CONFIG.USER_SAXI_25 {false} \
    CONFIG.USER_SAXI_26 {false} \
    CONFIG.USER_SAXI_27 {false} \
    CONFIG.USER_SAXI_28 {false} \
    CONFIG.USER_SAXI_29 {false} \
    CONFIG.USER_SAXI_30 {false} \
    CONFIG.USER_SAXI_31 {false} \
    CONFIG.USER_SWITCH_ENABLE_00 {TRUE} \
    CONFIG.USER_SWITCH_ENABLE_01 {TRUE} \
     CONFIG.USER_XSDB_INTF_EN {TRUE} \
  ] $hbm_0

  # Create instance: clk_wiz_0, and set properties
  set clk_wiz_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wiz:6.0 clk_wiz_0 ]
  set_property -dict [list \
    CONFIG.AUTO_PRIMITIVE {PLL} \
    CONFIG.CLKIN1_JITTER_PS {100.0} \
    CONFIG.CLKOUT1_DRIVES {Buffer} \
    CONFIG.CLKOUT1_JITTER {137.681} \
    CONFIG.CLKOUT1_PHASE_ERROR {105.461} \
    CONFIG.CLKOUT2_DRIVES {Buffer} \
    CONFIG.CLKOUT2_JITTER {103.830} \
    CONFIG.CLKOUT2_PHASE_ERROR {105.461} \
    CONFIG.CLKOUT2_REQUESTED_OUT_FREQ {450.000} \
    CONFIG.CLKOUT2_USED {true} \
    CONFIG.CLKOUT3_DRIVES {Buffer} \
    CONFIG.CLKOUT4_DRIVES {Buffer} \
    CONFIG.CLKOUT5_DRIVES {Buffer} \
    CONFIG.CLKOUT6_DRIVES {Buffer} \
    CONFIG.CLKOUT7_DRIVES {Buffer} \
    CONFIG.CLK_IN1_BOARD_INTERFACE {Custom} \
    CONFIG.CLK_IN2_BOARD_INTERFACE {Custom} \
    CONFIG.CLK_OUT1_PORT {apb_clk} \
    CONFIG.CLK_OUT2_PORT {axi_clk} \
    CONFIG.FEEDBACK_SOURCE {FDBK_AUTO} \
    CONFIG.MMCM_BANDWIDTH {OPTIMIZED} \
    CONFIG.MMCM_CLKFBOUT_MULT_F {9} \
    CONFIG.MMCM_CLKIN1_PERIOD {10.000} \
    CONFIG.MMCM_CLKIN2_PERIOD {10.000} \
    CONFIG.MMCM_CLKOUT0_DIVIDE_F {9} \
    CONFIG.MMCM_CLKOUT1_DIVIDE {2} \
    CONFIG.MMCM_COMPENSATION {AUTO} \
    CONFIG.MMCM_DIVCLK_DIVIDE {1} \
    CONFIG.NUM_OUT_CLKS {2} \
    CONFIG.OPTIMIZE_CLOCKING_STRUCTURE_EN {true} \
    CONFIG.PRIMITIVE {Auto} \
    CONFIG.PRIM_SOURCE {No_buffer} \
    CONFIG.RESET_BOARD_INTERFACE {Custom} \
    CONFIG.RESET_PORT {resetn} \
    CONFIG.RESET_TYPE {ACTIVE_LOW} \
    CONFIG.SECONDARY_SOURCE {Single_ended_clock_capable_pin} \
    CONFIG.USE_LOCKED {true} \
    CONFIG.USE_PHASE_ALIGNMENT {false} \
    CONFIG.USE_RESET {true} \
    CONFIG.USE_SAFE_CLOCK_STARTUP {false} \
  ] $clk_wiz_0


  # Resets: 0 = APB (HBM controller), 1 = 450 MHz HBM AXI + RAMA, 2 = SmartConnects (axi_clk)
  set proc_sys_reset_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_0 ]
  set proc_sys_reset_1 [ create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_1 ]
  set proc_sys_reset_2 [ create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_2 ]

  # Per channel: SmartConnect (axi_clk -> 450 MHz) -> RAMA -> HBM SAXI
  set hbm_aclk_pins    {}
  set hbm_aresetn_pins {}
  set sc_aclk_pins     {}
  set sc_aclk1_pins    {}
  set sc_aresetn_pins  {}
  set rama_aclk_pins   {}
  set rama_aresetn_pins {}
  set n 0
  foreach ch $hbm_channels {
    lassign $ch port saxi
    set sc   [ create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 smartconnect_$n ]
    set_property -dict [list \
      CONFIG.ADVANCED_PROPERTIES {   __view__ { clocking { SW0 { ASSOCIATED_CLK aclk1 } } }  } \
      CONFIG.NUM_CLKS {2} \
      CONFIG.NUM_MI {1} \
      CONFIG.NUM_SI {1} \
    ] $sc
    set rama [ create_bd_cell -type ip -vlnv xilinx.com:ip:rama:1.1 rama_$n ]

    connect_bd_intf_net -intf_net ${port}_net [get_bd_intf_ports $port] [get_bd_intf_pins smartconnect_$n/S00_AXI]
    connect_bd_intf_net -intf_net smartconnect_${n}_M00_AXI [get_bd_intf_pins smartconnect_$n/M00_AXI] [get_bd_intf_pins rama_$n/s_axi]
    connect_bd_intf_net -intf_net rama_${n}_m_axi [get_bd_intf_pins rama_$n/m_axi] [get_bd_intf_pins hbm_0/SAXI_${saxi}_8HI]

    lappend sc_aclk_pins      [get_bd_pins smartconnect_$n/aclk]
    lappend sc_aclk1_pins     [get_bd_pins smartconnect_$n/aclk1]
    lappend sc_aresetn_pins   [get_bd_pins smartconnect_$n/aresetn]
    lappend rama_aclk_pins    [get_bd_pins rama_$n/axi_aclk]
    lappend rama_aresetn_pins [get_bd_pins rama_$n/axi_aresetn]
    lappend hbm_aclk_pins     [get_bd_pins hbm_0/AXI_${saxi}_ACLK]
    lappend hbm_aresetn_pins  [get_bd_pins hbm_0/AXI_${saxi}_ARESET_N]
    incr n
  }

  # Create port connections
  connect_bd_net -net HBM_REF_CLK_0_0_1  [get_bd_ports HBM_REF_CLK_0_0] \
  [get_bd_pins clk_wiz_0/clk_in1]
  connect_bd_net -net aresetn_0_1  [get_bd_ports aresetn_0] \
  [get_bd_pins proc_sys_reset_1/ext_reset_in] \
  [get_bd_pins proc_sys_reset_0/ext_reset_in] \
  [get_bd_pins clk_wiz_0/resetn] \
  [get_bd_pins proc_sys_reset_2/ext_reset_in]
  connect_bd_net -net axi_clk_1  [get_bd_ports axi_clk] \
  [get_bd_pins proc_sys_reset_2/slowest_sync_clk] \
  {*}$sc_aclk_pins
  connect_bd_net -net clk_wiz_0_apb_clk  [get_bd_pins clk_wiz_0/apb_clk] \
  [get_bd_pins hbm_0/APB_0_PCLK] \
  [get_bd_pins hbm_0/APB_1_PCLK] \
  [get_bd_pins proc_sys_reset_0/slowest_sync_clk] \
  [get_bd_pins hbm_0/HBM_REF_CLK_1] \
  [get_bd_pins hbm_0/HBM_REF_CLK_0]
  connect_bd_net -net clk_wiz_0_axi_450_clk  [get_bd_pins clk_wiz_0/axi_clk] \
  [get_bd_pins proc_sys_reset_1/slowest_sync_clk] \
  {*}$hbm_aclk_pins {*}$sc_aclk1_pins {*}$rama_aclk_pins
  # proc_sys_reset_2 too: the SmartConnects cross axi_clk <-> the 450 MHz clk_wiz output (aclk1),
  # their reset must not release before that clock is locked
  connect_bd_net -net clk_wiz_0_locked  [get_bd_pins clk_wiz_0/locked] \
  [get_bd_pins proc_sys_reset_1/dcm_locked] \
  [get_bd_pins proc_sys_reset_0/dcm_locked] \
  [get_bd_pins proc_sys_reset_2/dcm_locked] \
  [get_bd_ports hbm_clk_locked]
  connect_bd_net [get_bd_pins hbm_0/DRAM_0_STAT_CATTRIP] [get_bd_ports hbm_cattrip_0]
  connect_bd_net [get_bd_pins hbm_0/DRAM_1_STAT_CATTRIP] [get_bd_ports hbm_cattrip_1]
  connect_bd_net [get_bd_pins hbm_0/DRAM_0_STAT_TEMP]    [get_bd_ports hbm_temp_0]
  connect_bd_net [get_bd_pins hbm_0/DRAM_1_STAT_TEMP]    [get_bd_ports hbm_temp_1]
  connect_bd_net -net hbm_0_apb_complete_0  [get_bd_pins hbm_0/apb_complete_0] \
  [get_bd_ports apb_complete_0_0]
  connect_bd_net -net hbm_0_apb_complete_1  [get_bd_pins hbm_0/apb_complete_1] \
  [get_bd_ports apb_complete_1_0]
  connect_bd_net -net proc_sys_reset_0_peripheral_aresetn  [get_bd_pins proc_sys_reset_0/peripheral_aresetn] \
  [get_bd_pins hbm_0/APB_0_PRESET_N] \
  [get_bd_pins hbm_0/APB_1_PRESET_N]
  connect_bd_net -net proc_sys_reset_1_peripheral_aresetn  [get_bd_pins proc_sys_reset_1/peripheral_aresetn] \
  {*}$hbm_aresetn_pins {*}$rama_aresetn_pins
  connect_bd_net -net proc_sys_reset_2_interconnect_aresetn  [get_bd_pins proc_sys_reset_2/interconnect_aresetn] \
  {*}$sc_aresetn_pins

  # Create address segments: every channel sees the whole HBM (32 x 512 MB pseudo channels)
  foreach ch $hbm_channels {
    lassign $ch port saxi
    for {set pc 0} {$pc < 32} {incr pc} {
      assign_bd_address -offset [format 0x%09X [expr {$pc * 0x20000000}]] -range 0x20000000 \
        -target_address_space [get_bd_addr_spaces $port] \
        [get_bd_addr_segs [format hbm_0/SAXI_%s_8HI/HBM_MEM%02d $saxi $pc]] -force
    }
  }

  # Host (QDMA MM) path debug: only with -debug_qdma 1 (open-nic-shell build option).
  # One System ILA monitors QDMA_AXI -> smartconnect_0/S00_AXI (axi_clk port, 250 MHz).
  # One capture shows where a host read stops: no ARVALID (QDMA), ARVALID without ARREADY
  # (interconnect/HBM), AR accepted but no RVALID (HBM/CDC), RRESP != OKAY (address map).
  if {[info exists ::debug_qdma] && $::debug_qdma} {
    set ila system_ila_qdma
    set cell [ create_bd_cell -type ip -vlnv xilinx.com:ip:system_ila:1.1 $ila ]
    set_property -dict [list \
      CONFIG.C_MON_TYPE {INTERFACE} \
      CONFIG.C_NUM_MONITOR_SLOTS {1} \
      CONFIG.C_SLOT_0_INTF_TYPE {xilinx.com:interface:aximm_rtl:1.0} \
      CONFIG.C_DATA_DEPTH {2048} \
      CONFIG.C_INPUT_PIPE_STAGES {2} \
      CONFIG.C_SLOT_0_AXI_W_SEL_DATA {0} \
    ] $cell
    # W data not captured: host writes work, and the 512-bit W payload only adds load on the
    # monitored nets. AR/R/AW/B stay fully captured.
    connect_bd_intf_net -intf_net [get_bd_intf_nets QDMA_AXI_net] [get_bd_intf_ports QDMA_AXI] \
      [get_bd_intf_pins $ila/SLOT_0_AXI]
    connect_bd_net [get_bd_ports axi_clk] [get_bd_pins $ila/clk]
    connect_bd_net [get_bd_pins proc_sys_reset_2/interconnect_aresetn] [get_bd_pins $ila/resetn]
    puts "INFO: \[hbm_interface\] -debug_qdma: System ILA on the QDMA_AXI path"
  }

  # Restore current instance
  current_bd_instance $oldCurInst

  validate_bd_design
  save_bd_design
}
# End of create_root_design()


##################################################################
# MAIN FLOW
##################################################################

create_root_design ""



# ==============================================================================
#  Copyright (C) 2026, Politecnico di Milano. All rights reserved.
#  SPDX-License-Identifier: MIT
#
# ==============================================================================
#
# Makefile
# -- Build the open-nic-shell project (RecoNIC box_250mhz plugin included) and,
#    optionally, run synthesis / implementation to generate the bitstream.
#
#    Sources are used in place from hw/open-nic-shell/src: nothing is
#    copied. Vivado output goes to $(BUILD_DIR)/$(BOARD).
#
#    make build_nic                 # project + synthesis + implementation
#    make synth                     # project + synthesis only
#    make project                   # project only
#    make build_nic OVERWRITE=1     # also regenerate all IPs from scratch
#    make synth BOOTROM_DIR=../examples/systolic_mm/bootrom_u55
#                                   # use that directory's bootrom.sv
#    make build_nic CE_CORE=mini    # riscv-mini (or snitch) compute engine instead of VexRiscv
#    make build_nic CE_CORE=vex2    # VexiiRiscv (dual issue, hw/riscv-cores/hw/cores/vex2/DSE.md dat2_rb_la)
#    make build_nic CE_FREQ_CORE=200 CE_FREQ_CLUSTER=100
#                                   # compute engine clocks in MHz (default 250 / 250);
#                                   # different values need CE_CLK_DOM_MODE = ASYNC_CDC
#                                   # in compute_engine_<core>.sv (checked by check_ce_clocks)
#    make mcs                       # convert $(BUILD_DIR)/$(BOARD)/bitstream/
#                                   # open_nic_shell.bit to .mcs (same dir)
#    make mcs BITSTREAM=foo.bit     # convert another bitstream
#    make program_fpga_bit TARGET_ID=<id>  # program the FPGA with the .bit
#                                          # (lost on cold reboot)
#    make program_fpga_mcs TARGET_ID=<id>  # write the .mcs to the flash
#                                          # (REMOTE_HOST=<host> for a remote hw_server)
#    make clean                     # delete $(BUILD_DIR)/$(BOARD)
#
# ==============================================================================

ROOT_DIR            := $(abspath ..)
BUILD_DIR           := $(ROOT_DIR)/build
SMARTNIC_SCRIPT_DIR := $(ROOT_DIR)/hw/open-nic-shell/script

BOARD       ?= au55c
JOBS        ?= 8
MAX_PKT_LEN ?= 9600
# 1: regenerate every IP; 0: reuse IPs already built in $(BUILD_DIR)/$(BOARD)
OVERWRITE   ?= 0
IMPL        ?= 1
SYNTH       ?= 1
# RISC-V compute engine, cores from the riscv-cores submodule:
# vex (compute_engine_vex), vex2 (compute_engine_vex2), mini (compute_engine_mini) or snitch (compute_engine_snitch)
CE_CORE     ?= vex
# compute engine clocks in MHz (cores, cluster crossbar), generated from the 250 MHz axis_aclk
CE_FREQ_CORE    ?= 250
CE_FREQ_CLUSTER ?= 250
# core <-> cluster clock-domain mode, read from `localparam cd_mode CE_CLK_DOM_MODE` of the selected
# compute engine. SAME_CLOCK runs the cores on the cluster clock (no CDC): CE_FREQ_CORE is then not
# used and must equal CE_FREQ_CLUSTER, checked by check_ce_clocks. Other frequencies need ASYNC_CDC.
CE_RTL          = $(ROOT_DIR)/hw/reconic/compute/dpa/compute_engine_$(CE_CORE).sv
CE_CLK_DOM_MODE = $(shell sed -n 's/^ *localparam *cd_mode *CE_CLK_DOM_MODE *= *\([A-Z_]*\) *;.*/\1/p' $(CE_RTL) 2>/dev/null)
# cluster clock-domain mode (`localparam cd_mode CLUSTER_CLK_DOM_MODE`): SAME_CLOCK runs the cluster and the cores on the CE reference
# clock (axis_aclk, CE_REF_FREQ MHz) without the cluster MMCM, so CE_FREQ_CORE and CE_FREQ_CLUSTER must both equal CE_REF_FREQ.
CLUSTER_CLK_DOM_MODE = $(shell sed -n 's/^ *localparam *cd_mode *CLUSTER_CLK_DOM_MODE *= *\([A-Z_]*\) *;.*/\1/p' $(CE_RTL) 2>/dev/null)
CE_REF_FREQ     = 250
RISCV_CORES := $(ROOT_DIR)/hw/riscv-cores
CE_BUILD_DIR = $(BUILD_DIR)/$(BOARD)/compute_engine
# Directory of the bootrom.sv (module bootrom) compiled into the compute engine.
# Empty: built from $(RISCV_CORES)/bootrom_u55 for CE_CORE in $(CE_BUILD_DIR)
BOOTROM_DIR ?=
# VexiiRiscv (vex2) runs the VexRiscv rv32im bootrom (sw/dpa/bootrom/vex)
CE_BOOTROM_CORE = $(if $(filter vex2,$(CE_CORE)),vex,$(CE_CORE))
BOOTROM      = $(if $(BOOTROM_DIR),$(abspath $(BOOTROM_DIR))/bootrom.sv,$(CE_BUILD_DIR)/bootrom_$(CE_BOOTROM_CORE)/bootrom.sv)
# riscv-mini Tile, generated from chisel (sbt) by the riscv-cores Makefile
CE_MINI_RTL  = $(CE_BUILD_DIR)/riscv_mini/Tile.sv
# VexRiscvU55, generated from SpinalHDL (sbt) by the riscv-cores Makefile
CE_VEX_RTL   = $(CE_BUILD_DIR)/vexriscv/VexRiscvU55.v
# VexiiRiscvU55, generated from SpinalHDL (sbt) by the riscv-cores Makefile (its default VEX2_ARGS: dat2_rb_la)
CE_VEX2_RTL  = $(CE_BUILD_DIR)/vexiiriscv/VexiiRiscvU55.v
CE_DEPS      = $(BOOTROM) $(if $(filter mini,$(CE_CORE)),$(CE_MINI_RTL)) \
               $(if $(filter vex,$(CE_CORE)),$(CE_VEX_RTL)) $(if $(filter vex2,$(CE_CORE)),$(CE_VEX2_RTL))

VIVADO      ?= vivado
PYTHON      ?= python3

IMPL_DIR      = $(BUILD_DIR)/$(BOARD)/open_nic_shell/open_nic_shell.runs/impl_1
BITSTREAM_DIR = $(BUILD_DIR)/$(BOARD)/bitstream
# Bitstream converted by `make mcs` and the resulting MCS file
BITSTREAM   ?= $(BITSTREAM_DIR)/open_nic_shell.bit
MCS_FILE    ?= $(BITSTREAM:.bit=.mcs)
# Debug probes file loaded when programming the FPGA
LTX_FILE    ?= $(BITSTREAM:.bit=.ltx)
# Hardware target name ID (Vivado Hardware Manager -> Open New Target), e.g. TARGET_ID=21770297400LA
TARGET_ID   ?=
# Optional remote hw_server hostname or IP
REMOTE_HOST ?=

PROGRAM_ARGS = -config_file $(LTX_FILE) -target_id $(TARGET_ID) \
               $(if $(REMOTE_HOST),-remote_host $(REMOTE_HOST))

# -rebuild 1: recreate the top-level project without the interactive prompt
# build.tcl shows when $(BUILD_DIR)/$(BOARD) already exists
VIVADO_ARGS = -board $(BOARD) -max_pkt_len $(MAX_PKT_LEN) -jobs $(JOBS) \
              -overwrite $(OVERWRITE) -rebuild 1 -synth $(SYNTH) -impl $(IMPL) \
              -bootrom $(BOOTROM) -ce_core $(CE_CORE) \
              -ce_core_freq_mhz $(CE_FREQ_CORE) -ce_cluster_freq_mhz $(CE_FREQ_CLUSTER) \
              $(if $(filter mini,$(CE_CORE)),-ce_mini_rtl $(CE_MINI_RTL)) \
              $(if $(filter vex,$(CE_CORE)),-ce_vex_rtl $(CE_VEX_RTL)) \
              $(if $(filter vex2,$(CE_CORE)),-ce_vex2_rtl $(CE_VEX2_RTL))

.PHONY: build_nic mcs program_fpga_bit program_fpga_mcs check_target_id check_ce_clocks synth project clean FORCE

build_nic: check_ce_clocks $(CE_DEPS)
	cd $(SMARTNIC_SCRIPT_DIR); $(VIVADO) -mode batch -source build.tcl -tclargs $(VIVADO_ARGS) < /dev/null
ifeq ($(IMPL),1)
	mkdir -p $(BITSTREAM_DIR)
	cp $(IMPL_DIR)/open_nic_shell.ltx $(IMPL_DIR)/open_nic_shell.bit $(BITSTREAM_DIR)
endif

mcs:
	$(VIVADO) -mode batch -source generate_mcs.tcl -nojournal -nolog \
	  -tclargs -bitstream $(BITSTREAM) -mcs_file $(MCS_FILE) < /dev/null

program_fpga_bit: check_target_id
	$(VIVADO) -mode batch -source program_hw.tcl -nojournal -nolog \
	  -tclargs -prog_file $(BITSTREAM) $(PROGRAM_ARGS) < /dev/null

program_fpga_mcs: check_target_id
	$(VIVADO) -mode batch -source program_hw.tcl -nojournal -nolog \
	  -tclargs -prog_file $(MCS_FILE) $(PROGRAM_ARGS) < /dev/null

check_target_id:
	@test -n "$(TARGET_ID)" || { echo "Error: set TARGET_ID=<hw target name ID>"; exit 1; }

# SAME_CLOCK (no core <-> cluster CDC) is only correct when both clocks have the same frequency
check_ce_clocks:
	@test -n "$(CE_CLK_DOM_MODE)" || { echo "Error: CE_CLK_DOM_MODE not found in $(CE_RTL)"; exit 1; }
	@if [ "$(CE_CLK_DOM_MODE)" = SAME_CLOCK ] && [ "$(CE_FREQ_CORE)" != "$(CE_FREQ_CLUSTER)" ]; then \
	  echo "Error: $(notdir $(CE_RTL)) has CE_CLK_DOM_MODE = SAME_CLOCK (cores on the cluster clock), but"; \
	  echo "       CE_FREQ_CORE=$(CE_FREQ_CORE) != CE_FREQ_CLUSTER=$(CE_FREQ_CLUSTER). Use equal frequencies or set ASYNC_CDC."; \
	  exit 1; fi
	@test -n "$(CLUSTER_CLK_DOM_MODE)" || { echo "Error: CLUSTER_CLK_DOM_MODE not found in $(CE_RTL)"; exit 1; }
	@if [ "$(CLUSTER_CLK_DOM_MODE)" = SAME_CLOCK ] && { [ "$(CE_FREQ_CORE)" != "$(CE_REF_FREQ)" ] || [ "$(CE_FREQ_CLUSTER)" != "$(CE_REF_FREQ)" ]; }; then \
	  echo "Error: $(notdir $(CE_RTL)) has CLUSTER_CLK_DOM_MODE = SAME_CLOCK (cluster and cores on the $(CE_REF_FREQ) MHz reference clock, no MMCM),"; \
	  echo "       but CE_FREQ_CORE=$(CE_FREQ_CORE) / CE_FREQ_CLUSTER=$(CE_FREQ_CLUSTER). Use $(CE_REF_FREQ) or set ASYNC_CDC."; \
	  exit 1; fi
	@echo "CE clocks: cluster on ref_clk: $(CLUSTER_CLK_DOM_MODE), core on cluster clock: $(CE_CLK_DOM_MODE), core $(CE_FREQ_CORE) MHz, cluster $(CE_FREQ_CLUSTER) MHz"

synth:
	$(MAKE) build_nic SYNTH=1 IMPL=0

project:
	$(MAKE) build_nic SYNTH=0 IMPL=0

# Default compute engine bootrom: sw/dpa/bootrom/<core> (ReCoNIC mailbox bootrom, not the
# riscv-cores bootrom_u55) built for CE_CORE; produces bootrom_<core>.{elf,bin,img,dump} and
# bootrom.sv (module bootrom). gen_rom.py is taken from the riscv-cores submodule.
# FORCE: the bootrom Makefile decides what to rebuild
$(CE_BUILD_DIR)/bootrom_%/bootrom.sv: FORCE
	$(MAKE) -C $(ROOT_DIR)/sw/dpa/bootrom/$* BUILD_DIR=$(@D) RISCV_CORES=$(RISCV_CORES)

# riscv-mini Tile (riscv-cores Makefile rule $(BUILD_DIR)/<run>/riscv_mini/Tile.sv)
$(CE_MINI_RTL):
	@test -f $(RISCV_CORES)/hw/cores/riscv-mini/Makefile || \
	  { echo "Error: no riscv-mini sources, run: git submodule update --init --recursive hw/riscv-cores"; exit 1; }
	$(MAKE) -C $(RISCV_CORES) BUILD_DIR=$(BUILD_DIR)/$(BOARD) $@

# VexRiscvU55 (riscv-cores Makefile rule $(BUILD_DIR)/<run>/vexriscv/VexRiscvU55.v)
$(CE_VEX_RTL):
	@test -f $(RISCV_CORES)/hw/cores/vex/VexRiscv/build.sbt || \
	  { echo "Error: no VexRiscv sources, run: git submodule update --init --recursive hw/riscv-cores"; exit 1; }
	$(MAKE) -C $(RISCV_CORES) BUILD_DIR=$(BUILD_DIR)/$(BOARD) $@

# VexiiRiscvU55 (riscv-cores Makefile rule $(BUILD_DIR)/<run>/vexiiriscv/VexiiRiscvU55.v; needs the VexiiRiscv
# submodules: git submodule update --init ext/SpinalHDL ext/rvls in hw/riscv-cores/hw/cores/vex2/VexiiRiscv)
$(CE_VEX2_RTL):
	@test -f $(RISCV_CORES)/hw/cores/vex2/VexiiRiscv/build.sbt || \
	  { echo "Error: no VexiiRiscv sources, run: git submodule update --init --recursive hw/riscv-cores"; exit 1; }
	$(MAKE) -C $(RISCV_CORES) BUILD_DIR=$(BUILD_DIR)/$(BOARD) $@

clean:
	rm -rf $(BUILD_DIR)/$(BOARD)

# ReCoNIC DPA bootrom, core mini. Legacy fixed jump, no mailbox (write-back D$ without uncached path).
# make [BUILD_DIR=<dir>] [RISCV_CORES=<riscv-cores checkout>] -> <dir>/bootrom.sv
CORE    = mini
CFLAGS  = -Os -ggdb -march=rv32i_zicsr -mabi=ilp32 -Wall -DMINI
LDSCRIPT = linker_mini.lds
LDLIBS  = -lgcc  # rv32i: libgcc for mul/div
include ../common.mk

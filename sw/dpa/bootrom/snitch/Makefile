# ReCoNIC DPA bootrom, core snitch. Mailbox boot (spec C5/F12).
# make [BUILD_DIR=<dir>] [RISCV_CORES=<riscv-cores checkout>] -> <dir>/bootrom.sv
CORE    = snitch
CFLAGS  = -Os -ggdb -march=rv32g -mabi=ilp32d -Wall
LDSCRIPT = linker.lds

include ../common.mk

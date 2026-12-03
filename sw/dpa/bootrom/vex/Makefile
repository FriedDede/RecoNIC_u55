# ReCoNIC DPA bootrom, core vex. Mailbox boot (spec C5/F12).
# make [BUILD_DIR=<dir>] [RISCV_CORES=<riscv-cores checkout>] -> <dir>/bootrom.sv
CORE    = vex
CFLAGS  = -Os -ggdb -march=rv32im_zicsr -mabi=ilp32 -Wall -DVEX
LDSCRIPT = linker.lds
# VexRiscv: rv32im, no fpu, no atomics, no compressed
include ../common.mk

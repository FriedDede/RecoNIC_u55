CROSSCOMPILE ?= riscv64-unknown-elf-
CC 			= ${CROSSCOMPILE}gcc
PYTHON		=python3

# compute engine core the bootrom runs on (same flags as hw/riscv-cores/bootrom_u55):
#   vex (default, VexRiscv: rv32im, no fpu, no atomics, no compressed) or snitch (rv32g)
CORE ?= vex

ifeq ($(CORE),vex)
 CFLAGS	 = -Os -ggdb -march=rv32im_zicsr -mabi=ilp32 -Wall -ffreestanding -fno-builtin -DVEX
else ifeq ($(CORE),snitch)
 CFLAGS	 = -Os -ggdb -march=rv32g -mabi=ilp32d -Wall -ffreestanding -fno-builtin
else
 $(error unknown CORE=$(CORE), expected vex or snitch)
endif

CCASFLAGS 	= -mcmodel=medany -mexplicit-relocs
LDFLAGS 	= -nostdlib -nostartfiles

INCLUDES 	= -I./ -I./src -I../

# no UART: its address (0x14000000) now decodes to the descriptor memory
SRCS_C 		= src/main.c
SRCS_ASM 	= startup.S
OBJS_C 		= $(SRCS_C:.c=.o)
OBJS_S 		= $(SRCS_ASM:.S=.o)

MAIN 		= bootrom.elf
MAIN_BIN 	= $(MAIN:.elf=.bin)
MAIN_IMG 	= $(MAIN:.elf=.img)
MAIN_SV 	= $(MAIN:.elf=.sv)

# bootrom compiled into the compute engine: pass this directory to the hardware build,
#   make -C scripts build_nic BOOTROM_DIR=../examples/systolic_mm/bootrom_u55
# or copy bootrom.sv somewhere else with make install HW_BOOTROM_DIR=<dir>
HW_BOOTROM_DIR ?=

.PHONY: all clean install

$(MAIN): $(OBJS_C) $(OBJS_S) linker.lds ../ctl_cmd.h
	$(CC) $(CFLAGS) $(LDFLAGS) $(INCLUDES) -Tlinker.lds $(OBJS_S) $(OBJS_C) -o $(MAIN)
	@echo "LD    >= $(MAIN)"

%.img: %.bin
	dd if=$< of=$@ bs=128

%.bin: %.elf
	$(CROSSCOMPILE)objcopy -O binary $< $@

%.o: %.c ../ctl_cmd.h
	@$(CC) $(CFLAGS) $(INCLUDES) -c $<  -o $@
	@echo "CC    <= $<"

%.o: %.S
	@$(CC) $(CFLAGS) $(CCASFLAGS) $(INCLUDES) -c $<  -o $@
	@echo "CC    <= $<"

%.sv: %.img
	$(PYTHON) ./gen_rom.py $<
	@echo "PYTHON >= $(MAIN_SV)"

clean:
	$(RM) $(OBJS_C) $(OBJS_S) $(MAIN) $(MAIN_BIN) $(MAIN_IMG) $(MAIN_SV) *.dtb

all: $(MAIN) $(MAIN_BIN) $(MAIN_IMG) $(MAIN_SV)
	@echo "zero stage bootloader has been compiled!"
	$(CROSSCOMPILE)objdump -d bootrom.elf > dump.txt

# copy the generated ROM into the hardware sources (rebuild the bitstream after)
install: all
	@test -n "$(HW_BOOTROM_DIR)" || { echo "set HW_BOOTROM_DIR=<dir>, or build with BOOTROM_DIR=$(CURDIR)"; exit 1; }
	cp $(MAIN_SV) $(HW_BOOTROM_DIR)/$(MAIN_SV)
	@echo "installed $(MAIN_SV) -> $(HW_BOOTROM_DIR)"

# DO NOT DELETE THIS LINE -- make depend needs it

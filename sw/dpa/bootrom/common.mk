# Common rules of the ReCoNIC DPA bootroms (sw/dpa/bootrom/<core>/Makefile includes this).
# The per-core Makefile sets CORE, CFLAGS, LDSCRIPT and optionally LDLIBS.
# Output: $(BUILD_DIR)/bootrom_<core>.{elf,bin,img,dump} and $(BUILD_DIR)/bootrom.sv (module bootrom).
# gen_rom.py is used as a tool from the riscv-cores submodule (not modified).
CROSSCOMPILE ?= riscv64-unknown-elf-
CC        = $(CROSSCOMPILE)gcc
PYTHON   ?= python3
RISCV_CORES ?= $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/../../../hw/riscv-cores)
GEN_ROM   = $(RISCV_CORES)/bootrom_u55/gen_rom.py
BUILD_DIR ?= $(abspath ./build)

CCASFLAGS = -mcmodel=medany -mexplicit-relocs
LDFLAGS   = -nostdlib -nostartfiles
INCLUDES  = -I./ -I../../platform

OBJ_DIR   = $(BUILD_DIR)/obj_$(CORE)
OBJS      = $(OBJ_DIR)/startup.o $(OBJ_DIR)/main.o
MAIN      = $(BUILD_DIR)/bootrom_$(CORE).elf

.PHONY: all clean
.SECONDARY: $(MAIN:.elf=.bin) $(MAIN:.elf=.img)

all: $(BUILD_DIR)/bootrom.sv $(MAIN:.elf=.dump)
	@echo "zero stage bootloader has been compiled: $(BUILD_DIR)/bootrom.sv"

$(MAIN): $(OBJS) $(LDSCRIPT)
	$(CC) $(CFLAGS) $(LDFLAGS) $(INCLUDES) -T$(LDSCRIPT) $(OBJ_DIR)/startup.o $(OBJ_DIR)/main.o $(LDLIBS) -o $@

%.img: %.bin
	dd if=$< of=$@ bs=128

%.bin: %.elf
	$(CROSSCOMPILE)objcopy -O binary $< $@

%.dump: %.elf
	$(CROSSCOMPILE)objdump -d $< > $@

$(OBJ_DIR)/main.o: main.c ../../platform/platform.h ../../platform/dpa_desc_map.h
	@mkdir -p $(OBJ_DIR)
	$(CC) $(CFLAGS) $(INCLUDES) -c $< -o $@

$(OBJ_DIR)/startup.o: startup.S ../../platform/smp.h
	@mkdir -p $(OBJ_DIR)
	$(CC) $(CFLAGS) $(CCASFLAGS) $(INCLUDES) -c $< -o $@

# gen_rom.py names the module after the file: feed it bootrom.img (module bootrom)
$(BUILD_DIR)/bootrom.sv: $(MAIN:.elf=.img) $(GEN_ROM)
	@test -f $(GEN_ROM) || { echo "Error: $(GEN_ROM) missing, run: git submodule update --init --recursive hw/riscv-cores"; exit 1; }
	cp $< $(BUILD_DIR)/bootrom.img
	cd $(BUILD_DIR) && $(PYTHON) $(GEN_ROM) $(BUILD_DIR)/bootrom.img > /dev/null

clean:
	$(RM) -r $(OBJ_DIR) $(BUILD_DIR)/bootrom_$(CORE).* $(BUILD_DIR)/bootrom.img $(BUILD_DIR)/bootrom.sv

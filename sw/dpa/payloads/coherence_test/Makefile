# DPA coherence payload for the compute engine (vex flags as bootrom_u55).
CROSSCOMPILE ?= riscv64-unknown-elf-
CC       = $(CROSSCOMPILE)gcc
OBJCOPY  = $(CROSSCOMPILE)objcopy
PYTHON  ?= python3
BUILD_DIR ?= build

# vex: rv32im, no fpu. For snitch pass CORE_FLAGS="-march=rv32g -mabi=ilp32d"
CORE_FLAGS ?= -march=rv32im_zicsr -mabi=ilp32
# CE core: vex (VexRiscv) or vex2 (VexiiRiscv: -DCE_VEX2, write-back D$ maintained with Zicbom, ../../platform/dpa_dcache.h)
CORE ?= vex
CORE_DEFS = $(if $(filter vex2,$(CORE)),-DCE_VEX2)
CACHE_L ?= 64      # lane cache line size (RTL CACHE_BLOCK_SIZE): the index hash of the conflict reads depends on it
CACHE_WAYS ?= 4    # lane cache associativity (RTL cache_ss_pkg::CACHE_WAYS): geometry of the conflict reads
CACHE_SIZE_LOG2 ?= 16   # log2(RTL cache_ss_pkg::CACHE_SIZE): the frame size of the conflict reads
CACHE_HASH ?= 1    # lane cache index hash (RTL cache_ss_pkg::CACHE_INDEX_HASH)
FLUSH_MODE ?= 2   # 0 none (timing experiments only), 1 whole D$ invalidate (vex only), 2 single-line operations on the lines read / written
CFLAGS   = -Os -DFLUSH_MODE=$(FLUSH_MODE) -DDPA_CACHE_IDX_LINE=$(CACHE_L) -DDPA_CACHE_WAYS=$(CACHE_WAYS) -DDPA_CACHE_SIZE_LOG2=$(CACHE_SIZE_LOG2) -DDPA_CACHE_INDEX_HASH=$(CACHE_HASH) -ggdb $(CORE_FLAGS) $(CORE_DEFS) -Wall -mcmodel=medany -I. -I../../platform
LDFLAGS  = -nostdlib -nostartfiles -T link.ld

NAME = $(BUILD_DIR)/dpa_coh

all: $(NAME).elf $(NAME).bin $(NAME).hex

$(NAME).elf: crt0.S main.c ../../platform/dpa_desc_map.h ../../platform/dpa_dcache.h link.ld
	@mkdir -p $(BUILD_DIR)
	$(CC) $(CFLAGS) $(LDFLAGS) crt0.S main.c -o $@

$(NAME).bin: $(NAME).elf
	$(OBJCOPY) -O binary $< $@

# 64-bit little-endian words, one per line, for $readmemh
$(NAME).hex: $(NAME).bin
	$(PYTHON) -c "import sys;d=open(sys.argv[1],'rb').read();d+=b'\0'*(-len(d)%8);open(sys.argv[2],'w').write(''.join('%016x\n'%int.from_bytes(d[i:i+8],'little') for i in range(0,len(d),8)))" $< $@

clean:
	$(RM) -r $(BUILD_DIR)

.PHONY: all clean

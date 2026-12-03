# DPA coherence payload for the compute engine (vex flags as bootrom_u55).
CROSSCOMPILE ?= riscv64-unknown-elf-
CC       = $(CROSSCOMPILE)gcc
OBJCOPY  = $(CROSSCOMPILE)objcopy
PYTHON  ?= python3
BUILD_DIR ?= build

# vex: rv32im, no fpu. For snitch pass CORE_FLAGS="-march=rv32g -mabi=ilp32d"
CORE_FLAGS ?= -march=rv32im_zicsr -mabi=ilp32
FLUSH_MODE ?= 2   # 0 none (timing experiments only), 1 whole D$ invalidate, 2 single-line invalidates of the lines read
CFLAGS   = -Os -DFLUSH_MODE=$(FLUSH_MODE) -ggdb $(CORE_FLAGS) -Wall -mcmodel=medany -I. -I../../platform
LDFLAGS  = -nostdlib -nostartfiles -T link.ld

NAME = $(BUILD_DIR)/dpa_coh

all: $(NAME).elf $(NAME).bin $(NAME).hex

$(NAME).elf: crt0.S main.c ../../platform/dpa_desc_map.h link.ld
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

/* Payload at DRAM_BASE + DRAM_PAYLOAD_OFFSET (hart 0 convention), image < 64 KB */
ENTRY(_start)
MEMORY { RAM (rwx) : ORIGIN = 0x80010000, LENGTH = 64K }
SECTIONS
{
    . = 0x80010000;
    .text   : { *(.text.start) *(.text*) } > RAM
    .rodata : { *(.rodata*) } > RAM
    .data   : { *(.data*) *(.sdata*) } > RAM
    . = ALIGN(4);
    .bss (NOLOAD) : {
        __bss_start = .;
        *(.sbss*) *(.bss*) *(COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > RAM
}

/* One image for all targets: code, data and stack in SRAM at 0x0, 64 KiB. */
OUTPUT_ARCH(riscv)
ENTRY(_start)
MEMORY { SRAM (rwx) : ORIGIN = 0x00000000, LENGTH = 64K }
SECTIONS
{
    .text : { KEEP(*(.text.start)) *(.text .text.*) } > SRAM
    .rodata : ALIGN(4) { *(.rodata .rodata.* .srodata .srodata.*) } > SRAM
    .data : ALIGN(4) { *(.data .data.* .sdata .sdata.*) } > SRAM
    .bss (NOLOAD) : ALIGN(4) {
        __bss_start = .;
        *(.bss .bss.* .sbss .sbss.* COMMON)
        . = ALIGN(4);
        __bss_end = .;
    } > SRAM
    __stack_top = ORIGIN(SRAM) + LENGTH(SRAM);
    /* 0x8000..0xBFFF are MVU buffers placed by the firmware (DMA_AREA), the stack
       grows down from 0x10000. */
    ASSERT(__bss_end <= 0x8000, "firmware overlaps the DMA area at 0x8000")
    /DISCARD/ : { *(.comment) *(.riscv.attributes) *(.note*) *(.eh_frame*) }
}

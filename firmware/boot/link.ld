/*
 * Linker script for the nano80 firmware.
 *
 * Memory layout matches `rtl/common/soc/picorv_bus.vhd`:
 *
 *   BOOT   0x00000000 – 0x00007FFF   32 KB BRAM (read/write, initialised
 *                                    from the bitstream). Holds .boot,
 *                                    .text, .rodata, .data, .bss AND the
 *                                    stack — firmware runs entirely from
 *                                    here. PicoRV32 never touches SDRAM
 *                                    at runtime; that bus belongs to the
 *                                    Z80 (sdram_z80_ram). This isolation
 *                                    is what lets SYSTEM-load work in
 *                                    turbo mode without arbitration
 *                                    starvation.
 *
 *   SDRAM  0x10000000 – 0x107FFFFF    8 MB on-die SDRAM. Reserved for
 *                                    explicit Z80-domain use only.
 *
 * .boot, .main and .bss all have VMA in BOOT. The boot stub still
 * runs a copy loop (.main LMA→VMA) because the stub is unchanged from
 * the SDRAM-firmware era, but the LMA and VMA are now the same address
 * so the loop is a harmless self-copy that completes in a few thousand
 * cycles before main() takes over.
 */

MEMORY
{
    BOOT  (rwx) : ORIGIN = 0x00000000, LENGTH = 32K
    SDRAM (rwx) : ORIGIN = 0x10000000, LENGTH = 8M
}

ENTRY(_start)

/* Stack lives at the top of BRAM. Stack grows down. With ~24 KB of
 * code/rodata + ~6 KB of bss, the remaining ~2 KB is plenty for the
 * shallow call depth of cas_pump + osd_menu_tick. */
PROVIDE(STACKTOP = ORIGIN(BOOT) + LENGTH(BOOT));

SECTIONS
{
    /*
     * Boot stub. Lives in BRAM at 0x0. The KEEP() prevents --gc-sections
     * from dropping it because nothing inside `.main` references it.
     */
    .boot 0x00000000 : ALIGN(4)
    {
        KEEP(*(.text.boot))
    } > BOOT

    /*
     * Main firmware code + data. VMA and LMA both in BRAM, immediately
     * after .boot. The boot stub still does its LMA→VMA copy (it can't
     * tell at runtime that they're the same), but with LMA==VMA the
     * copy is a no-op self-write that costs only a few thousand cycles
     * at boot.
     */
    .main : AT(LOADADDR(.boot) + SIZEOF(.boot)) ALIGN(4)
    {
        _main_vma = .;
        *(.text)
        *(.text.*)
        *(.rodata)
        *(.rodata.*)
        *(.srodata)
        *(.srodata.*)
        . = ALIGN(4);
        *(.data)
        *(.data.*)
        *(.sdata)
        *(.sdata.*)
        _main_end_vma = .;
    } > BOOT

    /*
     * .bss in BRAM (NOLOAD — boot stub does not zero it; bare-metal C
     * code in this tree must initialise its statics explicitly. Today
     * only diskio.c relies on a non-zero static, `disk_state`, which
     * gets the right value because it lives in .data with the rest of
     * the loaded payload).
     */
    .bss (NOLOAD) : ALIGN(4)
    {
        *(.bss)
        *(.bss.*)
        *(.sbss)
        *(.sbss.*)
        *(COMMON)
    } > BOOT

    /*
     * Symbols the boot stub uses to drive its copy loop. With the new
     * layout LMA==VMA, so the loop self-copies — harmless.
     */
    _main_lma       = LOADADDR(.main);
    _main_lma_end   = LOADADDR(.main) + SIZEOF(.main);

    /DISCARD/ :
    {
        *(.comment)
        *(.note*)
        *(.eh_frame)
        *(.eh_frame_hdr)
        *(.riscv.attributes)
    }
}

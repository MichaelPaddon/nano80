/*
 * Linker script for the nano80 firmware.
 *
 * Memory layout matches `rtl/common/soc/picorv_bus.vhd`:
 *
 *   BOOT   0x00000000 – 0x0000BFFF   48 KB BRAM (read/write, initialised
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
    BOOT  (rwx) : ORIGIN = 0x00000000, LENGTH = 48K
    SDRAM (rwx) : ORIGIN = 0x10000000, LENGTH = 8M
}

ENTRY(_start)

/* Stack lives at the top of BRAM. Stack grows down. The region was
 * grown from 32 KB to 48 KB on 2026-06-04 to fit the JV3/DMK disk-format
 * readers (~2.7 KB of extra code); with ~31 KB of code/rodata/data +
 * ~3 KB of bss, the remaining ~14 KB is ample stack for the shallow call
 * depth of cas_pump + osd_menu_tick + the FatFs disk paths. */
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
     * Off-chip scratch (Lever A). Large OSD-only buffers live in free
     * SDRAM (the first MB, below the Z80's 48 KB user RAM at SDRAM
     * offset 0x100000) instead of eating the scarce BRAM that also
     * holds the stack. NOLOAD: occupies address space only — not in
     * boot.bin, never zeroed by the stub, so everything placed here
     * MUST be written before it is read (entries[]/scratch buffers
     * are). Safe re: SDRAM arbitration because these are touched only
     * while the OSD is open, never during cassette/disk streaming.
     */
    .sdram_bss (NOLOAD) : ALIGN(8)
    {
        *(.sdram_bss)
        *(.sdram_bss.*)
    } > SDRAM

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

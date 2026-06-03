/*
 * PicoRV32 boot stub for the nano80 SoC (Phase C).
 *
 * Runs from BRAM at PC=0. Copies the `.main` section from its load
 * address (BRAM, immediately after `.boot`) to its virtual address
 * (SDRAM, 0x10000000), then jumps to the SDRAM entry point.
 *
 * Symbols come from link.ld:
 *   _main_lma     – source start (BRAM byte offset = SIZEOF(.boot))
 *   _main_lma_end – source end
 *   _main_vma     – destination start = 0x10000000
 *   main          – C entry point inside .main (the linker resolves
 *                   it to a SDRAM VMA address)
 *   STACKTOP      – top of SDRAM (sp grows down from here)
 *
 * The stub uses only registers + the GPIO mmio at 0x00010000. No
 * stack until we're running from SDRAM (sp set just before jumping).
 *
 * GPIO bit assignments (also matches main.c):
 *   bit 0 -> LED4    bit 1 -> LED5    bit 2 -> LED2 (boot done)
 *   bit 3 -> LED3   (set by main on entry, sticky thereafter)
 *
 * Note on cross-region jump: PC-relative jumps emitted by the
 * assembler use the link-time relative offset between source and
 * target. The stub's source VMA (== LMA == BRAM 0x0..) and main's
 * VMA (SDRAM 0x10000000..) differ, so a `j main` from BRAM would
 * land at the wrong physical address. We use `la t0, main; jr t0`
 * for an absolute jump.
 */

#define GPIO_BASE  0x00010000
#define LED2_BIT   0x4         /* GPIO bit 2 */

    .section .text.boot, "ax"
    .globl _start
_start:
    /*
     * Copy .main from BRAM (LMA) to SDRAM (VMA).
     *
     *   t0 = source pointer (BRAM, advances)
     *   t1 = destination pointer (SDRAM, advances)
     *   t2 = source end (LMA + size)
     */
    la t0, _main_lma
    la t1, _main_vma
    la t2, _main_lma_end

    /* Skip the loop if .main is empty (defensive). */
    bge t0, t2, copy_done

copy_loop:
    lw t3, 0(t0)
    sw t3, 0(t1)
    addi t0, t0, 4
    addi t1, t1, 4
    blt t0, t2, copy_loop

copy_done:
    /*
     * Light LED2 to indicate the boot stub finished its copy.
     * Sticky from here on; main does read-modify-write to preserve
     * this bit while writing the cycling LED4/LED5 bits.
     */
    li t0, GPIO_BASE
    li t1, LED2_BIT
    sw t1, 0(t0)

    /*
     * Set the stack pointer to the top of SDRAM and jump to main.
     * Stack grows down from STACKTOP.
     */
    la sp, STACKTOP
    la t0, main
    jr t0

    /*
     * Safety: if main ever returns, spin forever.
     */
1:  j 1b

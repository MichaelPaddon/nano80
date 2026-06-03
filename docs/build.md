# Building nano80 on Linux

## Toolchain (open-source flow)

You need:

| Tool | What for |
|------|----------|
| `ghdl` (with synthesis support) | VHDL elaboration & simulation |
| `yosys` (with `ghdl-yosys-plugin`) | Synthesis |
| `nextpnr-himbaechel` | Place & route for Gowin FPGAs |
| `gowin_pack` (from `apicula`) | Bitstream packing |
| `openFPGALoader` | Program the Tang Nano 20k |
| `riscv64-unknown-elf-gcc` (or override `CROSS_PREFIX`) | PicoRV32 boot firmware |
| `gtkwave` (optional) | Waveform viewer |

### Debian / Ubuntu

```bash
# GHDL (mcode backend is the easiest to install; LLVM backend works for
# larger designs but needs more deps).
sudo apt install ghdl gtkwave

# yosys + ghdl plugin — easiest via OSS CAD Suite (single tarball):
#   https://github.com/YosysHQ/oss-cad-suite-build/releases
# Untar somewhere and add the bin/ to PATH.

# openFPGALoader
sudo apt install openfpgaloader   # in newer distros; otherwise build from src
```

OSS CAD Suite already bundles `yosys`, `ghdl`, `ghdl-yosys-plugin`,
`nextpnr-himbaechel`, and `gowin_pack` — recommended path.

### Fedora / Arch

`ghdl`, `yosys`, `gtkwave` are in the official repos. `apicula` and
`nextpnr-himbaechel` are best obtained from OSS CAD Suite.

## ROM images

Place your TRS-80 ROMs in `roms/`:

- `level2.rom` — 12 KB Level 2 BASIC, three 4K chip images concatenated.
- `char.rom`   — character generator with full upper+lower glyphs.

Then run `make roms` to regenerate the VHDL init packages.

## Simulating

```bash
make sim
```

Without `level2.rom`, the simulation falls back on a stub ROM at
`sim/level2_init_pkg.vhd` that writes "READY" to the start of VRAM —
useful to verify the bus / CPU plumbing works.

## Boot firmware

The in-FPGA PicoRV32 SoC runs bare-metal firmware from `firmware/`. The boot
ROM init package `rtl/common/soc/boot_rom_init.vhd` is generated from it and is
not committed, so regenerate it before building the bitstream:

```bash
make boot
```

This compiles the firmware (RISC-V toolchain) and packs `boot.bin` into the VHDL
boot ROM. Override the cross-compiler prefix for non-Debian toolchains (e.g.
xPack):

```bash
make boot CROSS_PREFIX=riscv-none-elf-
```

## Building the Tang Nano 20k bitstream

```bash
make boot      # regenerate the boot ROM first (see above)
make tn20k
```

Produces `build/nano80.fs`.

## Programming the board

```bash
make prog      # load to volatile SRAM — fast, for iterating; lost on power-off
make flash     # write to on-board flash — persistent across power-cycle
```

`make prog` runs `openFPGALoader -b tangnano20k build/nano80.fs` (SRAM).
`make flash` adds `-f` to write the on-board SPI flash, so the design
boots automatically on power-up. To program an already-built bitstream
without re-running the build, invoke the loader directly:
`openFPGALoader -b tangnano20k -f build/nano80.fs`.

## Common bring-up issues

- **HDMI black screen**: verify the rPLL is locked (the on-board LED
  status is the easiest indicator). Try the 480p fallback by switching
  `VIDEO_ID_CODE` to 1 in `nano80_tn20k.vhd` and re-tuning the PLL in
  `pll_27_to_pix.vhd` to 25.175 MHz / 125.875 MHz.
- **No USB keyboard recognition**: confirm the 15 kΩ pull-downs on
  D+/D- are populated. The vendored `usb_hid_host` core needs a
  12 MHz clock — bring that path up cleanly with the second PLL.
- **CPU runs too fast/slow**: tweak `CPU_CE_DIV` in the target top.
  74.25 MHz ÷ 42 = 1.768 MHz (≈0.36 % slow). For 0.01 % accuracy use
  the NCO approach (TODO comment in target top).

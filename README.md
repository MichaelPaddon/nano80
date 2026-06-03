# nano80

A TRS-80 Model 1 emulator in VHDL, primary target: Sipeed Tang Nano 20k
(Gowin GW2AR-LV18 FPGA). Kept portable to other FPGAs.

## v1 features

- Z80 CPU at 1.77408 MHz (T80 core)
- 48 KB user RAM + 12 KB Level 2 ROM + 1 KB video RAM
- 64×16 character display, 6×12 cell, with **lowercase mod** from day one
- HDMI video at 1280×720@60 with embedded audio
- TRS-80 cassette-port (port `FFh`) sound routed through HDMI audio
- USB keyboard input via FPGA-side USB-A jack (vendored `usb_hid_host`)
- Pin allocations reserved for: real M1 keyboard, SD card, OSD button

## Layout

```
roms/             Level 2 BASIC + character-generator ROM images (user supplied)
tools/            Build helpers (rom2vhd.py converts binaries to VHDL init)
rtl/common/       Board-agnostic VHDL: CPU, memory, video, audio, HDMI, keyboard
rtl/targets/      Board-specific top, PLL, pin constraints
third_party/      Vendored Verilog cores (usb_hid_host, HDMI core)
sim/              GHDL testbenches
docs/             Architecture and porting notes
```

## Build

Open-source toolchain (yosys + ghdl-yosys-plugin + nextpnr-himbaechel
+ apicula). See `docs/build.md` for setup. Quick start:

```
make sim                       # GHDL boot testbench
make boot                      # build PicoRV32 firmware + boot ROM (needs RISC-V gcc)
make tn20k                     # bitstream for Tang Nano 20k
make prog                      # program board via openFPGALoader (volatile SRAM)
make flash                     # write to on-board flash (persistent boot)
```

## ROMs

You must supply two files in `roms/`:

- `level2.rom` — 12 KB Level 2 BASIC (three 4K chip images concatenated)
- `char.rom`   — character generator with full upper+lower set (lowercase mod)

These are not distributed with the project. Public-domain reconstructions
of the character ROM and properly licensed BASIC dumps exist; locate them
yourself.

## Status

- Phase 1 — scaffold + sim infrastructure: **done**
- Phase 2 — boot Level 2 BASIC to `READY` in GHDL: **done** (~28x sim speed)
- Phase 3 — hardware-target polish: **current**
- Phase 4 — FPGA bitstream + hardware bring-up: next


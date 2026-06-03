# Porting nano80 to another FPGA target

`rtl/common/` is meant to be fully portable VHDL with no
vendor-specific primitives. Everything board- or vendor-specific
lives under `rtl/targets/<board>/`.

## What a new target wrapper provides

1. **Clocking** — a PLL that produces:
   - `pix_clk` for HDMI at the chosen mode (74.25 MHz for 720p60,
     25.175 MHz for 480p60, etc.).
   - `pix_clk_5x` at five times that for TMDS serialisation.
   - `usb_clk` at 12 MHz (full-speed USB) ± 0.25 %.
2. **TMDS serialisation primitive** — the equivalent of Gowin's
   `OSER10` (10:1 serial output at the TMDS bit rate, with DDR).
3. **LVDS / TMDS output pads** — a vendor-specific differential output
   buffer for each of the four HDMI pairs.
4. **USB front-end clock** and inout pads to bring D+/D- to the FPGA
   I/O.
5. **Pin constraint file** in whatever format the vendor's place &
   route tool uses (`.cst` for Gowin, `.xdc` for Xilinx, `.lpf` for
   Lattice ECP5, `.qsf` for Intel, etc.).
6. **Board top entity** named `nano80_<board>` that instantiates
   `trs80_top` and wires everything up.

## Step-by-step

1. Copy `rtl/targets/_portable_template/` to `rtl/targets/<your_board>/`.
2. Replace clocking primitives with your vendor's PLL.
3. Replace `tmds_serializer_gw.vhd` with your vendor's equivalent
   10:1 serial output (Xilinx `OSERDESE2`, Lattice ECP5 `ODDR x5`,
   Intel `ALTLVDS_TX`, etc.).
4. Adjust the board top entity to match your board's pin names,
   button polarities, LED count, etc.
5. Write a pin constraint file.
6. Add a `make <your_board>` target in the top-level Makefile.

## Common gotchas

- **TMDS frequency**: 720p needs 371.25 MHz serial — not every FPGA
  family can clock IO that high. ECP5 / Cyclone 10 / Artix-7 are
  fine; smaller chips may be limited to 480p (125.875 MHz).
- **BRAM init**: the inferred-BRAM patterns in `rtl/common/memory/`
  assume the synthesiser maps initialised signal arrays to BRAM init
  bits. Most modern toolchains do this; some older ones need pragma
  hints (`syn_romstyle="block_rom"` etc.).
- **USB host on a vendor port**: if your dev board doesn't expose
  FPGA GPIO directly on a USB connector, you'll need an external
  USB-A breakout with 15 kΩ pull-downs (same as nano80's Tang Nano
  adapter PCB).
- **Verilog/SystemVerilog mixing**: nano80 vendors two non-VHDL
  cores (`usb_hid_host`, `hdmi`). They need a synthesiser that
  understands SV (yosys with `read_verilog -sv`, Vivado, Quartus).
  Pure-VHDL flows (synplify-only setups) need replacements.

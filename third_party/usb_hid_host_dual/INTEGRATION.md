# Integration notes for nano80

How to wire `usb_hid_host_dual` into the nano80 RTL hierarchy.

## Files needed by synthesis

| Path | Role |
|---|---|
| `rtl/usb_hid_host.v` | Top-level core (880 lines) + internal `ukp` microcode processor |
| `rtl/usb_hid_host_rom.v` | Single-port ROM that loads `rom/usb_hid_host_rom.mem` (Verilog hex) |
| `rtl/usb_hid_host_dual_rom.v` | Dual-port ROM variant (only needed if two USB ports share one ROM — we have one port, use single-port version) |
| `rom/usb_hid_host_rom.mem` | Microcode binary, ~512 bytes, loaded at synthesis via `$readmemh` |

The Xilinx-specific files under `Xilinx/` are NOT included in our
build — we write Gowin-equivalent versions ourselves:

- `usb_hid_host_dual.v` (Xilinx two-port wrapper) → not relevant
- `usb_hid_host_dual.xdc` (Xilinx timing constraints) → port to
  `.cst`/`.sdc` for Gowin
- `system_top.v` (Xilinx demo) → not used
- `util_reset_sync.v` (Xilinx-style CDC sync) → use Gowin-friendly
  two-flop synchroniser instead (the existing wrapper already has one)

## Module instantiation template

```verilog
usb_hid_host #(
  .FULL_SPEED        (1),   // enable dual-speed; 60 MHz clock required
  .KEYBOARD_SUPPORT  (1),
  .MOUSE_SUPPORT     (0),   // save LUTs — nano80 doesn't use mouse
  .GAME_SUPPORT      (0)    // save LUTs — nano80 doesn't use gamepad
) u_host (
  .clk        (usb_clk60),   // 60 MHz (LS uses prescaler)
  .reset      (~usb_rst_n),  // active-high
  .cs         (1'b1),        // always selected

  // USB physical: split tristate. Wrap with Gowin IOBUF in the target top.
  .usb_dm_i   (usb_dm_in),
  .usb_dp_i   (usb_dp_in),
  .usb_dm_o   (usb_dm_out),
  .usb_dp_o   (usb_dp_out),
  .usb_oe     (usb_oe),

  // HID output
  .typ            (typ),            // 01 = keyboard
  .full_report    (full_report),    // pulse on each report
  .connerr        (),
  .busy           (),

  // Keyboard (6KRO)
  .key_modifiers  (key_modifiers),
  .key_0          (key_0),
  .key_1          (key_1),
  .key_2          (key_2),
  .key_3          (key_3),
  .key_4          (key_4),
  .key_5          (key_5),

  // Mouse/gamepad outputs — leave open
  .mouse_btn (), .mouse_dx (), .mouse_dy (),
  .game_l(), .game_r(), .game_u(), .game_d(),
  .game_a(), .game_b(), .game_x(), .game_y(),
  .game_sel(), .game_sta(), .game_extra(),

  // Debug (optional)
  .dbg_hid_report (),
  .dbg_hid_regs   (),

  // External ROM
  .rom_addr  (rom_addr),
  .rom_dout  (rom_dout),
  .rom_en    (rom_en)
);

usb_hid_host_rom u_rom (
  .clk     (usb_clk60),
  .addr    (rom_addr),
  .en      (rom_en),
  .dout    (rom_dout)
);
```

## Clock requirements

- 60 MHz USB clock. Derive from existing PLL or instantiate a new
  `rPLL` in the Tang Nano 20k target.
- The 27 MHz reference divides cleanly to 60 MHz:
  `60 = 27 × 20 / 9`. Gowin rPLL supports fractional ratios; use
  IDIV=9, FBDIV=20, ODIV=8 (or similar — Gowin IDE-generated PLL is
  fine).
- The current `pix_clk` (74.25 MHz) is a separate PLL output from
  HDMI's clocking; 60 MHz can come from a second rPLL or from a
  spare output on the same PLL if free.

## I/O primitive wrapping (Gowin)

The core uses split tristate (`_i` / `_o` / `_oe`). On Gowin, wrap
each USB pin in an IOBUF:

```verilog
IOBUF u_iobuf_dp (.IO(usb_dp_pad), .O(usb_dp_in), .I(usb_dp_out), .OEN(~usb_oe));
IOBUF u_iobuf_dm (.IO(usb_dm_pad), .O(usb_dm_in), .I(usb_dm_out), .OEN(~usb_oe));
```

Note Gowin's `OEN` is active-low ("output-enable NOT") whereas the
core's `usb_oe` is active-high; invert.

## VHDL wrapper changes vs current `usb_hid_host_wrap.vhd`

The existing wrapper at `rtl/targets/tang_nano_20k/usb_hid_host_wrap.vhd`
must be rewritten for the new core's interface. Key changes:

| Aspect | Old (LS-only core) | New (dual-speed core) |
|---|---|---|
| Verilog shim needed? | Yes (`report` is a VHDL keyword) | Yes (`full_report` is fine but the `_i`/`_o` split is messy in VHDL; shim provides bidirectional pins to the wrapper) |
| USB clock | 12 MHz | 60 MHz |
| Reset polarity | `usbrst_n` (active-low) | `reset` (active-high) — shim or wrapper inverts |
| Key count in `pressed` bitmap | 4 keys + 8 modifier bits | 6 keys + 8 modifier bits |
| Outward port list | (kept stable per plan) | **identical** — `pressed` bitmap construction internal; consumers downstream unchanged |

The wrapper's outward port signature stays:
```
usb_clk, usb_rst_n, usb_dm, usb_dp, cpu_clk → matrix_out
```
so `trs80_top.vhd` and downstream code don't move.

## Files to write in nano80 (Phase 2)

1. `rtl/targets/tang_nano_20k/usb_hid_host_shim.v` — Verilog shim that:
   - exposes the core via bidirectional `usb_dm`/`usb_dp` (instantiates `IOBUF`)
   - inverts reset polarity (active-low input → active-high to core)
   - re-exports 6-key outputs in a VHDL-friendly grouping
2. `rtl/targets/tang_nano_20k/usb_hid_host_wrap.vhd` — rewrite to:
   - declare the new shim as a `component`
   - build `pressed_usb` bitmap from 6 keys + modifiers (was 4 keys)
   - keep the rest (decode via `hid_to_matrix`, CDC to cpu_clk) identical
3. `rtl/targets/tang_nano_20k/nano80_tn20k.vhd` —
   - replace 12 MHz USB clock generation with 60 MHz rPLL
   - bind the new ROM instance alongside the core
4. `sim/Makefile` — drop `third_party/usb_hid_host/` from `RTL_SRC`,
   add `third_party/usb_hid_host_dual/rtl/*.v` and the wrapper changes.
   The microcode `.mem` path needs to resolve from the synthesis
   working directory.

## Resource estimate (Tang Nano 20k, FULL_SPEED=1, kbd-only)

Unknown precisely (upstream doesn't publish numbers). Rough estimate
based on module size (~880 lines incl. mouse/gamepad code):
- ~1500–2500 LUT4
- 1 BRAM (microcode ROM ~2 KB) + a few more for FIFOs/counters
- Comfortably fits in remaining GW2AR-LV18 budget.

## Risks / known unknowns to surface in Phase 2

- **Gowin synthesis of `$readmemh` for the ROM .mem file** — Gowin
  generally supports this in IDE flow but yosys may need an explicit
  parameter. If issues, convert to a Gowin BRAM IP instance with init
  values baked in (similar to how `rom_level2.vhd` works in nano80
  today).
- **`default_nettype none` directive** — yosys should handle this fine.
- **PLL configuration** for 60 MHz on the same chip as the existing
  HDMI PLL — verify no PLL conflict; Gowin GW2AR-18 has multiple PLLs.
- **CDC timing** — the existing 2-flop sync into pix_clk works because
  matrix changes are at human rates. Same pattern applies; nothing
  needs changing in the CDC topology.
- **Microcode size** — the `usb_hid_host_rom.mem` file should be
  ~512 bytes (10-bit address × 4 bits). Verify size matches the
  ROM module's parameters.

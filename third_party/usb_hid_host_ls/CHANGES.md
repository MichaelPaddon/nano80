# Local vendoring notes — usb_hid_host_ls

Vendored from upstream `nand2mario/usb_hid_host` for the nano80
project's low-speed USB keyboard host. Active core as of 2026-05-29.

## Upstream

- Repository: https://github.com/nand2mario/usb_hid_host
- License: Apache-2.0 (preserved in `LICENSE`)
- Era: 2023 LS-only predecessor to the m1nl 2026 dual-speed fork.

## Why this core was chosen

We previously used the m1nl dual-speed fork (`third_party/usb_hid_host_dual/`,
now parked — see its `CHANGES.md`). The fork's FS path worked but
its LS path failed on two LS keyboards in a row (TK-FCP096 and
Sanwa SKB-SL098K) under Gowin synthesis. Rather than debug the
fork's microcode, we swapped to nand2mario's original LS-only core,
which is documented working on Tang Nano 20k in multiple
retro-emulator projects.

Tradeoff: we lose FS support. Worth it — the FS keyboards we
tested were all "nice to have" mechanical/gaming keyboards, not
the typing-oriented LS hardware the TRS-80 emulator actually wants
to pair with.

## Integration status (2026-05-29)

- **Gowin/Tang Nano 20k integration**: complete. PLL at 12 MHz
  (`pll_27_to_usb12.vhd`), Verilog shim (`usb_hid_host_shim_ls.v`),
  Gowin-friendly ROM (`usb_hid_host_rom_ls_gw.v`), VHDL wrapper
  (`usb_hid_host_wrap.vhd`), inferred IOBUF on the top-level
  `usb_dp`/`usb_dn` inout pins. Validated end-to-end with the
  TK-FCP096 LS keyboard.
- **FS support**: not provided by this core. Out of scope for
  nano80; see the parked dual-speed tree if it ever needs to be
  brought back.
- **Hub class enumeration**: not supported. No real-world failure
  has demanded it. See `docs/usb-keyboard-compat.md` for guidance.
- **Composite descriptor parsing**: not supported. The core picks
  the first interface descriptor. Composite keyboards where the
  keyboard isn't on interface 0 will not enumerate as keyboards.

## Local patches

### Module + port renames so both cores can coexist

| Original | Renamed |
|---|---|
| `usb_hid_host` (top) | `usb_hid_host_ls` |
| `ukp` (microcode CPU) | `ukp_ls` |
| `usb_hid_host_rom` | `usb_hid_host_rom_ls` |

Why: the m1nl dual-speed tree at `third_party/usb_hid_host_dual/`
defines `usb_hid_host`, `ukp` and `usb_hid_host_rom` with the same
names. The Makefile globs `third_party -name '*.v'`, so without
renames yosys hits duplicate-module errors. We keep both trees so
A/B comparisons are cheap.

### Split-tristate ports

The original `inout usb_dm, usb_dp` were split into
`usb_dm_i/usb_dm_o + usb_dp_i/usb_dp_o + usb_oe`. The driver
`assign usb_dp = ug ? up : 1'bZ` was replaced with
`assign usb_dp_o = up;` (with `usb_oe` provided as a separate
output). The top-level VHDL re-combines them into a conditional
assign that yosys infers as a real Gowin IOBUF. A tristate
`assign` buried inside a sub-module synthesises as a generic
`$_TBUF_` that no Gowin BEL can implement.

### ROM externalised + project-rooted path

The upstream `usb_hid_host_rom.v` (`$readmemh` from a working-dir
relative path) was deleted from this vendored tree. The replacement
lives in the target dir at
`rtl/targets/tang_nano_20k/usb_hid_host_rom_ls_gw.v` and reads from
`third_party/usb_hid_host_ls/rom/usb_hid_host_rom.hex` — a
project-rooted path so synthesis from the project root works
regardless of which subdirectory `find` lands in.

The ROM contents (`rom/usb_hid_host_rom.hex`, 536 × 4 bit) are
verbatim from upstream; the microcode is untouched.

## Module port summary (for integrators)

Top-level after renames: `module usb_hid_host_ls` in `rtl/usb_hid_host.v`.

| Group | Signal | Notes |
|---|---|---|
| Clock/reset | `usbclk` | 12 MHz exact |
| | `usbrst_n` | active-LOW |
| USB physical | `usb_dm_i`, `usb_dp_i` | inputs from FPGA pad (split from old `inout`) |
| | `usb_dm_o`, `usb_dp_o`, `usb_oe` | outputs + tristate enable to FPGA pad |
| HID output | `typ[1:0]` | 0=none, 1=keyboard, 2=mouse, 3=gamepad |
| | `report` | pulse on each report (renamed to `pkt_rdy` in the shim — `report` is a VHDL reserved word) |
| | `conerr` | sticky enumeration error |
| Keyboard | `key_modifiers[7:0]` | shift/ctrl/alt/gui bits per HID boot report |
| | `key1`–`key4` | **4-key rollover** (the shim pads to a 6-key facade with key_5/key_6 tied 0) |
| Mouse | `mouse_btn`, `mouse_dx`, `mouse_dy` | unused in nano80; LS shim discards |
| Gamepad | `game_*` | unused in nano80; LS shim discards |
| Debug | `dbg_hid_report[63:0]` | last HID report bytes |

## Known limitations carried from upstream

- LS-only (1.5 Mbps). No FS or HS support.
- 4-key rollover, not 6.
- No hub-class enumeration.
- No composite-descriptor walk: picks interface 0 only.
- No per-VID/PID override table (that was added in the m1nl fork).

## Files removed from the vendor tree

To keep the synthesis path clean (the project's top-level Makefile
globs `third_party -name '*.v'`), the following were deleted from
the vendored copy:

| Path | Reason |
|---|---|
| `rtl/usb_hid_host_rom.v` | Generic ROM with `$readmemh` of relative-path `.hex`; replaced by a Gowin-specific version in `rtl/targets/tang_nano_20k/usb_hid_host_rom_ls_gw.v` |

The original can be recovered from the upstream commit if needed.

## Future drift

If a non-trivial improvement lands (hub support, composite walk),
upstream it rather than carrying a long-lived fork.

# Local vendoring notes — usb_hid_host_dual

> **PARKED 2026-05-29.** This core is no longer compiled into the
> nano80 build. Its LS protocol path failed on two LS keyboards in
> a row (TK-FCP096 and Sanwa SKB-SL098K, 099a:6330) under Gowin
> synthesis — the failure is in the core, not the hardware, and is
> too deep to chase given that nand2mario's LS-only predecessor
> works out of the box on the same target. The active core is now
> `third_party/usb_hid_host_ls/` (nand2mario 2023). FS support is
> dropped; if it ever needs to come back, fix m1nl's LS path or
> build a dual-core variant.
>
> Files preserved in-tree as A/B-reference dead code. Nothing in
> `rtl/` instantiates them; yosys strips them as unused.
>
> Notes below describe the m1nl tree as it was when active. The
> per-VID/PID override table (including the Sanwa entry forced
> `typ_next=1`) is now functionally moot — kept on-record because
> the format is useful documentation if the LS path is ever fixed.

Vendored from upstream `m1nl/usb_hid_host` for the nano80 project's
full-speed USB keyboard host.

## Upstream

- Repository: https://github.com/m1nl/usb_hid_host
- Commit: `8b72f038c6fb9cbca5f6cfe86d679d1fb5242c22`
- Date: 2026-05-15
- License: Apache-2.0 (preserved in `LICENSE`)

## Why this core was chosen

Replaces the previous LS-only `third_party/usb_hid_host/` (also by
nand2mario, original 2023). This one is a complete rewrite by m1nl
(2026) that adds:

- Dual-speed (LS 1.5 Mbps + FS 12 Mbps) with line-state auto-detection
- 60 MHz clock for FS, prescaler for LS off the same 60 MHz clock
- External-ROM microcode (was embedded) — easier to patch
- 6-key rollover (was 4)
- `SET_IDLE`, `GET_DESCRIPTOR/DEVICE`, `GET_DESCRIPTOR/HID` transactions
- `STALL` response handling
- VID/PID-based device-specific mappings
- Apache-2.0 license

No external USB PHY chip needed — still bit-bangs D+/D- directly on
FPGA pins. No soft CPU.

## Integration status (2026-05-27)

- **Gowin/Tang Nano 20k integration**: complete. PLL at 60 MHz
  (`pll_27_to_usb60.vhd`), Verilog shim (`usb_hid_host_shim_dual.v`),
  Gowin-friendly ROM (`usb_hid_host_rom_gw.v`), VHDL wrapper
  (`usb_hid_host_wrap.vhd`), inferred IOBUF on the top-level
  `usb_dp`/`usb_dn` inout pins. Validated end-to-end with multiple
  FS boot keyboards (e.g. Logitech PRO X Gaming Keyboard).
- **Hub class enumeration**: deferred indefinitely. No real-world
  failure has demanded it; layering on top of this core would also
  require microcode + buffer-architecture changes that are out of
  scope. See `docs/usb-keyboard-compat.md` for guidance.
- **General composite-descriptor scanner**: deferred. The per-VID/PID
  override pattern below covers known cases at minimal cost.

## Local patches

The microcode ROM image (`rom/usb_hid_host_rom.mem`) is **verbatim**
from upstream. `rtl/usb_hid_host.v` carries the per-device VID/PID
overrides described below; otherwise verbatim.

### Composite-keyboard VID/PID overrides

The upstream core has VID/PID-keyed `casez` tables for Xbox 360 gamepad
quirks. We extend the same pattern for composite keyboards whose first
interface descriptor parses correctly via the descriptor-driven path
**or** to put devices on-record as supported even if no override is
strictly needed. Each new device gets up to three entries:

1. `typ_next` block (line ~210): force `typ_next = 1` (keyboard) if the
   default descriptor-driven path picks something else. **Safe to add
   even when not strictly needed** — same result, kept for record.
2. `in_payload` block (line ~225): set IN endpoint payload bytes if the
   keyboard endpoint isn't the default EP1 (`81 58`). Encoding
   convention per the upstream comments and rayslogic.com USB token
   table: high nibble of byte 0 = PID type (1=IN, 9=OUT), low nibble =
   endpoint number; byte 1 = CRC5 of {device-addr, endpoint, PID}.
3. `polling_interval` block (line ~246): only if the device's
   `bInterval` differs from the per-class default (10 ms for LS
   anything, 1 ms for FS keyboard, 2 ms for FS mouse, ...).

#### Currently recorded devices

| Device | VID:PID | typ_next override | in_payload override | poll override |
|---|---|---|---|---|
| Sanwa SKB-SL098K (Zippy Tech) | 099a:6330 | force kbd | EP1 (matches default) | none — LS default already 10 ms |

Adding a new device: capture `lsusb -v` on Linux, then for each
override entry: comment the device name on the line, document any
non-trivial CRC5 calculation, and append a row to this table.

### Files removed from the vendor tree

To keep the synthesis path clean (the project's top-level Makefile
globs `third_party -name '*.v'`), the following were deleted from
the vendored copy:

| Path | Reason |
|---|---|
| `Xilinx/system_top.v`, `Xilinx/usb_hid_host_dual.v`, `Xilinx/usb_hid_host_dual.xdc`, `Xilinx/system_constr.xdc`, `Xilinx/util_reset_sync.v` | Xilinx-specific demo + constraints; not relevant on Gowin |
| `tb/` (entire directory) | Stand-alone testbench with its own copy of the ROM; would pull duplicate module definitions into yosys |
| `rtl/usb_hid_host_rom.v` | Generic ROM with `$readmemh` of relative-path `.mem`; replaced by a Gowin-specific version in `rtl/targets/tang_nano_20k/usb_hid_host_rom_gw.v` that uses a project-rooted path |
| `rtl/usb_hid_host_dual_rom.v` | Dual-port ROM variant only needed if instantiating two USB ports; nano80 has one port |

The originals can be recovered from the upstream commit pin above
if a reason arises (e.g., wanting to bring up a second USB port for
mice/gamepads).

### Future drift

If we make non-trivial improvements (e.g., the hub-walk integration
points or the composite-device interface selection), we should
upstream them where reasonable rather than carrying a long-lived fork.

## Module port summary (for integrators)

Top-level: `module usb_hid_host` in `rtl/usb_hid_host.v`.

| Group | Signal | Notes |
|---|---|---|
| Clock/reset | `clk` | 60 MHz when `FULL_SPEED=1` (this build), 12 MHz when `FULL_SPEED=0` |
| | `reset` | active-high |
| | `cs` | chip-select (synchronous enable) |
| USB physical | `usb_dm_i`, `usb_dp_i` | inputs from FPGA pad (split from old `inout`) |
| | `usb_dm_o`, `usb_dp_o`, `usb_oe` | outputs + tristate enable to FPGA pad |
| HID output | `typ[1:0]` | 0=none, 1=keyboard, 2=mouse, 3=gamepad |
| | `full_report` | pulse on each report |
| | `connerr`, `busy` | status |
| Keyboard | `key_modifiers[7:0]` | shift/ctrl/alt/gui bits per HID boot report |
| | `key_0`–`key_5` | 6KRO scancodes |
| ROM | `rom_addr[9:0]`, `rom_en`, `rom_dout[3:0]` | external microcode ROM |
| Debug | `dbg_hid_report`, `dbg_hid_regs` | last HID report and internal regs |

Parameters of interest:
- `FULL_SPEED=1` — enable dual-speed (we want this)
- `KEYBOARD_SUPPORT=1` — keep
- `MOUSE_SUPPORT=0` — disable (saves LUTs; nano80 doesn't use mouse)
- `GAME_SUPPORT=0` — disable (saves LUTs; nano80 doesn't use gamepad)

Note that disabling MOUSE/GAME at the parameter level still compiles
the corresponding microcode in `rom/usb_hid_host_rom.mem`. The
microcode ROM is small (~512 bytes); the LUT savings come from
removing the data-path decoders.

## Known limitations carried from upstream

- 8BitDo Retro Keyboard doesn't work (dual-interface + NKRO-only).
- No hub class — devices with internal hubs do not enumerate.
- Composite-device handling exists for specific VID/PID known to
  upstream but isn't a general parser; some keyboards may need
  per-device entries (see the override mechanism above).

## Known limitations discovered downstream (nano80)

- **Sanwa SKB-SL098K (Zippy Tech, 099a:6330)** doesn't enumerate.
  Diagnosed 2026-05-27 with on-board sticky-latched line-state LEDs:
  D- never asserts, D+ flickers briefly during the device's own
  boot cycle, the host's BE-on-line-state op in cstart2 never catches
  a stable attach, enumeration never starts. The device is
  electrically non-compliant with how bit-banged FPGA USB hosts
  detect speed. Linux's hardened USB controller picks it up as LS
  anyway; our soft host can't. Not fixable without either a hardware
  USB transceiver chip or analogue conditioning specific to this
  device. See `docs/usb-keyboard-compat.md`.

## Tested by upstream (covers our target compat list)

Working:
- 8BitDo Pro 3 / Ultimate 2C (wireless, FS)
- Logitech Unifying Receiver with Y-R0012 / K400r (LS)
- SpeedLink Competition PRO joystick
- Legacy Logitech LS mouse
- IBM Corp. NetVista Full Width Keyboard (LS)
- **Keychron C3 Pro** (FS keyboard) ✓
- **Keychron K2** (FS keyboard) ✓

Not working:
- 8BitDo Retro Keyboard Receiver (2dc8:5201) — dual-interface NKRO issue
- 8BitDo Retro 87 Adapter X (2dc8:202e) — same family

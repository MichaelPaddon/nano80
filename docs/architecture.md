# nano80 architecture

## Top-level block diagram

```
                  ┌──── PLL/CLKDIV (target-specific) ────┐
   27 MHz ──────► │  pix_clk    74.25 MHz                │
                  │  pix_clk_5x 371.25 MHz (TMDS bit)    │
                  │  usb_clk    ~12 MHz                  │
                  │  cpu_ce     1.768 MHz pulse          │
                  └──────────────────────────────────────┘

   ┌──────────┐    ┌──────────── system bus (sys_clk) ───────────┐
   │ T80 Z80  │◄──►│ addr decoder + read mux                     │
   └──────────┘    └──┬───────┬────────┬────────┬────────┬───────┘
                      │       │        │        │        │
                  ┌───▼──┐ ┌──▼───┐ ┌──▼───┐ ┌──▼──┐ ┌───▼────┐
                  │ROM12K│ │RAM48K│ │VRAM 1│ │KBD  │ │I/O stub│
                  │      │ │      │ │KB    │ │mtx  │ │37E0..  │
                  └──────┘ └──────┘ └──┬───┘ └──▲──┘ └────────┘
                                       │        │
                              ┌────────▼───────┐│   ┌──────────────┐
                              │ video_         ││   │ usb_hid_host │
                              │  controller    ││   │  + decoder   │
                              │ + char_rom     ││   └──────────────┘
                              └────────┬───────┘│           │
                                       │        │           ▼
                              ┌────────▼───────┐│   ┌──────────────┐
                              │ hdmi_top       ││   │ hid_to_matrix│
                              │ (hdl-util)     ││   └──────┬───────┘
                              └────────┬───────┘│          │
                                       │        │          │
                                       ▼        └──────────┘
                                 TMDS pairs
```

## Clock domains

| Domain | Source | Where it's used |
|--------|--------|-----------------|
| sys_clk | pix_clk (74.25 MHz) | trs80_top (CPU+bus+VRAM port A); gated by cpu_ce for actual CPU rate |
| pix_clk | rPLL output | timing_gen, video_controller, char_rom, VRAM port B, hdmi_top |
| pix_clk_5x | rPLL output | hdmi.sv internal serializer |
| usb_clk | 60 MHz from dedicated rPLL (`pll_27_to_usb60`) | usb_hid_host_dual core (FS+LS) |
| audio_clk | 1-pulse-per-48 kHz strobe in pix_clk | hdmi_top audio packet generator |

Cross-domain handoffs:
- USB → CPU: kbd_matrix bits, two-stage synchroniser per bit (changes
  are at human Hz scale, no async-FIFO needed).
- CPU → HDMI audio: cassette_dac runs in sys_clk; pcm_resampler
  generates 48 kHz strobes also in sys_clk; the same `sys_clk` happens
  to be `pix_clk` in the Tang Nano 20k target, so no cross-domain.

## Memory map (TRS-80 Model 1)

| Range | Size | Contents |
|-------|------|----------|
| 0000–2FFF | 12 KB | Level 2 BASIC ROM (synchronous BRAM, init from `level2_init_pkg`) |
| 3000–37DF | 2016 B | Unused; read returns 0xFF |
| 37E0–37FF | 32 B | I/O stub (cassette/RTC/disk) — returns 0xFF in v1 |
| 3800–3BFF | 1 KB | Keyboard matrix (read-only window) |
| 3C00–3FFF | 1 KB | Video RAM (dual-port BRAM) |
| 4000–FFFF | 48 KB | User RAM (BRAM-backed) |

## I/O map (Z80 ports)

| Port | Direction | Purpose |
|------|-----------|---------|
| FFh  | Write     | Cassette DAC, bits 0/1 = 2-bit DAC output |
| (others) | — | Stubbed; reads return 0xFF, writes ignored |

## USB keyboard host

Dual-speed (LS 1.5 Mbps + FS 12 Mbps) HID host bit-banged in the FPGA
fabric — no external USB transceiver chip. Source:
`third_party/usb_hid_host_dual/` (m1nl, Apache-2.0). Integration
modules: `pll_27_to_usb60.vhd` (60 MHz clock), `usb_hid_host_rom_gw.v`
(microcode ROM), `usb_hid_host_shim_dual.v` (Verilog port-shape adapter),
`usb_hid_host_wrap.vhd` (VHDL wrapper + CDC into `pix_clk`,
report bitmap rebuilder, `hid_to_matrix` decode). Output: 8x8 TRS-80
matrix bits into `kbd_matrix`.

A composite-keyboard VID/PID override table inside
`usb_hid_host.v` extends to per-device quirks; see
`third_party/usb_hid_host_dual/CHANGES.md` for the entry format.

User-facing keyboard compatibility (known-working list,
known-incompatible list, how to debug a new device) lives at
`docs/usb-keyboard-compat.md`.

## Video pipeline

`timing_gen` emits CEA-mode 720p60 pixel timing. `video_controller` derives:

```
img_(x,y) = screen_(x,y) - (BORDER_L, BORDER_T)      [active only inside 1152×576]
native_(x,y) = img_(x,y) / 3                          [384×192]
text_(col,row) = (native_x/6, native_y/12)            [64×16]
dot_x = native_x mod 6
cell_line = native_y mod 12
```

Each pixel involves a two-stage BRAM read pipeline:
1. VRAM[text_row*64 + text_col] → char_code (one cycle)
2. char_rom[char_code*8 + cell_line[2:0]] → glyph_line (one cycle)

`cell_line >= 8` is forced blank (line-spacing area within the 12-line
cell). `dot_x` selects bit `(5 - dot_x)` of the 8-bit glyph line.
Output is monochrome white-on-black.

## Audio pipeline

`cassette_dac` snapshots `OUT FFh` writes' lower two bits. It maps the
4 possible patterns to signed 16-bit samples roughly matching the
documented Model 1 DAC ladder voltages. `pcm_resampler` produces a
48 kHz stream (with a trivial 2-tap moving average for smoothing).

`hdmi_top` (wrapping `hdl-util/hdmi`) embeds the LPCM samples into
HDMI data-island packets, alongside the video TMDS symbols. The HDMI
sink reproduces sound through its own speakers / AVR.

## Pin reservations (Tang Nano 20k)

See `rtl/targets/tang_nano_20k/nano80.cst`. Highlights:

- HDMI: PIN33–40 (TMDS) and PIN52/PIN53 (EDID) — on-board socket;
  IO banks 5 (TMDS clock), 4 (TMDS data), 3 (EDID DDC).
- USB-A keyboard: PIN74 (D-), PIN75 (D+); **J5.2 / J5.3**, bank 1.
  Deliberately placed away from HDMI's banks; previous PIN25/PIN26
  allocation caused bank-5 VCCIO coupling from HDMI's TMDS clock to
  float D+ high at idle. See `hardware/usb_breakout/README.md`.
- M1 keyboard (reserved, unwired in v1): COL inputs on bank 1 +
  bank 3 (EDID-only, quiet); ROW outputs and KYBD_N output on
  banks 4/5 (drive-direction, coupling can't change the line state).
- SD card: PIN80–PIN85 fully reserved.
- Buttons: PIN87 (KEY_S2), PIN88 (KEY_S1) — external case-mount
  reset/OSD switches wire in parallel to S1/S2; no extra pins.
- LED0–5, RGB LED: free for status.
- Cassette I/O: PIN72 (PWM out), PIN71 (LM393 in), PIN86 (motor SSR).

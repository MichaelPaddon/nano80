# nano80 — cassette emulation from SD card

## Context

The TRS-80 Model 1 emulator currently has cassette OUT only: writes to
port `$FF` bits 0–1 drive `cassette_dac.vhd:55–60` and produce audio
out through HDMI. There is no cassette IN — port `$FF` reads return
the default `x"FF"` from the trs80_top read mux (`trs80_top.vhd:208`),
so any ROM CLOAD attempt sees no pulses and times out.

Goal: load a `.CAS` image off a microSD card, play it back into the
emulator so the standard Level II `CLOAD` / `SYSTEM` commands receive
a real cassette bit stream. SD pins PIN80–85 are reserved on the .cst
but currently unwired. No FDC / disk work in this plan.

User experience target: format SD card as FAT16, drop one `.CAS` file
at the root, power on the board, type `CLOAD` at the `READY` prompt,
program loads. S2 = rewind tape.

## Architecture

Three new modules + two wiring changes in `trs80_top.vhd`. All in the
`pix_clk` (74.25 MHz) domain since that's already `sys_clk` upstream.

```
microSD pins ─┬─→ sd_spi.vhd ─────→ fat16_ro.vhd ──→ cas_player.vhd ──→ cas_in
              │   (init, CMD17        (MBR/BPB/         (byte→bit→            │
              │    block read)         dir walk,         pulse,               │
              │                        cluster chain)    500-baud timing)     │
              │                                                               ▼
              └─────────────────────────────────────────  port $FF bit 7 read mux
```

### New module 1: `rtl/common/sd/sd_spi.vhd`

SD-card-over-SPI controller. Bit-bangs the standard init sequence
(CMD0 → CMD8 → ACMD41 → CMD58 → CMD16(512)) then services single
`read_block(lba)` requests with `CMD17`. SPI clock divided from
pix_clk: ~400 kHz during init, ~25 MHz (÷3) after init for streaming.

Ports:
- `clk`, `rst_n`
- `sd_clk`, `sd_cmd` (MOSI), `sd_dat0` (MISO), `sd_dat3` (CS_n) —
  4-wire SPI on the 6 reserved pins; `sd_dat1`, `sd_dat2` left tristate
- `init_done`, `init_err` — status
- `rd_lba : in unsigned(31 downto 0)`, `rd_req : in std_logic`,
  `rd_busy : out std_logic`, `rd_valid : out std_logic`,
  `rd_data : out std_logic_vector(7 downto 0)` — 512 bytes stream out

Internally one big state machine, no nested FSMs. ~350 lines incl.
the CRC7 table for command frames.

### New module 2: `rtl/common/sd/fat16_ro.vhd`

Read-only FAT16 reader. On `rst_n` release, walks:

1. LBA 0 → MBR → partition entry 0 → partition LBA offset & type
   (accept FAT16 type `0x06` or `0x0E`; ignore others)
2. Partition LBA 0 → BPB. Validate `BytsPerSec=512`, save
   `SecPerClus`, `RsvdSecCnt`, `NumFATs`, `RootEntCnt`, `FATSz16`
3. Compute `fat_start`, `root_start`, `data_start`
4. Scan root directory entries (32 B each) looking for the first
   entry whose name ends `.CAS` and isn't deleted/volume-label.
   Latch its `FstClusLO` and `FileSize`

After init, exposes a streaming byte interface:

- `file_size : out unsigned(31 downto 0)`
- `rewind : in std_logic` — restart from byte 0
- `byte_req : in std_logic` (combinational request)
- `byte_valid : out std_logic`
- `byte_data : out std_logic_vector(7 downto 0)`
- `eof : out std_logic`

Internally caches one 512-byte sector in BRAM. When the consumer
walks off the end of the cached sector, the FAT16 module figures
out the next sector LBA (advancing the cluster chain via an
on-demand FAT lookup, which costs one extra SD read per cluster
boundary) and asks `sd_spi` for it. ~450 lines.

State exposed for OSD/debug: `mount_err : out std_logic_vector(3:0)`
(no card / not FAT16 / no .CAS / etc.) — wire to status LEDs for now.

### New module 3: `rtl/common/audio/cas_player.vhd`

Converts a byte stream into the port `$FF` bit-7 cassette-input
waveform that the Level II ROM expects.

Model 1 cassette format (used by both Level II `CLOAD` and `SYSTEM`)
is 500 baud — single timing profile across all M1 software. Each bit
cell is 2 ms.
- Clock pulse: 250 µs HIGH at t=0
- Data pulse if bit='1': 250 µs HIGH at t=1000 µs
- LOW the rest of the cell

At pix_clk 74.25 MHz: 250 µs = 18 562 cycles, 1 ms = 74 250, 2 ms
= 148 500. Counter is 18 bits.

```
entity cas_player is
  port (
    clk         : in  std_logic;
    rst_n       : in  std_logic;

    -- byte source (fat16_ro)
    byte_data   : in  std_logic_vector(7 downto 0);
    byte_valid  : in  std_logic;
    byte_req    : out std_logic;
    eof         : in  std_logic;

    -- control
    play        : in  std_logic;   -- gate; '0' = motor off, line idle
    rewind      : in  std_logic;   -- restart at byte 0 (passed through)

    -- cassette input as the CPU sees it (port $FF bit 7)
    cas_in_bit  : out std_logic;
    playing     : out std_logic
  );
end;
```

Internally a small FSM walks each byte MSB-first, runs the bit-cell
counter, drops `byte_req` once per byte. At `eof` it stays idle with
`cas_in_bit = '0'` (the CPU's read timeout takes care of end-of-tape).

For the `play` gate in phase 1: tie `play = '1'` permanently — the
M1 cassette ROM doesn't drive motor control for read (the motor
relay is on port `$FF` bit 2 *write* side, and the ROM `CLOAD` /
`SYSTEM` paths assert it themselves before sampling). Adding motor
sense only matters if we want to gate playback during loader prompts.

For the rewind input: drive from the debounced S2 one-shot already
in place from the last task — rising-edge → `rewind` pulse on cas_player
and on fat16_ro. ~250 lines.

### Wiring: `rtl/common/trs80_top.vhd`

Two changes:

**Change 1 — read-mux port `$FF` decode.** At line 200, extend the
mux so an I/O read from address `$FF` returns `cas_in_bit & "1111111"`
(bit 7 = cassette in, bits 6:0 = 1 as on real hardware floating bus).
The existing mux is memory-mapped only — add an I/O read pulse:

```vhdl
io_rd_pulse <= '1' when cpu_iorq_n = '0' and cpu_rd_n = '0' and
                        cpu_m1_n = '1' else '0';

process(...all read sources..., io_rd_pulse, cpu_a, cas_in_bit)
begin
  if io_rd_pulse = '1' and cpu_a(7 downto 0) = x"FF" then
    cpu_di <= cas_in_bit & "1111111";
  elsif sel_rom = '1' then cpu_di <= rom_dout;
  ... (existing branches unchanged)
  end if;
end process;
```

The Z80 only drives IORQ during I/O cycles, so this branch can't
collide with memory reads.

**Change 2 — instantiate the three new modules.** New port on
`trs80_top` for the SD pins (forwarded up to the tn20k top), and a
new input port for the S2-derived rewind pulse:

```vhdl
port (
  ...existing...,
  sd_clk     : out std_logic;
  sd_cmd     : out std_logic;     -- MOSI
  sd_dat0    : in  std_logic;     -- MISO
  sd_dat3    : out std_logic;     -- CS_n
  rewind     : in  std_logic
);
```

Three `entity work.X` instantiations downstream, wired per the
diagram. No changes to T80, video, kbd_matrix, sync_ram, dp_ram.

### Wiring: `rtl/targets/tang_nano_20k/nano80_tn20k.vhd`

1. Uncomment the SD pins in the .cst at lines 125–134 — already
   reserved as PIN80–85.
2. Add ports on the top entity for those pins (output buffers on
   sd_clk, sd_cmd, sd_dat3; input on sd_dat0). Leave sd_dat1 and
   sd_dat2 unconnected ('Z') — they're not used in SPI mode but
   the pins are reserved by SDR layout.
3. Forward the S2 one-shot (`s2_enter` is currently OR'd into the
   keyboard matrix — split into two consumers: keep the matrix-Enter
   wire, and additionally route the same one-shot as `cas_rewind` into
   `trs80_top`). The press still types Enter to BASIC, *and* rewinds
   the tape. That's acceptable for a single button on a dev board.
   - If that double-duty turns out to be annoying in practice
     (e.g., user wants to retry CLOAD without re-pressing Enter
     into BASIC), the easy fix is to swap to a long-press = rewind,
     short-press = Enter. Defer.

## Phasing for execution

Three checkpoints inside this single plan. Each is independently
verifiable on hardware.

### Phase 1A — SD bring-up only (no CPU integration)
- Build `sd_spi.vhd` with hard-coded `read_block(0)` after init.
- Add a tiny debug consumer that latches the first 8 bytes of LBA 0
  into a register, displays them on the 5 status LEDs (cycling 4-bit
  nibbles, ~1 Hz) and asserts a "init_done" LED.
- **Verify on hardware:** an MBR-formatted SD card should show
  `55 AA` somewhere in the byte stream (offset 510). A card formatted
  with a FAT16 partition table should show `06` or `0E` at byte 450
  (partition type). Visible on the LEDs.

### Phase 1B — FAT16 reader, no audio yet
- Build `fat16_ro.vhd` chained behind `sd_spi`.
- Debug consumer: latch `file_size`, `mount_err`, and the first 16
  bytes of the .CAS file into registers, dump on LEDs in a slow
  rotating display.
- **Verify on hardware:** with `HELLO.CAS` on the SD root, LEDs show
  `mount_err=0`, `file_size` matches the actual file (in hex), first
  16 bytes match `xxd HELLO.CAS | head -1`.

### Phase 1C — full cassette playback into emulator
- Build `cas_player.vhd`, add `io_rd_pulse` decode, wire all three.
- **Verify on hardware:**
  - Boot, get past `MEM SIZE?` via S2 as today.
  - At `READY`, type `CLOAD` + S2-as-Enter.
  - LED3 lights to indicate `cas_player.playing = '1'`.
  - HDMI shows the loading indicator (the `*` flicker the ROM
    produces during cassette read).
  - After ~30 s (a small BASIC program at 500 baud), screen says
    `READY` again. `LIST` shows the program.

## Critical files

| File | Change |
|------|--------|
| `rtl/common/sd/sd_spi.vhd` | **new** — SD-card SPI controller + init + block read |
| `rtl/common/sd/fat16_ro.vhd` | **new** — read-only FAT16 directory walk + byte stream |
| `rtl/common/audio/cas_player.vhd` | **new** — byte → 500-baud bit cell → port $FF bit 7 |
| `rtl/common/trs80_top.vhd` | add `io_rd_pulse`, extend read mux for port $FF read, instantiate three new modules, new top-level ports for SD pins and rewind |
| `rtl/targets/tang_nano_20k/nano80_tn20k.vhd` | uncomment SD pin lines in cst section, forward S2 one-shot to trs80_top rewind, wire SD pins through |
| `rtl/targets/tang_nano_20k/nano80.cst` | uncomment lines 125–134 (SD pins PIN80–85) |
| `sim/Makefile` | add the three new VHDL files to `RTL_SRC` so the source tree stays elaboratable from sim, even though no testbench instantiates them yet |

## Verification (end-to-end)

Sequence after all three phases land:

1. `make sim` — passes (the new modules aren't instantiated by
   `tb_trs80_top`, so sim is unchanged).
2. `make tn20k` — builds. Resource budget: ~400 LUT for SD/FAT,
   ~150 LUT for cas_player, well under 5% of GW2AR-LV18.
3. SD card preparation (host side, one-time):
   - Format FAT16, single partition starting at LBA ≥ 2048.
   - Copy `HELLO.CAS` (a known-good Level II 500-baud BASIC program)
     to the root.
4. `make prog`, then:
   - LEDs go through Phase-1A status pattern → `init_done` lit.
   - HDMI boots, shows `MEM SIZE?`. Press S2 → `READY`.
   - Type `CLOAD` then S2 → screen shows `*` activity.
   - On completion → `READY`. Type `LIST` then S2 → program prints.
5. Rewind test: press S2 mid-load — the load aborts, BASIC's
   timeout fires, screen returns to `READY`. (Reasonable behaviour;
   S2 is overloaded with Enter as noted above.)

## Out of scope (deferred to later plans)

- **WD1791 / disk emulation** — separate plan once cassette is solid.
- **Model 3/4 1500-baud cassettes** — Model 1 (Level II `CLOAD` and
  `SYSTEM` both) is exclusively 500 baud, so `cas_player` only needs
  one timing profile. If we ever extend the emulator to Model 3, the
  cassette block becomes a two-mode device.
- **Cassette OUT to SD** (`CSAVE` to a new .CAS file) — write path
  through FAT16 is ~2× the read-only code. Read-only first.
- **Multi-file selection / OSD picker** — Phase 1 just mounts the
  first `.CAS` in the root. Once OSD framework exists, hook in a
  directory list view.
- **Motor control on port `$FF` bit 2** — Level II `CLOAD` works
  without it. SYSTEM tapes may need it; add when a SYSTEM tape
  fails to load.
- **Write protection / `CSAVE` blocking** — `cassette_dac` already
  consumes port `$FF` writes for audio; non-issue.
- **SDHC vs SD card discrimination** — `sd_spi` always issues
  `CMD8` and assumes block-addressed; reject pre-SDHC cards. Vast
  majority of available cards are SDHC+.

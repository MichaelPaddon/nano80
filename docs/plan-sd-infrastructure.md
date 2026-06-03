# nano80 — SD/FatFs infrastructure for cassette, disk and HDV emulation

## Context

The TRS-80 Model 1 emulator needs persistent mass storage so the user
can load and save cassette images, virtual floppies and virtual hard
drives without rebuilding the bitstream. Requirements pulled from the
user spec:

- Consumer-grade SD card support → FAT32 (FAT16 also accepted).
- Full filesystem operations: read, write/create, delete, rename, plus
  directory iteration for the eventual OSD picker.
- File formats to emulate end-to-end:
  - **.CAS** (cassette, byte stream — both CLOAD/SYSTEM at 500 baud).
    Two emulated decks per the L2 BASIC convention: **TAPE 1** (main
    unit) and **TAPE 2** (Expansion Interface).
  - **JV1** (single-density floppy — 256 B × 10 sec × up to 40 tracks)
  - **JV3** (mixed-density floppy with header — variable layout)
  - **DMK** (raw track image with IDAM/CRC fields — universal preservation format)
  - **HDV** (TRS-HD virtual hard drive — sector-linear, optional 256 B header)
- OSD displays the directory and lets the user mount / unmount images.

This plan **supersedes** `docs/plan-cassette-from-sd.md` (FAT16
read-only, RTL-only). Cassette emulation becomes one consumer of
the shared infrastructure built here.

SPI bandwidth is not a constraint: 25 MHz SPI = ~3 MB/s, well above
the ~625 kB/s peak of an ST-506 drive, ~200× a WD1771. Period-correct
floppy timing will need *injected* latency, not optimisation.

## Architecture

Soft-CPU-and-firmware approach. Rationale (LUT cost is the smaller
argument; the bigger one is FatFs is ~10 KLOC of battle-tested C and
re-implementing it in VHDL is multi-week with corruption risk):

| Path | LUT (est.) | BRAM (KB est.) | Code path | Risk |
|---|---|---|---|---|
| Pure RTL FAT32 R/W + LFN + per-format wrappers + OSD nav | 6 500–10 500 | 16–32 | All VHDL | High (FS edge cases) |
| **Soft CPU + FatFs (chosen)** | **2 500–3 200** | **22–48 (firmware + SDRAM ctrl)** | C + small RTL controllers | Lower; FatFs is mature |

### Block diagram

```
                           ┌────────────────────────────────────────┐
                           │           PicoRV32 (~1 kLUT)           │
                           │   IM/DM bus → memory-mapped peripherals│
                           └──┬─────────┬───────────┬──────────┬────┘
                              │         │           │          │
                       boot ROM    SDRAM ctrl  flash SPI   peripherals
                       (BRAM 4KB)   (~600 LUT) (~200 LUT)
                              │         │           │          │
                       reset stub  8 MB on-die   user-data       │
                       (init SDR,  SDRAM         partition in    │
                       copy fw,    (firmware     onboard 4 MB    │
                       jump)       runs here)    flash           │
                                                                 │
        ┌────────────────────────────────────────────────────────┘
        │
        ├──→ SD-SPI controller (~250 LUT)  ← shared bus master
        │      • 4-wire SPI on PIN80–85 (SCLK / MOSI / MISO / CS_n)
        │      • read_block / write_block / erase_block primitives
        │      • exposed as 3 mmio regs to PicoRV32: cmd, lba, status
        │
        ├──→ "Drive" mailboxes — one per emulated device:
        │      • cas_drive  (port $FF bit-7 ← byte stream from firmware)
        │      • fdc_drive  (WD1791 register file emulation; the
        │                    firmware-side answers sector R/W requests)
        │      • hdv_drive  (TRS-HD register file emulation)
        │      Each mailbox = sector buffer (BRAM) + cmd/status regs
        │
        └──→ OSD overlay generator (~600 LUT + char ROM reuse)
               • Composites a 64 × 16 text plane over video_controller
                 output; CPU writes a 1 KB BRAM with chars+attrs
               • Toggle button: S1 (currently the reset, swap to S2-long
                 press for OSD; S2 short-press stays as Enter)
```

The Z80 (T80) sees:
- Port `$FF` read → cassette bit-7 from `cas_drive`
- Memory-mapped `$37E0–$37EF` → WD1791 register façade in `fdc_drive`
- Memory-mapped hard-disk ports (`$C8–$CF`) → TRS-HD façade in `hdv_drive`

PicoRV32 runs an event loop that polls each mailbox for pending I/O
and handles it via FatFs reads/writes plus per-format
serialise/deserialise routines.

### Why SDRAM, why flash

User selected: firmware lives in SDRAM, sourced from the unused area
of the onboard 4 MB SPI flash. Flow at power-on:

1. Gowin loads bitstream from flash at offset 0.
2. FPGA out of reset → boot ROM (BRAM, ~4 KB) starts on PicoRV32.
3. Boot ROM init's SDRAM controller (precharge, mode register, refresh).
4. Boot ROM reads firmware from flash user-data partition (e.g.,
   offset 0x100000) into SDRAM via the post-boot SPI flash interface.
5. Boot ROM jumps to SDRAM entry point; FatFs world starts.

Firmware budget: ~64 KB code + 16 KB heap fits in any practical SDRAM
configuration. Flash budget: bitstream ~1 MB + firmware 64 KB ≈ 1.1 MB
used; ~2.9 MB free.

## Components

### RTL (new modules)

| Module | Purpose | LUT (est.) | BRAM |
|---|---|---|---|
| `rtl/common/cpu/picorv32/picorv32.v` | Vendor PicoRV32 (small config: no muldiv, no barrel-shift; ENABLE_REGS_16_31=0 if tight) | ~1 000 | — |
| `rtl/common/soc/boot_rom.vhd` | 4 KB BRAM ROM with reset stub. Init'd from `boot.bin` produced by riscv-gcc. | ~50 | 2 |
| `rtl/common/soc/picorv_bus.vhd` | Simple 32-bit bus mux: ROM / SDRAM / flash SPI / peripherals | ~200 | — |
| `rtl/common/soc/sdram_ctrl.vhd` | Gowin/open-source SDR SDRAM controller. Single-issue, no burst initially. | ~600 | — |
| `rtl/common/soc/flash_spi.vhd` | Read-only SPI flash interface (post-boot, re-uses bitstream pins) | ~200 | — |
| `rtl/common/sd/sd_spi.vhd` | SD-card SPI: init + CMD17 read + CMD24 write + status. mmio-mapped. | ~300 | 1 (512 B sector FIFO) |
| `rtl/common/peripherals/cas_drive.vhd` | Cassette byte-stream → port `$FF` bit-7 (read), and bit-1 capture (write) for CSAVE | ~150 | 1 (1 KB ring FIFO) |
| `rtl/common/peripherals/fdc_wd1791.vhd` | WD1791 register file + command FSM. Sector buffer mailbox to firmware. | ~700 | 2 (sector + dir buffers) |
| `rtl/common/peripherals/hdc_trs_hd.vhd` | TRS-HD register façade. Same mailbox pattern. | ~400 | 1 |
| `rtl/common/video/osd_overlay.vhd` | 64×16 text plane over video, composited in `video_controller` | ~500 | 2 (text plane + attr) |
| `rtl/common/soc/mailbox.vhd` | Generic mailbox primitive (used by cas/fdc/hdc) | ~80 | — |

**RTL LUT total: ~4 180.** With register-balance and synthesis
optimisation expect 3 200–4 500.

### Firmware (new repo subtree)

| File | Purpose | Approx. size |
|---|---|---|
| `firmware/boot/boot.S` | Reset stub, SDRAM init handshake, flash → SDRAM copy, jump to `main` | ~1 KB |
| `firmware/main.c` | Event loop, mailbox dispatch, OSD state machine | ~6 KB |
| `firmware/fatfs/` | FatFs r0.15a, FF_TINY = 0 (since we have SDRAM), FF_USE_LFN = 1 | ~14 KB |
| `firmware/drivers/sd_spi.c` | FatFs disk I/O layer talking to `sd_spi` mmio | ~1 KB |
| `firmware/drivers/cas.c` | .CAS load/save: byte stream ↔ FatFs file ↔ `cas_drive` ring FIFO | ~1.5 KB |
| `firmware/drivers/jv1.c` | JV1 sector R/W, fixed 35 trk × 10 sec × 256 B | ~1.5 KB |
| `firmware/drivers/jv3.c` | JV3 header-driven sector R/W, mixed density support | ~3 KB |
| `firmware/drivers/dmk.c` | DMK track-level R/W with IDAM/CRC, double-sided | ~4 KB |
| `firmware/drivers/hdv.c` | HDV linear sector R/W with optional 256 B header skip | ~1 KB |
| `firmware/osd/menu.c` | Directory iteration, scroll/select, mount/unmount, rename, delete | ~3 KB |
| `firmware/osd/glyph.c` | Glyph blitting into `osd_overlay` text plane | ~1 KB |

**Firmware: ~37 KB code + ~16 KB heap.** Well within 8 MB SDRAM.

### Toolchain addition

- **riscv-none-elf-gcc** (or any RV32IM cross — actually RV32I since
  we disable muldiv in PicoRV32 to save LUTs).
- `firmware/Makefile` produces `firmware.bin`.
- Top-level `Makefile` gains:
  - `make firmware` → builds `firmware.bin`
  - `make boot` → compiles `boot.S` + linker stub into the BRAM
    `boot_rom.vhd` (Python `bin2vhd.py` similar to existing `rom2vhd.py`)
  - `make tn20k` → also incorporates `firmware.bin` into the .fs user
    partition via Gowin's user-data feature (or a Python step that
    splices it at offset 0x100000 of the flash image).

## Phasing

Eight phases. Each is independently verifiable on hardware before the
next starts. Stop the train at any phase if priorities shift.

### Phase A — SDRAM bring-up (no CPU yet)
Standalone SDRAM controller + a small RTL test harness (counter writes
pattern, reader compares). Verify by a status LED that lights when
1 M reads match writes. ~600 LUT, ~1 day.

### Phase B — PicoRV32 hello world (BRAM-only)
Synthesize PicoRV32, boot ROM, bus, single mmio GPIO. Firmware: blink
LEDs from C. Proves toolchain + bus + reset stub. No SDRAM yet.
~1 050 LUT cumulative.

### Phase C — SDRAM-resident firmware
Add the flash SPI reader + boot-stub copy. PicoRV32 now runs from SDRAM
with the same blink-loop. Verifies the boot path that will carry FatFs.
~1 850 LUT cumulative.

### Phase D — SD over SPI + raw block read/write
Add `sd_spi.vhd` mmio. Firmware does CMD0/CMD8/ACMD41/CMD16, then
CMD17/CMD24. Verifies an SD card responds. Status to LEDs +
optional UART (if a USB-UART can be enabled on a spare pin).
~2 200 LUT cumulative.

### Phase E — FatFs read+write
Drop FatFs r0.15a into `firmware/fatfs/`. Wire disk-IO layer to
`sd_spi`. Test program: open existing `HELLO.TXT`, append a byte,
close. Verify on the host by re-reading the card. No emulator
integration yet.
~2 200 LUT cumulative (firmware only growing).

### Phase F — Cassette emulation (replaces old plan)
Build `cas_drive.vhd` and `firmware/drivers/cas.c`. CLOAD reads from
the mounted `.CAS`; CSAVE captures port `$FF` writes into a
firmware-side buffer that flushes to a new `.CAS` file on the SD.
First end-to-end FS use. Pick a single hardcoded filename
(`AUTOLOAD.CAS`) at first; OSD picker waits for Phase H.
~2 350 LUT cumulative.

### Phase G — Floppy + HDV
Build `fdc_wd1791.vhd` (the big one — register file + command FSM +
sector buffer mailbox) and `hdc_trs_hd.vhd`. Firmware drivers for JV1
first, then JV3, then DMK; HDV last. Validate each format by booting
a known disk image (e.g., TRSDOS 2.3 on JV1, NEWDOS80 on JV3, an LDOS
DMK, an LDOS HDV). Hardcode filenames until OSD.
~3 450 LUT cumulative.

### Phase H — OSD
Build `osd_overlay.vhd` and the firmware menu. S2-long-press toggles
the OSD; arrow keys navigate; Enter mounts the selected image into
the appropriate emulated drive (CAS / floppy 0–3 / HD 0–1). Delete /
rename via menu actions. Save mount selections to a small config file
on the SD so the box reboots into the last selection.
~3 950 LUT cumulative — final.

## Critical files (full list)

| File | Status | Notes |
|---|---|---|
| `rtl/common/cpu/picorv32/picorv32.v` | **new** (vendor) | Pull from Clifford Wolf upstream; vendor under `third_party/picorv32/` and symlink |
| `rtl/common/soc/boot_rom.vhd` | **new** | Initialised from `firmware/boot/boot.bin` via `tools/bin2vhd.py` |
| `rtl/common/soc/picorv_bus.vhd` | **new** | 32-bit bus + decoder |
| `rtl/common/soc/sdram_ctrl.vhd` | **new** | SDR SDRAM controller; consider porting nand2mario's MiSTer-Nano controller |
| `rtl/common/soc/flash_spi.vhd` | **new** | Post-boot SPI flash reader (reuses bitstream MOSI/MISO/SCLK/CS pins) |
| `rtl/common/soc/mailbox.vhd` | **new** | Generic mailbox primitive |
| `rtl/common/sd/sd_spi.vhd` | **new** | SD card SPI controller, mmio'd |
| `rtl/common/peripherals/cas_drive.vhd` | **new** | Cassette R/W façade for port `$FF` |
| `rtl/common/peripherals/fdc_wd1791.vhd` | **new** | WD1791 register file + command FSM |
| `rtl/common/peripherals/hdc_trs_hd.vhd` | **new** | TRS-HD register façade |
| `rtl/common/video/osd_overlay.vhd` | **new** | Text overlay plane |
| `rtl/common/video/video_controller.vhd` | **modify** | Composite OSD plane into output |
| `rtl/common/trs80_top.vhd` | **modify** | Instantiate peripherals, route ports/mem ranges, surface SDRAM/flash/SD/OSD pins |
| `rtl/targets/tang_nano_20k/nano80_tn20k.vhd` | **modify** | Wire SD (PIN80–85), SDRAM (internal SiP pins per Gowin SDK), flash SPI pins, OSD button mapping |
| `rtl/targets/tang_nano_20k/nano80.cst` | **modify** | Uncomment SD lines (125–134); add SDRAM and user-flash pin constraints |
| `firmware/**` | **new** | Entire subtree; FatFs vendored under `firmware/fatfs/` |
| `tools/bin2vhd.py` | **new** | Mirror of existing `rom2vhd.py` for boot ROM |
| `Makefile` | **modify** | Add `firmware`, `boot` targets; chain `tn20k` to splice firmware into .fs |
| `sim/Makefile` | **modify** | Add all new RTL files to `RTL_SRC` |
| `docs/architecture.md` | **modify** | Add SoC section: PicoRV32, SDRAM, flash, mailboxes |
| `docs/plan-cassette-from-sd.md` | **delete** | Superseded by this plan |

## Resource budget summary

| Resource | Used now (est.) | Added by this plan | Total | Capacity | Headroom |
|---|---|---|---|---|---|
| LUT4 | ~7 000 | ~3 500 | ~10 500 | 20 736 | ~10 000 (50%) |
| BRAM (KB) | ~70 | ~22 | ~92 | ~103 | ~10 |
| SDRAM (MB) | 0 | ~0.1 in use, 8 available | 0.1 / 8 | 8 | ~8 |
| Flash (MB) | ~1 (bitstream) | ~0.06 (firmware) | ~1.1 | 4 | ~2.9 |
| External pins | many | 4 (SD only — SDRAM and flash are internal SiP) | — | — | — |

BRAM headroom is the tightest. If `fdc_wd1791` or `osd_overlay`
end up larger than estimated, we drop the dir-buffer BRAM from
`fdc_wd1791` (firmware can re-read from SD) or compress glyph storage.

## Verification (end-to-end after Phase H)

1. Power-on with a FAT32 SD inserted, no images present →
   OSD opens to an empty-directory message after boot.
2. Insert SD with `AUTOLOAD.CAS`, `LDOS.DMK`, and `LDOS.HDV` →
   OSD lists three files; arrow + Enter mounts `LDOS.DMK` into
   drive 0 and `LDOS.HDV` into HD 0; emulator boots LDOS.
3. From LDOS, format a new floppy image: firmware creates
   `WORK.DMK` on SD via FatFs `f_open`/`f_write`; LDOS formats it;
   FORMAT.CMD completes.
4. From LDOS, copy a file to the work disk and verify the host
   sees it on the SD after a clean power-off.
5. From the OSD: delete `WORK.DMK`, rename `LDOS.DMK` to
   `BOOT.DMK`, mount, reboot Z80 — boots from the renamed disk.
6. `make sim` still passes (peripherals are FPGA-only; sim
   bypasses them with stub modules).
7. Resource report: `tn20k.log` shows LUT < 12 000, BRAM ≤ 46.

## Out of scope (deferred or rejected)

- **SD 4-bit SDIO mode** — SPI at 25 MHz is ~3 MB/s, 5× faster than
  the fastest TRS-80 storage. SDIO would be more LUTs for no gain.
- **NTSC/PAL composite OSD** — overlay is HDMI-only; HDMI is our
  only video output.
- **Real-time clock for FAT timestamps** — files written by the
  firmware get the FatFs default 1980-01-01 stamp. Acceptable; an
  RTC is a separate plan.
- **Network filesystem mounting** — out of scope; flash + SD only.
- **Disk write protection per-image** — file is RW if FatFs opens
  it RW. Per-image WP can be a metadata file (e.g., `LDOS.DMK.ro`)
  added later if desired.
- **Bitstream multi-boot (golden + user image)** — out of scope;
  one bitstream + appended firmware in the same flash device.

## Open questions to resolve during execution (not blocking the plan)

- **Resolved 2026-05-29:** SDRAM controller = nand2mario's MiSTer-Nano
  port (Apache-2.0 SystemVerilog, proven on Tang Nano 20k in
  NES/SNES/Genesis emulator builds). Single-issue, no burst initially.
- **Resolved 2026-05-29:** OSD button = S2 short-press. S2 is no longer
  the Enter shim (removed in the same commit); S1 still drives reset.
- WD1791 INTRQ delivery to the Z80 — does Model 1 wire it to NMI or
  poll-only? Confirm before Phase G against the M1 Expansion
  Interface schematic.

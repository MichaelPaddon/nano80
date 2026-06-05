# nano80 — Floppy (WD1791) interface contract

Phase G, Slice 0/1. Defines the two interfaces the floppy subsystem is built
against: the **Z80-facing WD179x register façade** and the **PicoRV32 ↔ FDC
mailbox**. Validated against the NEWDOS/80 sssd JV1 boot disk
(`NEWDOS_80sssd_jv1.DSK`, 80 trk × 10 sec × 256 B; boot sector drives
`$37EC`/`$37E1`/`$37EF` and polls status; directory on track 17).

TRS-80 **Model 1**. One WD1791 façade serves **all 4 drives** (real hardware:
one controller, drive picked by the select latch). Firmware holds 4 mounted
image handles. OSD drive 1–4 → DOS drive 0–3. Read-only first (Slices 0–3);
write is Slice 4.

## 1. Z80-facing registers (memory-mapped, decoded in trs80_top iostub)

| Addr | Access | Meaning |
|------|--------|---------|
| `$37E0–$37E3` | write | Drive-select / control latch (A1:A0 ignored — whole range) |
| `$37E0` | read | Interrupt-status latch: bit 7 = FDC INTRQ pending |
| `$37EC` | write / read | WD179x **command** / **status** |
| `$37ED` | r/w | Track register |
| `$37EE` | r/w | Sector register |
| `$37EF` | r/w | Data register |

Drive-select latch write bits (Model 1 convention):
- bits 0–3: select drive 0–3 (one-hot; boot writes `0x01` = drive 0)
- bit 4: side select (0 for this single-sided disk)
- bit 6: (Doubler density select — ignored in SD/JV1)
- others: ignored for now

## 2. WD179x status register (`$37EC` read)

| bit | Type I (seek) | Type II/III (read/write) |
|-----|---------------|--------------------------|
| 0 | BUSY | BUSY |
| 1 | INDEX | DRQ |
| 2 | TRACK 0 | LOST DATA |
| 3 | CRC ERROR | CRC ERROR |
| 4 | SEEK ERROR | RECORD NOT FOUND |
| 5 | HEAD LOADED | RECORD TYPE (1 = directory/deleted DAM) |
| 6 | WRITE PROTECT | WRITE PROTECT |
| 7 | NOT READY | NOT READY |

## 3. Commands implemented in Slice 0/1 (read path, poll-only)

- **Type I** — Restore (→ track 0), Seek, Step / Step-in / Step-out: update the
  track register, set TRACK 0 when at 0, clear BUSY + set INTRQ when done.
  (Stepping is virtual — no media; "seek" just sets the track register.)
- **Type II** — Read Sector (single record): fetch the sector from firmware,
  then stream 256 bytes out `$37EF` with DRQ. Set RECORD TYPE from the DAM.
- Deferred: Write Sector, Read Address, Read/Write Track, multi-record, Force
  Interrupt side effects beyond aborting BUSY.

Because the whole sector is pre-staged in BRAM before streaming, DRQ can be
raised immediately per byte — no Z80 WAIT-state injection needed for boot.
Period-correct timing injection is a later, optional refinement.

## 4. PicoRV32 ↔ FDC mailbox (new mmio block, base `0x0006_0000`)

| Offset | Access (firmware) | Contents |
|--------|-------------------|----------|
| `0x00` REQUEST | read | bit0 = valid, bit1 = is_write, bits[3:2] = drive, bit4 = side, bits[15:8] = track, bits[23:16] = sector |
| `0x04` RESPONSE | write | bit0 = ack (pulse), bits[2:1] = status (0 ok, 1 RNF, 2 CRC), bit3 = record_type (DAM: 1 = directory), bit4 = write_protect |
| `0x08` CONTROL/STATUS | read | bit0 = selected drive valid, bits[2:1] = selected drive, motor/ready bits as needed |
| `0x1000–0x10FF` SECTOR BUF | r/w | 256-byte sector buffer (BRAM window): firmware fills on read, drains on write |

### Read-sector handshake
1. Z80: select drive (`$37E1`), Type I seek, set sector reg (`$37EE`), issue
   Read Sector (`$37EC`).
2. FSM: set BUSY; latch `{drive, track(reg), side, sector(reg), is_write=0}`
   into REQUEST; set valid.
3. Firmware: poll REQUEST.valid → read fields → call format driver → f_lseek +
   f_read 256 B into SECTOR BUF → write RESPONSE `{ack, status, record_type}`.
4. FSM: on ack, clear valid; stream SECTOR BUF → data register with DRQ as the
   Z80 reads `$37EF`.
5. FSM: on last byte, clear BUSY, set INTRQ, set RECORD TYPE in status.

If RESPONSE.status = RNF, the FSM sets RECORD NOT FOUND and skips streaming.

## 5. JV1 format driver (firmware/drivers/jv1.c) — Slice 1

JV1 = raw sectors, no header. Fixed geometry, single density, single sided:
- `SECTORS_PER_TRACK = 10`, `SECTOR_SIZE = 256`, sectors numbered 0–9.
- `offset = (track * 10 + sector) * 256`.
- bounds: `offset + 256 > filesize` → RECORD NOT FOUND.
- **record_type / DAM:** `track == 17` → directory DAM (RECORD TYPE = 1);
  all other tracks → normal. (xtrs JV1 convention; lets the DOS find the dir.)
- read: `f_lseek(fp, offset); f_read(fp, sectorbuf, 256)`.

Auto-detection (later, Slice 5): DMK by its 16-byte header, JV3 by its
sector-map header, else raw → JV1.

## 6. Build wiring (mirrors the cassette peripheral)

- `rtl/common/peripherals/fdc_wd1791.vhd` — register façade + command FSM +
  sector-buffer mailbox (the WD179x FSM; the "big one").
- `rtl/common/soc/picorv_bus.vhd` — add `sel_fdc` at `0x0006_xxxx`, fan out
  fdc_sel/we/addr/wdata/rdata, extend mem_ready + read mux.
- `rtl/common/trs80_top.vhd` — decode `$37E0/$37EC–$37EF` in the iostub range,
  route reads/writes to the FDC façade (Z80 clock domain).
- `rtl/targets/tang_nano_20k/nano80_tn20k.vhd` — instantiate `u_fdc`, wire its
  PicoRV32 port to picorv_bus and its Z80 port into trs80_top.
- `firmware/fdc.c` / `fdc.h` — mailbox driver: poll REQUEST, dispatch to format
  driver, fill SECTOR BUF, write RESPONSE.
- `firmware/drivers/jv1.c` — the mapping above.
- `firmware/main.c` — call `fdc_service()` in the event loop (alongside
  `cas_pump_byte`); hardcode-mount the JV1 image to drive 0 until OSD (Slice 5).

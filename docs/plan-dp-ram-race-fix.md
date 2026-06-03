# Plan: eliminate dp_ram same-cycle write/read race

> **CLOSED, NO ACTION (2026-05-31).** A diagnostic test pattern fed
> directly to the HDMI core showed the artifacts persisted with a
> *synthetic* VRAM source bypassing dp_ram entirely, and persisted again
> with a synthetic char ROM bypassing rom_charset. The actual cause was
> yosys+ghdl synthesising `scaled_x mod 6` (and friends) into a wide
> reducer that returned deterministically wrong values at rare bit
> transitions. Fix: replace `mod N` / `/N` for non-power-of-2 N with
> counter-based state in `rtl/common/video/video_controller.vhd` and
> `rtl/common/video/crt_effect.vhd`. dp_ram is correct as written; the
> "acceptable for CRT scanout" comment in `rtl/common/memory/dp_ram.vhd`
> stands and was never the source of the artifacts. The plan below is
> kept for historical context.

---

Pixel-wide HDMI artifacts remain visible after the video-pipeline and
SDC fixes. The dp_ram (1 KB VRAM, true dual-port BRAM) is the
suspected source: when port A (CPU) writes a cell on the same pix_clk
edge that port B (video) reads it, the BRAM output carries a
transient that survives unsmoothed onto HDMI. The original dp_ram
comment called this "acceptable for a CRT scanout" — explicitly
anticipating the artifact and accepting it for analog displays only.

## Confirmed symptoms

- Single bright/dark pixel at the cursor position while the cursor
  blinks (cursor toggle = repeated writes to one VRAM cell).
- Same at the asterisk position(s) during CLOAD / SYSTEM (asterisks
  blink → repeated writes).
- "Negative" 1-pixel ghosting at adjacent-cell boundaries in dense
  block graphics (Defense Command) — *mostly* resolved by the
  vram_data_s1 pipeline alignment fix (commit `0a49145`); residual
  may also be this race when CPU stores to RAM near the screen edge.

## Diagnostic prerequisite

Before any structural change, confirm the race is the cause of the
*specific* artifacts the user is still seeing. There is also a class
of artifacts visible in static-no-writes regions (e.g. "between MEM
and SIZE" on the boot screen) that *cannot* be the race — no writes
are happening there. Those need a separate investigation.

Quick discriminator: enter a tight Z80 NOP loop (or hold reset on the
keyboard input so the cursor blink stops). Does the artifact at the
cursor / asterisk position go away? If yes → race confirmed. If no →
other source.

## Approaches considered

### A. Drain writes during HBLANK (write-FIFO)
Buffer port-A writes in a small FIFO during HACTIVE; flush to BRAM
during HBLANK (370 idle pix_clk cycles per line — plenty). Z80 reads
through port A consult the FIFO first to see writes that haven't
landed yet.
- Eliminates the race deterministically (BRAM never sees simultaneous
  write + read).
- Cost: ~100–200 LUTs (FIFO + read-merge comparator).
- Adds 1–N pix_clk write latency from CPU perspective (worst case
  one scanline = ~22 µs). Z80 doesn't notice — its own read path
  bypasses via the FIFO merge.
- Most invasive of the options.

### B. Replace inferred BSRAM with explicit Gowin `DPB` primitive in `WRITE_THROUGH` mode
Wrap the vendor primitive with a portable VHDL shim. `WRITE_THROUGH`
forwards `a_din` to port B on a same-address conflict so the read
returns the new byte deterministically — no transient. **Recommended**.
- Cost: one wrapper file; current `dp_ram.vhd` becomes a thin
  selector (generic) between the inferred TDP and the primitive
  instantiation.
- Hardware-defined semantics — no yosys inference uncertainty.
- Vendor lock to Gowin, but isolated to a single file; a
  non-Gowin target keeps the current inferred-TDP fallback.

### C. Defer the video BRAM read by 1 pix_clk on `cpu_clk_en` pulses
Skip the video read for the pix_clk cycle that coincides with the CPU
clock-enable; hold the previous b_dout value through that cycle.
- Trivial change (one hold register, one enable).
- *Not actually a fix*: just relocates the 1-pixel ghost to a
  scan-phase-dependent position. Visible artifact remains, just
  shifted. Rejected.

### D. Mirror VRAM into two BSRAMs
Already explored mentally — both BSRAMs face the same race because
each still has the simultaneous-write/read pattern between its own A
and B ports. Rejected.

## Phasing

### Phase 1 — Diagnostic (small, do first)
Verify the race is the *whole* story for the cursor/asterisk artifacts.
- Drive a keyboard from the host where Shift is held continuously
  (suppresses cursor blink at READY) and observe.
- Or: temporarily patch out the cursor-blink VRAM write in the L2
  ROM image (one byte change, easy to revert).
- Decision point: if cursor-position artifact disappears → confirm
  Option B. If it persists → race isn't the cause; defer Phase 2.

### Phase 2 — Option B implementation (~1 day)
- New file `rtl/targets/tang_nano_20k/dp_ram_gw.vhd` instantiating
  Gowin `DPB` with `WRITE_MODE_A = "11"` (WRITE_THROUGH) and
  `READ_MODE_*` set to bypass-on-conflict.
- Convert `rtl/common/memory/dp_ram.vhd` to a generic `BACKEND :
  string := "INFER"` switch. Default keeps current inferred TDP for
  portability; tn20k overrides to `"GOWIN_DPB_WT"`.
- Verify yosys still maps everything to a single BSRAM block (LUT
  delta should be ~0).

### Phase 3 — Verification (~30 min)
- Boot. Observe cursor at READY — no blinking pixel ghost.
- CLOAD AUTOLOAD.CAS. Watch asterisks: no leakage into adjacent
  cells through blink cycles.
- Run Defense Command. No 1-pixel artifacts during dense play.
- Diff `make tn20k` resource report against the pre-fix build:
  expected zero BSRAM change, ≤ ~50 LUT delta.

### Phase 4 (deferred) — Separate static-region artifact investigation
If artifacts persist in regions with no CPU writes (the "between MEM
and SIZE" symptom), this plan does not address them. Likely
candidates to investigate then:
- Z80 reads from VRAM disturbing the BRAM port-A read register
- Yosys packing VRAM into a 2K × 9 BSRAM with 2 cells per word
  (write to cell N could disturb cell N±1)
- HDMI TMDS encoding artifact at saturated white→black transitions

Start by inspecting the json output to confirm the BSRAM mode and
width yosys actually chose. If it's 2K × 9 with two cells per word,
force a different mapping via a `(* ram_style = "block" *)` attribute
or by widening the VRAM to 16 bits with bit padding.

## Out of scope
- Phase 4 (separate root cause) — call it out, but do not implement
  speculatively as part of this plan.
- The cassette-write direction (CSAVE) deferred from Phase F.
- The OSD overlay (Phase H from the cassette/SD plan).

## Critical files

| File | Change |
|---|---|
| `rtl/common/memory/dp_ram.vhd` | Add `BACKEND` generic; keep current behaviour as `"INFER"` default. |
| `rtl/targets/tang_nano_20k/dp_ram_gw.vhd` | **new** — Gowin `DPB` primitive wrapper with `WRITE_THROUGH`. |
| `rtl/common/trs80_top.vhd` | Pass `BACKEND => "GOWIN_DPB_WT"` to its `dp_ram` instance (one-line generic map addition). |
| `docs/architecture.md` | One-sentence note in the video / VRAM section pointing at this plan. |

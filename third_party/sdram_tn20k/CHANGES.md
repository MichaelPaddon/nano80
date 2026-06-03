# Local vendoring notes — sdram_tn20k

Vendored from upstream `nand2mario/sdram-tang-nano-20k` for the
nano80 project's Phase A SDRAM bring-up and later FatFs/firmware
support.

## Upstream

- Repository: https://github.com/nand2mario/sdram-tang-nano-20k
- License: Apache-2.0 (preserved in `LICENSE`)

## Why this core was chosen

The Tang Nano 20K carries a GW2AR-LV18 SiP with an embedded 64-Mbit
SDRAM die (32-bit wide, 2K rows × 256 cols × 4 banks = 8 MB total).
This is the single-port, byte-oriented version of nand2mario's SDRAM
controller — the same author also maintains the multi-port NES
variant in `nestang`, but that one is GPL-3.0 and would force a
project-wide license change. This standalone repo is Apache-2.0 and
the smaller / cleaner of the two.

Single-port suits us fine: PicoRV32 is the only client at first; if
the Z80/HDMI path ever needs SDRAM access we add a small arbiter in
front. No burst; data_ready / busy handshake; 4-cycle read latency.

## Integration status (2026-05-29)

- **Phase A — SDRAM bring-up**: in progress. Phase A integrates the
  controller into the existing `nano80_tn20k` top, drives a small
  VHDL test FSM, and lights LED2 (pass) / LED3 (fail).
- Magic SiP port names (`O_sdram_*`, `IO_sdram_dq`) recognised
  natively by apicula's chipdb for GW2A-18C — no `IO_LOC` entries
  needed in `nano80.cst`.
- PLL: a dedicated `pll_27_to_sdram65.vhd` generates a 64.8 MHz
  clock plus a 180°-phase-shifted twin on `CLKOUTP` for `SDRAM_CLK`.

## Local patches

None. Vendored verbatim.

Files removed from the upstream tree:
- `src/sdram_top.v` — kept here as reference but NOT included in the
  synthesis path; it's a self-contained demo whose UART print logic
  pulls in `print.v` and `uart_tx_V2.v`, and whose top-level entity
  would collide with our own.
- `src/print.v`, `src/uart_tx_V2.v` — UART/printf, used only by the
  demo top.

The .gao (Gowin analyzer debug) and .cst (the demo's own constraints)
files were not vendored.

## Files in synthesis path

| File | Role |
|---|---|
| `src/sdram.v` | The controller. Single-port byte-oriented; needs `clk`, 180°-shifted `clk_sdram`, `rd`/`wr`/`refresh` pulses, 23-bit byte addr, 8-bit din/dout |
| `src/sdram_top.v` | **NOT** in synth path — local copy of upstream demo. Carried for reference only. |

`Makefile` glob `find third_party -name '*.v'` will pick up both;
`sdram_top.v` is harmless because nothing instantiates it (yosys
strips unused modules).

## Module port summary

```verilog
module sdram #(
    parameter FREQ = 64_800_000,   // Hz; max 66.7 MHz with these timings
    parameter DATA_WIDTH = 32,     // 4 bytes per SDRAM word
    parameter ROW_WIDTH  = 11,     // 2K rows
    parameter COL_WIDTH  = 8,      // 256 words per row
    parameter BANK_WIDTH = 2       // 4 banks
)(
    // SDRAM SiP signals (magic names — apicula auto-locates pins)
    inout  [31:0] SDRAM_DQ,
    output [10:0] SDRAM_A,
    output [1:0]  SDRAM_BA,
    output        SDRAM_nCS, nWE, nRAS, nCAS, CLK, CKE,
    output [3:0]  SDRAM_DQM,

    // Logic side
    input         clk,
    input         clk_sdram,   // 180°-shifted, drives SDRAM_CLK
    input         resetn,
    input         rd, wr, refresh,  // pulses
    input  [22:0] addr,        // byte address (8 MB)
    input  [7:0]  din,
    output [7:0]  dout,        // available 4 clk after rd=1
    output [31:0] dout32,      // full 32-bit word
    output        data_ready,  // pulse: dout/dout32 valid
    output        busy         // 0 = ready for next command
);
```

## Refresh constraint

4096 refresh cycles per 64 ms → `refresh` must pulse at least once
per ~15 µs. The Phase A test FSM tracks this with a counter; the
later firmware path can either drive it explicitly or piggyback on
idle cycles (the upstream demo shows both styles).

# Local vendoring notes — picorv32

Vendored from upstream `YosysHQ/picorv32` for the nano80 project's
Phase B onwards: SoC for SD-card/FatFs/OSD firmware.

## Upstream

- Repository: https://github.com/YosysHQ/picorv32
- License: ISC (preserved in `COPYING`) — MIT-compatible
- Author: Claire Xenia Wolf

## Why this CPU was chosen

Plan called for a "small soft CPU" to host FatFs and the OSD firmware.
PicoRV32 is the natural fit:

- Single-file Verilog (3 kLOC), no external dependencies.
- RV32I (RV32IMC optionally) — minimum LUT footprint when M/C are
  disabled, matching plan target of ~1 kLUT.
- Memory-mapped bus interface clean enough to drop straight into a
  small RTL bus mux.
- Battle-tested; runs Linux when configured with M/A/F (we won't
  enable those).
- ISC license — clean fit alongside the project's MIT licence and
  the Apache-2.0 vendored RTL.

## Configuration we will use

Targeted parameters (set at instantiation, not in the vendored file):

| Parameter | Value | Reason |
|---|---|---|
| `ENABLE_COUNTERS` | `0` | We don't need cycle/instret CSRs in firmware. |
| `ENABLE_COUNTERS64` | `0` | Same. |
| `ENABLE_REGS_16_31` | `1` | Keep x16..x31 — calling-convention compliance. |
| `ENABLE_REGS_DUALPORT` | `1` | Saves wait cycles on reg-reg ops. |
| `LATCHED_MEM_RDATA` | `0` | We provide registered ready/valid. |
| `TWO_STAGE_SHIFT` | `1` | Faster shifts, cheap. |
| `BARREL_SHIFTER` | `0` | Saves LUTs; shifts are rare in our firmware. |
| `TWO_CYCLE_COMPARE` | `0` | One-cycle compare; small. |
| `TWO_CYCLE_ALU` | `0` | Same. |
| `COMPRESSED_ISA` | `0` | RV32IC saves code-size but adds decode LUTs. |
| `CATCH_MISALIGN` | `0` | Firmware is alignment-correct. |
| `CATCH_ILLINSN` | `0` | No illegal instructions in production firmware. |
| `ENABLE_PCPI` | `0` | No custom coprocessor. |
| `ENABLE_MUL` | `0` | We don't need multiply. |
| `ENABLE_FAST_MUL` | `0` | Same. |
| `ENABLE_DIV` | `0` | We don't need divide. |
| `ENABLE_IRQ` | `0` | Polled I/O; no interrupts. |
| `ENABLE_IRQ_QREGS` | `0` | Same. |
| `ENABLE_IRQ_TIMER` | `0` | Same. |
| `ENABLE_TRACE` | `0` | No trace port. |
| `REGS_INIT_ZERO` | `1` | Deterministic boot. |
| `PROGADDR_RESET` | `32'h0000_0000` | Boot ROM at address 0. |
| `PROGADDR_IRQ` | unused | IRQ disabled. |
| `STACKADDR` | linker-managed | We'll point sp at boot RAM top. |

This minimum config should hit the ~1 000 LUT estimate from the plan.

## Local patches

None. Vendored verbatim.

## Files in synthesis path

| File | Role |
|---|---|
| `rtl/picorv32.v` | The CPU. Contains module `picorv32` and a number of optional helpers (`picorv32_axi`, `picorv32_pcpi_*`, etc.). Yosys strips the unused helpers automatically. |

`Makefile`'s glob `find third_party -name '*.v'` picks this up
automatically. No build infrastructure changes required.

## Toolchain

Phase B and onward firmware is built with `gcc-riscv64-unknown-elf`
(Debian package — newlib + GCC for bare-metal RV32/RV64). Compile
with `-march=rv32i -mabi=ilp32 -nostdlib -nostartfiles` for the
PicoRV32 RV32I bare-metal target.

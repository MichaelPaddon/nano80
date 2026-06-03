# USB-A keyboard host breakout for nano80

A small 20 × 31 mm 2-layer breadboard-pluggable breakout PCB that
gives a Tang Nano 20k a USB-A receptacle for a host-mode keyboard.
Plugs into a breadboard via a 1×4 male header on its bottom edge.
The USB-A receptacle sits at the top edge with its cable mouth
overhanging the board by ~1 mm so the plug enters cleanly from
outside the board outline. Includes ESD protection, host-mode
pull-downs, VBUS bulk + bypass capacitance, a polyfuse, and
source-series resistors for edge shaping.


## Header pinout (bottom edge, left → right)

```
       cable ▲
   ╔═════════════════════╗  ← USB-A mouth overhangs top edge ~1 mm
   ╠═════════════════════╣
   │ ●  J1 body  ●        │  ← shell-tab PTH (left & right)
   │  ┌──────────────┐    │
   │  │ pad row      │    │  y=12
   │  └──────────────┘    │
   │   R3  U1   R4        │  y=16.5 (rot=-90: D-/D+ flank GND
   │                      │           on U1's NORTH face)
   │         C3           │  y=19.5
   │   C1   F1   C2       │  y=22.5
   │   R1            R2   │  y=25
   │    ●  ●  ●  ●        │  y=28  ← 1×4 male header (breadboard)
   └─────────────────────┘
        V D- D+ G
```

Board is 20 mm wide × 31 mm tall. J1 (USB-A receptacle) is rotated
180° from the default footprint orientation so the body extends
"off" the top edge instead of into the board's interior; the cable
opening points outward.

The cable from this breakout to the Tang Nano 20k:

| Header pin | Signal | Tang Nano 20k header pin | FPGA pin |
|:----------:|:-------|:-------------------------|:---------|
| 1          | +5 V   | **J6.1**                 | — (5 V rail) |
| 2          | D-     | **J5.2**                 | PIN74 (IOT34B, bank 1) |
| 3          | D+     | **J5.3**                 | PIN75 (IOT34A, bank 1) |
| 4          | GND    | **J5.20** (or any GND)   | —        |

Note that VBUS is on J6 and the data pair is on J5, so the cable
spans both headers on the Tang Nano.

**Why these J5 positions** (2026-05-29 reallocation): the original
wiring at J5.10/J5.11 = PIN25/PIN26 (IOB6A/B, bank 5, labelled
LCD_HS/VS in the Sipeed pin diagram) shared bank 5 with the HDMI
TMDS clock pair on PIN33/34. Whenever a real monitor loaded the
TMDS lines, bank-VCCIO noise floated D+ high enough to register a
phantom FS attach, breaking enumeration. PIN74/PIN75 are in bank 1
(top edge of the chip) with no HDMI signals in the bank; the
breakout's R3/R4 = 15 kΩ pull-downs now hold D+/D- cleanly low at
idle regardless of HDMI plug state.

## What's in this directory

```
usb_breakout.kicad_pro            KiCad 9 project file
usb_breakout.kicad_sch            Schematic (flat sheet, global-label connectivity)
usb_breakout.kicad_pcb            PCB (footprints placed, GND pours, edge cuts, silk)
build_pcb.py                      Script that regenerates the .kicad_pcb
build_sch.py                      Script that regenerates the .kicad_sch
gerbers/                          Gerber + drill files (CURRENT STATE — see "Routing" below)
assembly/
  usb_breakout-top-pos.csv        Pick-and-place file (KiCad CSV format)
  usb_breakout-bom.csv            BOM generated from the schematic
```

The schematic uses **global labels at every pin** instead of drawn
wires — KiCad treats matching label names as electrically connected.
Net topology is identical to the PCB's pad-net assignments; verify
with `kicad-cli sch export netlist` if you ever doubt them.

**Pad-net authority**: both scripts (`build_sch.py` and `build_pcb.py`)
encode the same parts list and the same pin → net mapping. If you
change one, change the other to match — there's no automatic sync.
If you start editing the schematic in eeschema or the PCB in pcbnew
GUI, that becomes the new source of truth and the build scripts
should not be re-run without porting changes back.

## Routing — fully wired by `build_pcb.py`

`build_pcb.py` lays every signal track and via, including the data
spines, the VBUS distribution tree, and the two B.Cu jumpers needed
to clear crossings. DRC reports **0 violations, 0 unconnected items**
out of the box. The shipped gerbers in `gerbers/` are fab-ready.

Topology summary (see Phase 17 of the plan file for details):

| Net       | Routing                                                                              |
|-----------|--------------------------------------------------------------------------------------|
| VBUS_IN   | F.Cu L-bend J2.1 → F1.1 hugging y=27 to clear D- dive at x=4.825                    |
| VBUS      | F.Cu trunk at y=20.4 (narrow 0.2 mm to fit between C3.2 south and F1.1 north). Branches up to C3.1 / U1.5, down to C1.1 / C2.1, and straight north on F.Cu to J1.1. |
| D-        | F.Cu tree at y=13.7 north of U1: J1.2 ↘ U1.1 NE, west bus to R3.1, vertical dive to R1.2 with B.Cu hop across VBUS trunk. |
| D+        | B.Cu bus at y=14.0 (avoids same-layer crossing with D-). Surface vias at U1.3, R4.1, and R2.2 tap points; F.Cu only at the final pad approach. |
| D-_HDR    | F.Cu stub + B.Cu jumper at y=26.5 across VBUS_IN's vertical at x=7.875.              |
| D+_HDR    | F.Cu L-bend R2.1 → J2.3                                                              |
| GND       | F.Cu + B.Cu zone pours with ~11 stitching vias                                       |

If you change anything in the placement or net assignments, re-run
`python3 build_pcb.py` and DRC. If iteration leaves clearance issues,
nudge offending points by 0.2–0.5 mm.

To regenerate fab artifacts after a `build_pcb.py` change:

```
kicad-cli pcb export gerbers --output gerbers/ usb_breakout.kicad_pcb
kicad-cli pcb export drill   --output gerbers/ --excellon-units mm usb_breakout.kicad_pcb
kicad-cli pcb export pos --side front --format csv --units mm \
    --output assembly/usb_breakout-top-pos.csv usb_breakout.kicad_pcb
(cd gerbers && 7z a -tzip ../usb_breakout-gerbers.zip ./*)
```

## Caveat: U1 (ESD) footprint pin mapping

The PCB uses a generic SOT-23-6 footprint with these pin assignments
(per the most common USBLC6-2SC6Y datasheet):

| Pin | Net  | Function |
|-----|------|----------|
| 1   | D-   | I/O1 (data line 1 clamp) |
| 2   | GND  |  |
| 3   | D+   | I/O2 (data line 2 clamp) |
| 4   | n/c  | I/O3 — unused on a 2-line USB design |
| 5   | VBUS | Rail clamp reference     |
| 6   | n/c  | I/O4 — unused            |

**If you substitute a different ESD IC (e.g. SP0503BAHT, PRTR5V0U2X,
SRV05-4), verify the pin assignment against that part's datasheet
before fab.** Different SOT-23-6 ESD parts have different I/O / VBUS /
GND pin mappings, and swapping them blindly can short VBUS to a data
line.

## Ordering from JLCPCB (PCB fab + assembly)

For just the bare PCB, any fab house works (PCBWay, OSH Park, etc.) —
2-layer 1.6 mm FR4 with HASL is the default. Cost is ~$5 for 5 boards
plus shipping. The recommended path on this project is **JLCPCB with
SMT + PTH assembly** so you receive boards with everything except the
USB-A receptacle (J1) already populated. Then you only have to solder
six joints on J1 to finish the board.

### Files to upload

| File | What it is |
|------|------------|
| `usb_breakout-gerbers.zip`             | Board manufacture (gerbers + drill) |
| `assembly/usb_breakout-jlcpcb-bom.csv` | Parts list with LCSC part numbers |
| `assembly/usb_breakout-jlcpcb-cpl.csv` | Position + rotation of each placed part |

The BOM and CPL are pre-built in JLCPCB's expected column format —
do not edit unless you change the placement.

### LCSC part numbers in the BOM

Most are pre-filled with stable basic / extended LCSC parts:

| LCSC #  | Part                | Tier (typical)      |
|---------|---------------------|---------------------|
| C28323   | 10 µF 0805 X5R      | Basic (no fee)      |
| C14663   | 100 nF 0603 X7R     | Basic (no fee)      |
| C22809   | 15 kΩ 0603 1% (R3, R4) | Basic (no fee)   |
| C106264  | 500 mA 1206 polyfuse PTTC SMD1206P050TF/15 (F1) | Extended ($3 setup) |
| C2687116 | USBLC6-2SC6 (UMW, SMD SOT-23-6) | Extended ($3 setup) |
| C124378  | 1×4 male pin header 2.54 mm | Extended (PTH)|
| C18077686| USB-A receptacle Bossie BX-TYPE-A-MWC4P | Extended (PTH) |
| 0603WAF240JT5E | 24 Ω 0603 5% UNI-ROYAL (R1, R2) | Basic (no fee) — MPN in LCSC field, parser resolves |

**R1, R2 (24 Ω 0603)** uses the MPN `0603WAF240JT5E` in the
LCSC field. JLCPCB's BOM parser cross-references MPNs to
C-numbers, so this resolves at upload time. ±5% tolerance is
fine for USB-FS source-series (no eye-diagram impact). If the
parser flags it, accept the suggested C-number in the UI.

Same drill if any other LCSC # shows red in JLCPCB's BOM-parser
preview — pick a substitute with the same value / footprint.

**Note on F1 package change**: Phase 19 moved F1 from 1812 to
1206. Reasons: 1206 has more LCSC stock, smaller pads improve
clearance to surrounding components, and the VBUS trunk can run
at its natural 0.4 mm width (instead of Phase 17's 0.2 mm
narrowing to clear the 1812's 3.4 mm-tall pads).

### About J1 (USB-A receptacle)

**J1 is in the BOM as Bossie BX-TYPE-A-MWC4P (LCSC C18077686).**
JLCPCB places and solders it during PCBA — the assembled board
arrives with the USB connector already installed.

The Bossie part's mechanical dimensions were verified against the
Stewart SS-52100-001 footprint our PCB uses:

| Dimension              | Footprint | BX-TYPE-A-MWC4P  |
|------------------------|-----------|-------------------|
| Signal-pin pitch       | 2.5/2.0/2.5 mm | 2.5/2.0/2.5 mm |
| Shell-tab span         | 13.14 mm  | 13.15 ± 0.10 mm  |
| Mounting style         | TH horizontal | TH horizontal |

The 2.5/2.0/2.5 mm signal spacing is the USB-A specification (it's
not a Stewart-specific quirk — most horizontal USB-A receptacles
use it), so most LCSC USB-A horizontals will drop in. Candidates
already verified to have the right pin geometry, in case
C18077686 ever goes out of stock: C404969 (Jing Extension),
C319166 (Korean Hroparts), C2937 (Honghua), C46398 (XKB).

When uploading the BOM, **verify the JLCPCB Assembly Preview** —
J1's silhouette should appear at the top edge of the board with
the mouth flange overhanging by ~1 mm. If the silhouette is
shifted relative to the PCB silkscreen, the chosen part doesn't
match the footprint after all and you should pick a substitute
from the candidates above before placing the order.

### 5-step JLCPCB order workflow

1. jlcpcb.com → Order Now → upload `usb_breakout-gerbers.zip`.
   Default options: 2-layer, 1.6 mm FR4, HASL, green soldermask,
   white silkscreen, 1 oz copper.
2. Scroll to **PCB Assembly** and toggle it ON. Choose **Standard
   PCBA**, **top side only**, tooling holes **Added by JLCPCB**,
   panelisation **By Customer**, quantity **1 board** (your minimum
   PCB quantity is 5, but assembly is per single PCB — they assemble
   one).
3. Inside the assembly settings, **tick the PTH (through-hole)
   option** so J2 (and J1 if added) get soldered.
4. Upload `assembly/usb_breakout-jlcpcb-bom.csv` then
   `assembly/usb_breakout-jlcpcb-cpl.csv`. JLCPCB's BOM parser shows
   each part with its LCSC match; **fix anything red** (out-of-stock
   substitutions). Then review the **Assembly Preview**:
   - All SMT parts present and inside their silkscreen outlines.
   - **U1 (SOT-23-6) pin 1 orientation** — pin 1 of USBLC6-2SC6
     should align with the pad nearest the "1" mark on the
     silkscreen. If it's flipped 180°, set a +180° rotation offset
     in JLCPCB's UI for U1 (a known KiCad ↔ JLCPCB SOT-23-6
     mismatch). All other parts are non-polarised.
   - J2 sits along the bottom edge.
5. Place order. Typical cost: **$18–35** for 5 boards + assembly +
   parts + shipping. Adds one more PTH joint set (6 joints for
   J1) + the LCSC part cost; the bulk of the cost is still the
   $25 SMT setup fee. Lead time: 5–10 business days.

### After assembly arrives

The board arrives **fully populated** — both J1 (USB-A receptacle)
and J2 (1×4 male header) are placed and soldered by JLCPCB. No
hand-soldering required. Proceed directly to the bring-up
checklist below.

## Bring-up checklist (after assembly)

Before plugging in a Tang Nano:

1. **Continuity test, board only**: no shorts between adjacent pads on
   the 1×4 header. ~Ω resistance between VBUS and GND (caps charged
   through ESR, briefly).
2. **15 kΩ verification**: between J2.2 (D-) and J2.4 (GND), expect
   ~15 kΩ. Same between J2.3 (D+) and J2.4.
3. **Polyfuse**: J2.1 (+5V) to F1's downstream side reads near 0 Ω in
   the cold state.

With Tang Nano connected, no USB device plugged into the receptacle:

4. Measure D- and D+ at the USB-A receptacle (pins 2 and 3). Both
   should sit at ≈ 0 V (the 15 kΩ pull-downs dominate the floating
   FPGA inputs). VBUS at the receptacle (pin 1) ≈ 5 V minus polyfuse
   drop (~0.1 V at 0 mA).

With a known-good USB-FS keyboard plugged in:

5. D+ should pull up to ≈ 3.0–3.3 V (device's 1.5 kΩ wins against our
   15 kΩ). D- stays low. This signals "FS device attached" to the
   FPGA's `usb_hid_host` core.
6. Watch the heartbeat LED on the Tang Nano — keyboard enumeration
   should not stall it.

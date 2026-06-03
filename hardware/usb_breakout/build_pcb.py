#!/usr/bin/env python3
"""Generate usb_breakout.kicad_pcb programmatically.

Produces a 20×31 mm 2-layer breadboard-pluggable USB-A host breakout.
Stock KiCad 9 footprints only.

The board lays the USB-A receptacle (J1) rotated 180° at the top edge
so the cable mouth points OFF the board (overhangs by ~1 mm). The
1×4 male header (J2) plugs into a breadboard on the bottom edge.
"""

import pcbnew
import os

# -------------------- Constants --------------------

BOARD_W = 20.0
BOARD_H = 31.0
CX      = BOARD_W / 2          # = 10.0
FP_LIB  = "/usr/share/kicad/footprints"

def mm(x):     return pcbnew.FromMM(x)
def vec(x, y): return pcbnew.VECTOR2I(mm(x), mm(y))
def ang(deg):  return pcbnew.EDA_ANGLE(deg, pcbnew.DEGREES_T)

# -------------------- Board setup --------------------

board = pcbnew.BOARD()
board.SetCopperLayerCount(2)

ds = board.GetDesignSettings()
ds.m_TrackMinWidth     = mm(0.15)
ds.m_ViasMinSize       = mm(0.45)
ds.m_MinThroughDrill   = mm(0.3)
ds.m_MinResolvedSpokes = 1
ds.SetAuxOrigin(vec(0, BOARD_H))
ds.SetGridOrigin(vec(0, BOARD_H))

# -------------------- Nets --------------------

NET_NAMES = ["GND", "VBUS_IN", "VBUS", "D-_HDR", "D+_HDR", "D-", "D+"]
nets = {}
for i, n in enumerate(NET_NAMES, start=1):
    info = pcbnew.NETINFO_ITEM(board, n, i)
    board.Add(info)
    nets[n] = info
def net(name): return nets[name]

# -------------------- Edge cuts --------------------

def edge(x1, y1, x2, y2):
    s = pcbnew.PCB_SHAPE(board)
    s.SetShape(pcbnew.SHAPE_T_SEGMENT)
    s.SetStart(vec(x1, y1))
    s.SetEnd(vec(x2, y2))
    s.SetLayer(pcbnew.Edge_Cuts)
    s.SetWidth(mm(0.1))
    board.Add(s)

edge(0, 0,            BOARD_W, 0)
edge(BOARD_W, 0,      BOARD_W, BOARD_H)
edge(BOARD_W, BOARD_H, 0, BOARD_H)
edge(0, BOARD_H,      0, 0)

# -------------------- Footprint placement helpers --------------------

def place(libname, fpname, ref, value, x, y, rot=0, pad_nets=None):
    fp = pcbnew.FootprintLoad(os.path.join(FP_LIB, libname + ".pretty"), fpname)
    if fp is None:
        raise RuntimeError(f"Footprint not found: {libname}:{fpname}")
    fp.SetReference(ref)
    fp.SetValue(value)
    if rot:
        fp.Rotate(vec(0, 0), ang(rot))
    fp.SetPosition(vec(x, y))
    board.Add(fp)
    if pad_nets:
        for pad in fp.Pads():
            num = pad.GetNumber()
            if num in pad_nets:
                pad.SetNet(net(pad_nets[num]))
    fp.Value().SetVisible(False)
    ref_obj = fp.Reference()
    ref_obj.SetTextSize(pcbnew.VECTOR2I(mm(0.8), mm(0.8)))
    ref_obj.SetTextThickness(mm(0.15))
    # Move ref labels to F.Fab so they don't crowd the tight silkscreen.
    # Header pin labels remain on F.SilkS as plain `silk()` text.
    ref_obj.SetLayer(pcbnew.F_Fab)
    return fp

# -------------------- Components --------------------
#
# Layout (KiCad Y-down; (0,0) is top-left):
#
#   y=-1   ╔════════════════════╗
#          ║ USB-A mouth (lip)  ║   ← overhangs top edge by ~1 mm
#   y=0  ┌─╫────────────────────╫─┐
#        │ ║       J1 body      ║ │
#        │ ●  shell tab pads  ● │   y=9.29
#        │  pad row (4 sigs)    │   y=12
#        ├──────────────────────┤
#        │ R3 ▒  U1 ▒    ▒ R4   │   y=17
#        │       C3             │   y=19.5
#        │ C1 ▒  F1 ▒    ▒ C2   │   y=22.5
#        │ R1                R2 │   y=25
#        │  ●   ●   ●   ●       │   y=28  ← 1×4 male header
#        └──────────────────────┘
#         6.19 8.73 11.27 13.81
#         VBUS  D-   D+   GND
#

# 1×4 male header (breadboard pin). Rot 90 → pads run along X.
J2_X0 = 6.19    # pad 1 (leftmost)
J2_Y  = 28.0
HDR_PINS = [J2_X0 + i * 2.54 for i in range(4)]   # 6.19, 8.73, 11.27, 13.81
# J2 sits on the BOTTOM layer (header body on the underside of the
# PCB, pins poking down into the breadboard, top surface clear).
# Flipping mirrors the pad column horizontally about the placement
# point. To keep the physical hole positions at x = 6.19..13.81 and
# the user-facing V/D-/D+/G silk labels meaningful, we place at the
# rightmost-hole X (13.81) and reverse the pad-net dict (pad 1 → GND
# at the right, pad 4 → VBUS at the left).
j2_fp = place("Connector_PinHeader_2.54mm", "PinHeader_1x04_P2.54mm_Vertical",
      "J2", "Conn_01x04_Male",
      HDR_PINS[-1], J2_Y, rot=90,
      pad_nets={"1": "GND", "2": "D+_HDR", "3": "D-_HDR", "4": "VBUS_IN"})
j2_fp.Flip(j2_fp.GetPosition(), False)

# USB-A receptacle (J1). 180° rotated so the body extends OFF the top
# edge of the board. Footprint origin = pad 1. Pad 1 placed at
# (13.5, 12) — after rotation, pad 1 (VBUS) is the RIGHTMOST signal
# pad, pad 4 (GND) is leftmost. Pad-net assignments stay canonical
# (1=VBUS, 2=D-, 3=D+, 4=GND); routing handles the L↔R asymmetry
# vs J2.
#
# Pad positions after rotation + translation:
#   J1.1 (VBUS) → (13.5, 12)   J1.2 (D-) → (11.0, 12)
#   J1.3 (D+)   → (9.0, 12)    J1.4 (GND) → (6.5, 12)
#   J1.5 shells → (16.57, 9.29) and (3.43, 9.29)
# Body fab outline: x=3.75..16.25, y=-0.49..13.01 (mouth flange to
# y=-0.99, ≈1 mm past top edge).
J1_PAD1_X = 13.5
J1_PAD1_Y = 12.0
place("Connector_USB", "USB_A_Stewart_SS-52100-001_Horizontal",
      "J1", "USB_A",
      J1_PAD1_X, J1_PAD1_Y, rot=180,
      pad_nets={"1": "VBUS", "2": "D-", "3": "D+", "4": "GND", "5": "GND"})

# ESD clamp U1 (USBLC6-2SC6, SOT-23-6) centred below J1, rotated -90°.
# Default SOT-23-6 has both data pads on the same column (left), which
# forces awkward wrap-around routing. Rotating -90° lays the pin
# numbers as a 3×2 grid with this map:
#   U1.1 (D-)   → NE (10.95, 15.863)
#   U1.2 (GND)  → N  (10.0,  15.863)
#   U1.3 (D+)   → NW (9.05,  15.863)
#   U1.4 (NC)   → SW (9.05,  18.137)
#   U1.5 (VBUS) → S  (10.0,  18.137)
#   U1.6 (NC)   → SE (10.95, 18.137)
# Now D- and D+ are on the NORTH side flanking GND, so J1.2 (D-, x=11)
# drops nearly straight into U1.1 and J1.3 (D+, x=9) into U1.3. VBUS
# exits to the south toward the F1/cap row.
# Pads 4 and 6 (I/O3 / I/O4) stay unassigned — different SOT-23-6 ESD
# parts map these pins differently; tying them to GND can damage some.
u1 = place("Package_TO_SOT_SMD", "SOT-23-6",
      "U1", "USBLC6-2SC6",
      CX, 16.5, rot=-90,
      pad_nets={"1": "D-", "2": "GND", "3": "D+", "5": "VBUS"})
for p in u1.Pads():
    if p.GetNumber() == "2":
        p.SetLocalZoneConnection(pcbnew.ZONE_CONNECTION_FULL)

# 15 kΩ pull-downs flanking U1. rot=-90 puts pad 1 (signal) NORTH
# and pad 2 (GND) SOUTH, lining up with the D-/D+ bus that runs at
# y≈16.05.
place("Resistor_SMD", "R_0603_1608Metric",
      "R3", "15k",
      3.0, 17.0, rot=-90,
      pad_nets={"1": "D-", "2": "GND"})
place("Resistor_SMD", "R_0603_1608Metric",
      "R4", "15k",
      17.0, 17.0, rot=-90,
      pad_nets={"1": "D+", "2": "GND"})

# 100 nF on U1's VBUS pin. At y=19.5 with C3 0603 body y=19.1..19.9.
# Combined with VBUS trunk pushed to y=20.5, leaves 0.275 mm pad-to-
# trace clearance and stays clear of U1's south courtyard (≤18.6).
place("Capacitor_SMD", "C_0603_1608Metric",
      "C3", "100nF",
      CX, 19.5,
      pad_nets={"1": "VBUS", "2": "GND"})

# VBUS bulk + polyfuse + bypass row. rot=-90 puts pad 1 (VBUS) NORTH
# so the trunk at y=20.4 reaches it without crossing pad 2 (GND).
# C1 and C2 pulled out to x=2 / x=18 so their south GND pads stay
# clear of the D-/D+ F.Cu dive traces at x=4.825 / x=16.825.
place("Capacitor_SMD", "C_0805_2012Metric",
      "C1", "10uF",
      2.0, 22.5, rot=-90,
      pad_nets={"1": "VBUS", "2": "GND"})
place("Fuse", "Fuse_1206_3216Metric",
      "F1", "500mA",
      CX, 22.5,
      pad_nets={"1": "VBUS_IN", "2": "VBUS"})
place("Capacitor_SMD", "C_0603_1608Metric",
      "C2", "100nF",
      18.0, 22.5, rot=-90,
      pad_nets={"1": "VBUS", "2": "GND"})

# 24 Ω series Rs on the FPGA-side data lines. Pushed to x=4 and x=16
# so R1.2 / R2.2 (the dive landings) are ≥1 mm from VBUS_IN's
# vertical at x=6.19 / from the right edge.
place("Resistor_SMD", "R_0603_1608Metric",
      "R1", "24R",
      4.0, 25.0,
      pad_nets={"1": "D-_HDR", "2": "D-"})
place("Resistor_SMD", "R_0603_1608Metric",
      "R2", "24R",
      16.0, 25.0,
      pad_nets={"1": "D+_HDR", "2": "D+"})

# -------------------- Routing helpers --------------------

def track(x1, y1, x2, y2, net_name, layer=pcbnew.F_Cu, width=0.25):
    t = pcbnew.PCB_TRACK(board)
    t.SetStart(vec(x1, y1))
    t.SetEnd(vec(x2, y2))
    t.SetLayer(layer)
    t.SetWidth(mm(width))
    t.SetNet(net(net_name))
    board.Add(t)

def via(x, y, net_name, drill=0.3, dia=0.6):
    v = pcbnew.PCB_VIA(board)
    v.SetPosition(vec(x, y))
    v.SetDrill(mm(drill))
    v.SetWidth(mm(dia))
    v.SetNet(net(net_name))
    v.SetLayerPair(pcbnew.F_Cu, pcbnew.B_Cu)
    board.Add(v)

def route(net_name, points, layer=pcbnew.F_Cu, width=0.25):
    for i in range(len(points) - 1):
        x1, y1 = points[i]
        x2, y2 = points[i + 1]
        track(x1, y1, x2, y2, net_name, layer=layer, width=width)

def pad_pos(ref, num):
    fp = board.FindFootprintByReference(ref)
    if fp is None:
        raise KeyError(f"footprint {ref} not placed yet")
    for p in fp.Pads():
        if p.GetNumber() == num:
            pos = p.GetPosition()
            return (pcbnew.ToMM(pos.x), pcbnew.ToMM(pos.y))
    raise KeyError(f"{ref}.{num}")

# -------------------- GND pours --------------------

def add_zone(layer, net_name, polygon, clearance=0.2):
    z = pcbnew.ZONE(board)
    z.SetLayer(layer)
    z.SetNet(net(net_name))
    z.SetLocalClearance(mm(clearance))
    z.SetMinThickness(mm(0.2))
    z.SetThermalReliefGap(mm(0.4))
    z.SetThermalReliefSpokeWidth(mm(0.4))
    chain = pcbnew.SHAPE_LINE_CHAIN()
    for (px, py) in polygon:
        chain.Append(mm(px), mm(py))
    chain.SetClosed(True)
    z.AddPolygon(chain)
    z.SetIsRuleArea(False)
    z.SetAssignedPriority(0)
    z.SetPadConnection(pcbnew.ZONE_CONNECTION_THERMAL)
    board.Add(z)
    return z

margin = 0.3
outline = [
    (margin, margin),
    (BOARD_W - margin, margin),
    (BOARD_W - margin, BOARD_H - margin),
    (margin, BOARD_H - margin),
]
add_zone(pcbnew.B_Cu, "GND", outline)
add_zone(pcbnew.F_Cu, "GND", outline)

# -------------------- Pad position lookups --------------------

j1_v  = pad_pos("J1", "1");  j1_dm = pad_pos("J1", "2")
j1_dp = pad_pos("J1", "3");  j1_g  = pad_pos("J1", "4")
# J2 is on B.Cu (flipped). After flip + pad-net reversal, the physical
# hole at the LEFT (x=6.19) is pad #4 with VBUS_IN; the RIGHT hole
# (x=13.81) is pad #1 with GND. Look up positions by NET to keep the
# routing topology identical.
j2_vi = pad_pos("J2", "4");  j2_dm = pad_pos("J2", "3")
j2_dp = pad_pos("J2", "2");  j2_g  = pad_pos("J2", "1")
r1_h  = pad_pos("R1", "1");  r1_d  = pad_pos("R1", "2")
r2_h  = pad_pos("R2", "1");  r2_d  = pad_pos("R2", "2")
r3_d  = pad_pos("R3", "1");  r3_g  = pad_pos("R3", "2")
r4_d  = pad_pos("R4", "1");  r4_g  = pad_pos("R4", "2")
u1_dm = pad_pos("U1", "1");  u1_g  = pad_pos("U1", "2")
u1_dp = pad_pos("U1", "3");  u1_vb = pad_pos("U1", "5")
c1_v  = pad_pos("C1", "1");  c1_g  = pad_pos("C1", "2")
c2_v  = pad_pos("C2", "1");  c2_g  = pad_pos("C2", "2")
c3_v  = pad_pos("C3", "1");  c3_g  = pad_pos("C3", "2")
f1_in = pad_pos("F1", "1");  f1_out = pad_pos("F1", "2")

# -------------------- Signal routing --------------------
# After J1 is rotated 180°, J1's L→R signal order on the board is
# GND, D+, D-, VBUS (pad 4 leftmost, pad 1 rightmost). J2's L→R
# order is VBUS_IN, D-_HDR, D+_HDR, GND (pad 1 leftmost). So D-/D+
# swap sides between J1 and U1, and VBUS crosses from J1's right
# (x≈13.5) to J2/F1 in the middle. GND is handled by the pours.

# ---- VBUS_IN: J2.1 → F1.1. Horizontal at y=24 clears both the J2
# pad row (y=28) and the F1 body (y=21.9..23.1 for 1206 at y=22.5),
# while staying clear of R1's body (y=24.6..25.4 at x=4). ----
route("VBUS_IN",
      [j2_vi, (j2_vi[0], 24.0), (f1_in[0], 24.0), f1_in],
      width=0.4)

# ---- VBUS distribution ----
# Trunk at y=20.4 (between C3 body top y=19.9 and F1 body top y=20.9),
# from x=3 (C1) to x=17 (C2). Branches drop to C1.1 / C2.1 (now NORTH
# pads, ~21.675), up to C3.1 / U1.5, and a B.Cu dive up to J1.1.
VBUS_Y = 20.4
# Trunk west and east of F1.2. With F1 as 1206 (after Phase 19),
# F1.1's pad north edge sits at y=21.625 (pad 1.75 mm tall) — plenty
# of room for the trunk at the natural 0.4 mm width. Clearance to
# C3.2 (south pad at y=19.925) is 0.275 mm; clearance to F1.1's
# north edge is 1.025 mm.
route("VBUS",
      [(c1_v[0], VBUS_Y), (c2_v[0], VBUS_Y)],
      width=0.4)
# F1.2 → trunk
route("VBUS",
      [f1_out, (f1_out[0], VBUS_Y)],
      width=0.4)
# Trunk → C1.1 / C2.1 (north drops)
route("VBUS", [(c1_v[0], VBUS_Y), c1_v], width=0.4)
route("VBUS", [(c2_v[0], VBUS_Y), c2_v], width=0.4)
# Trunk → C3.1 (north drop) and U1.5 (north drop). C3.1 is at
# x=c3_v[0]=9.225 (WEST pad of C3 at rot 0). U1.5 is now at the SOUTH
# of U1 (10, 18.137) after U1 rot=-90, so the trunk-to-U1.5 is a
# short north-going drop. The trace at x=10 passes BETWEEN C3.1 and
# C3.2 (x=9.225 / 10.775); a 0.25 mm trace at x=10 leaves 0.325 mm
# pad clearance both sides.
route("VBUS", [(c3_v[0], VBUS_Y), c3_v], width=0.3)
# U1.5 branch trace narrowed to 0.2 mm so it clears C3.1 / C3.2 pad
# edges (at x=9.675 / 10.325) by 0.225 mm on each side at x=10.
route("VBUS", [(u1_vb[0], VBUS_Y), u1_vb], width=0.2)
# Trunk → J1.1 (F.Cu vertical up through J1 body). At x=13.5 the
# path is clear of D- bus (which ends at x=10.95), D+ B.Cu bus (which
# is at y=14 on the other layer), U1 body (x=9.5..10.5), and the
# F1/C2 components.
route("VBUS",
      [(j1_v[0], VBUS_Y), j1_v],
      width=0.4)

# ---- D-: F.Cu tree ----
# After U1 rot=-90 the D-, GND, D+ pads sit on the NORTH face of U1
# at y=15.863 (x=10.95 / 10.0 / 9.05). J1.2 (D- at x=11) drops nearly
# straight into U1.1; the bus then runs WEST north of U1's body to
# reach R3.1 and the R1.2 dive tap. Bus y=14.0 clears U1's NORTH pad
# row (edges at y≈15.388) with ~1 mm of margin.
#
# Tree topology, fanning from the J1.2 → U1.1 corner at (10.95, 14.0):
#   J1.2 (11, 12) ─→ (10.95, 14.0) ─→ U1.1 (10.95, 15.863)
#                                   ─→ (3, 14.0) ─→ R3.1 (3, 16.175)
#                                   ─→ (4.825, 14.0) ─→ R1.2 dive
DM_BUS_Y = 13.7
route("D-", [j1_dm, (u1_dm[0], DM_BUS_Y)])
route("D-", [(u1_dm[0], DM_BUS_Y), u1_dm])
route("D-", [(u1_dm[0], DM_BUS_Y), (r3_d[0], DM_BUS_Y), r3_d])
# Dive to R1.2 — crosses VBUS trunk at y=20.4, split with B.Cu hop.
DM_DIVE_X = r1_d[0]      # 4.825 with R1 at (4, 25)
DM_TOP_Y  = 19.5
DM_BOT_Y  = 21.3
via(DM_DIVE_X, DM_TOP_Y, "D-")
via(DM_DIVE_X, DM_BOT_Y, "D-")
route("D-",
      [(DM_DIVE_X, DM_BUS_Y), (DM_DIVE_X, DM_TOP_Y)])
route("D-",
      [(DM_DIVE_X, DM_TOP_Y), (DM_DIVE_X, DM_BOT_Y)],
      layer=pcbnew.B_Cu)
route("D-",
      [(DM_DIVE_X, DM_BOT_Y), r1_d])

# ---- D+: B.Cu bus + F.Cu surface taps ----
# D+ would conflict with the D- F.Cu bus at y=14.0 if also on F.Cu in
# the same region. Drop the whole bus to B.Cu instead — different
# layer eliminates same-layer crossings. The B.Cu spans from J1.3 at
# the top (PTH carries both layers) through U1.3 tap, across to R4.1
# tap, down to R2.2. Three surface vias bring D+ back to F.Cu at the
# three SMD landings (U1.3, R4.1, R2.2).
DP_BUS_Y = 14.0
DP_U1_VIA_Y = 14.4        # 0.963 mm north of U1.3 pad (clearance 0.263)
DP_R4_VIA_X = r4_d[0]     # 17, R4.1 is at (17, 16.175) — surface via at (17, 14.0)
DP_R2_VIA_Y = 24.0        # via just north of R2.2 pad (R2 at (16, 25))
DP_DIVE_X = r2_d[0]       # 16.825

# B.Cu bus from J1.3 to U1.3 tap to R4.1 tap to R2.2 dive
route("D+",
      [j1_dp, (u1_dp[0], j1_dp[1]), (u1_dp[0], DP_BUS_Y)],
      layer=pcbnew.B_Cu)
route("D+",
      [(u1_dp[0], DP_BUS_Y), (DP_DIVE_X, DP_BUS_Y)],
      layer=pcbnew.B_Cu)
route("D+",
      [(DP_DIVE_X, DP_BUS_Y), (DP_DIVE_X, DP_R2_VIA_Y)],
      layer=pcbnew.B_Cu)
route("D+",
      [(DP_DIVE_X, DP_BUS_Y), (DP_R4_VIA_X, DP_BUS_Y)],
      layer=pcbnew.B_Cu)

# Branch: U1.3 surface via at (u1_dp[0], 14.7), F.Cu down to pad.
via(u1_dp[0], DP_U1_VIA_Y, "D+")
route("D+",
      [(u1_dp[0], DP_BUS_Y), (u1_dp[0], DP_U1_VIA_Y)],
      layer=pcbnew.B_Cu)
route("D+",
      [(u1_dp[0], DP_U1_VIA_Y), u1_dp])

# Branch: R4.1 surface via at (17, 14.0), F.Cu down to pad.
via(DP_R4_VIA_X, DP_BUS_Y, "D+")
route("D+",
      [(DP_R4_VIA_X, DP_BUS_Y), r4_d])

# R2.2 surface via at (16.825, 24.0), F.Cu down to pad.
via(DP_DIVE_X, DP_R2_VIA_Y, "D+")
route("D+",
      [(DP_DIVE_X, DP_R2_VIA_Y), r2_d])

# ---- D-_HDR (R1.1 → J2.2): B.Cu jumper across VBUS_IN at x=7.875 ----
# R1.1 at (3.175, 25). J2.2 at (8.73, 28). VBUS_IN's verticals run
# at x=6.19 (y=27..28) and x=7.875 (y=22.5..27). Drop south on F.Cu
# from R1.1, via to B.Cu at y=26.5, B.Cu east to J2.2 (J2.2 is PTH
# so the B.Cu trace lands on the pad directly).
DMHDR_BCU_Y = 26.5
via(r1_h[0], DMHDR_BCU_Y, "D-_HDR")
route("D-_HDR", [r1_h, (r1_h[0], DMHDR_BCU_Y)])
route("D-_HDR",
      [(r1_h[0], DMHDR_BCU_Y), (j2_dm[0], DMHDR_BCU_Y), j2_dm],
      layer=pcbnew.B_Cu)

# ---- D+_HDR (R2.1 → J2.3): F.Cu L-bend ----
# R2.1 (x=15.175) west to J2.3 (x=11.27). VBUS_IN and D-_HDR
# B.Cu are far west — no crossings on F.Cu.
route("D+_HDR",
      [r2_h, (r2_h[0], 26.5), (j2_dp[0], 26.5), j2_dp])

# -------------------- Stitching vias --------------------

GND_VIAS = [
    # Corners by USB shell
    (1.5, 6.0), (BOARD_W - 1.5, 6.0),
    # Mid-board sides — far from any signal traces
    (1.5, 14.0), (BOARD_W - 1.5, 14.0),
    (1.0, 24.0), (BOARD_W - 1.0, 24.0),
    # In-cluster stitching for SMD GND pads. Stitching vias placed
    # 1 mm away from each pad to keep ≥0.2 mm clearance from D-/D+
    # F.Cu dive traces (at x=4.825 / 16.825) and from the D+ B.Cu
    # vertical at x=16.825.
    (4.0,  17.825),   # near R3.2 — 1 mm east of pad, 0.825 west of dive
    (16.0, 17.825),   # near R4.2
    (3.5,  c1_g[1]),  # near C1.2 — C1 now at x=2, via 1.5 mm east
    (16.0, c2_g[1]),  # near C2.2 — placed at x=16, clear of D+ B.Cu vertical at x=16.825 by 0.825 mm
    (12.0, 19.5),     # near C3.2 — east of C3, clear of U1
]
for vx, vy in GND_VIAS:
    via(vx, vy, "GND")

# -------------------- Silkscreen --------------------

def silk(text, x, y, size=1.0, rot=0, layer=pcbnew.F_SilkS,
         thickness=0.15, h_align=pcbnew.GR_TEXT_H_ALIGN_CENTER):
    t = pcbnew.PCB_TEXT(board)
    t.SetText(text)
    t.SetLayer(layer)
    t.SetTextPos(vec(x, y))
    t.SetTextSize(pcbnew.VECTOR2I(mm(size), mm(size)))
    t.SetTextThickness(mm(thickness))
    t.SetTextAngle(ang(rot))
    t.SetHorizJustify(h_align)
    # Back-layer text needs to be mirrored so it reads correctly when
    # the board is flipped over.
    if layer == pcbnew.B_SilkS:
        t.SetMirrored(True)
    board.Add(t)

# Header pin labels. The header body extends y=26.73..29.27 and
# board bottom is y=30, so silk lives on the NORTH side of the header
# just above the body, between R1/R2 (y=24.6..25.4) and J2 body top.
silk("V",    HDR_PINS[0], 26.0, size=0.8)
silk("D-",   HDR_PINS[1], 26.0, size=0.8)
silk("D+",   HDR_PINS[2], 26.0, size=0.8)
silk("G",    HDR_PINS[3], 26.0, size=0.8)

# Back-side title (mirrored for legibility).
silk("nano80 USB-A KBD",   CX, BOARD_H / 2, size=0.9,
     thickness=0.15, layer=pcbnew.B_SilkS)

# -------------------- Finish --------------------

print("Saving board ...", flush=True)
out = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   "usb_breakout.kicad_pcb")
pcbnew.SaveBoard(out, board)
print("Wrote", out, flush=True)

# Zone fill via two-pass save (KiCad 9 segfaults if filled in memory).
print("Filling GND zones ...", flush=True)
b2 = pcbnew.LoadBoard(out)
filler = pcbnew.ZONE_FILLER(b2)
filler.Fill(b2.Zones())
pcbnew.SaveBoard(out, b2)
print("Zones filled.", flush=True)

# -------------------- Export fab artifacts --------------------
# Use the Bouni kicad-jlcpcb-tools algorithm directly (proven to
# match JLCPCB's preview):
#  - Gerbers + drill: page-origin / absolute (NO --use-drill-file-origin)
#  - CPL: pcbnew positions with Y negated; bottom-layer rotation
#    transformed by (180 - rot) mod 360; per-footprint DB offsets
#    from JLCKicadTools' cpl_rotations_db.csv applied (notably
#    SOT-23 needs -90°).
import subprocess, csv, math, re
hw_dir = os.path.dirname(os.path.abspath(__file__))
g_dir  = os.path.join(hw_dir, "gerbers")
a_dir  = os.path.join(hw_dir, "assembly")
os.makedirs(g_dir, exist_ok=True)
os.makedirs(a_dir, exist_ok=True)

print("Exporting gerbers ...", flush=True)
subprocess.run(["kicad-cli", "pcb", "export", "gerbers",
                "--output", g_dir + "/", out],
               check=True, capture_output=True)
print("Exporting drill ...", flush=True)
subprocess.run(["kicad-cli", "pcb", "export", "drill",
                "--excellon-units", "mm",
                "--output", g_dir + "/", out],
               check=True, capture_output=True)

# Build the JLCPCB CPL ourselves from pcbnew (Bouni algorithm).
print("Generating JLCPCB CPL ...", flush=True)
ROT_DB = [
    # JLCPCB rotation + position offsets per-footprint, applied via the
    # Bouni algorithm. The position offset is applied AFTER the final
    # rotation is set (= KiCad rot, post-bottom-transform, post-DB-rot).
    # So (dx, dy) must be specified in the FINAL-ROTATION frame.
    (re.compile(r"^SOT-23"),                                -90, 0.0,  0.0),
    # USB-A Stewart: pad-bbox centroid (NOT F.Fab body centroid — the
    # JLCPCB library's body shape for the Bossie part differs from
    # KiCad's Stewart, but the pad pattern is identical). After rot=180:
    # body center is at pcbnew + (-3.5, -10.645+12)? See computation:
    # placement at (13.5, 12), pad bbox center at (10, 10.645) per pcbnew.
    # Offset from placement to pad centroid: (-3.5, -1.355).
    # Pre-rotation footprint-local offset: at rot=180, (dx, dy) → (-dx, -dy).
    # So (dx, dy) = (3.5, 1.355) gives offset (-3.5, -1.355) in pcbnew.
    (re.compile(r"^USB_A_Stewart"),                           0, 3.5,  1.355),
    # 1×4 vertical pin header: rotation offset -90° so JLCPCB's library
    # default (body horizontal at rot=0) aligns with our gerber's
    # horizontal pin row. Position offset puts CPL at body center.
    # With final_rot=0 (after -90 correction), need pcbnew offset
    # (-3.81, 0). Formula gives ox = -dx (after bottom flip) → dx=3.81.
    (re.compile(r"^PinHeader_1x04_P2\.54mm_Vertical"),      -90, 3.81, 0.0),
]
def db_lookup(fp_name, ref, value):
    for pat, dr, dx, dy in ROT_DB:
        for cand in (fp_name, ref, value):
            if pat.match(str(cand)):
                return dr, dx, dy
    return 0, 0.0, 0.0

b3 = pcbnew.LoadBoard(out)
cpl_rows = [("Designator","Mid X","Mid Y","Layer","Rotation")]
for fp in b3.GetFootprints():
    ref      = fp.GetReferenceAsString()
    val      = fp.GetValue()
    fp_name  = fp.GetFPID().GetLibItemName().c_str()
    pos      = fp.GetPosition()
    krot     = fp.GetOrientationDegrees()
    is_bot   = (fp.GetLayer() != 0)

    rot = krot
    if is_bot:
        rot = (180 - rot) % 360
    dr, dx, dy = db_lookup(fp_name, ref, val)
    rot = (rot + dr) % 360
    # Bouni's plugin applies the position offset BEFORE Y-negation
    # (the offset is computed in pcbnew internal Y-down frame).
    px_int = pos.x / 1e6
    py_int = pos.y / 1e6
    th = math.radians(rot)
    ox =  dx*math.cos(th) + dy*math.sin(th)
    oy = -dx*math.sin(th) + dy*math.cos(th)
    if is_bot: ox = -ox
    px = px_int + ox
    py = -(py_int + oy)   # Y-negate AFTER applying offset
    cpl_rows.append((ref, f"{px:.6f}", f"{py:.6f}",
                     "bottom" if is_bot else "top", f"{rot:.6f}"))
cpl_path = os.path.join(a_dir, "usb_breakout-jlcpcb-cpl.csv")
with open(cpl_path, "w", newline="") as f:
    csv.writer(f).writerows(cpl_rows)
print(f"Wrote {cpl_path}", flush=True)
print("Done.", flush=True)

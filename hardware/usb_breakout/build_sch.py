#!/usr/bin/env python3
"""Generate usb_breakout.kicad_sch from a flat declarative parts list.

The schematic uses global labels at every pin instead of drawn wires —
KiCad treats matching label names as electrically connected, and that
keeps the generator one-dimensional (no 2D wire routing).

Pin coordinates and symbol definitions come from
/usr/share/kicad/symbols/*.kicad_sym; the script embeds each symbol
body verbatim in the schematic's (lib_symbols ...) block.

Pair this with build_pcb.py — the two share the same pad-net authority.
"""

import os
import re
import uuid

SYMBOLS_DIR  = "/usr/share/kicad/symbols"
PROJECT_NAME = "usb_breakout"

# Stable UUIDs so re-runs produce identical-modulo-UUIDs output. (Random
# UUIDs would make git diffs noisy; if you genuinely want different
# UUIDs each run, replace these with uuid.uuid4() calls.)
SHEET_UUID  = "11111111-1111-1111-1111-000000000001"
def fixed_uuid(tag):
    # Deterministic v5-ish UUID derived from the project + tag
    return str(uuid.uuid5(uuid.NAMESPACE_OID, f"{PROJECT_NAME}/{tag}"))

# ---------------------------------------------------------------------
# Symbol pin coordinates in symbol-local space (Y is up, mm).
# Read out of the stock .kicad_sym files; do not change.
# ---------------------------------------------------------------------
SYMBOL_PINS = {
    "Device:R":        {"1": (0,  3.81), "2": (0, -3.81)},
    "Device:C":        {"1": (0,  3.81), "2": (0, -3.81)},
    "Device:Polyfuse": {"1": (0,  3.81), "2": (0, -3.81)},
    "Connector_Generic:Conn_01x04": {
        "1": (-5.08,  2.54), "2": (-5.08,  0.0),
        "3": (-5.08, -2.54), "4": (-5.08, -5.08),
    },
    "Connector:USB_A": {
        "1": (7.62,  5.08), "2": (7.62, -2.54), "3": (7.62, 0.0),
        "4": (0.0, -10.16), "5": (-2.54, -10.16),
    },
    "Power_Protection:USBLC6-2SC6": {
        "1": (-5.08,  0.0), "2": (0.0, -7.62), "3": (-5.08, -2.54),
        "4": ( 5.08, -2.54), "5": (0.0,  5.08), "6": ( 5.08,  0.0),
    },
    "power:GND":      {"1": (0, 0)},
    "power:PWR_FLAG": {"1": (0, 0)},
}

# Mapping lib_id -> (source library file, symbol name in that file).
# For symbols that "extends" another in their library (e.g. USBLC6-2SC6),
# we embed the *parent* and rename it to the child's name — this avoids
# needing to resolve extends within the schematic's lib_symbols block,
# which KiCad doesn't do at schematic load time.
LIB_LOC = {
    "Device:R":                          ("Device.kicad_sym",            "R",            "R"),
    "Device:C":                          ("Device.kicad_sym",            "C",            "C"),
    "Device:Polyfuse":                   ("Device.kicad_sym",            "Polyfuse",     "Polyfuse"),
    "Connector:USB_A":                   ("Connector.kicad_sym",         "USB_A",        "USB_A"),
    "Connector_Generic:Conn_01x04":      ("Connector_Generic.kicad_sym", "Conn_01x04",   "Conn_01x04"),
    "Power_Protection:USBLC6-2SC6":      ("Power_Protection.kicad_sym",  "USBLC6-2P6",   "USBLC6-2SC6"),
    "power:GND":                         ("power.kicad_sym",             "GND",          "GND"),
    "power:PWR_FLAG":                    ("power.kicad_sym",             "PWR_FLAG",     "PWR_FLAG"),
}

# ---------------------------------------------------------------------
# Component placement and net assignments
# ---------------------------------------------------------------------
# Tuple shape: (lib_id, ref, value, footprint, x, y, pin_nets, no_connect_pins)
# Sheet is A4 landscape (297 x 210 mm). All angles 0; legibility comes
# from spacing, not orientation.
# All positions are multiples of 1.27 mm so every pin lands on the
# KiCad 0.05" connection grid (avoids endpoint_off_grid ERC warnings).
PLACED = [
    ("Connector:USB_A",                       "J1", "USB_A",
     "Connector_USB:USB_A_Stewart_SS-52100-001_Horizontal",
     50.8, 60.96,
     {"1": "VBUS", "2": "D-", "3": "D+", "4": "GND", "5": "GND"}, []),

    ("Connector_Generic:Conn_01x04",     "J2", "Conn_01x04_Male",
     "Connector_PinHeader_2.54mm:PinHeader_1x04_P2.54mm_Vertical",
     231.14, 69.85,
     {"1": "VBUS_IN", "2": "D-_HDR", "3": "D+_HDR", "4": "GND"}, []),

    ("Power_Protection:USBLC6-2SC6",          "U1", "USBLC6-2SC6",
     "Package_TO_SOT_SMD:SOT-23-6",
     130.81, 95.25,
     {"1": "D-", "2": "GND", "3": "D+", "5": "VBUS"}, ["4", "6"]),

    ("Device:R", "R3", "15k", "Resistor_SMD:R_0603_1608Metric",
     101.6, 95.25, {"1": "D-", "2": "GND"}, []),

    ("Device:R", "R4", "15k", "Resistor_SMD:R_0603_1608Metric",
     160.02, 95.25, {"1": "D+", "2": "GND"}, []),

    ("Device:C", "C3", "100nF", "Capacitor_SMD:C_0603_1608Metric",
     130.81, 124.46, {"1": "VBUS", "2": "GND"}, []),

    ("Device:Polyfuse", "F1", "500mA", "Fuse:Fuse_1206_3216Metric",
     130.81, 154.94, {"1": "VBUS_IN", "2": "VBUS"}, []),

    ("Device:C", "C1", "10uF", "Capacitor_SMD:C_0805_2012Metric",
     101.6, 154.94, {"1": "VBUS", "2": "GND"}, []),

    ("Device:C", "C2", "100nF", "Capacitor_SMD:C_0603_1608Metric",
     160.02, 154.94, {"1": "VBUS", "2": "GND"}, []),

    ("Device:R", "R1", "24R", "Resistor_SMD:R_0603_1608Metric",
     184.15, 95.25, {"1": "D-_HDR", "2": "D-"}, []),

    ("Device:R", "R2", "24R", "Resistor_SMD:R_0603_1608Metric",
     205.74, 95.25, {"1": "D+_HDR", "2": "D+"}, []),
]

# Power-symbol decoration:
#   - one GND symbol so the GND net is grounded and the sheet shows it
#   - PWR_FLAG on each *user-supplied* power net (VBUS, VBUS_IN). These
#     tell ERC "yes this net is driven, just not by anything inside the
#     schematic"; without them ERC errors with power_pin_not_driven.
GND_POWER = [
    ("power:GND",      "#PWR01", "GND",      "", 231.14, 100.33, {"1": "GND"},     []),
    ("power:PWR_FLAG", "#FLG01", "PWR_FLAG", "",  45.72,  50.8,  {"1": "VBUS"},    []),
    ("power:PWR_FLAG", "#FLG02", "PWR_FLAG", "", 226.06,  60.96, {"1": "VBUS_IN"}, []),
    ("power:PWR_FLAG", "#FLG03", "PWR_FLAG", "",  45.72, 180.34, {"1": "GND"},     []),
]

# ---------------------------------------------------------------------
# Symbol extraction
# ---------------------------------------------------------------------

def extract_symbol_block(libfile_path, source_name, dest_short_name, lib_prefix):
    """Pull (symbol "<source_name>" ...) out of libfile_path, rename it,
    and return the renamed block as a string.

    - source_name: name inside the .kicad_sym (e.g. "R", "USBLC6-2P6").
    - dest_short_name: the name we want the embedded symbol to have for
      KiCad's purposes (e.g. "R", "USBLC6-2SC6"). Sub-symbols inside the
      block (like "USBLC6-2P6_0_1") get their prefix replaced too.
    - lib_prefix: library prefix to prepend on the outer name only
      (e.g. "Device" -> "(symbol \"Device:R\" ...)").
    """
    with open(libfile_path) as f:
        text = f.read()
    needle = f'\t(symbol "{source_name}"\n'
    start = text.find(needle)
    if start < 0:
        raise KeyError(f"{source_name} not in {libfile_path}")
    depth = 0
    end = start
    for i in range(start, len(text)):
        c = text[i]
        if c == '(':
            depth += 1
        elif c == ')':
            depth -= 1
            if depth == 0:
                end = i + 1
                break
    block = text[start:end]
    # Drop any (extends "...") line — we've absorbed the parent already.
    block = re.sub(r'\n\s*\(extends "[^"]+"\)', '', block)
    # Rename source -> dest in sub-symbol names and property values.
    if source_name != dest_short_name:
        block = block.replace(source_name, dest_short_name)
    # Now upgrade the outer header to include the lib prefix.
    block = block.replace(
        f'(symbol "{dest_short_name}"',
        f'(symbol "{lib_prefix}:{dest_short_name}"', 1)
    return block

def render_lib_symbols(lib_ids):
    out = ["\t(lib_symbols"]
    for lid in lib_ids:
        libfile, src, dst = LIB_LOC[lid]
        lib_prefix = lid.split(":")[0]
        body = extract_symbol_block(
            os.path.join(SYMBOLS_DIR, libfile), src, dst, lib_prefix)
        # Increase indent by 1 tab (block is already 1-tab-indented in lib).
        body = "\n".join("\t" + line for line in body.splitlines())
        out.append(body)
    out.append("\t)")
    return "\n".join(out)

# ---------------------------------------------------------------------
# Schematic content emitters
# ---------------------------------------------------------------------

def render_instance(comp, idx):
    lib_id, ref, value, footprint, x, y, pin_nets, nc = comp
    inst_uuid = fixed_uuid(f"inst-{ref}-{idx}")
    pins = SYMBOL_PINS[lib_id]
    pin_blocks = "\n".join(
        f'\t\t(pin "{p}"\n\t\t\t(uuid "{fixed_uuid(f"pin-{ref}-{p}")}")\n\t\t)'
        for p in sorted(pins)
    )
    # Reference / Value text placed to the right of the symbol so it
    # doesn't collide with the symbol body.
    label_dx = 5.08
    return f"""\t(symbol
\t\t(lib_id "{lib_id}")
\t\t(at {x} {y} 0)
\t\t(unit 1)
\t\t(exclude_from_sim no)
\t\t(in_bom yes)
\t\t(on_board yes)
\t\t(dnp no)
\t\t(uuid "{inst_uuid}")
\t\t(property "Reference" "{ref}"
\t\t\t(at {x + label_dx} {y - 2.54} 0)
\t\t\t(effects
\t\t\t\t(font (size 1.27 1.27))
\t\t\t\t(justify left)
\t\t\t)
\t\t)
\t\t(property "Value" "{value}"
\t\t\t(at {x + label_dx} {y} 0)
\t\t\t(effects
\t\t\t\t(font (size 1.27 1.27))
\t\t\t\t(justify left)
\t\t\t)
\t\t)
\t\t(property "Footprint" "{footprint}"
\t\t\t(at {x} {y} 0)
\t\t\t(effects (font (size 1.27 1.27)) (hide yes))
\t\t)
\t\t(property "Datasheet" "~"
\t\t\t(at {x} {y} 0)
\t\t\t(effects (font (size 1.27 1.27)) (hide yes))
\t\t)
{pin_blocks}
\t\t(instances
\t\t\t(project "{PROJECT_NAME}"
\t\t\t\t(path "/{SHEET_UUID}"
\t\t\t\t\t(reference "{ref}")
\t\t\t\t\t(unit 1)
\t\t\t\t)
\t\t\t)
\t\t)
\t)"""

def render_global_label(net, x, y, idx):
    return f"""\t(global_label "{net}"
\t\t(shape passive)
\t\t(at {x} {y} 0)
\t\t(fields_autoplaced yes)
\t\t(effects
\t\t\t(font (size 1.27 1.27))
\t\t\t(justify left)
\t\t)
\t\t(uuid "{fixed_uuid(f"glabel-{idx}-{net}-{x}-{y}")}")
\t)"""

def render_no_connect(x, y, idx):
    return f"""\t(no_connect
\t\t(at {x} {y})
\t\t(uuid "{fixed_uuid(f"nc-{idx}-{x}-{y}")}")
\t)"""

def pin_sheet_xy(comp, pin_num):
    lib_id, _, _, _, x, y, _, _ = comp
    lx, ly = SYMBOL_PINS[lib_id][pin_num]
    # Symbol space Y-up; sheet Y-down. Flip Y.
    return (x + lx, y - ly)

# ---------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------

def main():
    all_comps = PLACED + GND_POWER
    lib_ids = sorted({c[0] for c in all_comps})

    parts = []
    parts.append(f"""(kicad_sch
\t(version 20250114)
\t(generator "build_sch_py")
\t(generator_version "9.0")
\t(uuid "{SHEET_UUID}")
\t(paper "A4")""")
    parts.append(render_lib_symbols(lib_ids))

    # Component instances.
    for i, comp in enumerate(all_comps):
        parts.append(render_instance(comp, i))

    # Global labels for every used pin on every placed component
    # (GND power symbol gets one too).
    label_idx = 0
    for comp in all_comps:
        for pin_num, net in comp[6].items():
            px, py = pin_sheet_xy(comp, pin_num)
            parts.append(render_global_label(net, px, py, label_idx))
            label_idx += 1

    # No-connect markers (U1 pins 4 and 6 — the unused I/O3 and I/O4 of
    # USBLC6-2SC6).
    nc_idx = 0
    for comp in all_comps:
        for nc_pin in comp[7]:
            px, py = pin_sheet_xy(comp, nc_pin)
            parts.append(render_no_connect(px, py, nc_idx))
            nc_idx += 1

    parts.append("""\t(sheet_instances
\t\t(path "/"
\t\t\t(page "1")
\t\t)
\t)
\t(embedded_fonts no)
)""")

    out = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                       "usb_breakout.kicad_sch")
    with open(out, "w") as f:
        f.write("\n".join(parts))
        f.write("\n")
    print(f"Wrote {out}  ({len(parts)} blocks)")

if __name__ == "__main__":
    main()

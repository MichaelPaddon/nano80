# ROM images

This directory expects two files. They are **not** distributed with the
project — supply them yourself.

| File          | Size  | Content                                                  |
|---------------|-------|----------------------------------------------------------|
| `level2.rom`  | 12 KB | TRS-80 Model 1 Level 2 BASIC (three 4K chips concatenated) |
| `char.rom`    | ≤2 KB | Character generator with **full upper+lower glyph set** (lowercase mod) |

`make roms` converts each binary to a VHDL constant array used for BRAM
initialisation. See `tools/rom2vhd.py`.

The `char.rom` should be a public-domain reconstruction of the
lowercase-modified TRS-80 character generator (e.g. the version shipped
with trs80gp or MAME). 8 bits wide, 12 rows per glyph, 128–256 glyphs.

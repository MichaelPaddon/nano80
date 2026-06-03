# FatFs vendored under nano80

## Upstream

- **Project:** FatFs - Generic FAT Filesystem Module
- **Author:** ChaN
- **Version:** R0.15a (released 2024-11-22)
- **Source:** http://elm-chan.org/fsw/ff/arc/ff15a.zip
- **Site:** http://elm-chan.org/fsw/ff/00index_e.html
- **License:** BSD-1-clause (see LICENSE.txt)

## Tree

`source/` holds the unmodified upstream sources. `documents/` is
the application notes shipped with the zip. Only `source/ffconf.h`
carries a local edit.

## Local edits

- **source/ffconf.h** — `FF_CODE_PAGE` set to `437` (US English) so
  that `source/ffunicode.c` is no longer required at link time. The
  default `932` (Japanese DBCS) pulls in ~15 KLOC of conversion
  tables that we have no use for. With single-byte CP437, FatFs
  needs only `ff.c` (+ `diskio.c`, which we replace with our own
  glue at `firmware/diskio.c`).

## Disk-IO glue

`firmware/diskio.c` provides the disk_initialize / disk_status /
disk_read / disk_write / disk_ioctl entry points expected by FatFs,
calling into the nano80 SD-SPI driver (`firmware/sd.c`). The
upstream `source/diskio.c` is a stub and is not compiled into the
firmware.

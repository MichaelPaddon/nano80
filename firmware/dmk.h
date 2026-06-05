#ifndef NANO80_DMK_H
#define NANO80_DMK_H

#include "ff.h"

/*
 * DMK floppy format: a 16-byte file header followed by per-track images
 * that store the actual on-disk byte stream. Each track begins with a
 * 128-byte IDAM pointer table (64 little-endian entries, each pointing
 * at an ID address mark within the track; bit15 = double density), then
 * the raw track bytes (ID fields, gaps, data-address-marks, sector data,
 * CRCs). It can represent essentially any TRS-80 disk.
 *
 * Header:
 *   [0]   write protect (0xFF = WP)
 *   [1]   track count (cylinders)
 *   [2:3] track length (LE), includes the 128-byte IDAM table
 *   [4]   options: bit6 single-sided, bit4 single-density
 *
 * Only 256-byte sectors are served (the RTL sector buffer is fixed).
 *
 * dmk_detect(): 1 if the open file validates as DMK.
 * dmk_read_sector(): reads (track, side, sector) into buf[256]; sets
 * *dam (1 = directory/deleted DAM). Non-zero return = record-not-found.
 */
int dmk_detect(FIL *fp);
int dmk_read_sector(FIL *fp, unsigned int track, unsigned int side,
                    unsigned int sector, unsigned char *buf, int *dam);
/* Overwrite a sector's data field in place (f_write + f_sync) and set its
 * data-address-mark (deldam != 0 selects the directory/deleted DAM). The
 * ID field and CRCs are untouched. Returns 0 on success; non-zero reason
 * code (1 = sector not on track). */
int dmk_write_sector(FIL *fp, unsigned int track, unsigned int side,
                     unsigned int sector, const unsigned char *buf, int deldam);

/* Format a track: build a standard 10x256 single-density track image
 * (IDAM table + framed sectors, data filled with `fill`) and write it in
 * place. The file's DMK header must already exist (tracklen/sides). All
 * sectors get the normal DAM. Returns 0 on success. */
int dmk_format_track(FIL *fp, unsigned int track, unsigned int side,
                     const unsigned char *fill);

/* Create a blank DMK image: 16-byte header (single-sided single-density,
 * `tracks` tracks) plus every track built with `fill` data. */
int dmk_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill);

#endif /* NANO80_DMK_H */

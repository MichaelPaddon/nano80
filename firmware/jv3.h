#ifndef NANO80_JV3_H
#define NANO80_JV3_H

#include "ff.h"

/*
 * JV3 floppy format: a fixed 8704-byte header block of 2901 three-byte
 * sector-id entries (track, sector, flags) plus a write-protect byte,
 * followed by tightly-packed sector data in header order. Unlike JV1 it
 * carries explicit per-sector side, density, size and data-address-mark,
 * so it can represent disks JV1 cannot (e.g. NEWDOS/80 directories).
 *
 * Only 256-byte sectors are served (the RTL sector buffer is fixed at
 * 256 bytes); a request for any other size returns record-not-found.
 *
 * jv3_detect(): returns 1 if the open file's header validates as JV3.
 * jv3_read_sector(): reads (track, side, sector) into buf[256]. On
 * success returns 0 and sets *dam (1 = directory/deleted DAM). Non-zero
 * is a record-not-found reason code.
 */
int jv3_detect(FIL *fp);
int jv3_read_sector(FIL *fp, unsigned int track, unsigned int side,
                    unsigned int sector, unsigned char *buf, int *dam);
/* Overwrite an existing 256-byte sector in place (f_write + f_sync) and
 * set its data-address-mark (deldam != 0 selects the directory/deleted
 * DAM). Returns 0 on success; non-zero reason code (1 = sector absent). */
int jv3_write_sector(FIL *fp, unsigned int track, unsigned int side,
                     unsigned int sector, const unsigned char *buf, int deldam);

/* Format a track: lay down (or re-initialise) its 10 sectors filled with
 * `fill`. Existing sectors are overwritten; missing ones are allocated and
 * appended. All sectors get the normal DAM (the directory DAM is applied
 * later by a deleted-DAM Write Sector). */
int jv3_format_track(FIL *fp, unsigned int track, unsigned int side,
                     const unsigned char *fill);

/* Create a blank JV3 image: header with `tracks`*10 allocated 256-byte
 * sectors (normal DAM) plus their `fill` data. */
int jv3_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill);

#endif /* NANO80_JV3_H */

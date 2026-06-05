#ifndef NANO80_JV1_H
#define NANO80_JV1_H

#include "ff.h"

/*
 * JV1 floppy format: raw 256-byte sectors, single density, single
 * sided, 10 sectors/track (sectors 0..9). No header. The directory
 * track (17) carries a directory data-address-mark.
 *
 * Reads sector `sector` of `track` into buf[256]. On success returns 0
 * and sets *dam (1 = directory DAM, for track 17). Returns non-zero on
 * record-not-found (bad sector/track or short read).
 */
int jv1_read_sector(FIL *fp, unsigned int track, unsigned int sector,
                    unsigned char *buf, int *dam);

/* Overwrite the raw 256-byte sector in place (f_write + f_sync). Returns
 * 0 on success; non-zero reason code (1 = bad sector, 2 = past EOF). */
int jv1_write_sector(FIL *fp, unsigned int track, unsigned int sector,
                     const unsigned char *buf);

/* Lay down (format) all 10 sectors of `track`, filled with `fill` (a
 * 256-byte pattern, normally 0xE5). Grows the file as needed. Returns 0
 * on success. */
int jv1_format_track(FIL *fp, unsigned int track, const unsigned char *fill);

/* Create a blank JV1 image of `tracks` tracks (all sectors `fill`). */
int jv1_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill);

#endif /* NANO80_JV1_H */

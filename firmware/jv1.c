/*
 * JV1 floppy format driver. See jv1.h.
 *
 * JV1 stores sectors back-to-back with no metadata:
 *   offset = (track * 10 + sector) * 256
 * The directory track (17) is reported with the directory DAM so the
 * DOS can distinguish it (xtrs JV1 convention).
 */

#include "jv1.h"

#define JV1_SPT        10u    /* sectors per track (single density) */
#define JV1_SECSZ      256u
#define JV1_DIR_TRACK  17u

int jv1_read_sector(FIL *fp, unsigned int track, unsigned int sector,
                    unsigned char *buf, int *dam)
{
    UINT br;
    unsigned int offset;

    /* Non-zero returns are distinct reason codes for diagnostics:
     * 1 = sector out of range, 2 = offset past EOF, 3 = lseek failed,
     * 4 = read failed/short. */
    if (sector >= JV1_SPT) return 1;

    offset = (track * JV1_SPT + sector) * JV1_SECSZ;
    if (offset + JV1_SECSZ > (unsigned int) f_size(fp)) return 2;

    if (f_lseek(fp, offset) != FR_OK) return 3;
    if (f_read(fp, buf, JV1_SECSZ, &br) != FR_OK || br != JV1_SECSZ) return 4;

    *dam = (track == JV1_DIR_TRACK) ? 1 : 0;
    return 0;
}

int jv1_write_sector(FIL *fp, unsigned int track, unsigned int sector,
                     const unsigned char *buf)
{
    UINT bw;
    unsigned int offset;

    if (sector >= JV1_SPT) return 1;
    offset = (track * JV1_SPT + sector) * JV1_SECSZ;
    /* JV1 has no metadata: overwrite the raw 256-byte slot in place. The
     * file must already be long enough (no implicit grow). */
    if (offset + JV1_SECSZ > (unsigned int) f_size(fp)) return 2;

    if (f_lseek(fp, offset) != FR_OK) return 3;
    if (f_write(fp, buf, JV1_SECSZ, &bw) != FR_OK || bw != JV1_SECSZ) return 4;
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

int jv1_format_track(FIL *fp, unsigned int track, const unsigned char *fill)
{
    UINT bw;
    unsigned int offset = track * JV1_SPT * JV1_SECSZ;   /* track*2560 */
    unsigned int s;

    /* JV1 geometry is implicit: a formatted track is just its 10 sectors
     * laid down (filled with the format byte). The file grows as tracks
     * are formatted in order; the directory DAM is synthesised on read. */
    if (f_lseek(fp, offset) != FR_OK) return 3;
    for (s = 0; s < JV1_SPT; s++) {
        if (f_write(fp, fill, JV1_SECSZ, &bw) != FR_OK || bw != JV1_SECSZ)
            return 4;
    }
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

int jv1_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill)
{
    unsigned int t;
    for (t = 0; t < tracks; t++) {
        int rc = jv1_format_track(fp, t, fill);
        if (rc) return rc;
    }
    return 0;
}

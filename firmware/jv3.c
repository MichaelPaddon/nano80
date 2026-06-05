/*
 * JV3 floppy format driver. See jv3.h.
 *
 * Layout (Tim Mann's dskspec):
 *   offset 0      : 2901 x 3-byte sector-id entries (track, sector, flags)
 *   offset 0x2200 : sector data, tightly packed in header order
 * A second header+data block follows iff the file is long enough; most
 * disks (<= 2901 sectors) use only the first block, which is all we read.
 *
 * flags bits:
 *   0x80 density (1=dden)   0x60 DAM    0x10 side
 *   0x08 CRC error          0x04 short  0x03 size code
 *
 * Size code -> bytes differs for in-use vs free entries:
 *   in-use: 0=256 1=128 2=1024 3=512
 *   free  : 0=512 1=1024 2=128 3=256   (flags = 0xFC | free-code)
 * Free sectors still occupy file space, so their size counts when
 * walking to a later sector's data block.
 */

#include "jv3.h"

#define JV3_ENTRIES    2901u
#define JV3_HDR_SIZE   0x2200u        /* 2901*3 + 1 write-protect byte */
#define JV3_FREE_TRK   0xFFu

#define JV3_DAM        0x60u
#define JV3_SIDE       0x10u
#define JV3_SIZE       0x03u
#define JV3_DAM_DIR    0x60u          /* F8 (deleted) = directory DAM (SD) */
#define JV3_DIR_TRACK  17u

#define SECSZ          256u

/* In-use and free size-code tables (index = flags & 0x03). */
static const unsigned int used_size[4] = { 256u, 128u, 1024u, 512u };
static const unsigned int free_size[4] = { 512u, 1024u, 128u, 256u };

/* The 2901-entry header is 8703 bytes; pull it in chunks into a small
 * stack buffer rather than holding it all (boot-ROM stack is precious).
 * Each entry is 3 bytes; read a window at a time. */
#define HDR_WIN  192u                  /* 64 entries per read (multiple of 3) */

int jv3_detect(FIL *fp)
{
    unsigned char win[HDR_WIN];
    UINT br;
    unsigned int e;
    int saw_used = 0;

    if ((unsigned int) f_size(fp) < JV3_HDR_SIZE) return 0;
    if (f_lseek(fp, 0) != FR_OK) return 0;

    /* Validate every entry: free (0xFF track) or a plausible in-use id. */
    e = 0;
    while (e < JV3_ENTRIES) {
        unsigned int n, i;
        if (f_read(fp, win, HDR_WIN, &br) != FR_OK) return 0;
        n = br / 3u;
        if (n == 0) break;
        for (i = 0; i < n && e < JV3_ENTRIES; i++, e++) {
            unsigned char t = win[3 * i];
            unsigned char s = win[3 * i + 1];
            if (t == JV3_FREE_TRK) continue;     /* free / unused */
            if (t > 96u) return 0;
            if (s > 35u) return 0;
            saw_used = 1;
        }
    }
    return saw_used;
}

/* Walk the header (block 0) and return the file offset of the data block
 * for the in-use sector matching (track, side, sector), or 0 if absent.
 * On a hit *flags receives the entry's flags byte and, if hdr_off is
 * non-NULL, *hdr_off receives the byte offset of the 3-byte header entry. */
static unsigned int jv3_locate(FIL *fp, unsigned int track, unsigned int side,
                               unsigned int sector, unsigned char *flags,
                               unsigned int *hdr_off)
{
    unsigned char win[HDR_WIN];
    UINT br;
    unsigned int e;
    unsigned int data_off = JV3_HDR_SIZE;

    if (f_lseek(fp, 0) != FR_OK) return 0;

    e = 0;
    while (e < JV3_ENTRIES) {
        unsigned int n, i;
        if (f_read(fp, win, HDR_WIN, &br) != FR_OK) return 0;
        n = br / 3u;
        if (n == 0) break;
        for (i = 0; i < n && e < JV3_ENTRIES; i++, e++) {
            unsigned char t = win[3 * i];
            unsigned char s = win[3 * i + 1];
            unsigned char f = win[3 * i + 2];
            if (t == JV3_FREE_TRK) {
                data_off += free_size[f & JV3_SIZE];
            } else {
                if (t == track && s == sector &&
                    ((f & JV3_SIDE) ? 1u : 0u) == side) {
                    *flags = f;
                    if (hdr_off) *hdr_off = e * 3u;
                    return data_off;
                }
                data_off += used_size[f & JV3_SIZE];
            }
        }
    }
    return 0;
}

int jv3_read_sector(FIL *fp, unsigned int track, unsigned int side,
                    unsigned int sector, unsigned char *buf, int *dam)
{
    UINT br;
    unsigned char flags = 0;
    unsigned int off = jv3_locate(fp, track, side, sector, &flags, 0);

    if (off == 0) return 1;
    if (used_size[flags & JV3_SIZE] != SECSZ) return 1;  /* 256-byte only */
    if (off + SECSZ > (unsigned int) f_size(fp)) return 2;

    if (f_lseek(fp, off) != FR_OK) return 3;
    if (f_read(fp, buf, SECSZ, &br) != FR_OK || br != SECSZ) return 4;

    /* Directory/deleted data-address-marks (anything but normal FB) set
     * the WD179x record-type bit, matching the JV1 directory convention. */
    *dam = (flags & JV3_DAM) ? 1 : 0;
    return 0;
}

int jv3_write_sector(FIL *fp, unsigned int track, unsigned int side,
                     unsigned int sector, const unsigned char *buf, int deldam)
{
    UINT bw;
    unsigned char flags = 0;
    unsigned int hdr_off = 0;
    unsigned int off = jv3_locate(fp, track, side, sector, &flags, &hdr_off);

    /* Only overwrite an existing 256-byte sector; allocating new sectors
     * (growing the header/data) isn't supported. */
    if (off == 0) return 1;
    if (used_size[flags & JV3_SIZE] != SECSZ) return 1;
    if (off + SECSZ > (unsigned int) f_size(fp)) return 2;

    if (f_lseek(fp, off) != FR_OK) return 3;
    if (f_write(fp, buf, SECSZ, &bw) != FR_OK || bw != SECSZ) return 4;

    /* Set the sector's data-address-mark per the Write Sector command:
     * deldam selects the directory (deleted) DAM, else normal. This is how
     * the DOS marks directory sectors during FORMAT. */
    {
        unsigned char nf = (unsigned char)
            ((flags & ~JV3_DAM) | (deldam ? JV3_DAM_DIR : 0u));
        if (nf != flags) {
            if (f_lseek(fp, hdr_off + 2u) != FR_OK) return 3;
            if (f_write(fp, &nf, 1, &bw) != FR_OK || bw != 1) return 4;
        }
    }
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

int jv3_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill)
{
    UINT bw;
    unsigned char buf[252];               /* 84 entries; multiple of 3 */
    unsigned int used = tracks * 10u;     /* allocated sectors */
    unsigned int e = 0, k;

    /* Header: 2901 three-byte entries then a write-protect byte. Allocate
     * the first `used` entries (track, sector, normal DAM) in order so the
     * data packs sequentially; the rest are free (0xFF). */
    if (f_lseek(fp, 0) != FR_OK) return 3;
    while (e < JV3_ENTRIES) {
        unsigned int bi = 0;
        while (bi < sizeof buf && e < JV3_ENTRIES) {
            if (e < used) {
                buf[bi++] = (unsigned char) (e / 10u);   /* track */
                buf[bi++] = (unsigned char) (e % 10u);   /* sector */
                buf[bi++] = 0x00;                        /* 256B, SD, FB DAM */
            } else {
                buf[bi++] = 0xFF; buf[bi++] = 0xFF; buf[bi++] = 0xFF;
            }
            e++;
        }
        if (f_write(fp, buf, bi, &bw) != FR_OK || bw != bi) return 4;
    }
    {
        unsigned char wp = 0x00;          /* writable */
        if (f_write(fp, &wp, 1, &bw) != FR_OK || bw != 1) return 4;
    }
    /* Data area: one 256-byte block per allocated sector, header order. */
    for (k = 0; k < used; k++) {
        if (f_write(fp, fill, SECSZ, &bw) != FR_OK || bw != SECSZ) return 4;
    }
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

/* Byte offset of the first free header entry (track == 0xFF), or -1. */
static int jv3_free_slot(FIL *fp)
{
    unsigned char win[HDR_WIN];
    UINT br;
    unsigned int e = 0;
    if (f_lseek(fp, 0) != FR_OK) return -1;
    while (e < JV3_ENTRIES) {
        unsigned int n, i;
        if (f_read(fp, win, HDR_WIN, &br) != FR_OK) return -1;
        n = br / 3u;
        if (n == 0) break;
        for (i = 0; i < n && e < JV3_ENTRIES; i++, e++) {
            if (win[3 * i] == JV3_FREE_TRK) return (int) (e * 3u);
        }
    }
    return -1;
}

int jv3_format_track(FIL *fp, unsigned int track, unsigned int side,
                     const unsigned char *fill)
{
    UINT bw;
    unsigned int s;

    for (s = 0; s < 10u; s++) {
        unsigned char flags = 0;
        unsigned int off = jv3_locate(fp, track, side, s, &flags, 0);
        if (off != 0) {
            /* Sector already present (blank was pre-allocated, or a
             * reformat): just re-initialise its data. */
            if (f_lseek(fp, off) != FR_OK) return 3;
            if (f_write(fp, fill, SECSZ, &bw) != FR_OK || bw != SECSZ) return 4;
        } else {
            /* Allocate a new entry and append its data at end-of-file.
             * Sequential formatting fills the header in order, so the
             * appended block lands at the entry's packed offset. */
            int slot = jv3_free_slot(fp);
            unsigned char hdr[3];
            unsigned int eof;
            if (slot < 0) return 1;                /* header full */
            hdr[0] = (unsigned char) track;
            hdr[1] = (unsigned char) s;
            /* Normal data-address-mark for every track: the directory DAM
             * is applied later, when the DOS writes the directory with a
             * deleted-DAM Write Sector. size code 0 = 256, density single. */
            hdr[2] = (unsigned char) (side ? JV3_SIDE : 0u);
            if (f_lseek(fp, (unsigned int) slot) != FR_OK) return 3;
            if (f_write(fp, hdr, 3, &bw) != FR_OK || bw != 3) return 4;
            eof = (unsigned int) f_size(fp);
            if (f_lseek(fp, eof) != FR_OK) return 3;
            if (f_write(fp, fill, SECSZ, &bw) != FR_OK || bw != SECSZ) return 4;
        }
    }
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

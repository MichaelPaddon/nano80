/*
 * DMK floppy format driver. See dmk.h.
 *
 * Reading a sector:
 *   1. Locate the track image: offset = 16 + (track*sides + side)*tracklen.
 *   2. Read the 128-byte IDAM table; each non-zero entry's low 14 bits is
 *      the byte offset (within the track) of an ID address mark (0xFE).
 *   3. At that offset parse the ID field: FE, track, side, sector, size,
 *      CRC, CRC. Match (track, side, sector).
 *   4. Scan forward for the data-address-mark (0xF8..0xFB), after which
 *      the sector's data bytes follow.
 *
 * Single-density images may store each track byte twice ("doubling");
 * we auto-detect that per IDAM (an FE immediately followed by FE) and
 * step by 2 when reading the ID/DAM/data. Double-density images step
 * by 1 (the FE sits at the pointer; any A1 preamble precedes it and is
 * irrelevant to a value-based scan).
 */

#include "dmk.h"

#define DMK_HDR       16u
#define IDAM_TABLE    128u
#define DMK_OPT_SS    0x40u           /* single-sided */

#define SECSZ         256u
/* Window read at an IDAM, large enough to cover FE + ID(6) + gap + DAM
 * even when single-density bytes are doubled. */
#define IDWIN         128u

/* Scratch for the doubled-byte (single-density) data read. File-scope so
 * the 512-byte buffer never lands on the precious boot-ROM stack; only
 * fdc_service (single-threaded) reaches the DMK reader. */
static unsigned char dmk_d2[2 * SECSZ];

/* Track-build scratch for format (a whole single-density track image).
 * File-scope for the same stack reason. */
#define DMK_TRACK_MAX  3600u
#define DMK_DIR_TRACK  17u
static unsigned char dmk_track[DMK_TRACK_MAX];

int dmk_detect(FIL *fp)
{
    unsigned char h[DMK_HDR];
    UINT br;
    unsigned int tracks, tracklen, sides, expect;
    unsigned int sz = (unsigned int) f_size(fp);

    if (sz < DMK_HDR + IDAM_TABLE) return 0;
    if (f_lseek(fp, 0) != FR_OK) return 0;
    if (f_read(fp, h, DMK_HDR, &br) != FR_OK || br != DMK_HDR) return 0;

    if (h[0] != 0x00 && h[0] != 0xFF) return 0;         /* write-protect */
    tracks   = h[1];
    if (tracks == 0 || tracks > 96) return 0;
    tracklen = h[2] | ((unsigned int) h[3] << 8);
    if (tracklen < 0x80 || tracklen > 0x3FFF) return 0;
    if (h[4] & 0x2E) return 0;                           /* reserved bits */
    if (h[5] || h[6] || h[7] || h[8] || h[9] || h[10] || h[11]) return 0;

    sides  = (h[4] & DMK_OPT_SS) ? 1u : 2u;
    expect = DMK_HDR + tracks * sides * tracklen;
    return sz == expect;
}

/* Locate the data bytes of sector (track, side, sector) within the track
 * image. On success returns 0, sets *data_off to the absolute file offset
 * of the first data byte, *step to 1 (normal) or 2 (single-density bytes
 * doubled), and *dam to the data-address-mark byte. Non-zero = reason
 * code (1 = sector not on track / unsupported size). */
static int dmk_locate(FIL *fp, unsigned int track, unsigned int side,
                      unsigned int sector, unsigned int *data_off,
                      unsigned int *step_out, unsigned char *dam_out)
{
    unsigned char h[DMK_HDR];
    unsigned char tab[IDAM_TABLE];
    UINT br;
    unsigned int tracklen, sides, base, fidx;
    int i;

    if (f_lseek(fp, 0) != FR_OK) return 3;
    if (f_read(fp, h, DMK_HDR, &br) != FR_OK || br != DMK_HDR) return 4;
    tracklen = h[2] | ((unsigned int) h[3] << 8);
    sides    = (h[4] & DMK_OPT_SS) ? 1u : 2u;

    if (side >= sides) return 1;
    fidx = track * sides + side;
    base = DMK_HDR + fidx * tracklen;
    if (base + tracklen > (unsigned int) f_size(fp)) return 2;

    if (f_lseek(fp, base) != FR_OK) return 3;
    if (f_read(fp, tab, IDAM_TABLE, &br) != FR_OK || br != IDAM_TABLE) return 4;

    for (i = 0; i < 64; i++) {
        unsigned int ent = tab[2 * i] | ((unsigned int) tab[2 * i + 1] << 8);
        unsigned char w[IDWIN];
        unsigned int off, win, datapos;
        unsigned int step, p, k;
        unsigned char dm;

        if ((ent & 0x3FFF) == 0) continue;        /* empty slot */
        off = ent & 0x3FFF;
        if (off + 8u >= tracklen) continue;

        /* Pull a window covering the ID field, gap and DAM in one read. */
        win = tracklen - off;
        if (win > IDWIN) win = IDWIN;
        if (f_lseek(fp, base + off) != FR_OK) return 3;
        if (f_read(fp, w, win, &br) != FR_OK || br != win) return 4;

        if (w[0] != 0xFE) continue;               /* not an ID address mark */
        step = (win > 1 && w[1] == 0xFE) ? 2u : 1u;
        if (off + 7u * step >= tracklen) continue;

        /* ID field: FE track side sector size crc crc. */
        if (w[1 * step] != track || w[2 * step] != side ||
            w[3 * step] != sector) continue;
        if ((128u << w[4 * step]) != SECSZ) return 1;  /* 256-byte only */

        /* Scan forward for the data-address-mark after the ID CRC. */
        p = 7u * step;
        dm = 0;
        for (k = 0; k < 60u && p < win; k++) {
            if (w[p] >= 0xF8 && w[p] <= 0xFB) { dm = w[p]; break; }
            p += step;
        }
        if (dm == 0) return 1;                     /* no DAM found */

        datapos = off + p + step;                 /* first data byte */
        if (step == 2u && datapos + 2u * SECSZ > tracklen) return 1;
        if (step == 1u && datapos + SECSZ > tracklen) return 1;

        *data_off = base + datapos;
        *step_out = step;
        *dam_out  = dm;
        return 0;
    }
    return 1;                                      /* sector not on track */
}

int dmk_read_sector(FIL *fp, unsigned int track, unsigned int side,
                    unsigned int sector, unsigned char *buf, int *dam)
{
    UINT br;
    unsigned int off, step, k;
    unsigned char dm;
    int rc = dmk_locate(fp, track, side, sector, &off, &step, &dm);
    if (rc != 0) return rc;

    if (step == 1u) {
        if (f_lseek(fp, off) != FR_OK) return 3;
        if (f_read(fp, buf, SECSZ, &br) != FR_OK || br != SECSZ) return 4;
    } else {
        /* Doubled single-density: read 512, keep every other byte. */
        if (f_lseek(fp, off) != FR_OK) return 3;
        if (f_read(fp, dmk_d2, 2 * SECSZ, &br) != FR_OK || br != 2 * SECSZ)
            return 4;
        for (k = 0; k < SECSZ; k++) buf[k] = dmk_d2[2 * k];
    }
    *dam = (dm != 0xFB) ? 1 : 0;
    return 0;
}

int dmk_write_sector(FIL *fp, unsigned int track, unsigned int side,
                     unsigned int sector, const unsigned char *buf, int deldam)
{
    UINT bw;
    unsigned int off, step, k;
    unsigned char dm;
    int rc = dmk_locate(fp, track, side, sector, &off, &step, &dm);
    if (rc != 0) return rc;

    /* Set the data-address-mark per the Write Sector command: deldam picks
     * the directory (deleted, 0xF8) DAM, else normal (0xFB). The DAM byte
     * sits one step before the data. step==2 writes the doubled copy too. */
    {
        unsigned char nd = deldam ? 0xF8u : 0xFBu;
        if (nd != dm) {
            if (f_lseek(fp, off - step) != FR_OK) return 3;
            if (f_write(fp, &nd, 1, &bw) != FR_OK || bw != 1) return 4;
            if (step == 2u) {
                if (f_lseek(fp, off - 1u) != FR_OK) return 3;
                if (f_write(fp, &nd, 1, &bw) != FR_OK || bw != 1) return 4;
            }
        }
    }

    /* Overwrite the data field in place. The ID field and CRCs are left
     * as-is (reads ignore the data CRC). step==2 writes each byte twice. */
    if (step == 1u) {
        if (f_lseek(fp, off) != FR_OK) return 3;
        if (f_write(fp, buf, SECSZ, &bw) != FR_OK || bw != SECSZ) return 4;
    } else {
        for (k = 0; k < SECSZ; k++) {
            dmk_d2[2 * k]     = buf[k];
            dmk_d2[2 * k + 1] = buf[k];
        }
        if (f_lseek(fp, off) != FR_OK) return 3;
        if (f_write(fp, dmk_d2, 2 * SECSZ, &bw) != FR_OK || bw != 2 * SECSZ)
            return 4;
    }
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

int dmk_format_track(FIL *fp, unsigned int track, unsigned int side,
                     const unsigned char *fill)
{
    unsigned char h[DMK_HDR];
    UINT br, bw;
    unsigned int tracklen, sides, base, fidx, pos, s, k;
    unsigned int idam[10];

    if (f_lseek(fp, 0) != FR_OK) return 3;
    if (f_read(fp, h, DMK_HDR, &br) != FR_OK || br != DMK_HDR) return 4;
    tracklen = h[2] | ((unsigned int) h[3] << 8);
    sides    = (h[4] & DMK_OPT_SS) ? 1u : 2u;
    if (side >= sides) return 1;
    if (tracklen < 256u || tracklen > DMK_TRACK_MAX) return 1;
    fidx = track * sides + side;
    base = DMK_HDR + fidx * tracklen;

    /* Default the whole track to gap (0xFF), then clear the 128-byte IDAM
     * pointer table. */
    for (k = 0; k < tracklen; k++) dmk_track[k] = 0xFFu;
    for (k = 0; k < IDAM_TABLE; k++) dmk_track[k] = 0x00u;

    /* Lay 10 single-density sectors after a short leading gap. Bytes that
     * matter to the reader: the 0xFE ID mark, the 4-byte ID, and the
     * 0xF8/0xFB data-address-mark before the 256 data bytes. CRCs are
     * placeholders (reads don't check them). */
    pos = IDAM_TABLE + 32u;
    if (pos + 10u * 297u > tracklen) return 1;        /* track too short */
    for (s = 0; s < 10u; s++) {
        for (k = 0; k < 6u; k++) dmk_track[pos++] = 0x00u;   /* sync */
        idam[s] = pos;                                       /* -> 0xFE */
        dmk_track[pos++] = 0xFEu;
        dmk_track[pos++] = (unsigned char) track;
        dmk_track[pos++] = (unsigned char) side;
        dmk_track[pos++] = (unsigned char) s;
        dmk_track[pos++] = 0x01u;                            /* size 256 */
        dmk_track[pos++] = 0x00u;                            /* ID CRC hi */
        dmk_track[pos++] = 0x00u;                            /* ID CRC lo */
        for (k = 0; k < 11u; k++) dmk_track[pos++] = 0xFFu;  /* gap */
        /* Normal DAM on every track; the directory DAM is written later by
         * the DOS via a deleted-DAM Write Sector. */
        dmk_track[pos++] = 0xFBu;                            /* DAM */
        for (k = 0; k < SECSZ; k++) dmk_track[pos++] = fill[k];
        dmk_track[pos++] = 0x00u;                            /* data CRC hi */
        dmk_track[pos++] = 0x00u;                            /* data CRC lo */
        for (k = 0; k < 14u; k++) dmk_track[pos++] = 0xFFu;  /* gap */
    }

    /* IDAM pointer table: little-endian offset of each 0xFE; bit15 = 0
     * marks single density. */
    for (s = 0; s < 10u; s++) {
        dmk_track[2 * s]     = (unsigned char) (idam[s] & 0xFFu);
        dmk_track[2 * s + 1] = (unsigned char) ((idam[s] >> 8) & 0x3Fu);
    }

    if (f_lseek(fp, base) != FR_OK) return 3;
    if (f_write(fp, dmk_track, tracklen, &bw) != FR_OK || bw != tracklen)
        return 4;
    if (f_sync(fp) != FR_OK) return 4;
    return 0;
}

#define DMK_DEF_TRACKLEN  3264u

int dmk_create_blank(FIL *fp, unsigned int tracks, const unsigned char *fill)
{
    UINT bw;
    unsigned char hdr[DMK_HDR];
    unsigned int i, t;

    for (i = 0; i < DMK_HDR; i++) hdr[i] = 0x00u;
    hdr[0] = 0x00u;                                   /* writable */
    hdr[1] = (unsigned char) tracks;
    hdr[2] = (unsigned char) (DMK_DEF_TRACKLEN & 0xFFu);
    hdr[3] = (unsigned char) (DMK_DEF_TRACKLEN >> 8);
    hdr[4] = 0x50u;                                   /* single-sided, SD */

    if (f_lseek(fp, 0) != FR_OK) return 3;
    if (f_write(fp, hdr, DMK_HDR, &bw) != FR_OK || bw != DMK_HDR) return 4;
    /* Build every track (grows the file to its full size). */
    for (t = 0; t < tracks; t++) {
        int rc = dmk_format_track(fp, t, 0, fill);
        if (rc) return rc;
    }
    return 0;
}

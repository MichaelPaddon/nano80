/*
 * Floppy mailbox driver. See fdc.h and docs/fdc-interface.md.
 *
 * Read-only across JV1/JV3/DMK. The format of each mounted image is
 * auto-detected at mount time (DMK and JV3 carry validatable headers;
 * JV1 is the raw fallback) and reads dispatch to the matching driver.
 */

#include "fdc.h"
#include "jv1.h"
#include "jv3.h"
#include "dmk.h"

/* Mailbox registers (word-addressed) and the 256-byte sector buffer. */
#define FDC_REG_BASE  ((volatile unsigned int *) 0x00060000u)
#define FDC_REQUEST   0u    /* read  */
#define FDC_RESPONSE  1u    /* write */
#define FDC_CONTROL   2u    /* read  */
#define FDC_DRIVEWP   3u    /* write: per-drive write-protect mask (bits 3:0) */
#define FDC_BUF       ((volatile unsigned int *) 0x00061000u)  /* 64 words */

/* REQUEST bits. */
#define REQ_VALID     0x00000001u
#define REQ_ISWRITE   0x00000002u
#define REQ_ISFMT     0x00000020u   /* format-track (Write Track) */
#define REQ_DELDAM    0x00000040u   /* Write Sector deleted (directory) DAM */
#define REQ_DRIVE(r)  (((r) >> 2) & 0x3u)
#define REQ_SIDE(r)   (((r) >> 4) & 0x1u)
#define REQ_TRACK(r)  (((r) >> 8) & 0xFFu)
#define REQ_SECTOR(r) (((r) >> 16) & 0xFFu)

/* RESPONSE status codes (bits 2:1). */
#define RESP_OK       0u
#define RESP_RNF      1u
#define RESP_CRC      2u

static FIL          *drive_fp[FDC_NDRIVE]  = { 0, 0, 0, 0 };
static unsigned char  drive_fmt[FDC_NDRIVE] = { 0, 0, 0, 0 };

/* Per-drive write-protect mask mirrored to the RTL (bit d = 1 → drive d
 * is read-only). Reset default in hardware is all-protected; firmware
 * clears a bit when it mounts a writable image. */
static unsigned int   drive_wp = 0xFu;

/* Scratch sector. File-scope (not stack) — fdc_service runs in the hot
 * event loop and the boot-ROM stack is precious. */
static unsigned char sec_buf[256];

void fdc_set_wp(int drive, int wp)
{
    if (drive < 0 || drive >= FDC_NDRIVE) return;
    if (wp) drive_wp |=  (1u << drive);
    else    drive_wp &= ~(1u << drive);
    FDC_REG_BASE[FDC_DRIVEWP] = drive_wp & 0xFu;
}

int fdc_create_blank(FIL *fp, int fmt, int tracks)
{
    int i;
    if (fp == 0 || tracks <= 0 || tracks > 96) return -1;
    for (i = 0; i < 256; i++) sec_buf[i] = 0xE5u;     /* format fill byte */
    switch (fmt) {
    case FDC_FMT_JV3: return jv3_create_blank(fp, (unsigned int) tracks, sec_buf);
    case FDC_FMT_DMK: return dmk_create_blank(fp, (unsigned int) tracks, sec_buf);
    case FDC_FMT_JV1:
    default:          return jv1_create_blank(fp, (unsigned int) tracks, sec_buf);
    }
}

int fdc_image_wp(int drive)
{
    FIL *fp;
    if (drive < 0 || drive >= FDC_NDRIVE) return 1;
    fp = drive_fp[drive];
    if (fp == 0) return 1;
    /* DMK carries an in-image write-protect flag in header byte 0
     * (0xFF = protected). Honour it so a pristine image isn't modified
     * by a DOS that writes on boot. JV1 has no such flag; JV3's
     * write-protect byte has ambiguous polarity, so neither is honoured
     * here — those rely on the SD file's read-only attribute. */
    if (drive_fmt[drive] == FDC_FMT_DMK) {
        unsigned char b;
        UINT br;
        if (f_lseek(fp, 0) == FR_OK &&
            f_read(fp, &b, 1, &br) == FR_OK && br == 1) {
            return (b == 0xFFu) ? 1 : 0;
        }
        return 1;                      /* can't tell → protect */
    }
    return 0;
}

int fdc_detect(FIL *fp)
{
    if (fp == 0) return FDC_FMT_NONE;
    /* Detect most-specific first; JV1 (raw) is the fallback. */
    if (dmk_detect(fp)) return FDC_FMT_DMK;
    if (jv3_detect(fp)) return FDC_FMT_JV3;
    return FDC_FMT_JV1;
}

void fdc_mount(int drive, FIL *fp)
{
    if (drive < 0 || drive >= FDC_NDRIVE) return;
    drive_fp[drive]  = fp;
    drive_fmt[drive] = (unsigned char) fdc_detect(fp);
}

void fdc_unmount(int drive)
{
    if (drive >= 0 && drive < FDC_NDRIVE) {
        drive_fp[drive]  = 0;
        drive_fmt[drive] = FDC_FMT_NONE;
    }
}

int fdc_format(int drive)
{
    if (drive < 0 || drive >= FDC_NDRIVE) return FDC_FMT_NONE;
    return drive_fmt[drive];
}

const char *fdc_format_name(int drive)
{
    switch (fdc_format(drive)) {
    case FDC_FMT_JV1: return "JV1";
    case FDC_FMT_JV3: return "JV3";
    case FDC_FMT_DMK: return "DMK";
    default:          return "--";
    }
}

void fdc_service(void)
{
    unsigned int req = FDC_REG_BASE[FDC_REQUEST];
    unsigned int drive, track, sector, side;
    unsigned int status = RESP_RNF;
    int dam = 0;
    int rc = 1;
    FIL *fp;

    if ((req & REQ_VALID) == 0u) return;

    drive  = REQ_DRIVE(req);
    track  = REQ_TRACK(req);
    sector = REQ_SECTOR(req);
    side   = REQ_SIDE(req);
    fp     = drive_fp[drive];

    if (req & REQ_ISFMT) {
        /* Format a track: synthesise a standard 10x256 SD track filled
         * with 0xE5. (The streamed track bytes were discarded by the RTL.) */
        if (fp != 0) {
            int i;
            for (i = 0; i < 256; i++) sec_buf[i] = 0xE5u;
            switch (drive_fmt[drive]) {
            case FDC_FMT_DMK:
                rc = dmk_format_track(fp, track, side, sec_buf);
                break;
            case FDC_FMT_JV3:
                rc = jv3_format_track(fp, track, side, sec_buf);
                break;
            case FDC_FMT_JV1:
            default:
                rc = jv1_format_track(fp, track, sec_buf);
                break;
            }
            if (rc == 0) status = RESP_OK;
        }
        FDC_REG_BASE[FDC_RESPONSE] = 0x1u | ((status & 0x3u) << 1);
        return;
    }

    if (req & REQ_ISWRITE) {
        /* Write: the Z80 already streamed 256 bytes into the buffer.
         * Read it back, then commit to the image at the format's offset. */
        if (fp != 0) {
            int w;
            for (w = 0; w < 64; w++) {
                unsigned int word = FDC_BUF[w];
                sec_buf[4 * w]     = (unsigned char) (word);
                sec_buf[4 * w + 1] = (unsigned char) (word >> 8);
                sec_buf[4 * w + 2] = (unsigned char) (word >> 16);
                sec_buf[4 * w + 3] = (unsigned char) (word >> 24);
            }
            int deldam = (req & REQ_DELDAM) ? 1 : 0;
            switch (drive_fmt[drive]) {
            case FDC_FMT_DMK:
                rc = dmk_write_sector(fp, track, side, sector, sec_buf, deldam);
                break;
            case FDC_FMT_JV3:
                rc = jv3_write_sector(fp, track, side, sector, sec_buf, deldam);
                break;
            case FDC_FMT_JV1:
            default:
                rc = jv1_write_sector(fp, track, sector, sec_buf);
                break;
            }
            if (rc == 0) status = RESP_OK;
        }
        FDC_REG_BASE[FDC_RESPONSE] = 0x1u | ((status & 0x3u) << 1);
        return;
    }

    if (fp != 0) {
        switch (drive_fmt[drive]) {
        case FDC_FMT_DMK:
            rc = dmk_read_sector(fp, track, side, sector, sec_buf, &dam);
            break;
        case FDC_FMT_JV3:
            rc = jv3_read_sector(fp, track, side, sector, sec_buf, &dam);
            break;
        case FDC_FMT_JV1:
        default:
            rc = jv1_read_sector(fp, track, sector, sec_buf, &dam);
            break;
        }
        if (rc == 0) {
            int w;
            for (w = 0; w < 64; w++) {
                FDC_BUF[w] = (unsigned int) sec_buf[4 * w]
                           | ((unsigned int) sec_buf[4 * w + 1] << 8)
                           | ((unsigned int) sec_buf[4 * w + 2] << 16)
                           | ((unsigned int) sec_buf[4 * w + 3] << 24);
            }
            status = RESP_OK;
        }
    }

    /* Fill the buffer BEFORE acking: the FSM streams from it as soon as
     * it sees ack, so the data must be settled first. ack=1, status,
     * dam (record-type for the directory track). */
    FDC_REG_BASE[FDC_RESPONSE] =
        0x1u | ((status & 0x3u) << 1) | (dam ? 0x8u : 0u);
}

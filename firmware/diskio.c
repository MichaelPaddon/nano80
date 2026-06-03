/*
 * FatFs disk-IO glue. The five entry points below are what FatFs
 * calls into; everything else lives in third_party/fatfs/source/ff.c.
 * We support a single drive (pdrv = 0), the on-board SD card.
 *
 * Sector size is fixed at 512 bytes — ffconf.h pins FF_MIN_SS and
 * FF_MAX_SS to 512 to match, so GET_SECTOR_SIZE / GET_BLOCK_SIZE
 * etc. never need to vary at runtime. We also don't expose volume
 * geometry to FatFs because FF_USE_MKFS=0; GET_SECTOR_COUNT can be
 * stubbed.
 *
 * CTRL_SYNC is a no-op: sd_write_block already polls the card busy
 * line before returning, so there's no pending state to flush.
 */

#include "ff.h"
#include "diskio.h"
#include "sd.h"

static DSTATUS disk_state = STA_NOINIT;

DSTATUS disk_initialize(BYTE pdrv)
{
    if (pdrv != 0) {
        return STA_NOINIT;
    }
    if (sd_init() != 0) {
        disk_state = STA_NOINIT;
        return disk_state;
    }
    disk_state = 0;
    return disk_state;
}

DSTATUS disk_status(BYTE pdrv)
{
    if (pdrv != 0) {
        return STA_NOINIT;
    }
    return disk_state;
}

DRESULT disk_read(BYTE pdrv, BYTE *buff, LBA_t sector, UINT count)
{
    UINT i;

    if (pdrv != 0 || (disk_state & STA_NOINIT) != 0) {
        return RES_NOTRDY;
    }
    for (i = 0; i < count; ++i) {
        if (sd_read_block((unsigned int) (sector + i),
                          buff + (i * 512u)) != 0) {
            return RES_ERROR;
        }
    }
    return RES_OK;
}

DRESULT disk_write(BYTE pdrv, const BYTE *buff, LBA_t sector, UINT count)
{
    UINT i;

    if (pdrv != 0 || (disk_state & STA_NOINIT) != 0) {
        return RES_NOTRDY;
    }
    for (i = 0; i < count; ++i) {
        if (sd_write_block((unsigned int) (sector + i),
                           buff + (i * 512u)) != 0) {
            return RES_ERROR;
        }
    }
    return RES_OK;
}

DRESULT disk_ioctl(BYTE pdrv, BYTE cmd, void *buff)
{
    (void) buff;

    if (pdrv != 0) {
        return RES_PARERR;
    }
    switch (cmd) {
        case CTRL_SYNC:
            /* sd_write_block already drains card-busy. */
            return RES_OK;
        default:
            return RES_PARERR;
    }
}

/* FatFs calls get_fattime() when timestamping new files and
 * directories. We have no RTC, so return a fixed plausible
 * timestamp (2026-01-01 00:00:00). FAT-encoded:
 *   bits 31:25 year-1980 (=46), 24:21 month (=1), 20:16 day (=1),
 *   bits 15:11 hour, 10:5 minute, 4:0 second/2.
 */
DWORD get_fattime(void)
{
    return ((DWORD)(2026 - 1980) << 25)
         | ((DWORD)1 << 21)
         | ((DWORD)1 << 16);
}

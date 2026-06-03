#ifndef NANO80_SD_H
#define NANO80_SD_H

/*
 * Minimal SD-SPI driver for the nano80 SoC. Sits on top of the
 * sd_spi mmio at 0x00020000. SDSC and SDHC/SDXC are both supported;
 * the difference is handled internally (SDHC uses LBA-addressed
 * block ops, SDSC uses byte-addressed) and exposed to the caller
 * as the same `sd_read_block(lba, buf)` interface.
 *
 * All public functions return 0 on success, non-zero on failure.
 */

#include <stddef.h>

/* sd_init() — bring the card through CMD0/CMD8/ACMD41/CMD58 and
 * leave it ready to accept block reads / writes. */
int sd_init(void);

/* Read one 512-byte block. `buf` must be 512 bytes (writable). */
int sd_read_block(unsigned int lba, unsigned char *buf);

/* Write one 512-byte block. `buf` must be 512 bytes. */
int sd_write_block(unsigned int lba, const unsigned char *buf);

#endif

/*
 * Minimal SD-SPI driver. References:
 *   - SD Physical Layer Simplified Spec v9.10
 *   - elm-chan FatFs sample mmc_spi.c
 *
 * Init sequence (CMD0/CMD8/ACMD41/CMD58/CMD16) leaves the card in
 * transfer state. After init, `sd_read_block()` issues CMD17 and
 * shuttles the 512-byte response over SPI.
 *
 * SDHC vs SDSC: CMD8 + the CCS bit of OCR (returned by CMD58) tell
 * us the card type. SDHC/SDXC use LBA-addressed block ops; SDSC
 * uses byte addresses, so we multiply LBA × 512 internally.
 */

#include "sd.h"

#define SPI_BASE    ((volatile unsigned int *) 0x00020000u)
#define SPI_DATA    (SPI_BASE[0])
#define SPI_CTRL    (SPI_BASE[1])
#define SPI_STATUS  (SPI_BASE[2])

/* CTRL field encodings — must match sd_spi.vhd. */
#define CTRL_CS_BIT       0x00000001u
#define CTRL_DIV_SHIFT    8
#define DIV_SLOW          127u    /* ~188 kHz at 48 MHz */
#define DIV_FAST          1u      /* ~12 MHz */

#define STATUS_BUSY_BIT   0x00000001u

/* Card type detected during init. */
static int sdhc;

static unsigned char spi_xfer(unsigned char b)
{
    SPI_DATA = b;
    while (SPI_STATUS & STATUS_BUSY_BIT) { /* spin */ }
    return (unsigned char) (SPI_DATA & 0xffu);
}

static void spi_cs(int active)
{
    unsigned int ctrl = SPI_CTRL;
    if (active) {
        ctrl &= ~CTRL_CS_BIT;
    } else {
        ctrl |= CTRL_CS_BIT;
    }
    SPI_CTRL = ctrl;
}

static void spi_set_div(unsigned char div)
{
    unsigned int ctrl = SPI_CTRL;
    ctrl = (ctrl & ~0x0000ff00u) | ((unsigned int) div << CTRL_DIV_SHIFT);
    SPI_CTRL = ctrl;
}

/* Wait up to `tries` polls for a non-0xFF response byte (the card
 * holds MISO high while busy). Returns the byte (0xFF on timeout). */
static unsigned char wait_resp(unsigned int tries)
{
    unsigned char r;
    do {
        r = spi_xfer(0xff);
        if (r != 0xff) {
            return r;
        }
    } while (--tries);
    return 0xff;
}

/* Issue a 6-byte SPI command frame. `crc` is only checked by the
 * card for CMD0 and CMD8; the others can use any CRC byte. */
static unsigned char send_cmd(unsigned char cmd, unsigned int arg,
                              unsigned char crc)
{
    /* Per spec, give the card a few clocks before the next command. */
    (void) spi_xfer(0xff);

    spi_xfer(0x40u | cmd);
    spi_xfer((unsigned char) (arg >> 24));
    spi_xfer((unsigned char) (arg >> 16));
    spi_xfer((unsigned char) (arg >> 8));
    spi_xfer((unsigned char) arg);
    spi_xfer(crc);

    /* Card replies within 1–8 byte times. Poll up to 16 to be safe. */
    return wait_resp(16);
}

int sd_init(void)
{
    int i;
    unsigned char r;
    unsigned int ocr;
    int v2_card;
    unsigned int retries;

    sdhc = 0;
    v2_card = 0;

    /* Start slow per spec (100–400 kHz) and leave CS de-asserted
     * while we clock the card into native SPI mode. */
    spi_set_div(DIV_SLOW);
    spi_cs(0);

    /* ≥74 clocks with MOSI=1, CS=1. 10 bytes = 80 clocks. */
    for (i = 0; i < 10; ++i) {
        (void) spi_xfer(0xff);
    }

    /* CMD0 — reset to idle. CRC 0x95 is the only one the card
     * mandates in SPI mode. Expect R1 = 0x01. */
    spi_cs(1);
    r = send_cmd(0, 0u, 0x95);
    if (r != 0x01) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 1;
    }

    /* CMD8 — interface condition. arg = 0x000001AA (3.3 V supply,
     * pattern 0xAA). CRC 0x87 is the precomputed one for this arg. */
    r = send_cmd(8, 0x000001aau, 0x87);
    if (r == 0x01) {
        /* v2.x card — read the 4-byte echo. The low byte should be 0xAA. */
        unsigned char b3 = spi_xfer(0xff);
        unsigned char b2 = spi_xfer(0xff);
        unsigned char b1 = spi_xfer(0xff);
        unsigned char b0 = spi_xfer(0xff);
        (void) b3; (void) b2;
        if (b1 != 0x01 || b0 != 0xaa) {
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 2;
        }
        v2_card = 1;
    } else if (r != 0x05) {
        /* Anything other than "OK" or "illegal command" is a fault. */
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 3;
    }

    /* ACMD41 (= CMD55 then CMD41) — kick the card out of idle. For
     * v2.x cards set HCS (bit 30) to advertise SDHC support. Loop
     * until R1 = 0x00 or we give up. */
    retries = 50000u;
    for (;;) {
        r = send_cmd(55, 0u, 0xff);
        if (r > 0x01) {
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 4;
        }
        r = send_cmd(41, v2_card ? 0x40000000u : 0u, 0xff);
        if (r == 0x00) {
            break;
        }
        if (--retries == 0u) {
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 5;
        }
    }

    /* CMD58 — read OCR. CCS (bit 30) = 1 → SDHC/SDXC; LBA addressing. */
    if (v2_card) {
        r = send_cmd(58, 0u, 0xff);
        if (r != 0x00) {
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 6;
        }
        ocr =  ((unsigned int) spi_xfer(0xff)) << 24;
        ocr |= ((unsigned int) spi_xfer(0xff)) << 16;
        ocr |= ((unsigned int) spi_xfer(0xff)) << 8;
        ocr |=  (unsigned int) spi_xfer(0xff);
        sdhc = (ocr & 0x40000000u) != 0u;
    }

    /* CMD16 — fix block length at 512 (no-op on SDHC). */
    if (!sdhc) {
        r = send_cmd(16, 512u, 0xff);
        if (r != 0x00) {
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 7;
        }
    }

    /* Init done — release CS and crank up the clock. */
    spi_cs(0);
    (void) spi_xfer(0xff);
    spi_set_div(DIV_FAST);

    return 0;
}

int sd_read_block(unsigned int lba, unsigned char *buf)
{
    unsigned char r;
    unsigned int i;
    unsigned int arg;

    arg = sdhc ? lba : (lba * 512u);

    spi_cs(1);

    r = send_cmd(17, arg, 0xff);
    if (r != 0x00) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 1;
    }

    /* Wait for the data token (0xFE). Spec allows up to 100 ms;
     * at ~12 MHz SPI ≈ 1.5 Mbyte/s ≈ 150 000 byte-times. */
    for (i = 0; i < 200000u; ++i) {
        r = spi_xfer(0xff);
        if (r == 0xfe) {
            break;
        }
        if ((r & 0xf0u) == 0u && r != 0x00u) {
            /* Error token. */
            spi_cs(0);
            (void) spi_xfer(0xff);
            return 2;
        }
    }
    if (r != 0xfe) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 3;
    }

    for (i = 0; i < 512u; ++i) {
        buf[i] = spi_xfer(0xff);
    }
    /* Two-byte CRC — discard. */
    (void) spi_xfer(0xff);
    (void) spi_xfer(0xff);

    spi_cs(0);
    (void) spi_xfer(0xff);
    return 0;
}

int sd_write_block(unsigned int lba, const unsigned char *buf)
{
    unsigned char r;
    unsigned int i;
    unsigned int arg;

    arg = sdhc ? lba : (lba * 512u);

    spi_cs(1);

    r = send_cmd(24, arg, 0xff);
    if (r != 0x00) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 1;
    }

    /* One byte gap before the data token (per the elm-chan reference
     * driver — the card needs ≥1 NWR cycle between R1 and the token). */
    (void) spi_xfer(0xff);

    /* Start-of-block data token for CMD24. */
    (void) spi_xfer(0xfe);

    for (i = 0; i < 512u; ++i) {
        (void) spi_xfer(buf[i]);
    }
    /* Dummy CRC. */
    (void) spi_xfer(0xff);
    (void) spi_xfer(0xff);

    /* Data response: bits [3:1] are the status code; 010 = accepted. */
    r = spi_xfer(0xff);
    if ((r & 0x1fu) != 0x05u) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 2;
    }

    /* Card holds MISO low while programming. Wait for MISO to go
     * high again (idle). Up to ~250 ms per the spec; cap at a generous
     * count of byte-times to bail out on a stuck card. */
    for (i = 0; i < 500000u; ++i) {
        if (spi_xfer(0xff) == 0xffu) {
            break;
        }
    }
    if (i == 500000u) {
        spi_cs(0);
        (void) spi_xfer(0xff);
        return 3;
    }

    spi_cs(0);
    (void) spi_xfer(0xff);
    return 0;
}

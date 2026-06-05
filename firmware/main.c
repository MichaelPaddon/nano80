/*
 * nano80 firmware. On boot:
 *   1. Sets look_mode = GREEN via the OSD control register (the
 *      hardware no longer hardcodes a default; firmware owns it).
 *   2. Mounts the SD and restores all cassette/floppy mounts from
 *      /nano80.cfg. No images are hardcoded — nothing is mounted unless
 *      the config binds it (set up via the OSD).
 *   3. Enters an event loop that:
 *        - polls kbd_mirror for S2 / Shift+0 events and toggles OSD;
 *        - while the OSD is open, paints a status banner with the
 *          live keyboard matrix bytes so basic navigation can be
 *          checked end-to-end before the menu code lands;
 *        - while the OSD is closed and the Z80 has the cassette
 *          motor asserted, streams .CAS bytes into the playback
 *          FIFO (formerly handled by cas_play_file()'s tight loop).
 *
 * LED encoding:
 *   LED2 — boot stub done (sticky).
 *   LED3 — main() reached (sticky).
 *   LED4 — a cassette image is mounted on deck 0 (from config).
 *   LED5 — cassette motor LIVE (wired in top to cas_motor_z80).
 */

#include "cas.h"
#include "fdc.h"
#include "ff.h"
#include "sd.h"
#include "osd_menu.h"
#include "osd_cfg.h"

#define GPIO_BASE  ((volatile unsigned int *) 0x00010000)
#define LED3_BIT   0x8u
#define LED4_BIT   0x1u
/* Spare GPIO output bits wired to the hardware reset-request pulse
 * generators (see nano80_tn20k.vhd). Rising edge triggers the reset. */
#define GPIO_Z80_RST   (1u << 8)   /* Z80 reboot (short-S1 equivalent)  */
#define GPIO_FULL_RST  (1u << 9)   /* full reboot (long-S1 equivalent)  */

/* OSD overlay control register (the menu code owns the text plane). */
#define OSD_CTRL   (*(volatile unsigned int  *) 0x00040800)
#define OSD_ENABLE       (1u << 0)
#define OSD_LOOK_SHIFT   4
#define OSD_LOOK_MASK    (0x3u << OSD_LOOK_SHIFT)

/* Keyboard mirror. */
#define KBD_BASE         ((volatile unsigned int *) 0x00050000u)
#define KBD_EVENTS       (KBD_BASE[2])   /* bit 0 = S2, bit 1 = Shift+0 (clear-on-read) */
#define KBD_CTRL         (KBD_BASE[3])   /* bit 0 = matrix_freeze */
#define KBD_EVT_S2       0x1u
#define KBD_EVT_SHIFT0   0x2u
#define KBD_CTRL_FREEZE  0x1u

static FATFS fs;
static FIL   fp[2];                /* one open .CAS handle per deck */
static int   fp_open[2] = { 0, 0 };

/* Floppy drive image handles (drives 0..3). Slice 1 hardcode-mounts a
 * single JV1 image to drive 0 until the OSD wires up drive mounting. */
static FIL   fdc_fp[FDC_NDRIVE];
static int   fdc_open[FDC_NDRIVE] = { 0, 0, 0, 0 };

/* Basename of the file actually mounted on each deck (the part after
 * the last '/'), or "" when the deck is empty. This is the single
 * source of truth for the OSD footer — the config cache only records
 * the *intended* mounts, which may not match reality (no card, failed
 * open). */
static char  mounted_name[2][14] = { { 0 }, { 0 } };

/* Basename mounted on each floppy drive (0..3), or "" when empty. */
static char  floppy_name[FDC_NDRIVE][14] = { { 0 }, { 0 }, { 0 }, { 0 } };

const char *main_deck_name(int d);
const char *main_deck_name(int d)
{
    if (d < 0 || d >= 2) return "";
    return mounted_name[d];
}

const char *main_floppy_name(int d);
const char *main_floppy_name(int d)
{
    if (d < 0 || d >= FDC_NDRIVE) return "";
    return floppy_name[d];
}

static void led_set(unsigned int bit)
{
    GPIO_BASE[0] = GPIO_BASE[0] | bit;
}

/* Whether Shift+0 opens the OSD. Volatile by design: a plain variable
 * that resets to 1 (enabled) on every firmware boot and is never written
 * to /nano80.cfg, so the choice is forgotten across any reboot. S2 always
 * opens the OSD regardless. */
static int sh0_trigger_enabled = 1;

int main_get_sh0_enabled(void);
int main_get_sh0_enabled(void) { return sh0_trigger_enabled; }

void main_set_sh0_enabled(int en);
void main_set_sh0_enabled(int en) { sh0_trigger_enabled = en ? 1 : 0; }

/* Firmware-triggered resets, mirroring the S1 button. Pulse a spare GPIO
 * bit; the hardware edge-detects and stretches it into a clean reset. */
void main_reset_z80(void);
void main_reset_z80(void)
{
    /* Rising edge then fall (RMW preserves other GPIO bits). The hardware
     * stretches the pulse, so the Z80 reboots while firmware keeps running. */
    GPIO_BASE[0] = GPIO_BASE[0] | GPIO_Z80_RST;
    GPIO_BASE[0] = GPIO_BASE[0] & ~GPIO_Z80_RST;
}

void main_reset_full(void);
void main_reset_full(void)
{
    /* Full reboot: the PicoRV32 itself resets shortly after this write, so
     * there's no point clearing the bit (the GPIO register resets too). */
    GPIO_BASE[0] = GPIO_BASE[0] | GPIO_FULL_RST;
    for (;;) { /* wait for the hardware reset to take us down */ }
}

/* Mount the file at `path` into deck `d` (0 or 1). Closes any
 * previously-mounted file on that deck first. Returns 0 on success,
 * non-zero on FatFs error. */
int main_mount_deck(int d, const char *path);
int main_mount_deck(int d, const char *path)
{
    const char *base;
    const char *q;
    int i;

    if (d < 0 || d >= 2) return -1;
    if (fp_open[d]) {
        (void) f_close(&fp[d]);
        fp_open[d] = 0;
        cas_unmount(d);
    }
    mounted_name[d][0] = '\0';
    if (!path || !path[0]) return 0;              /* unmount only */
    if (f_open(&fp[d], path, FA_READ) != FR_OK) return 1;
    fp_open[d] = 1;
    cas_mount(d, &fp[d]);
    /* Record the basename (after the last '/') for the OSD footer. */
    base = path;
    for (q = path; *q; q++) {
        if (*q == '/') base = q + 1;
    }
    for (i = 0; i < 13 && base[i]; i++) mounted_name[d][i] = base[i];
    mounted_name[d][i] = '\0';
    return 0;
}

/* Mount the image at `path` into floppy drive `d` (0..3), or eject when
 * `path` is empty. Closes any previously-mounted image first. Returns 0
 * on success, non-zero on FatFs error. */
int main_mount_floppy(int d, const char *path);
int main_mount_floppy(int d, const char *path)
{
    const char *base;
    const char *q;
    int i;

    int wp;

    if (d < 0 || d >= FDC_NDRIVE) return -1;
    if (fdc_open[d]) {
        (void) f_close(&fdc_fp[d]);
        fdc_open[d] = 0;
        fdc_unmount(d);
    }
    floppy_name[d][0] = '\0';
    if (!path || !path[0]) {                      /* eject only */
        fdc_set_wp(d, 1);                         /* empty drive = protected */
        return 0;
    }
    /* Prefer a writable mount; fall back to read-only (and flag write
     * protect) when the file/card is read-only. */
    if (f_open(&fdc_fp[d], path, FA_READ | FA_WRITE) == FR_OK) {
        wp = 0;
    } else if (f_open(&fdc_fp[d], path, FA_READ) == FR_OK) {
        wp = 1;
    } else {
        return 1;
    }
    fdc_open[d] = 1;
    fdc_mount(d, &fdc_fp[d]);
    /* Also honour any in-image write-protect flag (e.g. a DMK marked
     * read-only) so a pristine image can't be modified even when the SD
     * file is writable. */
    if (fdc_image_wp(d)) wp = 1;
    fdc_set_wp(d, wp);
    base = path;
    for (q = path; *q; q++) {
        if (*q == '/') base = q + 1;
    }
    for (i = 0; i < 13 && base[i]; i++) floppy_name[d][i] = base[i];
    floppy_name[d][i] = '\0';
    return 0;
}

/* Preserve the current look_mode (= main-screen colour) on OSD
 * open/close. The settings page may live-update look_mode while the
 * OSD is open; outside the OSD the user's chosen look stays. */
static void osd_open_now(void)
{
    osd_menu_open();
    OSD_CTRL = (OSD_CTRL & OSD_LOOK_MASK) | OSD_ENABLE;
    KBD_CTRL = KBD_CTRL_FREEZE;
}

static void osd_close_now(void)
{
    OSD_CTRL = OSD_CTRL & OSD_LOOK_MASK;     /* clears OSD_ENABLE */
    KBD_CTRL = 0u;
}

void main(void)
{
    unsigned int osd_open = 0;
    unsigned int events;

    led_set(LED3_BIT);

    /* Apply default look_mode = GREEN. The menu code owns the text
     * plane from open onwards; until then we leave the (BRAM-init)
     * blank canvas alone. Will be overwritten below if /nano80.cfg
     * specifies a different look. */
    OSD_CTRL = (0x1u << OSD_LOOK_SHIFT);

    /* Drain any stale events latched during reset before the loop. */
    (void) KBD_EVENTS;

    if (f_mount(&fs, "", 1) == FR_OK) {
        /* All cassette decks and floppy drives are mounted entirely from
         * /nano80.cfg (deck1/2, drive0..3) by osd_cfg_load() — there are
         * no hardcoded default images. Nothing in the config = nothing
         * mounted; the box boots whatever (if anything) is bound to
         * floppy drive 0, and BREAK drops to BASIC when no disk is present.
         * osd_cfg_load runs before the event loop, so the Z80's first
         * drive-0 read — which blocks on DRQ until firmware serves it —
         * always finds the disk already mounted. */
        (void) osd_cfg_load();
        if (fp_open[0]) {
            led_set(LED4_BIT);
        }
        /* Apply the loaded look_mode immediately so the boot frame
         * uses the user's preferred tint. */
        OSD_CTRL = (OSD_CTRL & ~(0x3u << OSD_LOOK_SHIFT))
                 | (((unsigned int) osd_cfg_get_look_idx_bits()) << OSD_LOOK_SHIFT);
    }

    for (;;) {
        unsigned int toggle;

        /* Service floppy sector requests every iteration — the Z80 may
         * hit the disk whether or not the OSD is open. */
        fdc_service();

        events = KBD_EVENTS;
        /* S2 always toggles the OSD; Shift+0 only when enabled (volatile,
         * defaults on). When disabled, Shift+0 falls through to BASIC. */
        toggle = (events & KBD_EVT_S2);
        if (sh0_trigger_enabled) toggle |= (events & KBD_EVT_SHIFT0);
        if (toggle != 0u) {
            osd_open ^= 1u;
            if (osd_open) {
                osd_open_now();
            } else {
                osd_close_now();
            }
        }

        if (osd_open) {
            if (osd_menu_tick()) {
                osd_open = 0;
                osd_close_now();
            }
        } else {
            (void) cas_pump_byte(0);
            (void) cas_pump_byte(1);
        }
    }
}

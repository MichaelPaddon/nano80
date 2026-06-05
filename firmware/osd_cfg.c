/*
 * /nano80.cfg parser + serialiser. See osd_cfg.h for the format.
 *
 * Buffers are stack-sized for ~300 bytes total — well within budget
 * even on the tiny boot ROM.
 */

#include "ff.h"
#include "osd_cfg.h"

/* Implemented in main.c. */
extern int main_mount_deck(int deck, const char *path);
extern int main_mount_floppy(int drive, const char *path);

#define CFG_PATH         "/nano80.cfg"
#define CFG_BUF_SIZE     768
#define DECK_NAME_LEN    14
/* Floppy drives store the FULL path (e.g. /DSK/FOO.DSK), not just a
 * basename, so images in subdirectories re-mount correctly on reboot. */
#define DRIVE_PATH_LEN   64
#define FDC_NDRIVE       4

/* Park the config scratch buffer in SDRAM rather than BRAM (Lever A —
 * see firmware/boot/link.ld). Config load/save is OSD-only, written
 * before read, and off the streaming hot path. */
#define SDRAM_SCRATCH  __attribute__((section(".sdram_bss")))

/* Cached state mirroring the file contents. Updated on load and
 * before every save; the menu writes via the public setters below. */
static int  cached_look_idx = 1;     /* GREEN default */
/* Decks and drives both store the FULL path so images in subdirectories
 * survive a reboot. Default empty — nothing is mounted unless explicitly
 * bound via the OSD (no hardcoded AUTOLOAD.CAS / BOOT.DSK). */
static char cached_deck1[DRIVE_PATH_LEN] = "";
static char cached_deck2[DRIVE_PATH_LEN] = "";
static char cached_drive[FDC_NDRIVE][DRIVE_PATH_LEN] = { {0}, {0}, {0}, {0} };

/* FIL is ~600 bytes; buf is 320. Both are huge on the boot-ROM stack
 * (which has ~1 KB to share with every nested FatFs call). Keep them
 * file-scope so a save triggered from deep inside the menu's nav
 * handlers (path[128] already on stack, plus FatFs' own frames)
 * doesn't blow past .bss and corrupt the entry cache. Load and save
 * never run concurrently. */
static FIL  shared_fp;
static char shared_buf[CFG_BUF_SIZE] SDRAM_SCRATCH;

/* Small helpers — keep static so they don't bloat boot.bin. */
static int str_match(const char *a, const char *b)
{
    while (*a && *b && *a == *b) { a++; b++; }
    return *a == *b;
}

static void str_copy(char *dst, const char *src, int max)
{
    int i = 0;
    while (i < max - 1 && src[i]) {
        dst[i] = src[i];
        i++;
    }
    dst[i] = '\0';
}


/* Parse one whole line at `p`. Splits on '=' into key/value (modifies
 * the buffer with nulls). Returns the next-line start (past the
 * '\n'), or 0 at end of buffer. */
static char *parse_line(char *p, char **out_key, char **out_val)
{
    char *eq = 0;
    char *nl = p;
    *out_key = p;
    *out_val = 0;
    while (*nl && *nl != '\n' && *nl != '\r') {
        if (*nl == '=' && !eq) {
            eq = nl;
        }
        nl++;
    }
    if (eq) {
        *eq      = '\0';
        *out_val = eq + 1;
    }
    if (*nl) {
        *nl++ = '\0';
        if (*nl == '\n') nl++;       /* eat the second half of CRLF */
        return nl;
    }
    return 0;
}

int osd_cfg_load(void)
{
    FRESULT fr;
    UINT  br;
    char *p;
    char *key;
    char *val;

    fr = f_open(&shared_fp, CFG_PATH, FA_READ);
    if (fr != FR_OK) return 1;

    fr = f_read(&shared_fp, shared_buf, CFG_BUF_SIZE - 1u, &br);
    (void) f_close(&shared_fp);
    if (fr != FR_OK) return -1;
    shared_buf[br] = '\0';

    p = shared_buf;
    while (p && *p) {
        p = parse_line(p, &key, &val);
        if (!key || !*key) continue;
        if (key[0] == '#') continue;       /* comment */
        if (!val) continue;

        if (str_match(key, "look_mode")) {
            if (val[0] >= '0' && val[0] <= '3' && val[1] == '\0') {
                /* Stored value is the binary encoding (0..3). Map it
                 * back to the cycle index. */
                static const int bits_to_idx[4] = { 0, 1, 3, 2 };
                cached_look_idx = bits_to_idx[val[0] - '0'];
            }
        } else if (str_match(key, "deck1")) {
            str_copy(cached_deck1, val, DRIVE_PATH_LEN);
            if (cached_deck1[0]) (void) main_mount_deck(0, cached_deck1);
        } else if (str_match(key, "deck2")) {
            str_copy(cached_deck2, val, DRIVE_PATH_LEN);
            if (cached_deck2[0]) (void) main_mount_deck(1, cached_deck2);
        } else if (key[0] == 'd' && key[1] == 'r' && key[2] == 'i' &&
                   key[3] == 'v' && key[4] == 'e' &&
                   key[5] >= '0' && key[5] <= '3' && key[6] == '\0') {
            /* Value is a full path (leading '/'); mount it as-is. */
            int d = key[5] - '0';
            str_copy(cached_drive[d], val, DRIVE_PATH_LEN);
            if (cached_drive[d][0]) {
                (void) main_mount_floppy(d, cached_drive[d]);
            }
        }
    }
    return 0;
}

int osd_cfg_save(void)
{
    FRESULT fr;
    UINT  bw;
    int   n = 0;
    static const unsigned char idx_to_bits[4] = { 0, 1, 3, 2 };
    int   k;

    /* Header comment + look_mode line. */
    static const char hdr[] = "# nano80 OSD config (auto-saved)\nlook_mode=";
    for (k = 0; hdr[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = hdr[k];
    shared_buf[n++] = '0' + (char) idx_to_bits[cached_look_idx & 3];
    shared_buf[n++] = '\n';

    static const char d1[] = "deck1=";
    for (k = 0; d1[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = d1[k];
    for (k = 0; cached_deck1[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = cached_deck1[k];
    shared_buf[n++] = '\n';

    static const char d2[] = "deck2=";
    for (k = 0; d2[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = d2[k];
    for (k = 0; cached_deck2[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = cached_deck2[k];
    shared_buf[n++] = '\n';

    /* drive0=..drive3= — floppy mounts. */
    {
        int d;
        for (d = 0; d < FDC_NDRIVE; d++) {
            static const char dv[] = "drive";
            for (k = 0; dv[k] && n < CFG_BUF_SIZE - 1; k++) shared_buf[n++] = dv[k];
            if (n < CFG_BUF_SIZE - 1) shared_buf[n++] = (char) ('0' + d);
            if (n < CFG_BUF_SIZE - 1) shared_buf[n++] = '=';
            for (k = 0; cached_drive[d][k] && n < CFG_BUF_SIZE - 1; k++)
                shared_buf[n++] = cached_drive[d][k];
            if (n < CFG_BUF_SIZE - 1) shared_buf[n++] = '\n';
        }
    }

    fr = f_open(&shared_fp, CFG_PATH, FA_CREATE_ALWAYS | FA_WRITE);
    if (fr != FR_OK) return (fr == FR_DENIED) ? 2 : 1;
    fr = f_write(&shared_fp, shared_buf, (UINT) n, &bw);
    (void) f_close(&shared_fp);
    if (fr != FR_OK || bw != (UINT) n) return 1;
    return 0;
}

int osd_cfg_set_look_idx(int idx)
{
    if (idx < 0 || idx > 3) return -1;
    cached_look_idx = idx;
    return osd_cfg_save();
}

/* `path` is the full path to the .cas image (e.g. /TAPES/FOO.CAS), or
 * "" to clear the deck. */
int osd_cfg_set_deck_name(int deck, const char *path)
{
    if (deck < 0 || deck > 1) return -1;
    if (deck == 0) {
        str_copy(cached_deck1, path ? path : "", DRIVE_PATH_LEN);
    } else {
        str_copy(cached_deck2, path ? path : "", DRIVE_PATH_LEN);
    }
    return osd_cfg_save();
}

/* `path` is the full path to the image (e.g. /DSK/FOO.DSK), or "" to
 * clear the drive. */
int osd_cfg_set_drive_name(int drive, const char *path)
{
    if (drive < 0 || drive >= FDC_NDRIVE) return -1;
    str_copy(cached_drive[drive], path ? path : "", DRIVE_PATH_LEN);
    return osd_cfg_save();
}

int osd_cfg_get_look_idx(void)
{
    return cached_look_idx;
}

unsigned int osd_cfg_get_look_idx_bits(void)
{
    static const unsigned char idx_to_bits[4] = { 0, 1, 3, 2 };
    return idx_to_bits[cached_look_idx & 3];
}

const char *osd_cfg_get_deck_name(int deck)
{
    if (deck == 0) return cached_deck1;
    if (deck == 1) return cached_deck2;
    return "";
}

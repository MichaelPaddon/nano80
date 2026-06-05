/*
 * OSD menu state machine.
 *
 * v1 functionality (Phase 3):
 *   - Browse the SD root + subdirectories with arrow keys.
 *   - ENTER on a directory descends.
 *   - BREAK from a subdir pops to parent; BREAK from root closes
 *     the OSD.
 *   - Highlights the selected row via osd_overlay's selected_row
 *     register.
 *   - Status footer shows the cwd breadcrumb + cassette deck slots
 *     (deck 2 plumbed in Phase 4; here it shows "----" placeholder).
 *
 * Keyboard plumbing reads kbd_mirror's matrix snapshot and detects
 * key-down edges in firmware (sample, compare to previous, fire on
 * 0→1). The M1 keyboard has UP/DOWN/LEFT/RIGHT/ENTER/BREAK natively;
 * USB keys map onto the same matrix via hid_to_matrix.vhd.
 *
 * Phases 4–6 extend this with cassette mount (1/2), rename (R),
 * create (N), info (I), settings (S).
 */

#include "ff.h"
#include "osd_menu.h"
#include "osd_cfg.h"
#include "fdc.h"

/* main.c hands us the deck mounter so the menu doesn't need to know
 * how the FILE* lifecycle is structured. main_deck_name() returns the
 * basename actually mounted on a deck (or "") — the footer's source of
 * truth, independent of the config cache. */
extern int main_mount_deck(int deck, const char *path);
extern const char *main_deck_name(int deck);
/* Floppy drives 0..3 (the OSD numbers them the same as DOS). */
extern int main_mount_floppy(int drive, const char *path);
extern const char *main_floppy_name(int drive);

/* OSD overlay registers. */
#define OSD_TEXT_BASE    ((volatile unsigned char *) 0x00040000)
#define OSD_CTRL         (*(volatile unsigned int  *) 0x00040800)
#define OSD_ENABLE       (1u << 0)
#define OSD_LOOK_SHIFT   4
#define OSD_LOOK_GREEN   (0x1u << OSD_LOOK_SHIFT)
#define OSD_SEL_SHIFT    8

/* Keyboard mirror. */
#define KBD_BASE         ((volatile unsigned int *) 0x00050000u)
#define KBD_ROWS_LO      (KBD_BASE[0])
#define KBD_ROWS_HI      (KBD_BASE[1])

/* M1 matrix bit layout (see hid_to_matrix.vhd):
 *   Row 4 bit 0 = '0', bit 1 = '1', bit 2 = '2'
 *   Row 6 bit 0 = ENTER, bit 1 = CLEAR, bit 2 = BREAK,
 *         bit 3 = UP, bit 4 = DOWN, bit 5 = LEFT, bit 6 = RIGHT
 *   Row 7 bit 0 = SHIFT
 *
 * rows_lo bits[31:0] = (row3, row2, row1, row0), each byte = one row.
 * rows_hi bits[31:0] = (row7, row6, row5, row4). */
static unsigned char row_of(unsigned int lo, unsigned int hi, int r)
{
    if (r < 4) {
        return (unsigned char) ((lo >> (r * 8)) & 0xFFu);
    }
    return (unsigned char) ((hi >> ((r - 4) * 8)) & 0xFFu);
}

/* Bit helpers. */
#define BIT(v, n)   (((v) >> (n)) & 1u)

/* Place a large, OSD-only buffer in SDRAM scratch rather than BRAM
 * (Lever A — see firmware/boot/link.ld .sdram_bss). Frees BRAM for the
 * stack. Only valid for data written before it is read and never
 * touched on the cassette/disk streaming hot path. */
#define SDRAM_SCRATCH  __attribute__((section(".sdram_bss")))

#define OSD_COLS    72
#define OSD_ROWS    24

/* Reserve top 2 rows for header + breadcrumb, bottom 2 for footer,
 * leaving 20 visible entries in the listing. */
#define HEADER_ROW   0
#define BREAD_ROW    1
#define LIST_TOP     3
#define LIST_LINES   18
#define FOOT_HINT    22
#define FOOT_STATUS  23

/* Max directory entries cached per dir. The entries[] array now lives
 * in SDRAM scratch (SDRAM_SCRATCH below), not BRAM, so it no longer
 * competes with the boot-ROM stack — this cap is just a chosen limit
 * (128 × 24 B = 3 KB of SDRAM) and can be raised freely if needed.
 * It was historically driven down to 128 to stop the read_dir → FatFs
 * path overrunning the tiny BRAM stack (file listing vanished after a
 * deck mount); that pressure is gone now. */
#define MAX_ENTRIES  128

#define PATH_MAX     128
#define PATH_DEPTH   8

typedef enum {
    CAS_FMT_NONE = 0,             /* not a .CAS or directory               */
    CAS_FMT_BASIC,                /* CSAVE BASIC (D3 marker after A5 sync) */
    CAS_FMT_SYSTEM,               /* SYSTEM tape (55 marker)               */
    CAS_FMT_UNKNOWN               /* .CAS but payload doesn't match either */
} cas_format_t;

typedef struct {
    char          name[14];     /* 8.3 + dot + null */
    unsigned int  size;         /* fsize (bytes); 0 for directories */
    unsigned char attr;         /* AM_DIR, AM_RDO, ... */
    unsigned char fmt;          /* cas_format_t, populated at read_dir */
} entry_t;

typedef enum {
    ST_BROWSE = 0,
    ST_RENAME,
    ST_CREATE,
    ST_COPY,                 /* edit box: destination name for a copy */
    ST_NEWDISK,              /* create-blank-disk: pick a format, confirm */
    ST_SETTINGS,
    ST_CONFIRM_DELETE        /* delete awaiting (ENT)/(BRK), like resets */
} menu_state_t;

static entry_t entries[MAX_ENTRIES] SDRAM_SCRATCH;
static int     entry_count;
static int     sel_idx;         /* index into entries[], 0..entry_count-1 */
static int     view_top;        /* index of the row shown at LIST_TOP */
static char    cwd[PATH_MAX] = "/";
static int     depth;           /* 0 = root */

static unsigned int  prev_rows_lo;
static unsigned int  prev_rows_hi;

static int           paint_div;

/* Auto-repeat counters for browse-list navigation. Tick once per
 * osd_menu_tick call while the key is held; reset to 0 on release.
 * Loop rate is much faster than the old "~1 kHz" toast comment
 * suggested (the toast TTL hits the !dirty branch only). At feel,
 * 8000/800 gives ~1 s initial pause then ~10 Hz repeat. Not used
 * on settings (would hammer /nano80.cfg writes). */
static unsigned int  rep_up, rep_down;
#define REPEAT_INITIAL  30000u
#define REPEAT_PERIOD    4000u

/* Last-mounted file basename per deck, for the status footer. Empty
 * string = no mount on that deck. */
static char          deck_name[2][14] = { { 0 }, { 0 } };
static int           deck_status_dirty = 1;
static int           toast_ttl = 0;
static char          toast_msg[OSD_COLS + 1];

/* Edit-box state, used by ST_RENAME and ST_CREATE. */
static menu_state_t  state = ST_BROWSE;
static char          edit_buf[14];
static int           edit_len;
static int           edit_pos;
/* Original filename being renamed (for f_rename's old-path arg). */
static char          rename_src[PATH_MAX];

/* Source path of a copy in progress (ST_COPY); the edit box holds the
 * destination basename. */
static char          copy_src[PATH_MAX];

/* Create-blank-disk (ST_NEWDISK): selected format index into nd_fmts[]. */
static int           nd_sel;
static const struct { int fmt; const char *name; } nd_fmts[] = {
    { FDC_FMT_JV1, "JV1" },
    { FDC_FMT_JV3, "JV3" },
    { FDC_FMT_DMK, "DMK" }
};
#define ND_COUNT  3
#define ND_TRACKS 40

/* Pending file deletion (ST_CONFIRM_DELETE): the absolute path handed to
 * f_unlink, plus the basename shown in the confirmation prompt. */
static char          delete_path[PATH_MAX];
static char          delete_name[14];

/* Forward decl — implementation lives further down with the other
 * edit-box helpers. */
static void paint_edit_box(const char *prompt);
static void paint_delete_confirm(void);
static void paint_newdisk(void);
static void paint_settings_page(void);
static int  u32_to_dec(unsigned int v, char *buf);

/* Settings: look-mode cycle. Index into look_modes[] is what the
 * settings page shows; the .bits field is what gets written into
 * the OSD control register bits 5..4. The cycle order (CLEAN ->
 * GREEN -> AMBER -> WHITE) reads naturally, even though the binary
 * encoding has AMBER=11 and WHITE=10 (per crt_effect.vhd). */
static const struct {
    unsigned char       bits;
    const char * const  name;
} look_modes[] = {
    { 0x0u, "CLEAN" },
    { 0x1u, "GREEN" },
    { 0x3u, "AMBER" },
    { 0x2u, "WHITE" }
};
#define LOOK_MODE_COUNT  4
static int look_idx = 1;             /* power-on default = GREEN */

/* Settings page navigation. settings_sel selects which row is active;
 * settings_confirm is non-zero while a reset item awaits confirmation
 * (1 = TRS-80 reset, 2 = full system reset). */
enum {
    SET_LOOK = 0,
    SET_SH0,
    SET_RST_Z80,
    SET_RST_FULL,
    SETTINGS_COUNT
};
static int settings_sel     = 0;
static int settings_confirm = 0;

/* Provided by main.c. */
extern int  main_get_sh0_enabled(void);
extern void main_set_sh0_enabled(int en);
extern void main_reset_z80(void);
extern void main_reset_full(void);

static const int settings_rows[SETTINGS_COUNT] = { 4, 6, 8, 10 };

/* Returns 1 if a key should fire this tick. Fires once at the press
 * edge, then again exactly REPEAT_INITIAL ticks later, then every
 * REPEAT_PERIOD ticks while still held. */
static int key_repeat(unsigned int *cnt, unsigned int held, unsigned int edge)
{
    if (!held) { *cnt = 0; return edge ? 1 : 0; }
    (*cnt)++;
    if (edge) return 1;
    if (*cnt >= REPEAT_INITIAL) {
        *cnt -= REPEAT_PERIOD;
        return 1;
    }
    return 0;
}

/* ----------------- low-level OSD draw primitives ----------------- */

static void osd_clear(void)
{
    int i;
    for (i = 0; i < OSD_COLS * OSD_ROWS; i++) {
        OSD_TEXT_BASE[i] = ' ';
    }
}

static void osd_puts(int col, int row, const char *s)
{
    int i;
    if (row < 0 || row >= OSD_ROWS) return;
    i = row * OSD_COLS + col;
    while (*s && col < OSD_COLS) {
        OSD_TEXT_BASE[i++] = (unsigned char) *s++;
        col++;
    }
}

static void osd_putn(int col, int row, const char *s, int n)
{
    int i;
    if (row < 0 || row >= OSD_ROWS) return;
    i = row * OSD_COLS + col;
    while (n > 0 && col < OSD_COLS) {
        if (!*s) break;
        OSD_TEXT_BASE[i++] = (unsigned char) *s++;
        col++;
        n--;
    }
}

static void osd_fill_row(int row, unsigned char ch)
{
    int i;
    if (row < 0 || row >= OSD_ROWS) return;
    i = row * OSD_COLS;
    for (; i < (row + 1) * OSD_COLS; i++) {
        OSD_TEXT_BASE[i] = ch;
    }
}

static void osd_set_selected_row(int row)
{
    unsigned int ctrl = OSD_CTRL;
    ctrl &= ~(0x1Fu << OSD_SEL_SHIFT);
    if (row >= 0) {
        ctrl |= ((unsigned int) row & 0x1Fu) << OSD_SEL_SHIFT;
    } else {
        /* Off-screen value so no row is highlighted. */
        ctrl |= (31u << OSD_SEL_SHIFT);
    }
    OSD_CTRL = ctrl;
}

/* ----------------- path stack ----------------- */

static int str_len(const char *s)
{
    int n = 0;
    while (*s++) n++;
    return n;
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

/* Append "/name" to cwd. */
static void path_push(const char *name)
{
    int n = str_len(cwd);
    int i = 0;
    if (n > 1) {            /* not root → add separator */
        if (n < PATH_MAX - 1) cwd[n++] = '/';
    }
    while (name[i] && n < PATH_MAX - 1) {
        cwd[n++] = name[i++];
    }
    cwd[n] = '\0';
    depth++;
}

static void path_pop(void)
{
    int n = str_len(cwd);
    if (depth <= 0) return;
    while (n > 1 && cwd[n - 1] != '/') {
        n--;
    }
    if (n > 1) n--;         /* drop the trailing slash unless we're at "/" */
    if (n == 0) n = 1;      /* keep "/" */
    cwd[n] = '\0';
    if (n == 1) cwd[0] = '/';
    depth--;
}

/* ----------------- directory walk ----------------- */

static int ends_with_cas(const char *name);     /* fwd */
static int ends_with_floppy(const char *name);  /* fwd */

/* Static scratch buffers shared by all read_dir / detect_cas_format
 * invocations. Keeping them out of the stack avoids overflowing the
 * tight ~1 KB of BRAM stack the firmware has left. */
static unsigned char cas_scan_buf[320] SDRAM_SCRATCH;
static FIL           cas_scan_fp;
/* Second handle for file copy: cas_scan_fp is the source, this the
 * destination. Copy runs from the edit box (OSD open), never overlapping
 * read_dir's use of cas_scan_fp. */
static FIL           copy_dst_fp;

/* Upper bound on how much leader we'll wade through looking for the
 * sync byte. Some dump tools emit very long 0x00 leaders; the old
 * single-320-byte read mis-tagged perfectly loadable tapes as ?CAS. */
#define CAS_SCAN_MAX  8192

static cas_format_t marker_to_fmt(unsigned char m)
{
    switch (m) {
        case 0xD3u: return CAS_FMT_BASIC;   /* CSAVE BASIC */
        case 0x55u: return CAS_FMT_SYSTEM;  /* SYSTEM tape */
        default:    return CAS_FMT_UNKNOWN;
    }
}

/* Identify the payload of a .CAS file. Convention: a leader of 0x00
 * bytes (occasionally long), then sync 0xA5, then a marker byte
 * (0xD3 = BASIC, 0x55 = SYSTEM). We scan in chunks past the leader so
 * a long run of zeros doesn't defeat detection — the real loader just
 * waits for the sync, so we must too. */
static cas_format_t detect_cas_format(const char *path)
{
    UINT br;
    int  i;
    int  scanned     = 0;
    int  marker_next = 0;          /* sync ended a chunk; marker leads next */
    cas_format_t result = CAS_FMT_UNKNOWN;

    if (f_open(&cas_scan_fp, path, FA_READ) != FR_OK) return CAS_FMT_UNKNOWN;

    while (scanned < CAS_SCAN_MAX) {
        if (f_read(&cas_scan_fp, cas_scan_buf, sizeof cas_scan_buf, &br) != FR_OK
            || br == 0) {
            break;
        }
        scanned += (int) br;

        if (marker_next) {                       /* sync was last byte prior */
            result = marker_to_fmt(cas_scan_buf[0]);
            break;
        }

        for (i = 0; i < (int) br; i++) {
            if (cas_scan_buf[i] == 0x00u) continue;       /* still leader */
            if (cas_scan_buf[i] != 0xA5u) break;          /* junk -> UNKNOWN */
            if (i + 1 < (int) br) {
                result = marker_to_fmt(cas_scan_buf[i + 1]);
            } else {
                marker_next = 1;                          /* read one more chunk */
            }
            break;
        }

        /* Keep looping only while the whole chunk was 0x00 leader; once
         * a non-zero byte is seen we've either decided or queued the
         * marker for the next read. */
        if (i < (int) br && !marker_next) break;
    }

    (void) f_close(&cas_scan_fp);
    return result;
}

/* Classify a disk image (JV1/JV3/DMK) for the browser type column.
 * Opens the file with the shared scan handle and runs the same
 * header detection the FDC mount path uses. Returns FDC_FMT_*. */
static int detect_disk_format(const char *path)
{
    int fmt;
    if (f_open(&cas_scan_fp, path, FA_READ) != FR_OK) return FDC_FMT_NONE;
    fmt = fdc_detect(&cas_scan_fp);
    (void) f_close(&cas_scan_fp);
    return fmt;
}

static void read_dir(void)
{
    DIR  dir;
    FILINFO fno;
    FRESULT fr;
    char path[PATH_MAX];

    entry_count = 0;
    sel_idx     = 0;
    view_top    = 0;

    fr = f_opendir(&dir, cwd);
    if (fr != FR_OK) {
        return;
    }
    for (;;) {
        fr = f_readdir(&dir, &fno);
        if (fr != FR_OK || fno.fname[0] == '\0') break;
        if (entry_count >= MAX_ENTRIES) break;
        /* Skip the "." entry — FatFs in non-RPATH mode usually omits
         * it but be defensive. We do want ".." in subdirs but FatFs
         * also doesn't expose it; we synthesize a [..] entry in the
         * UI when depth > 0. */
        if (fno.fname[0] == '.' && fno.fname[1] == '\0') continue;
        if (fno.fname[0] == '.' && fno.fname[1] == '.' && fno.fname[2] == '\0') continue;
        str_copy(entries[entry_count].name, fno.fname, 14);
        entries[entry_count].attr = fno.fattrib;
        entries[entry_count].size = (unsigned int) fno.fsize;
        entries[entry_count].fmt  = CAS_FMT_NONE;
        /* For .CAS and disk images, classify the file for the type
         * column. Both need the cwd-relative path built first; the
         * fmt byte holds a cas_format_t for tapes or an FDC_FMT_* for
         * disks (paint_list disambiguates by extension). */
        if ((fno.fattrib & AM_DIR) == 0 &&
            (ends_with_cas(fno.fname) || ends_with_floppy(fno.fname))) {
            int n = 0;
            int k = str_len(cwd);
            int j = 0;
            while (n < (int)(sizeof path) - 1 && n < k) path[n] = cwd[n], n++;
            if (n > 0 && path[n - 1] != '/' && n < (int)(sizeof path) - 1) path[n++] = '/';
            while (n < (int)(sizeof path) - 1 && fno.fname[j]) path[n++] = fno.fname[j++];
            path[n] = '\0';
            if (ends_with_cas(fno.fname))
                entries[entry_count].fmt = (unsigned char) detect_cas_format(path);
            else
                entries[entry_count].fmt = (unsigned char) detect_disk_format(path);
        }
        entry_count++;
    }
    f_closedir(&dir);
}

/* The list shown to the user has a synthetic "[..]" row inserted at
 * position 0 whenever depth > 0. Functions below treat that visible
 * row count as ui_count = (depth > 0) ? entry_count + 1 : entry_count.
 * Selection index `sel_idx` is in ui-row coordinates: 0 = ".." (if
 * depth > 0), 1..entry_count = entries[0..entry_count-1]. */

static int ui_count(void)
{
    return entry_count + (depth > 0 ? 1 : 0);
}

static int ui_is_up_entry(int ui_idx)
{
    return depth > 0 && ui_idx == 0;
}

static const entry_t *ui_entry(int ui_idx)
{
    int j = ui_idx;
    if (depth > 0) j--;
    if (j < 0 || j >= entry_count) return 0;
    return &entries[j];
}

/* ----------------- painters ----------------- */

static void paint_header(void)
{
    osd_fill_row(HEADER_ROW, ' ');
    osd_puts(0,  HEADER_ROW, " nano80 OSD - SD browser ");
}

static void paint_breadcrumb(void)
{
    osd_fill_row(BREAD_ROW, ' ');
    osd_puts(0, BREAD_ROW, " path: ");
    osd_putn(7, BREAD_ROW, cwd, OSD_COLS - 8);
}

/* What the current selection affords — drives the footer hint so we
 * never advertise an action that does nothing on the highlighted row.
 * [..] and directories "open"; .cas files mount/eject; other files
 * have neither. Global actions ([N] new, [S] settings) always show. */
typedef enum {
    SEL_NONE = 0,   /* empty list */
    SEL_DIR,        /* directory or [..] — ENTER opens it */
    SEL_FILE,       /* plain file — ENTER is a no-op, so don't offer it */
    SEL_CAS,        /* .cas file — mountable to a cassette deck */
    SEL_FLOPPY      /* disk image — mountable to a floppy drive */
} sel_kind_t;

static int ends_with_floppy(const char *name);   /* fwd */

static sel_kind_t selection_kind(void)
{
    const entry_t *e;
    if (ui_count() == 0) return SEL_NONE;
    if (ui_is_up_entry(sel_idx)) return SEL_DIR;     /* [..] opens */
    e = ui_entry(sel_idx);
    if (!e) return SEL_NONE;
    if ((e->attr & AM_DIR) != 0) return SEL_DIR;
    if (ends_with_cas(e->name)) return SEL_CAS;
    if (ends_with_floppy(e->name)) return SEL_FLOPPY;
    return SEL_FILE;
}

static void paint_footer_hint(sel_kind_t kind)
{
    osd_fill_row(FOOT_HINT, ' ');
    switch (kind) {
    case SEL_DIR:
        osd_puts(0, FOOT_HINT,
                 " (ENT) open  (N)ew  (B)lank disk  (S)ettings");
        break;
    case SEL_CAS:
        osd_puts(0, FOOT_HINT,
                 " (1)/(2) mount  (R)ename  (C)opy  (D)elete  (W) R/O  (N)ew  (S)ettings");
        break;
    case SEL_FLOPPY:
        osd_puts(0, FOOT_HINT,
                 " (0)-(3) mount  (R)ename  (C)opy  (D)elete  (W) R/O  (N)ew  (S)ettings");
        break;
    case SEL_FILE:
        osd_puts(0, FOOT_HINT,
                 " (R)ename  (C)opy  (D)elete  (W) R/O  (N)ew  (S)ettings");
        break;
    case SEL_NONE:
    default:
        osd_puts(0, FOOT_HINT,
                 " (N)ew  (B)lank disk  (S)ettings");
        break;
    }
}

static void paint_footer_status(void)
{
    osd_fill_row(FOOT_STATUS, ' ');
    osd_puts(0,  FOOT_STATUS, " deck1: ");
    osd_putn(8,  FOOT_STATUS, deck_name[0][0] ? deck_name[0] : "----", 13);
    osd_puts(24, FOOT_STATUS, "  deck2: ");
    osd_putn(33, FOOT_STATUS, deck_name[1][0] ? deck_name[1] : "----", 13);
    if (toast_ttl > 0) {
        osd_puts(48, FOOT_STATUS, toast_msg);
        toast_ttl--;
    }
    deck_status_dirty = 0;
}

/* Floppy drive slots (row 21). Shows the image mounted on each of the
 * four drives, "----" when empty. */
static void paint_floppy_status(void)
{
    int d, col;
    char lbl[2];
    osd_fill_row(21, ' ');
    col = 1;
    for (d = 0; d < 4; d++) {
        const char *n = main_floppy_name(d);
        lbl[0] = (char) ('0' + d);
        lbl[1] = ':';
        osd_putn(col, 21, lbl, 2);
        osd_putn(col + 2, 21, n[0] ? n : "----", 13);
        col += 18;
    }
}

static int ends_with_cas(const char *name)
{
    int n = str_len(name);
    if (n < 4) return 0;
    /* Accept .CAS and .cas; everything in 8.3 is uppercase but be safe. */
    return (name[n-4] == '.') &&
           (name[n-3] == 'C' || name[n-3] == 'c') &&
           (name[n-2] == 'A' || name[n-2] == 'a') &&
           (name[n-1] == 'S' || name[n-1] == 's');
}

/* True for a floppy disk image extension: .DSK .JV1 .JV3 .DMK
 * (case-insensitive). Format is auto-detected at mount; for now all are
 * served as JV1. */
static int ext_is(const char *name, char a, char b, char c)
{
    int n = str_len(name);
    if (n < 4 || name[n-4] != '.') return 0;
    return (name[n-3] == a || name[n-3] == a + 32) &&
           (name[n-2] == b || name[n-2] == b + 32) &&
           (name[n-1] == c || name[n-1] == c + 32);
}

static int ends_with_floppy(const char *name)
{
    return ext_is(name, 'D', 'S', 'K') ||
           ext_is(name, 'J', 'V', '1') ||
           ext_is(name, 'J', 'V', '3') ||
           ext_is(name, 'D', 'M', 'K');
}

/* Right-justify a u32 into [col, col+width). Caller has already
 * filled the row with spaces, so we just stamp digits over the
 * rightmost positions. */
static void osd_putu_right(int col, int row, unsigned int v, int width)
{
    char buf[11];
    int  n = u32_to_dec(v, buf);
    int  start = col + width - n;
    if (n > width) start = col;        /* won't fit cleanly — clip left */
    osd_putn(start, row, buf, n);
}

/* List columns:
 *   2 .. 14  filename (13 chars)
 *  17 .. 26  size in bytes (right-justified) or "<DIR>"
 *  29 .. 30  RO / RW
 *  33 .. 38  type: BASIC / SYSTEM / ?CAS  (blank for non-.CAS / dirs)
 */
static void paint_list(void)
{
    int i;
    for (i = 0; i < LIST_LINES; i++) {
        int row = LIST_TOP + i;
        int idx = view_top + i;
        const char *fmt_str = "";
        osd_fill_row(row, ' ');
        if (idx >= ui_count()) continue;

        if (ui_is_up_entry(idx)) {
            osd_puts(2, row, "(..) parent directory");
        } else {
            const entry_t *e = ui_entry(idx);
            osd_putn(2, row, e->name, 13);
            if ((e->attr & AM_DIR) != 0) {
                osd_puts(19, row, "<DIR>");
            } else {
                osd_putu_right(17, row, e->size, 10);
            }
            osd_puts(29, row, (e->attr & AM_RDO) ? "RO" : "RW");
            /* Type column: disk images show their format (JV1/JV3/DMK),
             * tapes show the .CAS payload kind. The fmt byte is reused
             * for both, disambiguated here by file extension. */
            if (ends_with_floppy(e->name)) {
                switch (e->fmt) {
                    case FDC_FMT_JV1: fmt_str = "JV1"; break;
                    case FDC_FMT_JV3: fmt_str = "JV3"; break;
                    case FDC_FMT_DMK: fmt_str = "DMK"; break;
                    default:          fmt_str = "?DSK"; break;
                }
            } else {
                switch (e->fmt) {
                    case CAS_FMT_BASIC:   fmt_str = "BASIC";  break;
                    case CAS_FMT_SYSTEM:  fmt_str = "SYSTEM"; break;
                    case CAS_FMT_UNKNOWN: fmt_str = "?CAS";   break;
                    case CAS_FMT_NONE:
                    default:              fmt_str = "";       break;
                }
            }
            if (fmt_str[0]) osd_puts(33, row, fmt_str);
        }
    }
}

/* Move the hardware highlight to track sel_idx, or off-screen if the
 * selection has scrolled out of the visible window. */
static void paint_selection(void)
{
    int hl_row = -1;
    if (sel_idx >= view_top && sel_idx < view_top + LIST_LINES) {
        hl_row = LIST_TOP + (sel_idx - view_top);
    }
    osd_set_selected_row(hl_row);
}

/* Light repaint for plain up/down scrolling: only the list contents,
 * the highlight, and the context hint can change. Crucially this does
 * NOT call osd_clear() — blanking all 1728 cells every key-repeat tick
 * was the source of the scroll flicker, and the header/breadcrumb don't
 * change while scrolling anyway. Each painter fully fills its own rows,
 * so nothing stale survives. */
static void repaint_scroll(void)
{
    paint_list();
    paint_selection();
    paint_footer_hint(selection_kind());
}

/* Repaint everything (cheap; OSD is BRAM-backed). Used for layout
 * changes — directory moves, settings/edit overlays, mounts. */
static void repaint(void)
{
    /* Settings is its own clean full-screen page — paint it and bail
     * before the file-browser layout so nothing bleeds through. */
    if (state == ST_SETTINGS) {
        paint_settings_page();
        osd_set_selected_row(settings_confirm ? -1
                                              : settings_rows[settings_sel]);
        return;
    }

    osd_clear();
    paint_header();
    paint_breadcrumb();
    paint_list();

    if (state == ST_RENAME) {
        paint_edit_box("Rename to:");
        osd_set_selected_row(-1);
    } else if (state == ST_CREATE) {
        paint_edit_box("New file name:");
        osd_set_selected_row(-1);
    } else if (state == ST_COPY) {
        paint_edit_box("Copy to:");
        osd_set_selected_row(-1);
    } else if (state == ST_NEWDISK) {
        paint_newdisk();
        osd_set_selected_row(-1);
    } else if (state == ST_CONFIRM_DELETE) {
        paint_delete_confirm();
        osd_set_selected_row(-1);
    } else {
        paint_selection();
    }

    paint_footer_hint(selection_kind());
    paint_footer_status();
    paint_floppy_status();
}

/* ----------------- navigation ----------------- */

static void ensure_visible(void)
{
    if (sel_idx < view_top) {
        view_top = sel_idx;
    } else if (sel_idx >= view_top + LIST_LINES) {
        view_top = sel_idx - LIST_LINES + 1;
    }
    if (view_top < 0) view_top = 0;
}

static void nav_up(void)
{
    if (sel_idx > 0) {
        sel_idx--;
        ensure_visible();
    }
}

static void nav_down(void)
{
    if (sel_idx + 1 < ui_count()) {
        sel_idx++;
        ensure_visible();
    }
}

/* Return 1 if the OSD should close (BREAK pressed at root level). */
static int nav_break(void)
{
    if (depth == 0) return 1;
    path_pop();
    read_dir();
    return 0;
}

/* ENTER on a directory descends; on a file does nothing yet
 * (Phase 6 wires INFO). 1/2 keys handle cassette mount in Phase 4. */
static void nav_enter(void)
{
    const entry_t *e;
    if (ui_is_up_entry(sel_idx)) {
        path_pop();
        read_dir();
        return;
    }
    e = ui_entry(sel_idx);
    if (!e) return;
    if ((e->attr & AM_DIR) != 0) {
        path_push(e->name);
        read_dir();
    }
    /* ENTER on a file: deferred — Phase 6 wires INFO; until then no-op. */
}

/* Form the absolute path of the currently-selected file into `buf`
 * (at most `max-1` chars). Returns the entry, or NULL if the
 * selection isn't a real file (e.g. ".." or a directory). */
static const entry_t *selected_filepath(char *buf, int max)
{
    const entry_t *e;
    int n, i;
    if (ui_is_up_entry(sel_idx)) return 0;
    e = ui_entry(sel_idx);
    if (!e || (e->attr & AM_DIR) != 0) return 0;

    n = str_len(cwd);
    i = 0;
    while (i < max - 1 && i < n) {
        buf[i] = cwd[i];
        i++;
    }
    if (i > 0 && buf[i - 1] != '/' && i < max - 1) {
        buf[i++] = '/';
    }
    n = 0;
    while (i < max - 1 && e->name[n]) {
        buf[i++] = e->name[n++];
    }
    buf[i] = '\0';
    return e;
}

static void toast(const char *msg)
{
    int i = 0;
    while (i < OSD_COLS && msg[i]) {
        toast_msg[i] = msg[i];
        i++;
    }
    toast_msg[i] = '\0';
    /* TTL counted in repaint-footer ticks (see paint_div gate in
     * osd_menu_tick); ~64 ticks per second-ish at the current loop
     * rate, so 64 = roughly a second. Tuned by feel. */
    toast_ttl = 64;
    deck_status_dirty = 1;
}

/* ----------------- text input (M1 matrix → ASCII) ----------------- */

/* Map (row, bit) of the M1 keyboard matrix to a filename-safe ASCII
 * char. Returns 0 if the key isn't typeable in this context. Shift
 * state is ignored — 8.3 filenames are uppercase and the M1 charset
 * doesn't shift letters. */
static char matrix_to_ascii(int row, int bit)
{
    /* Row 0..3: letters @ A..Z. */
    if (row == 0 && bit >= 0 && bit < 8) {
        static const char *r0 = "@ABCDEFG";
        return r0[bit];
    }
    if (row == 1 && bit >= 0 && bit < 8) {
        static const char *r1 = "HIJKLMNO";
        return r1[bit];
    }
    if (row == 2 && bit >= 0 && bit < 8) {
        static const char *r2 = "PQRSTUVW";
        return r2[bit];
    }
    if (row == 3 && bit >= 0 && bit < 3) {
        static const char *r3 = "XYZ";
        return r3[bit];
    }
    /* Row 4: digits 0..7. */
    if (row == 4 && bit >= 0 && bit < 8) {
        static const char *r4 = "01234567";
        return r4[bit];
    }
    /* Row 5: 8 9 (others are punctuation we accept selectively). */
    if (row == 5) {
        if (bit == 0) return '8';
        if (bit == 1) return '9';
        if (bit == 5) return '-';   /* dash */
        if (bit == 6) return '.';   /* period */
    }
    /* Row 6 bit 7 = SPACE — but FAT 8.3 doesn't accept spaces in
     * filenames, so we silently drop them. */
    return 0;
}

/* ----------------- edit-box rendering ----------------- */

#define EDIT_ROW   12

static void paint_edit_box(const char *prompt)
{
    int i;
    osd_fill_row(EDIT_ROW - 1, ' ');
    osd_fill_row(EDIT_ROW,     ' ');
    osd_fill_row(EDIT_ROW + 1, ' ');
    osd_fill_row(EDIT_ROW + 2, ' ');
    osd_puts(20, EDIT_ROW - 1, prompt);
    osd_puts(20, EDIT_ROW,     "> ");
    osd_putn(22, EDIT_ROW,     edit_buf, edit_len);
    /* Underscore cursor sitting under the current edit position. */
    i = (EDIT_ROW + 1) * OSD_COLS + 22 + edit_pos;
    if (22 + edit_pos < OSD_COLS) {
        OSD_TEXT_BASE[i] = '_';
    }
    osd_puts(20, EDIT_ROW + 2, "  (ENT) save   (BRK) cancel");
}

/* Delete confirmation overlay. Reuses the edit-box rows so it sits in the
 * same spot as rename/create. Mirrors the settings-page reset confirm:
 * positive (ENT) to destroy, (BRK) to back out. */
static void paint_delete_confirm(void)
{
    osd_fill_row(EDIT_ROW - 1, ' ');
    osd_fill_row(EDIT_ROW,     ' ');
    osd_fill_row(EDIT_ROW + 1, ' ');
    osd_fill_row(EDIT_ROW + 2, ' ');
    osd_puts(20, EDIT_ROW - 1, "Delete this file?");
    osd_puts(20, EDIT_ROW,     "> ");
    osd_puts(22, EDIT_ROW,     delete_name);
    osd_puts(20, EDIT_ROW + 2, "  (ENT) confirm   (BRK) cancel");
}

/* Create-blank-disk overlay: pick a format with the </> keys. */
static void paint_newdisk(void)
{
    osd_fill_row(EDIT_ROW - 1, ' ');
    osd_fill_row(EDIT_ROW,     ' ');
    osd_fill_row(EDIT_ROW + 1, ' ');
    osd_fill_row(EDIT_ROW + 2, ' ');
    osd_puts(20, EDIT_ROW - 1, "Create blank disk:");
    osd_puts(20, EDIT_ROW,     "<  ");
    osd_puts(23, EDIT_ROW,     nd_fmts[nd_sel].name);
    osd_puts(27, EDIT_ROW,     ">   40 tracks");
    osd_puts(20, EDIT_ROW + 2, "  (</>) format  (ENT) create  (BRK) cancel");
}

/* A clean, full-screen settings page (no file-browser bleed-through). */
static void paint_settings_page(void)
{
    osd_clear();
    osd_fill_row(HEADER_ROW, ' ');
    osd_puts(0, HEADER_ROW, " nano80 OSD - Settings ");

    /* Row SET_LOOK: look mode selector. */
    osd_puts(4, settings_rows[SET_LOOK], "Look mode");
    osd_puts(26, settings_rows[SET_LOOK], "<");
    osd_puts(28, settings_rows[SET_LOOK], look_modes[look_idx].name);
    osd_puts(35, settings_rows[SET_LOOK], ">");

    /* Row SET_SH0: Shift-0 OSD shortcut (volatile). */
    osd_puts(4, settings_rows[SET_SH0], "Shift-0 opens OSD");
    osd_puts(26, settings_rows[SET_SH0], "<");
    osd_puts(28, settings_rows[SET_SH0], main_get_sh0_enabled() ? "ON " : "OFF");
    osd_puts(35, settings_rows[SET_SH0], ">");

    /* Rows SET_RST_*: action items. */
    osd_puts(4, settings_rows[SET_RST_Z80],  "TRS-80 reset");
    osd_puts(4, settings_rows[SET_RST_FULL], "Full system reset");

    if (settings_confirm) {
        osd_puts(4, 14, settings_confirm == 1
                 ? "Reset the TRS-80?"
                 : "Reset the WHOLE system (firmware, OSD, decks)?");
        osd_puts(4, 15, "(ENT) confirm   (BRK) cancel");
    }

    osd_fill_row(FOOT_HINT, ' ');
    if (settings_confirm) {
        osd_puts(0, FOOT_HINT, " confirm the reset, or cancel");
    } else {
        osd_puts(0, FOOT_HINT,
                 " arrows move  (<)/(>) change  (ENT) select  (BRK) back");
    }
}

/* Render a base-10 unsigned int into a small fixed buffer; returns the
 * number of chars written (1..10). The number is padded so that
 * sub-decade values still take the same column count, useful for
 * lining up the file-size column. */
static int u32_to_dec(unsigned int v, char *buf)
{
    char tmp[11];
    int  i = 0;
    int  j;
    if (v == 0) {
        buf[0] = '0';
        return 1;
    }
    while (v && i < 10) {
        tmp[i++] = '0' + (v % 10);
        v /= 10;
    }
    for (j = 0; j < i; j++) buf[j] = tmp[i - 1 - j];
    return i;
}


/* ----------------- file-create helpers ----------------- */

/* Find the next unused NEW0NNNN.CAS in the current directory and
 * write it into `dst`. Caller passes a buffer of at least 14 bytes. */
static void make_default_new_name(char *dst)
{
    int n;
    int i;
    int j;
    for (n = 1; n < 99999; n++) {
        /* Format: NEW00001.CAS (8.3) */
        dst[0] = 'N'; dst[1] = 'E'; dst[2] = 'W';
        dst[3] = '0' + ((n / 10000) % 10);
        dst[4] = '0' + ((n / 1000) % 10);
        dst[5] = '0' + ((n / 100) % 10);
        dst[6] = '0' + ((n / 10) % 10);
        dst[7] = '0' + (n % 10);
        dst[8] = '.';
        dst[9] = 'C'; dst[10] = 'A'; dst[11] = 'S';
        dst[12] = '\0';
        /* Probe entries[] for a match. */
        for (i = 0; i < entry_count; i++) {
            for (j = 0; j < 12; j++) {
                if (entries[i].name[j] != dst[j]) break;
                if (dst[j] == '\0') break;
            }
            if (entries[i].name[j] == dst[j]) break;  /* match */
        }
        if (i == entry_count) return;                 /* unused */
    }
    /* All taken — caller will see "NEW99999.CAS" and try to create
     * it; FatFs will fail, which is acceptable for the corner case. */
}

/* Form the cwd-relative path from a filename into buf. */
static void cwd_path(const char *name, char *buf, int max)
{
    int n = str_len(cwd);
    int i = 0;
    int j = 0;
    while (i < max - 1 && i < n) {
        buf[i] = cwd[i];
        i++;
    }
    if (i > 0 && buf[i - 1] != '/' && i < max - 1) {
        buf[i++] = '/';
    }
    while (i < max - 1 && name[j]) {
        buf[i++] = name[j++];
    }
    buf[i] = '\0';
}

static void enter_rename(void)
{
    const entry_t *e;
    int i;
    if (ui_is_up_entry(sel_idx)) return;
    e = ui_entry(sel_idx);
    if (!e || (e->attr & AM_DIR) != 0) return;
    /* Stash the source path so commit can call f_rename(src, dst). */
    cwd_path(e->name, rename_src, sizeof rename_src);
    for (i = 0; i < 13 && e->name[i]; i++) {
        edit_buf[i] = e->name[i];
    }
    edit_buf[i] = '\0';
    edit_len = i;
    edit_pos = i;
    state = ST_RENAME;
}

static void enter_create(void)
{
    int i;
    make_default_new_name(edit_buf);
    for (i = 0; edit_buf[i]; i++) { /* count */ }
    edit_len = i;
    edit_pos = i;
    state = ST_CREATE;
}

/* Begin a copy of the selected file: stash its source path and seed the
 * edit box with the source basename for the destination (the user edits
 * it to a free name in the same directory). No-op for dirs / [..]. */
static void enter_copy(void)
{
    const entry_t *e;
    int i;
    if (ui_is_up_entry(sel_idx)) return;
    e = ui_entry(sel_idx);
    if (!e || (e->attr & AM_DIR) != 0) return;
    cwd_path(e->name, copy_src, sizeof copy_src);
    for (i = 0; i < 13 && e->name[i]; i++) edit_buf[i] = e->name[i];
    edit_buf[i] = '\0';
    edit_len = i;
    edit_pos = i;
    state = ST_COPY;
}

/* Pick the next unused BLANKnnn.DSK in the current directory. */
static void make_default_disk_name(char *dst)
{
    int n, i;
    for (n = 1; n < 999; n++) {
        dst[0] = 'B'; dst[1] = 'L'; dst[2] = 'A'; dst[3] = 'N'; dst[4] = 'K';
        dst[5] = '0' + ((n / 100) % 10);
        dst[6] = '0' + ((n / 10) % 10);
        dst[7] = '0' + (n % 10);
        dst[8] = '.'; dst[9] = 'D'; dst[10] = 'S'; dst[11] = 'K';
        dst[12] = '\0';
        for (i = 0; i < entry_count; i++) {
            int j;
            for (j = 0; j < 12; j++) {
                if (entries[i].name[j] != dst[j]) break;
                if (dst[j] == '\0') break;
            }
            if (entries[i].name[j] == dst[j]) break;   /* match → taken */
        }
        if (i == entry_count) return;                  /* unused */
    }
}

static void enter_newdisk(void)
{
    nd_sel = 0;
    state  = ST_NEWDISK;
}

/* Create a blank disk of the selected format in the current directory. */
static void commit_newdisk(void)
{
    char name[14];
    char path[PATH_MAX];
    FRESULT fr;
    int rc;

    make_default_disk_name(name);
    cwd_path(name, path, sizeof path);
    fr = f_open(&copy_dst_fp, path, FA_CREATE_NEW | FA_READ | FA_WRITE);
    if (fr != FR_OK) {
        toast(fr == FR_EXIST ? "name in use" : "create FAILED");
        return;
    }
    toast("formatting...");
    paint_footer_status();                 /* show it before the long write */
    rc = fdc_create_blank(&copy_dst_fp, nd_fmts[nd_sel].fmt, ND_TRACKS);
    (void) f_close(&copy_dst_fp);
    if (rc == 0) {
        state = ST_BROWSE;
        read_dir();
        toast("blank disk created");
    } else {
        (void) f_unlink(path);
        toast("format FAILED");
    }
}

/* Case-sensitive whole-string compare (8.3 names are already uppercase). */
static int str_eq(const char *a, const char *b)
{
    while (*a && *a == *b) { a++; b++; }
    return *a == *b;
}

/* Refuse to delete a file that's mounted on a cassette deck or floppy
 * drive — pulling it out from under FatFs's open handle would corrupt the
 * filesystem. Basenames are unique within a directory, which is all the
 * browser can act on, so a basename match is sufficient. */
static int name_is_mounted(const char *name)
{
    int d;
    for (d = 0; d < 2; d++) {
        if (main_deck_name(d)[0] && str_eq(main_deck_name(d), name)) return 1;
    }
    for (d = 0; d < FDC_NDRIVE; d++) {
        if (main_floppy_name(d)[0] && str_eq(main_floppy_name(d), name)) return 1;
    }
    return 0;
}

/* Arm the delete confirmation for the selected file. No-op (with a toast)
 * for directories, [..], or a currently-mounted image. */
static void enter_delete(void)
{
    const entry_t *e = selected_filepath(delete_path, sizeof delete_path);
    if (!e) return;                       /* dir / [..] / empty list */
    if (name_is_mounted(e->name)) {
        toast("eject before deleting");
        return;
    }
    str_copy(delete_name, e->name, sizeof delete_name);
    state = ST_CONFIRM_DELETE;
}

/* Carry out the armed deletion, then drop back to the browser. */
static void commit_delete(void)
{
    FRESULT fr = f_unlink(delete_path);
    state = ST_BROWSE;
    if (fr == FR_OK) {
        toast("deleted");
        read_dir();
    } else if (fr == FR_DENIED) {
        toast("delete DENIED (R/O?)");
    } else {
        toast("delete FAILED");
    }
}

/* Write the currently-selected look_mode to the OSD control register,
 * preserving osd_enable + selected_row. Live preview while the user
 * cycles through values on the settings page. */
static void apply_look_mode(void)
{
    unsigned int ctrl = OSD_CTRL;
    ctrl &= ~(0x3u << OSD_LOOK_SHIFT);
    ctrl |= ((unsigned int) look_modes[look_idx].bits) << OSD_LOOK_SHIFT;
    OSD_CTRL = ctrl;
}

static void enter_settings(void)
{
    state           = ST_SETTINGS;
    settings_sel    = 0;
    settings_confirm = 0;
}

/* Toggle the R/O attribute on the currently-selected file. Updates
 * the cached entry attr in-place so the listing reflects the new
 * state without a re-scan. */
static void nav_toggle_rdo(void)
{
    char path[PATH_MAX];
    const entry_t *e;
    entry_t *be;
    unsigned char new_attr;
    int j;

    if (ui_is_up_entry(sel_idx)) return;
    e = ui_entry(sel_idx);
    if (!e || (e->attr & AM_DIR) != 0) return;
    cwd_path(e->name, path, sizeof path);
    new_attr = (e->attr & AM_RDO) ? 0 : AM_RDO;
    if (f_chmod(path, new_attr, AM_RDO) != FR_OK) {
        toast("chmod FAILED");
        return;
    }
    j = sel_idx;
    if (depth > 0) j--;
    if (j >= 0 && j < entry_count) {
        be = &entries[j];
        be->attr = (be->attr & ~AM_RDO) | (new_attr & AM_RDO);
    }
    toast((new_attr & AM_RDO) ? "R/O set" : "R/O cleared");
}

static void leave_edit(void)
{
    state = ST_BROWSE;
    edit_buf[0] = '\0';
    edit_len = 0;
    edit_pos = 0;
}

static void commit_rename(void)
{
    char dst[PATH_MAX];
    FRESULT fr;
    if (edit_len == 0) {
        toast("name empty");
        return;
    }
    edit_buf[edit_len] = '\0';
    cwd_path(edit_buf, dst, sizeof dst);
    fr = f_rename(rename_src, dst);
    if (fr == FR_OK) {
        toast("renamed");
        leave_edit();
        read_dir();
    } else if (fr == FR_DENIED) {
        toast("rename DENIED (R/O?)");
    } else if (fr == FR_EXIST) {
        toast("name in use");
    } else {
        toast("rename FAILED");
    }
}

static void commit_create(void)
{
    char path[PATH_MAX];
    FRESULT fr;
    if (edit_len == 0) {
        toast("name empty");
        return;
    }
    edit_buf[edit_len] = '\0';
    cwd_path(edit_buf, path, sizeof path);
    /* Reuse cas_scan_fp as the transient handle — no other menu code
     * is using it while we're in ST_CREATE. Saves 552 stack bytes. */
    fr = f_open(&cas_scan_fp, path, FA_CREATE_NEW | FA_WRITE);
    if (fr == FR_OK) {
        (void) f_close(&cas_scan_fp);
        toast("created");
        leave_edit();
        read_dir();
    } else if (fr == FR_EXIST) {
        toast("file exists");
    } else {
        toast("create FAILED");
    }
}

/* Copy copy_src to the edited destination name in the current directory.
 * Streams through cas_scan_buf; cas_scan_fp is the source, copy_dst_fp the
 * destination (CREATE_NEW so an existing name is rejected, not clobbered). */
static void commit_copy(void)
{
    char dst[PATH_MAX];
    FRESULT fr;
    UINT br, bw;

    if (edit_len == 0) {
        toast("name empty");
        return;
    }
    edit_buf[edit_len] = '\0';
    cwd_path(edit_buf, dst, sizeof dst);

    if (str_eq(dst, copy_src)) {
        toast("same as source");
        return;
    }
    if (f_open(&cas_scan_fp, copy_src, FA_READ) != FR_OK) {
        toast("copy: open src FAILED");
        return;
    }
    fr = f_open(&copy_dst_fp, dst, FA_CREATE_NEW | FA_WRITE);
    if (fr != FR_OK) {
        (void) f_close(&cas_scan_fp);
        toast(fr == FR_EXIST ? "name in use" : "copy: open dst FAILED");
        return;
    }
    /* Stream the bytes. Any short write (e.g. card full) aborts and
     * removes the partial destination so it isn't mistaken for a copy. */
    for (;;) {
        if (f_read(&cas_scan_fp, cas_scan_buf, sizeof cas_scan_buf, &br) != FR_OK) {
            fr = FR_DISK_ERR;
            break;
        }
        if (br == 0) { fr = FR_OK; break; }       /* EOF */
        if (f_write(&copy_dst_fp, cas_scan_buf, br, &bw) != FR_OK || bw != br) {
            fr = FR_DISK_ERR;
            break;
        }
    }
    (void) f_close(&cas_scan_fp);
    (void) f_close(&copy_dst_fp);
    if (fr == FR_OK) {
        toast("copied");
        leave_edit();
        read_dir();
    } else {
        (void) f_unlink(dst);                     /* drop the partial copy */
        toast("copy FAILED");
    }
}

/* Mount the selected file into the given deck — or, if that deck
 * already holds the selected file, eject it (the same key toggles).
 * Updates deck_name[] for the status footer and shows a toast. */
static void nav_mount_deck(int deck)
{
    char path[PATH_MAX];
    const entry_t *e;
    int rc, i;
    int eject = 0;
    int saved_sel  = sel_idx;
    int saved_view = view_top;

    e = selected_filepath(path, sizeof path);
    if (!e || !ends_with_cas(e->name)) return;

    /* Toggle: pressing the deck's key while it already holds this file
     * ejects it. (main_mount_deck unmounts when handed an empty path.) */
    if (deck_name[deck][0]) {
        eject = 1;
        for (i = 0; i < 14; i++) {
            if (deck_name[deck][i] != e->name[i]) { eject = 0; break; }
            if (e->name[i] == '\0') break;
        }
    }

    /* A tape may sit in only one deck at a time — refuse if the other
     * deck already holds this file rather than double-mounting it. */
    if (!eject) {
        int other = deck ^ 1;
        if (deck_name[other][0] && str_eq(deck_name[other], e->name)) {
            toast("already in other deck");
            return;
        }
    }

    rc = main_mount_deck(deck, eject ? "" : path);
    if (rc == 0) {
        if (eject) {
            deck_name[deck][0] = '\0';
            if (deck == 0) toast("ejected deck 1");
            else           toast("ejected deck 2");
        } else {
            const char *src = main_deck_name(deck);
            for (i = 0; i < 13 && src[i]; i++) {
                deck_name[deck][i] = src[i];
            }
            deck_name[deck][i] = '\0';
            if (deck == 0) toast("mounted -> deck 1");
            else           toast("mounted -> deck 2");
        }
        /* Persist the full path (eject clears it) so a .cas in a
         * subdirectory re-mounts correctly on reboot. */
        if (osd_cfg_set_deck_name(deck, eject ? "" : path) == 2) toast("config R/O");
    } else {
        if (deck == 0) toast("deck 1 mount FAILED");
        else           toast("deck 2 mount FAILED");
    }
    /* Preserve selection across the mount. Cheap belt-and-braces in
     * case any deep call path (FatFs, config save) trips a global. */
    sel_idx       = saved_sel;
    view_top      = saved_view;
    deck_status_dirty = 1;
}

/* Mount the selected disk image into floppy drive `drive` (0..3) — or,
 * if that drive already holds the selected image, eject it (same key
 * toggles). main.c owns the per-drive name; we read it back for the
 * toggle test and the row-21 status. */
static void nav_mount_floppy(int drive)
{
    char path[PATH_MAX];
    const entry_t *e;
    const char *cur;
    int rc, i;
    int eject = 0;
    int saved_sel  = sel_idx;
    int saved_view = view_top;

    e = selected_filepath(path, sizeof path);
    if (!e || !ends_with_floppy(e->name)) return;

    cur = main_floppy_name(drive);
    if (cur[0]) {
        eject = 1;
        for (i = 0; i < 14; i++) {
            if (cur[i] != e->name[i]) { eject = 0; break; }
            if (e->name[i] == '\0') break;
        }
    }

    /* A disk image may live in only one drive at a time. If it's already
     * mounted elsewhere, refuse rather than double-mount the same file. */
    if (!eject) {
        int d;
        for (d = 0; d < FDC_NDRIVE; d++) {
            if (d == drive) continue;
            if (main_floppy_name(d)[0] && str_eq(main_floppy_name(d), e->name)) {
                toast("already in another drive");
                return;
            }
        }
    }

    rc = main_mount_floppy(drive, eject ? "" : path);
    if (rc == 0) {
        /* Persist the full path so the drive re-mounts on reboot even
         * for images in subdirectories. Report a save failure so a
         * non-persisting mount isn't mistaken for success. */
        int sr = osd_cfg_set_drive_name(drive, eject ? "" : path);
        if (sr == 0)      toast(eject ? "floppy ejected" : "floppy mounted");
        else if (sr == 2) toast("config R/O");
        else              toast("config SAVE FAILED");
    } else {
        toast("floppy mount FAILED");
    }

    sel_idx       = saved_sel;
    view_top      = saved_view;
    deck_status_dirty = 1;
}

/* ----------------- public API ----------------- */

void osd_menu_open(void)
{
    cwd[0]   = '/';
    cwd[1]   = '\0';
    depth    = 0;
    prev_rows_lo = 0;
    prev_rows_hi = 0;
    paint_div = 0;
    state    = ST_BROWSE;
    edit_len = 0;
    edit_pos = 0;
    /* Settings-page cursor comes from the config; footer deck names
     * come from what is *actually* mounted (main_deck_name), so a
     * missing card / failed mount shows "----" rather than a stale
     * config entry. */
    look_idx = osd_cfg_get_look_idx();
    {
        int i, d;
        for (d = 0; d < 2; d++) {
            const char *src = main_deck_name(d);
            for (i = 0; i < 13 && src[i]; i++) deck_name[d][i] = src[i];
            deck_name[d][i] = '\0';
        }
    }
    read_dir();
    repaint();
}

/* ----------------- edit-box input ----------------- */

static void insert_char(char c)
{
    int i;
    if (edit_len >= 12) return;
    for (i = edit_len; i > edit_pos; i--) {
        edit_buf[i] = edit_buf[i - 1];
    }
    edit_buf[edit_pos] = c;
    edit_len++;
    edit_pos++;
    edit_buf[edit_len] = '\0';
}

static void backspace_char(void)
{
    int i;
    if (edit_pos == 0) return;
    for (i = edit_pos - 1; i < edit_len; i++) {
        edit_buf[i] = edit_buf[i + 1];
    }
    edit_len--;
    edit_pos--;
    edit_buf[edit_len] = '\0';
}

/* Returns 1 if any change happened (so the caller can repaint).
 * Also runs the commit/cancel branches that may exit ST_RENAME or
 * ST_CREATE; in that case the caller's repaint redraws the browse view. */
static int edit_tick(unsigned int rows_lo, unsigned int rows_hi)
{
    int r;
    int b;
    int dirty = 0;
    unsigned char row6 = row_of(rows_lo, rows_hi, 6);
    unsigned char prev6 = row_of(prev_rows_lo, prev_rows_hi, 6);
    unsigned char edge6 = row6 & ~prev6;

    /* Navigation keys take priority. */
    if (BIT(edge6, 0)) {           /* ENTER → commit */
        if      (state == ST_RENAME) commit_rename();
        else if (state == ST_COPY)   commit_copy();
        else                         commit_create();
        return 1;
    }
    if (BIT(edge6, 2)) {           /* BREAK → cancel */
        leave_edit();
        return 1;
    }
    if (BIT(edge6, 5) && edit_pos > 0)            { edit_pos--; dirty = 1; }
    if (BIT(edge6, 6) && edit_pos < edit_len)     { edit_pos++; dirty = 1; }
    if (BIT(edge6, 1))                             { backspace_char(); dirty = 1; }

    /* Printable chars across rows 0..5 (skip row 6 — nav above, and
     * row 7 — modifier-only). */
    for (r = 0; r < 6; r++) {
        unsigned char cur = row_of(rows_lo, rows_hi, r);
        unsigned char prev = row_of(prev_rows_lo, prev_rows_hi, r);
        unsigned char edge = cur & ~prev;
        for (b = 0; b < 8; b++) {
            if ((edge & (1u << b)) != 0u) {
                char c = matrix_to_ascii(r, b);
                if (c) {
                    insert_char(c);
                    dirty = 1;
                }
            }
        }
    }
    return dirty;
}

int osd_menu_tick(void)
{
    unsigned int rows_lo = KBD_ROWS_LO;
    unsigned int rows_hi = KBD_ROWS_HI;
    int dirty = 0;
    int scroll = 0;

    if (state == ST_RENAME || state == ST_CREATE || state == ST_COPY) {
        dirty = edit_tick(rows_lo, rows_hi);
        prev_rows_lo = rows_lo;
        prev_rows_hi = rows_hi;
        if (dirty) {
            repaint();
        }
        return 0;
    }

    if (state == ST_SETTINGS) {
        unsigned char row6  = row_of(rows_lo, rows_hi, 6);
        unsigned char prev6 = row_of(prev_rows_lo, prev_rows_hi, 6);
        unsigned char edge6 = row6 & ~prev6;
        int set_dirty = 0;

        /* Confirmation gate for the reset items. */
        if (settings_confirm) {
            if (BIT(edge6, 0)) {                 /* ENTER → do it */
                if (settings_confirm == 1) {
                    main_reset_z80();
                    prev_rows_lo = rows_lo;
                    prev_rows_hi = rows_hi;
                    return 1;                    /* close OSD; show the reboot */
                }
                main_reset_full();               /* never returns */
            } else if (BIT(edge6, 2)) {          /* BREAK → cancel */
                settings_confirm = 0;
                set_dirty = 1;
            }
            prev_rows_lo = rows_lo;
            prev_rows_hi = rows_hi;
            if (set_dirty) repaint();
            return 0;
        }

        /* Row navigation (key-repeat, no cfg writes). */
        if (key_repeat(&rep_up,   BIT(row6, 3), BIT(edge6, 3))) {
            if (settings_sel > 0) { settings_sel--; set_dirty = 1; }
        }
        if (key_repeat(&rep_down, BIT(row6, 4), BIT(edge6, 4))) {
            if (settings_sel + 1 < SETTINGS_COUNT) { settings_sel++; set_dirty = 1; }
        }

        if (BIT(edge6, 2)) {                      /* BREAK → back to browser */
            state = ST_BROWSE;
            set_dirty = 1;
        } else {
            switch (settings_sel) {
            case SET_LOOK:                        /* LEFT/RIGHT cycle, persisted */
                if (BIT(edge6, 5)) {
                    look_idx = (look_idx + LOOK_MODE_COUNT - 1) % LOOK_MODE_COUNT;
                    apply_look_mode();
                    if (osd_cfg_set_look_idx(look_idx) == 2) toast("config R/O");
                    set_dirty = 1;
                } else if (BIT(edge6, 6)) {
                    look_idx = (look_idx + 1) % LOOK_MODE_COUNT;
                    apply_look_mode();
                    if (osd_cfg_set_look_idx(look_idx) == 2) toast("config R/O");
                    set_dirty = 1;
                }
                break;
            case SET_SH0:                         /* ENTER/LEFT/RIGHT toggle (volatile) */
                if (BIT(edge6, 0) || BIT(edge6, 5) || BIT(edge6, 6)) {
                    main_set_sh0_enabled(!main_get_sh0_enabled());
                    set_dirty = 1;
                }
                break;
            case SET_RST_Z80:                     /* ENTER → confirm */
                if (BIT(edge6, 0)) { settings_confirm = 1; set_dirty = 1; }
                break;
            case SET_RST_FULL:
                if (BIT(edge6, 0)) { settings_confirm = 2; set_dirty = 1; }
                break;
            default:
                break;
            }
        }

        prev_rows_lo = rows_lo;
        prev_rows_hi = rows_hi;
        if (set_dirty) repaint();
        return 0;
    }

    if (state == ST_CONFIRM_DELETE) {
        unsigned char row6  = row_of(rows_lo, rows_hi, 6);
        unsigned char prev6 = row_of(prev_rows_lo, prev_rows_hi, 6);
        unsigned char edge6 = row6 & ~prev6;
        if (BIT(edge6, 0)) {                  /* ENTER → delete */
            commit_delete();
            dirty = 1;
        } else if (BIT(edge6, 2)) {           /* BREAK → cancel */
            state = ST_BROWSE;
            dirty = 1;
        }
        prev_rows_lo = rows_lo;
        prev_rows_hi = rows_hi;
        if (dirty) repaint();
        return 0;
    }

    if (state == ST_NEWDISK) {
        unsigned char row6  = row_of(rows_lo, rows_hi, 6);
        unsigned char prev6 = row_of(prev_rows_lo, prev_rows_hi, 6);
        unsigned char edge6 = row6 & ~prev6;
        if (BIT(edge6, 0)) {                  /* ENTER → create */
            commit_newdisk();
            dirty = 1;
        } else if (BIT(edge6, 2)) {           /* BREAK → cancel */
            state = ST_BROWSE;
            dirty = 1;
        } else if (BIT(edge6, 5)) {           /* LEFT → prev format */
            nd_sel = (nd_sel + ND_COUNT - 1) % ND_COUNT;
            dirty = 1;
        } else if (BIT(edge6, 6)) {           /* RIGHT → next format */
            nd_sel = (nd_sel + 1) % ND_COUNT;
            dirty = 1;
        }
        prev_rows_lo = rows_lo;
        prev_rows_hi = rows_hi;
        if (dirty) repaint();
        return 0;
    }

    {
        unsigned char row6  = row_of(rows_lo, rows_hi, 6);
        unsigned char prev6 = row_of(prev_rows_lo, prev_rows_hi, 6);
        unsigned char edge6 = row6 & ~prev6;
        unsigned char row4  = row_of(rows_lo, rows_hi, 4);
        unsigned char prev4 = row_of(prev_rows_lo, prev_rows_hi, 4);
        unsigned char edge4 = row4 & ~prev4;
        unsigned char row2  = row_of(rows_lo, rows_hi, 2);
        unsigned char prev2 = row_of(prev_rows_lo, prev_rows_hi, 2);
        unsigned char edge2 = row2 & ~prev2;
        unsigned char row1  = row_of(rows_lo, rows_hi, 1);
        unsigned char prev1 = row_of(prev_rows_lo, prev_rows_hi, 1);
        unsigned char edge1 = row1 & ~prev1;
        unsigned char row0  = row_of(rows_lo, rows_hi, 0);
        unsigned char prev0 = row_of(prev_rows_lo, prev_rows_hi, 0);
        unsigned char edge0 = row0 & ~prev0;

        /* Row 6: ENTER(0) CLEAR(1) BREAK(2) UP(3) DOWN(4) LEFT(5) RIGHT(6) SPACE(7) */
        /* Plain scrolling takes the light (no-clear) repaint path to
         * avoid the full-screen-blank flicker on key-repeat. */
        if (key_repeat(&rep_up,   BIT(row6, 3), BIT(edge6, 3))) { nav_up();   scroll = 1; }
        if (key_repeat(&rep_down, BIT(row6, 4), BIT(edge6, 4))) { nav_down(); scroll = 1; }
        if (BIT(edge6, 0)) { nav_enter(); dirty = 1; }
        if (BIT(edge6, 2)) {
            if (nav_break()) {
                prev_rows_lo = rows_lo;
                prev_rows_hi = rows_hi;
                return 1;
            }
            dirty = 1;
        }
        /* Row 4 = digits. Keys are interpreted by the selected file's
         * type (each handler no-ops on the wrong type): a .cas file
         * mounts to cassette deck 1/2 on keys 1/2; a disk image mounts
         * to floppy drive 0..3 on keys 0..3. */
        if (BIT(edge4, 0)) { nav_mount_floppy(0); dirty = 1; }
        if (BIT(edge4, 1)) { nav_mount_deck(0); nav_mount_floppy(1); dirty = 1; }
        if (BIT(edge4, 2)) { nav_mount_deck(1); nav_mount_floppy(2); dirty = 1; }
        if (BIT(edge4, 3)) { nav_mount_floppy(3); dirty = 1; }
        /* Row 0 bit 2 = B → new blank disk */
        if (BIT(edge0, 2)) { enter_newdisk(); dirty = 1; }
        /* Row 0 bit 3 = C → copy */
        if (BIT(edge0, 3)) { enter_copy();   dirty = 1; }
        /* Row 0 bit 4 = D → delete (with confirm) */
        if (BIT(edge0, 4)) { enter_delete(); dirty = 1; }
        /* Row 2 bit 2 = R → rename */
        if (BIT(edge2, 2)) { enter_rename(); dirty = 1; }
        /* Row 1 bit 6 = N → new file */
        if (BIT(edge1, 6)) { enter_create();   dirty = 1; }
        /* Row 2 bit 3 = S → settings page */
        if (BIT(edge2, 3)) { enter_settings(); dirty = 1; }
        /* Row 2 bit 7 = W → toggle R/O on selected file */
        if (BIT(edge2, 7)) { nav_toggle_rdo(); dirty = 1; }
    }

    prev_rows_lo = rows_lo;
    prev_rows_hi = rows_hi;

    if (dirty) {
        repaint();
    } else if (scroll) {
        repaint_scroll();
    } else {
        paint_div++;
        if ((paint_div & 0xFu) == 0u && (toast_ttl > 0 || deck_status_dirty)) {
            paint_footer_status();
        }
    }
    return 0;
}

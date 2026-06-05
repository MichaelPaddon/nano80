#ifndef NANO80_FDC_H
#define NANO80_FDC_H

#include "ff.h"

/*
 * Floppy (WD1791) mailbox driver. The RTL façade (fdc_wd1791.vhd)
 * presents WD179x registers to the Z80 and, on a read-sector command,
 * raises a REQUEST in the mailbox at mmio 0x60000. fdc_service() polls
 * that, maps (drive, track, sector) to a byte offset via the format
 * driver, fills the hardware sector buffer, and writes RESPONSE.
 *
 * Drives 0..3 (DOS numbering). The OSD calls them 1..4.
 */

#define FDC_NDRIVE  4

/* Detected image format per drive. */
enum {
    FDC_FMT_NONE = 0,
    FDC_FMT_JV1,
    FDC_FMT_JV3,
    FDC_FMT_DMK
};

/* Mount/unmount an open image file on a drive. fp must stay valid
 * while mounted. fdc_unmount() or fdc_mount(d, 0) clears the slot.
 * fdc_mount() auto-detects the image format (JV1/JV3/DMK). */
void fdc_mount(int drive, FIL *fp);
void fdc_unmount(int drive);

/* Detected format of the image on `drive` (FDC_FMT_*), or FDC_FMT_NONE
 * when empty. A short uppercase name ("JV1"/"JV3"/"DMK"/"--") for the OSD. */
int         fdc_format(int drive);
const char *fdc_format_name(int drive);

/* Classify an already-open image file (FDC_FMT_*). Used by the OSD file
 * browser to label disk images without mounting them. */
int         fdc_detect(FIL *fp);

/* Non-blocking: if a sector request is pending, serve it. Call every
 * event-loop iteration. */
void fdc_service(void);

/* Set/clear the write-protect flag for `drive` (wp != 0 → read-only) and
 * mirror the mask to the RTL so write-sector commands are gated there. */
void fdc_set_wp(int drive, int wp);

/* 1 if the mounted image carries an in-image write-protect flag (DMK
 * header). Lets the mount logic protect a pristine image even when the
 * SD file itself is writable. */
int fdc_image_wp(int drive);

/* Create a blank, formatted image of `fmt` (FDC_FMT_JV1/JV3/DMK) with
 * `tracks` tracks into the already-open, writable file `fp`. Returns 0 on
 * success. */
int fdc_create_blank(FIL *fp, int fmt, int tracks);

#endif /* NANO80_FDC_H */

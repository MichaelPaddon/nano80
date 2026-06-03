#ifndef NANO80_OSD_MENU_H
#define NANO80_OSD_MENU_H

#include "ff.h"

/*
 * OSD menu state machine. main()'s event loop calls osd_menu_tick()
 * once per iteration while the OSD is open; the menu paints the
 * overlay text plane, reads keyboard events, and signals back via
 * the return value whether the user wants the OSD closed.
 *
 * Returns 0 if the menu should stay open, 1 if it wants to close.
 *
 * The text plane is row-major, 72 cols x 24 rows, mapped at
 * 0x00040000 (see osd_overlay.vhd). Control register at 0x00040800.
 */

/* Call when the OSD opens (S2 or Shift+0 pressed). Resets the menu
 * to the BROWSE state at the current cwd. */
void osd_menu_open(void);

/* One iteration of the menu event loop. Returns non-zero if the
 * caller should close the OSD (firmware drops osd_enable + unfreezes
 * the keyboard matrix). */
int  osd_menu_tick(void);

#endif

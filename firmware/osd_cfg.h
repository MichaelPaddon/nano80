#ifndef NANO80_OSD_CFG_H
#define NANO80_OSD_CFG_H

/*
 * Tiny key=value config persisted at /nano80.cfg on the SD root.
 * Loaded once at boot to restore look_mode and mounted decks; saved
 * after every OSD change that touches one of those fields.
 *
 *   look_mode=1        # 0..3 binary value (00 CLEAN / 01 GREEN /
 *                      #                    10 WHITE / 11 AMBER)
 *   deck1=AUTOLOAD.CAS # 8.3 basename; empty value = unmounted
 *   deck2=
 *   drive0=LDOS.DSK    # floppy drive 0..3 image; empty = unmounted
 *   drive1=
 *   drive2=
 *   drive3=
 *
 * Unknown keys and malformed lines are silently skipped.
 */

/* On boot: read /nano80.cfg, restore look_mode + mount decks via
 * main_mount_deck(). No-op (defaults) if the file is missing.
 * Returns 0 on success, 1 if the file was missing, -1 on parse
 * error (caller treats parse errors as "use defaults"). */
int osd_cfg_load(void);

/* Snapshot current look_idx + deck assignments to /nano80.cfg.
 * Returns 0 on success. Non-zero if FatFs refused (e.g., the file
 * itself is read-only), in which case the caller can warn the user
 * via the OSD toast. */
int osd_cfg_save(void);

/* Setters from osd_menu — call after a user action changes the
 * persisted state. Both invoke osd_cfg_save() and report the result
 * back to the menu via the return code. */
int osd_cfg_set_look_idx(int idx);
int osd_cfg_set_deck_name(int deck, const char *name);
int osd_cfg_set_drive_name(int drive, const char *name);

/* Inverse: query the cached look_idx loaded at boot, so osd_menu
 * can initialise its on-screen state to match. */
int osd_cfg_get_look_idx(void);

/* Convenience: cached_look_idx mapped to the 2-bit binary look_mode
 * encoding that goes into the OSD control register's bits 5..4.
 * (Cycle order != binary order; see look_modes[] in osd_menu.c.) */
unsigned int osd_cfg_get_look_idx_bits(void);

/* Return the cached basename mounted on `deck` (0 or 1). Empty
 * string ("") = no mount. Pointer is valid until the next
 * osd_cfg_set_deck_name() call. */
const char *osd_cfg_get_deck_name(int deck);

#endif

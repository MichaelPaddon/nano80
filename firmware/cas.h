#ifndef NANO80_CAS_H
#define NANO80_CAS_H

#include "ff.h"

/*
 * Cassette mailbox driver — two-deck variant (Phase 4+).
 *
 * Decks 0 and 1 map to the two cas_top instances at PicoRV32 mmio
 * 0x00030000 and 0x00031000 respectively. Both decks always exist
 * in hardware; the EI deck-select latch at Z80 memory 0x37E4 D0
 * (driven by the Z80, mirrored by trs80_top into cas_deck_sel)
 * decides which one is electrically wired to port $FF bit 7. The
 * unselected deck's motor is gated off in the top-level wiring, so
 * its cas_top FIFO stays held in reset and its f_lseek loop is a
 * no-op (the per-iteration motor poll in cas_pump_byte returns
 * early when motor is off).
 *
 * Public API:
 *   cas_mount(deck, fp)   — record an open .CAS FILE* for the deck;
 *                           sets prev_motor = 0 so the next motor-on
 *                           rewinds the file to byte 0.
 *   cas_unmount(deck)     — forget the deck's file pointer; future
 *                           pumps for that deck do nothing.
 *   cas_pump_byte(deck)   — non-blocking. Returns immediately if the
 *                           selected deck's motor is off or the FIFO
 *                           is full. Otherwise reads one byte from
 *                           the mounted file and pushes it into the
 *                           FIFO. Call once per main-loop iteration
 *                           for each deck.
 */
int  cas_pump_byte(int deck);
void cas_mount(int deck, FIL *fp);
void cas_unmount(int deck);

#endif

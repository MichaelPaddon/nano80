/*
 * Cassette mailbox driver. See cas.h for the two-deck model.
 *
 * Both deck mailboxes have identical mmio layouts; we index a small
 * table of base pointers by deck number.
 */

#include "cas.h"

#define CAS_DECK_COUNT  2

#define DATA_OFFS       0u
#define STATUS_OFFS     1u
#define STATUS_FIFO_FULL 0x1u
#define STATUS_MOTOR_ON  0x2u

static volatile unsigned int * const cas_base[CAS_DECK_COUNT] = {
    (volatile unsigned int *) 0x00030000u,
    (volatile unsigned int *) 0x00031000u,
};

static FIL *deck_fp[CAS_DECK_COUNT]  = { 0, 0 };
static unsigned int prev_motor[CAS_DECK_COUNT] = { 0u, 0u };

void cas_mount(int deck, FIL *fp)
{
    if (deck < 0 || deck >= CAS_DECK_COUNT) return;
    deck_fp[deck]    = fp;
    prev_motor[deck] = 0u;
}

void cas_unmount(int deck)
{
    if (deck < 0 || deck >= CAS_DECK_COUNT) return;
    deck_fp[deck] = 0;
}

int cas_pump_byte(int deck)
{
    volatile unsigned int *base;
    unsigned int motor;
    unsigned char byte;
    UINT br;
    FIL *fp;

    if (deck < 0 || deck >= CAS_DECK_COUNT) return 0;
    fp = deck_fp[deck];
    if (!fp) return 0;

    base  = cas_base[deck];
    motor = base[STATUS_OFFS] & STATUS_MOTOR_ON;

    if (motor != 0u && prev_motor[deck] == 0u) {
        /* Motor just turned on — start (or re-start) playback. */
        (void) f_lseek(fp, 0);
    }
    prev_motor[deck] = motor;

    if (motor == 0u) return 0;
    if ((base[STATUS_OFFS] & STATUS_FIFO_FULL) != 0u) return 0;

    if (f_read(fp, &byte, 1u, &br) != FR_OK || br == 0u) return 0;

    base[DATA_OFFS] = byte;
    return 1;
}

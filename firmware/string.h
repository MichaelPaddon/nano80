/*
 * Minimal string.h for the bare-metal firmware. Declares the subset
 * of libc the rest of the firmware actually needs (provided by
 * libc_stubs.c). Drop-in for any caller that says #include <string.h>.
 */

#ifndef NANO80_STRING_H
#define NANO80_STRING_H

#include <stddef.h>

void  *memcpy (void *dst, const void *src, size_t n);
void  *memset (void *dst, int v, size_t n);
int    memcmp (const void *a, const void *b, size_t n);
char  *strchr (const char *s, int c);
size_t strlen (const char *s);

#endif

/*
 * Tiny libc stubs for the bare-metal firmware. The Debian
 * gcc-riscv64-unknown-elf package ships without newlib, so the
 * handful of C-library symbols that FatFs's ff.c references must
 * come from us. None of these are perf-critical (FatFs calls them
 * with short buffers during directory walks and FAT-entry handling),
 * so byte-at-a-time implementations are fine.
 *
 * GCC also synthesizes some calls (memcpy/memset for struct copies
 * and array fills) that have to resolve at link time even if we
 * didn't write them — those are why memcpy/memset are exported.
 */

#include <stddef.h>

void *memcpy(void *dst, const void *src, size_t n)
{
    unsigned char *d = (unsigned char *) dst;
    const unsigned char *s = (const unsigned char *) src;
    while (n--) {
        *d++ = *s++;
    }
    return dst;
}

void *memset(void *dst, int v, size_t n)
{
    unsigned char *d = (unsigned char *) dst;
    while (n--) {
        *d++ = (unsigned char) v;
    }
    return dst;
}

int memcmp(const void *a, const void *b, size_t n)
{
    const unsigned char *x = (const unsigned char *) a;
    const unsigned char *y = (const unsigned char *) b;
    while (n--) {
        if (*x != *y) {
            return (int) *x - (int) *y;
        }
        ++x; ++y;
    }
    return 0;
}

char *strchr(const char *s, int c)
{
    for (; *s; ++s) {
        if (*s == (char) c) {
            return (char *) s;
        }
    }
    return (c == 0) ? (char *) s : (char *) 0;
}

size_t strlen(const char *s)
{
    const char *p = s;
    while (*p) {
        ++p;
    }
    return (size_t) (p - s);
}

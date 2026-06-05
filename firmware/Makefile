# nano80 firmware Makefile
#
# Output: boot.bin  → tools/bin2vhd.py converts to BRAM init VHDL.
#
# Toolchain: gcc-riscv64-unknown-elf (Debian package) with -march=rv32i.
# Override CROSS_PREFIX on the make command line for xPack or
# similar:  make CROSS_PREFIX=riscv-none-elf-

CROSS_PREFIX ?= riscv64-unknown-elf-
CC      := $(CROSS_PREFIX)gcc
LD      := $(CROSS_PREFIX)gcc
OBJCOPY := $(CROSS_PREFIX)objcopy
OBJDUMP := $(CROSS_PREFIX)objdump

# Third-party FatFs lives in third_party/fatfs/source/. We compile
# ff.c directly out of that tree and add it to the include path so
# our own diskio.c can pull in ff.h / diskio.h without a sibling
# include path dance. ffunicode.c and ffsystem.c are deliberately
# left out: with FF_CODE_PAGE=437 / FF_USE_LFN=0 / FF_FS_REENTRANT=0
# they're not referenced.
FATFS_SRC := ../third_party/fatfs/source
# -I. picks up our stub string.h (and any future firmware/-local
# replacement headers) ahead of the system include path. ff.c
# does `#include <string.h>`, which only finds the stub via -I.
FATFS_INC := -I. -I$(FATFS_SRC)

CFLAGS  := -march=rv32i -mabi=ilp32 \
           -Os -ffreestanding -fno-builtin \
           -nostdlib -nostartfiles \
           -Wall -Wextra -Wno-main \
           -fno-common -fno-pic \
           -ffunction-sections -fdata-sections \
           $(FATFS_INC)
LDFLAGS := -march=rv32i -mabi=ilp32 \
           -nostdlib -nostartfiles \
           -Wl,--no-relax -Wl,--gc-sections \
           -Wl,-T,boot/link.ld

OBJS := boot/boot.o main.o sd.o diskio.o cas.o fdc.o jv1.o jv3.o dmk.o osd_menu.o osd_cfg.o ff.o libc_stubs.o

ff.o: $(FATFS_SRC)/ff.c
	$(CC) $(CFLAGS) -c -o $@ $<

all: boot.bin boot.lst

boot.elf: $(OBJS) boot/link.ld
	$(LD) $(LDFLAGS) -o $@ $(OBJS) -lgcc

%.o: %.S
	$(CC) $(CFLAGS) -c -o $@ $<

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

boot.bin: boot.elf
	$(OBJCOPY) -O binary --gap-fill=0 $< $@

boot.lst: boot.elf
	$(OBJDUMP) -d $< > $@

clean:
	rm -f $(OBJS) ff.o boot.elf boot.bin boot.lst

.PHONY: all clean

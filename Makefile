# nano80 — top-level Makefile
#
# Targets:
#   make sim       — run GHDL boot testbench
#   make tn20k     — synthesise + place+route + pack for Tang Nano 20k (OSS flow)
#   make prog      — program the Tang Nano 20k via openFPGALoader (volatile SRAM)
#   make flash     — write bitstream to on-board flash (persistent boot)
#   make roms      — regenerate VHDL ROM init from roms/*.rom
#   make clean     — remove build artefacts
#
# OSS toolchain expected: ghdl, yosys (with ghdl plugin), nextpnr-himbaechel,
# gowin_pack (apicula), openFPGALoader.

PROJ        := nano80
BUILD       := build
TARGET      := tang_nano_20k
TOP         := nano80_tn20k

# Open-source toolchain executables (override on the command line if needed)
GHDL        ?= ghdl
YOSYS       ?= yosys
NEXTPNR     ?= nextpnr-himbaechel
GOWIN_PACK  ?= gowin_pack
OPENFPGA    ?= openFPGALoader

# Tang Nano 20k device for himbaechel.
# The Tang Nano 20k carries a GW2AR-LV18 in the QN88 package (88-pin QFN
# with embedded 64-Mbit SDRAM die). Pin numbers in nano80.cst refer to
# the QN88 numbering.
DEVICE      := GW2AR-LV18QN88C8/I7
FAMILY      := GW2A-18C

# Sources
COMMON_VHDL := $(shell find rtl/common -name '*.vhd' 2>/dev/null)
TARGET_VHDL := $(shell find rtl/targets/$(TARGET) -name '*.vhd' 2>/dev/null)
T80_VHDL    := $(shell find rtl/common/cpu/T80 -name '*.vhd' 2>/dev/null)
# Plain Verilog files (yosys read_verilog)
VERILOG_V   := $(shell find third_party rtl/targets/$(TARGET) -name '*.v' 2>/dev/null)
# SystemVerilog files (read via slang plugin for unpacked-array port support)
VERILOG_SV  := $(shell find third_party rtl/targets/$(TARGET) -name '*.sv' 2>/dev/null)
CST         := rtl/targets/$(TARGET)/$(PROJ).cst
SDC         := rtl/targets/$(TARGET)/$(PROJ).sdc

# Generated ROM VHDL (depends on binaries in roms/)
ROM_INIT    := rtl/common/memory/rom_level2_init.vhd \
               rtl/common/memory/rom_charset_init.vhd

# Phase B+ firmware running on the in-FPGA PicoRV32 SoC.
# `firmware/boot.bin` is the bare-metal RV32I image; bin2vhd.py
# converts it to a VHDL BRAM init package (BOOT_INIT) that boot_rom.vhd
# uses. BOOT_INIT is a generated artefact (not committed); `make boot`
# regenerates it from the compiled firmware, so the RISC-V toolchain is
# required to (re)build it — see docs/build.md.
FIRMWARE_BIN := firmware/boot.bin
BOOT_INIT    := rtl/common/soc/boot_rom_init.vhd

.PHONY: all sim tn20k prog flash roms firmware boot clean dirs

all: tn20k

dirs:
	@mkdir -p $(BUILD)

roms: $(ROM_INIT)

rtl/common/memory/rom_level2_init.vhd: roms/level2.rom tools/rom2vhd.py
	python3 tools/rom2vhd.py --name level2_init --width 8 --depth 12288 $< $@

rtl/common/memory/rom_charset_init.vhd: roms/char.rom tools/rom2vhd.py
	python3 tools/rom2vhd.py --name charset_init --width 8 --depth 2048 $< $@

# --- PicoRV32 boot firmware ------------------------------------------
# `boot_rom_init.vhd` is a generated VHDL package (not committed). The
# RISC-V toolchain is required to build it. Like the ROM init packages,
# it must exist before `make tn20k` analyses the design, so generate it
# as a separate prep step first:
#
#   make boot tn20k     # compile firmware + regen boot ROM, then synth
#
# firmware/boot.bin is built by the firmware sub-make, which tracks its own
# C/asm dependencies. Recurse unconditionally (via the phony `firmware`) so
# edits to firmware sources are always picked up; the sub-make is a no-op when
# nothing changed.
firmware:
	$(MAKE) -C firmware boot.bin

$(FIRMWARE_BIN): firmware ;

$(BOOT_INIT): $(FIRMWARE_BIN) tools/bin2vhd.py
	python3 tools/bin2vhd.py --name boot_rom_init --depth 12288 \
	    $(FIRMWARE_BIN) $(BOOT_INIT)

boot: $(BOOT_INIT)

# --- Simulation ---------------------------------------------------------
sim: dirs $(ROM_INIT)
	$(MAKE) -C sim run

# --- Synthesis / P&R / pack (Tang Nano 20k OSS flow) --------------------
$(BUILD)/$(PROJ).json: $(ROM_INIT) $(COMMON_VHDL) $(TARGET_VHDL) $(VERILOG_V) $(VERILOG_SV) | dirs
	$(YOSYS) -m ghdl -m slang -p "\
	    read_slang --no-synthesis-define --compat vcs -DGW_IDE $(VERILOG_SV); \
	    read_verilog $(VERILOG_V); \
	    ghdl --std=08 -fsynopsys $(COMMON_VHDL) $(TARGET_VHDL) -e $(TOP); \
	    synth_gowin -top $(TOP) -json $@"

$(BUILD)/$(PROJ).pack: $(BUILD)/$(PROJ).json $(CST) $(SDC)
	$(NEXTPNR) --device $(DEVICE) --json $< --write $@ \
	    --vopt cst=$(CST) --vopt family=$(FAMILY) \
	    --sdc $(SDC) \
	    --timing-allow-fail

$(BUILD)/$(PROJ).fs: $(BUILD)/$(PROJ).pack
	$(GOWIN_PACK) -d $(FAMILY) -o $@ $<

tn20k: $(BUILD)/$(PROJ).fs

prog: $(BUILD)/$(PROJ).fs
	$(OPENFPGA) -b tangnano20k $<

# Persistent: write the bitstream to the on-board SPI flash so it boots on
# power-up. Same build chain as `prog`; only the -f (flash) flag differs.
flash: $(BUILD)/$(PROJ).fs
	$(OPENFPGA) -b tangnano20k -f $<

clean:
	rm -rf $(BUILD) work-obj*.cf $(ROM_INIT) $(BOOT_INIT)
	$(MAKE) -C sim clean

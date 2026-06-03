# nano80 simulation Makefile
#
# Uses GHDL --std=08 (VHDL-2008).
# Run:    make run
# View:   make view (opens GTKWave on the last GHW)

GHDL    ?= ghdl
GTKWAVE ?= gtkwave

STD     := --std=08
WORKDIR := work
FLAGS   := $(STD) --workdir=$(WORKDIR) -fsynopsys

# Suppress IEEE library assertion noise (NUMERIC_STD metavalue warnings)
# that fires once at t=0 because signals start as 'U' and propagate through
# in_range / comparisons before reset asserts. Real metavalue bugs after
# t=0 are still reported.
RUN_FLAGS := --ieee-asserts=disable-at-0

# ---------------------------------------------------------------------
# Sources — listed in dependency order. GHDL analyses left-to-right,
# so packages and base entities MUST appear before anything that uses
# them.
# ---------------------------------------------------------------------

T80_DIR := ../rtl/common/cpu/T80
T80_SRC := \
    $(T80_DIR)/T80_Pack.vhd      \
    $(T80_DIR)/T80_Reg.vhd       \
    $(T80_DIR)/T80_ALU.vhd       \
    $(T80_DIR)/T80_MCode.vhd     \
    $(T80_DIR)/T80.vhd           \
    $(T80_DIR)/T80se.vhd

COMMON := ../rtl/common
RTL_SRC := \
    $(COMMON)/trs80_pkg.vhd                         \
    $(COMMON)/memory/rom_level2_init.vhd            \
    $(COMMON)/memory/rom_charset_init.vhd           \
    $(COMMON)/memory/rom_level2.vhd                 \
    $(COMMON)/memory/rom_charset.vhd                \
    $(COMMON)/memory/sync_ram.vhd                   \
    $(COMMON)/memory/dp_ram.vhd                     \
    $(COMMON)/keyboard/hid_to_matrix.vhd            \
    $(COMMON)/keyboard/kbd_matrix.vhd               \
    $(COMMON)/audio/cassette_dac.vhd                \
    $(COMMON)/audio/pcm_resampler.vhd               \
    $(COMMON)/video/timing_gen.vhd                  \
    $(COMMON)/video/video_controller.vhd            \
    $(COMMON)/video/crt_effect.vhd                  \
    $(COMMON)/trs80_top.vhd

TB_SRC  := tb_kbd_matrix.vhd tb_trs80_top.vhd tb_video_controller.vhd

ALL_SRC := $(T80_SRC) $(RTL_SRC) $(TB_SRC)

# Pick the boot testbench as the default
DEFAULT_TB := tb_trs80_top

.PHONY: all run view video clean dirs

all: run

dirs:
	@mkdir -p $(WORKDIR)

# Re-analyse on any source change
$(WORKDIR)/.analysed: $(ALL_SRC) | dirs
	$(GHDL) -a $(FLAGS) $(ALL_SRC)
	@touch $@

run: $(WORKDIR)/.analysed
	$(GHDL) -e $(FLAGS) $(DEFAULT_TB)
	$(GHDL) -r $(FLAGS) $(DEFAULT_TB) $(RUN_FLAGS) --wave=$(DEFAULT_TB).ghw --stop-time=120ms

# Video pipeline render test: produces video_frame.ppm
# Needs ~35 ms simulated time: one full 720p60 frame (16.7 ms) to skip
# the partial frame after reset, plus another to capture.
video: $(WORKDIR)/.analysed
	$(GHDL) -e $(FLAGS) tb_video_controller
	$(GHDL) -r $(FLAGS) tb_video_controller $(RUN_FLAGS) --stop-time=50ms

view:
	$(GTKWAVE) $(DEFAULT_TB).ghw &

clean:
	rm -rf $(WORKDIR) *.ghw *.vcd *.cf $(DEFAULT_TB) tb_video_controller video_frame.ppm

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- Sipeed Tang Nano 20k board-level top for nano80.
--
-- Responsibilities:
--   - Clock generation: 27 MHz → pix_clk (74.25 MHz) + pix_clk_5x (371.25 MHz)
--     for 720p60 HDMI, plus a 12 MHz USB clock and a 1.77408 MHz CPU clock
--     enable.
--   - Instantiate trs80_top (board-agnostic SoC).
--   - Instantiate video_controller and feed it from trs80_top's VRAM port B
--     and the char ROM.
--   - Instantiate hdmi_top for HDMI video+audio.
--   - Instantiate usb_hid_host_wrap for USB keyboard.
--   - Drive PIN51 (audio amp shutdown) LOW so the on-board MAX98357A
--     stays muted while I2S pins are reserved for future M1 keyboard.

entity nano80_tn20k is
  port (
    clk_27m       : in  std_logic;

    -- On-board push-buttons (active-HIGH, switch-to-VCC with
    -- PULL_MODE=DOWN in the CST — verified against the Sipeed HDMI
    -- example):
    --   S1 (KEY_S1, PIN88) → TRS-80 reset. Short press: Z80 core only.
    --                        Hold ~3 s: full emulation reboot (PicoRV32
    --                        firmware, OSD and virtual decks too).
    --   S2 (KEY_S2, PIN87) → OSD trigger; edge-detected by kbd_mirror.
    btn_s1        : in  std_logic;
    btn_s2        : in  std_logic;

    -- HDMI differential pairs (LVDS25). Both halves of each pair are
    -- top-level ports driven by explicit TLVDS_OBUF primitives below;
    -- nextpnr-himbaechel does not auto-infer differential buffers
    -- from IO_TYPE=LVDS25 alone, so we instantiate them by hand.
    hdmi_clk_p    : out std_logic;
    hdmi_clk_n    : out std_logic;
    hdmi_d0_p     : out std_logic;
    hdmi_d0_n     : out std_logic;
    hdmi_d1_p     : out std_logic;
    hdmi_d1_n     : out std_logic;
    hdmi_d2_p     : out std_logic;
    hdmi_d2_n     : out std_logic;

    -- USB-A keyboard host (J5.2 D-, J5.3 D+; bank 1, away from HDMI).
    usb_dp        : inout std_logic;
    usb_dn        : inout std_logic;

    -- Audio amplifier shutdown (kept LOW so the on-board amp stays muted).
    amp_sd_n      : out std_logic;

    -- On-board LED0 (active-LOW per the Tang Nano 20k schematic).
    -- Blinks at ~1 Hz while the system is alive; dark while PLL is
    -- unlocked or reset is asserted.
    led_heartbeat : out std_logic;

    -- LED1 (active-LOW): USB enumeration status. Lights solid once
    -- any keyboard HID report has been received from the attached
    -- device.
    led_usb_ok    : out std_logic;

    -- LED2..5 (active-LOW): driven by Phase C firmware GPIO bits 2..3
    -- (sticky milestones) and 0..1 (cycling). Bits live in the GPIO
    -- mmio register at CPU address 0x00010000.
    --
    --   LED2 (PIN17) = boot stub copied .main to SDRAM and reached
    --                  its end (GPIO bit 2 set by boot stub in BRAM).
    --   LED3 (PIN18) = SDRAM main reached and executing (GPIO bit 3
    --                  set by main() on entry).
    --   LED4 (PIN19) = GPIO bit 0 — cycles with the SDRAM-resident
    --                  blink loop.
    --   LED5 (PIN20) = GPIO bit 1 — cycles likewise.
    led_gpio_2     : out std_logic;
    led_gpio_3     : out std_logic;
    led_gpio_0     : out std_logic;
    led_gpio_1     : out std_logic;

    -- ----------------------------------------------------------------
    -- On-board microSD socket (4-wire SPI mode). See nano80.cst for
    -- SD-socket signal → SPI-role mapping. DAT2 (PIN80) and DAT1
    -- (PIN85) are unused in SPI mode and intentionally not exposed
    -- on the top-level entity.
    -- ----------------------------------------------------------------
    sd_sclk       : out std_logic;
    sd_mosi       : out std_logic;
    sd_miso       : in  std_logic;
    sd_cs_n       : out std_logic;

    -- ----------------------------------------------------------------
    -- On-die GW2AR-18 SDRAM (8 MB, 32-bit wide). "Magic" port names
    -- recognised by apicula's chipdb for GW2A-18C — no IO_LOC entries
    -- needed; the SiP bonding is fixed.
    -- ----------------------------------------------------------------
    O_sdram_clk   : out   std_logic;
    O_sdram_cke   : out   std_logic;
    O_sdram_cs_n  : out   std_logic;
    O_sdram_cas_n : out   std_logic;
    O_sdram_ras_n : out   std_logic;
    O_sdram_wen_n : out   std_logic;
    O_sdram_addr  : out   std_logic_vector(10 downto 0);
    O_sdram_ba    : out   std_logic_vector(1 downto 0);
    O_sdram_dqm   : out   std_logic_vector(3 downto 0);
    IO_sdram_dq   : inout std_logic_vector(31 downto 0);

    -- ----------------------------------------------------------------
    -- Motherboard (TRS-80 case-fit replacement) signals.
    -- v0 routes these to safe tie-offs so the FPGA build can produce
    -- a bitstream for first-light testing on the motherboard before
    -- the real M1-keyboard scanner / cassette I/O logic lands.
    -- See [[reference_trs80_m1_keyboard]] re: 5V level shifters.
    -- ----------------------------------------------------------------

    -- M1 keyboard ribbon (17 signals through motherboard level shifters).
    -- Columns are read (74LVC245 outputs to FPGA), rows are driven
    -- (FPGA outputs to 74AHCT245). KYBD_N is the active-LOW chip-select
    -- output asserted during the scanner's read window. All FPGA-side
    -- I/O is LVCMOS33 at 3.3 V; the motherboard level-shifters bridge
    -- to the keyboard's native 5 V.
    m1kbd_col     : in  std_logic_vector(7 downto 0);
    m1kbd_row     : out std_logic_vector(7 downto 0);
    m1kbd_kybd_n  : out std_logic;   -- active-LOW chip select

    -- Cassette analog block on the motherboard.
    cas_pwm_out   : out std_logic;   -- to 2-pole RC LPF → 3.5 mm line-out
    cas_in_n      : in  std_logic;   -- from LM393 comparator (3.5 mm in)
    cas_motor_en  : out std_logic    -- to G3VM-21LR SSR (2.5 mm motor jack)
  );
end entity;

architecture rtl of nano80_tn20k is

  -- Gowin true-LVDS output buffer. Drives O = I, OB = NOT I on
  -- adjacent LVDS pair pins; mode is selected by the matching
  -- IO_TYPE=LVDS25 IO_PORT entry in the CST.
  component TLVDS_OBUF is
    port (
      I  : in  std_logic;
      O  : out std_logic;
      OB : out std_logic
    );
  end component;

  -- Clocking
  signal pix_clk       : std_logic;
  signal pix_clk_5x    : std_logic;
  signal pll_lock      : std_logic;
  signal usb_clk       : std_logic;
  signal usb_clk_lock  : std_logic;
  signal sdram_clk     : std_logic;        -- 64.8 MHz logic-side
  signal sdram_clk_p   : std_logic;        -- 64.8 MHz 180°-shifted → SDRAM_CLK
  signal sdram_pll_lock: std_logic;

  -- USB status: sticky enum-OK signal from the wrapper, drives LED1.
  signal usb_enum_ok   : std_logic;

  -- SDRAM-controller wiring (sdram_clk domain). The byte-port
  -- signals (sd_*) are driven by the Phase C sdram_bridge (which
  -- adapts the PicoRV32 native bus to the byte-port controller).
  signal sdram_rst_q   : std_logic_vector(7 downto 0) := (others => '0');
  signal sdram_rst_n   : std_logic;
  signal sd_rd, sd_wr, sd_refresh    : std_logic;
  signal sd_addr       : std_logic_vector(22 downto 0);
  signal sd_din        : std_logic_vector(7 downto 0);
  signal sd_dout       : std_logic_vector(7 downto 0);
  signal sd_dout32     : std_logic_vector(31 downto 0);
  signal sd_data_ready : std_logic;
  signal sd_busy       : std_logic;

  -- Phase B PicoRV32 SoC. CPU runs on sdram_clk (48 MHz) so it can
  -- talk to SDRAM (Phase C) without a CDC. Native PicoRV32 bus.
  signal pico_mem_valid : std_logic;
  signal pico_mem_ready : std_logic;
  signal pico_mem_addr  : std_logic_vector(31 downto 0);
  signal pico_mem_wdata : std_logic_vector(31 downto 0);
  signal pico_mem_wstrb : std_logic_vector(3 downto 0);
  signal pico_mem_rdata : std_logic_vector(31 downto 0);

  signal pico_rom_en    : std_logic;
  signal pico_rom_we    : std_logic_vector(3 downto 0);
  signal pico_rom_addr  : unsigned(13 downto 0);
  signal pico_rom_din   : std_logic_vector(31 downto 0);
  signal pico_rom_dout  : std_logic_vector(31 downto 0);

  signal pico_gpio_sel  : std_logic;
  signal pico_gpio_we   : std_logic;
  signal pico_gpio_wd   : std_logic_vector(31 downto 0);
  signal pico_gpio_rd   : std_logic_vector(31 downto 0);
  signal pico_gpio_out  : std_logic_vector(31 downto 0);

  signal pico_spi_sel   : std_logic;
  signal pico_spi_we    : std_logic;
  signal pico_spi_addr  : std_logic_vector(3 downto 2);
  signal pico_spi_wd    : std_logic_vector(31 downto 0);
  signal pico_spi_rd    : std_logic_vector(31 downto 0);

  signal pico_cas_sel   : std_logic;
  signal pico_cas_we    : std_logic;
  signal pico_cas_addr  : std_logic_vector(3 downto 2);
  signal pico_cas_wd    : std_logic_vector(31 downto 0);
  signal pico_cas_rd    : std_logic_vector(31 downto 0);

  signal pico_cas2_sel  : std_logic;
  signal pico_cas2_we   : std_logic;
  signal pico_cas2_addr : std_logic_vector(3 downto 2);
  signal pico_cas2_wd   : std_logic_vector(31 downto 0);
  signal pico_cas2_rd   : std_logic_vector(31 downto 0);

  signal pico_osd_sel   : std_logic;
  signal pico_osd_we    : std_logic;
  signal pico_osd_addr  : std_logic_vector(12 downto 2);
  signal pico_osd_wd    : std_logic_vector(31 downto 0);
  signal pico_osd_wstrb : std_logic_vector(3 downto 0);
  signal pico_osd_rd    : std_logic_vector(31 downto 0);

  signal pico_kbd_sel   : std_logic;
  signal pico_kbd_we    : std_logic;
  signal pico_kbd_addr  : std_logic_vector(3 downto 2);
  signal pico_kbd_wd    : std_logic_vector(31 downto 0);
  signal pico_kbd_wstrb : std_logic_vector(3 downto 0);
  signal pico_kbd_rd    : std_logic_vector(31 downto 0);

  -- Floppy (WD1791) mailbox: picorv_bus (sdram_clk) <-> u_fdc.
  signal pico_fdc_sel   : std_logic;
  signal pico_fdc_we    : std_logic;
  signal pico_fdc_addr  : std_logic_vector(12 downto 2);
  signal pico_fdc_wd    : std_logic_vector(31 downto 0);
  signal pico_fdc_rd    : std_logic_vector(31 downto 0);

  -- Floppy façade Z80-side bus: trs80_top (pix_clk) <-> u_fdc.
  signal fdc_z_sel      : std_logic;
  signal fdc_z_addr     : std_logic_vector(3 downto 0);
  signal fdc_z_wr       : std_logic;
  signal fdc_z_rd       : std_logic;
  signal fdc_z_wdata    : std_logic_vector(7 downto 0);
  signal fdc_z_rdata    : std_logic_vector(7 downto 0);

  -- Cassette signals between cas_top instances and trs80_top
  -- (sys_clk = pix_clk domain). The Z80 sees a single cas_in (bit 7
  -- of port $FF) and drives a single cas_motor (bit 2). The EI
  -- deck-select latch (37E4H D0) muxes which deck is wired:
  --   cas_deck_sel = 0 → deck 1 mounted; deck 2 silent
  --   cas_deck_sel = 1 → deck 2 mounted; deck 1 silent
  -- One deck at a time = one K1 4PDT relay; no cross-talk on bit 7.
  signal cas_in_deck1   : std_logic;
  signal cas_in_deck2   : std_logic;
  signal cas_in_z80     : std_logic;
  signal cas_motor_z80  : std_logic;
  signal cas_motor_deck1: std_logic;
  signal cas_motor_deck2: std_logic;
  signal cas_deck_sel   : std_logic;

  -- 32/64-col mode-select bit, latched by trs80_top from port $FF
  -- writes (D3). Drives video_controller's wide_mode_in. Same clock
  -- domain as the video controller (sys_clk == pix_clk in this build),
  -- so no synchroniser is needed.
  signal wide_mode      : std_logic;

  -- Phase C SDRAM bridge wiring between picorv_bus and the byte-port
  -- SDRAM controller. Lives in the sdram_clk domain.
  signal pico_sdram_valid : std_logic;
  signal pico_sdram_ready : std_logic;
  signal pico_sdram_addr  : std_logic_vector(22 downto 0);
  signal pico_sdram_wdata : std_logic_vector(31 downto 0);
  signal pico_sdram_wstrb : std_logic_vector(3 downto 0);
  signal pico_sdram_rdata : std_logic_vector(31 downto 0);

  -- Z80-user-RAM → SDRAM bridge. Z80 side is in pix_clk; SDRAM-master
  -- side joins the arbiter as port B.
  signal z80_ram_req    : std_logic;
  signal z80_ram_we     : std_logic;
  signal z80_ram_addr   : unsigned(15 downto 0);
  signal z80_ram_din    : std_logic_vector(7 downto 0);
  signal z80_ram_dout   : std_logic_vector(7 downto 0);
  signal z80_ram_wait_n : std_logic;

  signal z80_sdram_valid : std_logic;
  signal z80_sdram_ready : std_logic;
  signal z80_sdram_addr  : std_logic_vector(22 downto 0);
  signal z80_sdram_wdata : std_logic_vector(31 downto 0);
  signal z80_sdram_wstrb : std_logic_vector(3 downto 0);
  signal z80_sdram_rdata : std_logic_vector(31 downto 0);

  -- Arbiter → sdram_bridge wiring (one master fan-in to the controller).
  signal arb_valid       : std_logic;
  signal arb_ready       : std_logic;
  signal arb_addr        : std_logic_vector(22 downto 0);
  signal arb_wdata       : std_logic_vector(31 downto 0);
  signal arb_wstrb       : std_logic_vector(3 downto 0);
  signal arb_rdata       : std_logic_vector(31 downto 0);

  -- Vendored PicoRV32 (third_party/picorv32/rtl/picorv32.v). Generic
  -- defaults are the upstream "small" config. We narrow further at
  -- the instance with parameter overrides.
  component picorv32 is
    generic (
      ENABLE_COUNTERS      : integer := 1;
      ENABLE_COUNTERS64    : integer := 1;
      ENABLE_REGS_16_31    : integer := 1;
      ENABLE_REGS_DUALPORT : integer := 1;
      LATCHED_MEM_RDATA    : integer := 0;
      TWO_STAGE_SHIFT      : integer := 1;
      BARREL_SHIFTER       : integer := 0;
      TWO_CYCLE_COMPARE    : integer := 0;
      TWO_CYCLE_ALU        : integer := 0;
      COMPRESSED_ISA       : integer := 0;
      CATCH_MISALIGN       : integer := 1;
      CATCH_ILLINSN        : integer := 1;
      ENABLE_PCPI          : integer := 0;
      ENABLE_MUL           : integer := 0;
      ENABLE_FAST_MUL      : integer := 0;
      ENABLE_DIV           : integer := 0;
      ENABLE_IRQ           : integer := 0;
      ENABLE_IRQ_QREGS     : integer := 1;
      ENABLE_IRQ_TIMER     : integer := 1;
      ENABLE_TRACE         : integer := 0;
      REGS_INIT_ZERO       : integer := 0;
      MASKED_IRQ           : std_logic_vector(31 downto 0) := (others => '0');
      LATCHED_IRQ          : std_logic_vector(31 downto 0) := (others => '1');
      PROGADDR_RESET       : std_logic_vector(31 downto 0) := x"00000000";
      PROGADDR_IRQ         : std_logic_vector(31 downto 0) := x"00000010";
      STACKADDR            : std_logic_vector(31 downto 0) := x"FFFFFFFF"
    );
    port (
      clk            : in  std_logic;
      resetn         : in  std_logic;
      trap           : out std_logic;
      mem_valid      : out std_logic;
      mem_instr      : out std_logic;
      mem_ready      : in  std_logic;
      mem_addr       : out std_logic_vector(31 downto 0);
      mem_wdata      : out std_logic_vector(31 downto 0);
      mem_wstrb      : out std_logic_vector(3 downto 0);
      mem_rdata      : in  std_logic_vector(31 downto 0);
      mem_la_read    : out std_logic;
      mem_la_write   : out std_logic;
      mem_la_addr    : out std_logic_vector(31 downto 0);
      mem_la_wdata   : out std_logic_vector(31 downto 0);
      mem_la_wstrb   : out std_logic_vector(3 downto 0);
      pcpi_valid     : out std_logic;
      pcpi_insn      : out std_logic_vector(31 downto 0);
      pcpi_rs1       : out std_logic_vector(31 downto 0);
      pcpi_rs2       : out std_logic_vector(31 downto 0);
      pcpi_wr        : in  std_logic;
      pcpi_rd        : in  std_logic_vector(31 downto 0);
      pcpi_wait      : in  std_logic;
      pcpi_ready     : in  std_logic;
      irq            : in  std_logic_vector(31 downto 0);
      eoi            : out std_logic_vector(31 downto 0);
      trace_valid    : out std_logic;
      trace_data     : out std_logic_vector(35 downto 0)
    );
  end component;

  -- Split DQ for top-level IOBUF inference (mirrors USB pattern).
  signal sd_dq_i       : std_logic_vector(31 downto 0);
  signal sd_dq_o       : std_logic_vector(31 downto 0);
  signal sd_dq_oen     : std_logic;

  component sdram is
    port (
      sdram_dq_i   : in  std_logic_vector(31 downto 0);
      sdram_dq_o   : out std_logic_vector(31 downto 0);
      sdram_dq_oen : out std_logic;
      SDRAM_A    : out   std_logic_vector(10 downto 0);
      SDRAM_BA   : out   std_logic_vector(1 downto 0);
      SDRAM_nCS  : out   std_logic;
      SDRAM_nWE  : out   std_logic;
      SDRAM_nRAS : out   std_logic;
      SDRAM_nCAS : out   std_logic;
      SDRAM_CLK  : out   std_logic;
      SDRAM_CKE  : out   std_logic;
      SDRAM_DQM  : out   std_logic_vector(3 downto 0);
      clk        : in    std_logic;
      clk_sdram  : in    std_logic;
      resetn     : in    std_logic;
      rd         : in    std_logic;
      wr         : in    std_logic;
      refresh    : in    std_logic;
      addr       : in    std_logic_vector(22 downto 0);
      din        : in    std_logic_vector(7 downto 0);
      dout       : out   std_logic_vector(7 downto 0);
      dout32     : out   std_logic_vector(31 downto 0);
      data_ready : out   std_logic;
      busy       : out   std_logic
    );
  end component;

  -- Split tristate USB signals (wrapper consumes/produces these;
  -- the inout-conditional assign on usb_dp/usb_dn at the top level
  -- infers the Gowin IOBUF that nextpnr binds to the pin constraint).
  signal usb_dm_i      : std_logic;
  signal usb_dp_i      : std_logic;
  signal usb_dm_o      : std_logic;
  signal usb_dp_o      : std_logic;
  signal usb_oe        : std_logic;

  -- System clock for CPU: we drive trs80_top at pix_clk and assert a
  -- 1.77 MHz clock enable. Acceptable retro tolerance.
  signal cpu_ce        : std_logic;
  signal cpu_ce_cnt    : integer range 0 to 41 := 0;

  -- 48 kHz audio strobe (1 pix_clk pulse)
  signal aud_cnt       : integer range 0 to 1546 := 0;
  signal aud_clk       : std_logic;

  -- Reset chains.
  --   hdmi_rst_n: PLL-only. The HDMI core runs off this one so the
  --     sink keeps a continuous TMDS lock even when S1 is pressed.
  --   rst_n: PLL + S1. SoC core / audio / video / USB reset on either.
  --     A short S1 tap reboots only the Z80 side; the PicoRV32 firmware,
  --     OSD and virtual decks (sdram_rst_n domain) survive.
  --   sdram_rst_n: PLL + a long (~3 s) S1 hold. Holding S1 past the
  --     threshold also pulses this domain, giving a full emulation
  --     reboot (firmware re-runs, re-reads /nano80.cfg, re-mounts decks,
  --     OSD resets). HDMI stays up throughout via hdmi_rst_n.
  signal hdmi_rst_n    : std_logic;
  signal hdmi_rst_q    : std_logic_vector(7 downto 0) := (others => '0');
  signal rst_n         : std_logic;
  signal rst_q         : std_logic_vector(7 downto 0) := (others => '0');
  -- USB-host reset: power-on / full reboot only (NOT the Z80 reset), so a
  -- Z80 reset never wipes the keyboard's held-key state.
  signal usb_rst_n     : std_logic;
  signal usb_rst_q     : std_logic_vector(7 downto 0) := (others => '0');

  -- Button synchronisers (active-HIGH through 2 flops, pix_clk domain).
  -- Initial '0' = released; reset chain treats unknown as "released"
  -- so the SoC doesn't latch into reset at power-up.
  signal btn_s1_sync   : std_logic_vector(1 downto 0) := "00";
  signal btn_s2_sync   : std_logic_vector(1 downto 0) := "00";

  -- Long-press (~3 s) S1 → full reboot request. Counter runs in
  -- pix_clk while S1 is held; full_rst_req latches high at threshold.
  -- full_rst_req_sdram is the 2-flop crossing into the sdram_clk domain.
  constant FULL_RST_TICKS : natural := 222_750_000;  -- 74.25 MHz * 3 s
  signal s1_hold_cnt     : unsigned(27 downto 0) := (others => '0');
  signal full_rst_req    : std_logic := '0';
  signal pix_full_rst    : std_logic;                 -- long-press OR fw full-reset
  signal full_rst_sync   : std_logic_vector(1 downto 0) := "00";
  signal full_rst_req_sdram : std_logic;

  -- Firmware-driven resets via spare GPIO output bits (sdram_clk domain):
  --   pico_gpio_out(8) → Z80 reset (short-S1 equivalent)
  --   pico_gpio_out(9) → full reboot (long-S1 equivalent)
  -- Each is synchronised into pix_clk, edge-detected, and stretched by a
  -- free-running down-counter (NOT gated by any reset, so the full-reset
  -- pulse survives the sdram_rst it triggers).
  constant FW_RST_TICKS  : natural := 65535;          -- ~0.88 ms @ 74.25 MHz
  signal fw_z80_sync     : std_logic_vector(2 downto 0) := "000";
  signal fw_full_sync    : std_logic_vector(2 downto 0) := "000";
  signal fw_z80_cnt      : unsigned(15 downto 0) := (others => '0');
  signal fw_full_cnt     : unsigned(15 downto 0) := (others => '0');
  signal fw_z80_rst      : std_logic := '0';
  signal fw_full_rst     : std_logic := '0';

  -- OSD keyboard freeze (incl. drain) from kbd_mirror; gates the Z80
  -- keyboard read in trs80_top. Same clock domain (pix_clk) so no resync.
  signal kbd_freeze      : std_logic;

  -- Active-high OSD trigger. Edge-detected by kbd_mirror (u_kbd_mirror)
  -- to toggle the OSD in firmware; derived from S2.
  signal osd_button    : std_logic;

  -- Heartbeat: pix_clk (74.25 MHz) / 2^26 ≈ 1.1 Hz toggle on bit 25.
  signal heartbeat_cnt : unsigned(25 downto 0) := (others => '0');

  -- SoC interconnect
  signal kbd_matrix      : kbd_matrix_t;
  signal kbd_matrix_usb  : kbd_matrix_t;
  signal audio_sample  : signed(15 downto 0);
  signal pcm_left      : signed(15 downto 0);
  signal pcm_right     : signed(15 downto 0);
  signal pcm_valid     : std_logic;

  signal vram_b_addr   : unsigned(9 downto 0);
  signal vram_b_dout   : std_logic_vector(7 downto 0);


  signal char_addr     : unsigned(10 downto 0);
  signal char_data     : std_logic_vector(7 downto 0);

  -- OSD-side rom_charset port (port B of the shared dual-port ROM).
  signal osd_char_addr : unsigned(10 downto 0);
  signal osd_char_data : std_logic_vector(7 downto 0);

  -- OSD overlay pixel output + enable + look-mode register (driven by
  -- firmware via the osd_overlay mmio control register).
  signal osd_rgb       : std_logic_vector(23 downto 0);
  signal osd_enable    : std_logic;
  signal osd_look_mode : std_logic_vector(1 downto 0);

  -- Video timing
  signal de_in, hs_in, vs_in : std_logic;
  signal x_in, y_in    : unsigned(11 downto 0);
  signal frame_pulse   : std_logic;

  -- Video controller output (24-bit RGB, sync, DE)
  signal vc_r, vc_g, vc_b : std_logic_vector(7 downto 0);

  -- Pre-CRT mux: picks OSD pixels vs main TRS-80 video. crt_effect
  -- then recolours the result with look_mode so the OSD text takes
  -- on the same green/amber/white tint as the main screen.
  signal pre_r, pre_g, pre_b : std_logic_vector(7 downto 0);
  signal vc_de, vc_hs, vc_vs : std_logic;
  signal rgb24         : std_logic_vector(23 downto 0);

  -- CRT look-and-feel post-processor. The look_mode bits come from
  -- osd_overlay's mmio control register (driven by firmware); GREEN
  -- (01) is the power-on default chosen there.
  --   00 CLEAN, 01 GREEN (default), 10 WHITE_CRT, 11 AMBER
  signal look_mode     : std_logic_vector(1 downto 0);
  signal crt_r, crt_g, crt_b : std_logic_vector(7 downto 0);

  -- HDMI core output (single-ended TMDS at 5x rate)
  signal tmds_data_se  : std_logic_vector(2 downto 0);
  signal tmds_clk_se   : std_logic;

begin

  -- ----------------------------------------------------------------
  -- Clock generation
  -- ----------------------------------------------------------------
  u_pll : entity work.pll_27_to_pix
    port map (
      clk_in     => clk_27m,
      rst_n      => '1',
      pix_clk    => pix_clk,
      pix_clk_5x => pix_clk_5x,
      locked     => pll_lock
    );

  -- Combined SDRAM + USB rPLL. The GW2A-18C has only two rPLLs and
  -- one is the pixel-clock PLL above, so SDRAM (48 MHz, with a
  -- 180°-shifted twin for SDRAM_CLK) and USB (12 MHz, CLKOUTD/4)
  -- share the remaining PLL. Both outputs are exact integer ratios
  -- off the same VCO. See `pll_27_to_sdram48_usb12.vhd`.
  u_sdram_pll : entity work.pll_27_to_sdram48_usb12
    port map (
      clk_in       => clk_27m,
      rst_n        => '1',
      sdram_clk    => sdram_clk,
      sdram_clk_p  => sdram_clk_p,
      usb_clk_12   => usb_clk,
      locked       => sdram_pll_lock
    );

  -- USB and SDRAM share a PLL lock signal.
  usb_clk_lock <= sdram_pll_lock;

  -- Full reboot request (long-press S1 OR firmware), crossed into the
  -- sdram_clk domain.
  process(sdram_clk)
  begin
    if rising_edge(sdram_clk) then
      full_rst_sync <= full_rst_sync(0) & pix_full_rst;
    end if;
  end process;
  full_rst_req_sdram <= full_rst_sync(1);

  -- SDRAM reset chain: held in reset until the dedicated PLL is locked,
  -- then released after a short stretch so the controller's internal
  -- INIT/CONFIG state machine sees a clean rising edge of resetn. A
  -- long S1 hold (full_rst_req_sdram) also pulses it, rebooting the
  -- PicoRV32 firmware / OSD / virtual decks alongside the Z80.
  process(sdram_clk)
  begin
    if rising_edge(sdram_clk) then
      if sdram_pll_lock = '0' or full_rst_req_sdram = '1' then
        sdram_rst_q <= (others => '0');
      else
        sdram_rst_q <= sdram_rst_q(sdram_rst_q'high - 1 downto 0) & '1';
      end if;
    end if;
  end process;
  sdram_rst_n <= sdram_rst_q(sdram_rst_q'high);

  -- The vendored byte-port SDRAM controller (Apache-2.0,
  -- third_party/sdram_tn20k/src/sdram.v). Parameter defaults match the
  -- GW2AR-18 SiP geometry (32-bit data, 2K rows, 256 cols, 4 banks).
  u_sdram : sdram
    port map (
      sdram_dq_i   => sd_dq_i,
      sdram_dq_o   => sd_dq_o,
      sdram_dq_oen => sd_dq_oen,
      SDRAM_A    => O_sdram_addr,
      SDRAM_BA   => O_sdram_ba,
      SDRAM_nCS  => O_sdram_cs_n,
      SDRAM_nWE  => O_sdram_wen_n,
      SDRAM_nRAS => O_sdram_ras_n,
      SDRAM_nCAS => O_sdram_cas_n,
      SDRAM_CLK  => O_sdram_clk,
      SDRAM_CKE  => O_sdram_cke,
      SDRAM_DQM  => O_sdram_dqm,
      clk        => sdram_clk,
      clk_sdram  => sdram_clk_p,
      resetn     => sdram_rst_n,
      rd         => sd_rd,
      wr         => sd_wr,
      refresh    => sd_refresh,
      addr       => sd_addr,
      din        => sd_din,
      dout       => sd_dout,
      dout32     => sd_dout32,
      data_ready => sd_data_ready,
      busy       => sd_busy
    );

  -- SDRAM arbiter: PicoRV32 (port A, high priority for instruction
  -- fetch latency) wins over the Z80 user-RAM bridge (port B). Once
  -- a winner is granted, it owns the controller through its multi-
  -- cycle SDRAM op so we don't tear a transaction.
  u_sdram_arb : entity work.sdram_arb
    port map (
      clk      => sdram_clk,
      rst_n    => sdram_rst_n,
      a_valid  => pico_sdram_valid,
      a_ready  => pico_sdram_ready,
      a_addr   => pico_sdram_addr,
      a_wdata  => pico_sdram_wdata,
      a_wstrb  => pico_sdram_wstrb,
      a_rdata  => pico_sdram_rdata,
      b_valid  => z80_sdram_valid,
      b_ready  => z80_sdram_ready,
      b_addr   => z80_sdram_addr,
      b_wdata  => z80_sdram_wdata,
      b_wstrb  => z80_sdram_wstrb,
      b_rdata  => z80_sdram_rdata,
      m_valid  => arb_valid,
      m_ready  => arb_ready,
      m_addr   => arb_addr,
      m_wdata  => arb_wdata,
      m_wstrb  => arb_wstrb,
      m_rdata  => arb_rdata
    );

  -- Phase C bridge between the (arbitrated) PicoRV32 native bus and
  -- the byte-port SDRAM controller. Owns the 15 µs refresh schedule;
  -- sequences writes into 1–4 byte ops; turns reads into a single
  -- dout32 grab.
  u_sdram_bridge : entity work.sdram_bridge
    port map (
      clk              => sdram_clk,
      rst_n            => sdram_rst_n,
      mem_valid        => arb_valid,
      mem_ready        => arb_ready,
      mem_addr         => arb_addr,
      mem_wdata        => arb_wdata,
      mem_wstrb        => arb_wstrb,
      mem_rdata        => arb_rdata,
      sdram_busy       => sd_busy,
      sdram_data_ready => sd_data_ready,
      sdram_dout32     => sd_dout32,
      sdram_rd         => sd_rd,
      sdram_wr         => sd_wr,
      sdram_refresh    => sd_refresh,
      sdram_addr       => sd_addr,
      sdram_din        => sd_din
    );

  -- Z80 user-RAM (48 KB at 0x4000–0xFFFF) → SDRAM bridge. Replaces
  -- the old inferred-BRAM sync_ram inside trs80_top; frees ~22
  -- BSRAM tiles. Lives in two clock domains (Z80 pix_clk and SDRAM
  -- sdram_clk) with a 4-phase req/ack handshake.
  u_z80_ram : entity work.sdram_z80_ram
    port map (
      cpu_clk     => pix_clk,
      cpu_rst_n   => rst_n,
      cpu_req     => z80_ram_req,
      cpu_we      => z80_ram_we,
      cpu_addr    => z80_ram_addr,
      cpu_din     => z80_ram_din,
      cpu_dout    => z80_ram_dout,
      cpu_wait_n  => z80_ram_wait_n,
      sdram_clk   => sdram_clk,
      sdram_rst_n => sdram_rst_n,
      m_valid     => z80_sdram_valid,
      m_ready     => z80_sdram_ready,
      m_addr      => z80_sdram_addr,
      m_wdata     => z80_sdram_wdata,
      m_wstrb     => z80_sdram_wstrb,
      m_rdata     => z80_sdram_rdata
    );

  -- ----------------------------------------------------------------
  -- Phase B PicoRV32 SoC. Boot ROM at 0x00000000 (4 KB BRAM);
  -- GPIO mmio at 0x00010000; everything runs on the 48 MHz SDRAM
  -- clock so Phase C SDRAM access doesn't need a CDC.
  --
  -- Until you've installed the RISC-V toolchain
  -- (`gcc-riscv64-unknown-elf`) and run `make firmware boot`, the
  -- boot ROM is the all-NOPs stub at
  -- `rtl/common/soc/boot_rom_init.vhd` — the CPU runs but writes
  -- nothing to GPIO, so LED4/LED5 stay dark.
  -- ----------------------------------------------------------------
  u_picorv32 : picorv32
    generic map (
      ENABLE_COUNTERS      => 0,
      ENABLE_COUNTERS64    => 0,
      ENABLE_REGS_16_31    => 1,
      ENABLE_REGS_DUALPORT => 1,
      LATCHED_MEM_RDATA    => 0,
      TWO_STAGE_SHIFT      => 1,
      BARREL_SHIFTER       => 0,
      TWO_CYCLE_COMPARE    => 0,
      TWO_CYCLE_ALU        => 0,
      COMPRESSED_ISA       => 0,
      CATCH_MISALIGN       => 0,
      CATCH_ILLINSN        => 0,
      ENABLE_PCPI          => 0,
      ENABLE_MUL           => 0,
      ENABLE_FAST_MUL      => 0,
      ENABLE_DIV           => 0,
      ENABLE_IRQ           => 0,
      ENABLE_IRQ_QREGS     => 0,
      ENABLE_IRQ_TIMER     => 0,
      ENABLE_TRACE         => 0,
      REGS_INIT_ZERO       => 1,
      PROGADDR_RESET       => x"00000000",
      STACKADDR            => x"00001000"
    )
    port map (
      clk          => sdram_clk,
      resetn       => sdram_rst_n,
      trap         => open,
      mem_valid    => pico_mem_valid,
      mem_instr    => open,
      mem_ready    => pico_mem_ready,
      mem_addr     => pico_mem_addr,
      mem_wdata    => pico_mem_wdata,
      mem_wstrb    => pico_mem_wstrb,
      mem_rdata    => pico_mem_rdata,
      mem_la_read  => open,
      mem_la_write => open,
      mem_la_addr  => open,
      mem_la_wdata => open,
      mem_la_wstrb => open,
      pcpi_valid   => open,
      pcpi_insn    => open,
      pcpi_rs1     => open,
      pcpi_rs2     => open,
      pcpi_wr      => '0',
      pcpi_rd      => (others => '0'),
      pcpi_wait    => '0',
      pcpi_ready   => '0',
      irq          => (others => '0'),
      eoi          => open,
      trace_valid  => open,
      trace_data   => open
    );

  u_picorv_bus : entity work.picorv_bus
    port map (
      clk        => sdram_clk,
      rst_n      => sdram_rst_n,
      mem_valid  => pico_mem_valid,
      mem_ready  => pico_mem_ready,
      mem_addr   => pico_mem_addr,
      mem_wdata  => pico_mem_wdata,
      mem_wstrb  => pico_mem_wstrb,
      mem_rdata  => pico_mem_rdata,
      rom_en     => pico_rom_en,
      rom_we     => pico_rom_we,
      rom_addr   => pico_rom_addr,
      rom_din    => pico_rom_din,
      rom_dout   => pico_rom_dout,
      gpio_sel   => pico_gpio_sel,
      gpio_we    => pico_gpio_we,
      gpio_wdata => pico_gpio_wd,
      gpio_rdata => pico_gpio_rd,
      spi_sel    => pico_spi_sel,
      spi_we     => pico_spi_we,
      spi_addr   => pico_spi_addr,
      spi_wdata  => pico_spi_wd,
      spi_rdata  => pico_spi_rd,
      cas_sel    => pico_cas_sel,
      cas_we     => pico_cas_we,
      cas_addr   => pico_cas_addr,
      cas_wdata  => pico_cas_wd,
      cas_rdata  => pico_cas_rd,
      cas2_sel   => pico_cas2_sel,
      cas2_we    => pico_cas2_we,
      cas2_addr  => pico_cas2_addr,
      cas2_wdata => pico_cas2_wd,
      cas2_rdata => pico_cas2_rd,
      osd_sel    => pico_osd_sel,
      osd_we     => pico_osd_we,
      osd_addr   => pico_osd_addr,
      osd_wdata  => pico_osd_wd,
      osd_wstrb  => pico_osd_wstrb,
      osd_rdata  => pico_osd_rd,
      kbd_sel    => pico_kbd_sel,
      kbd_we     => pico_kbd_we,
      kbd_addr   => pico_kbd_addr,
      kbd_wdata  => pico_kbd_wd,
      kbd_wstrb  => pico_kbd_wstrb,
      kbd_rdata  => pico_kbd_rd,
      fdc_sel    => pico_fdc_sel,
      fdc_we     => pico_fdc_we,
      fdc_addr   => pico_fdc_addr,
      fdc_wdata  => pico_fdc_wd,
      fdc_rdata  => pico_fdc_rd,
      sdram_valid => pico_sdram_valid,
      sdram_ready => pico_sdram_ready,
      sdram_addr  => pico_sdram_addr,
      sdram_wdata => pico_sdram_wdata,
      sdram_wstrb => pico_sdram_wstrb,
      sdram_rdata => pico_sdram_rdata
    );

  u_boot_rom : entity work.boot_rom
    port map (
      clk  => sdram_clk,
      en   => pico_rom_en,
      we   => pico_rom_we,
      addr => pico_rom_addr,
      din  => pico_rom_din,
      dout => pico_rom_dout
    );

  u_gpio : entity work.gpio_mmio
    port map (
      clk      => sdram_clk,
      rst_n    => sdram_rst_n,
      sel      => pico_gpio_sel,
      we       => pico_gpio_we,
      wdata    => pico_gpio_wd,
      rdata    => pico_gpio_rd,
      gpio_out => pico_gpio_out
    );

  -- Phase D SD-SPI master. Lives at CPU 0x00020000; pads on
  -- PIN81–84 via the CST. Firmware in firmware/sd.c drives the
  -- command protocol on top of byte-level shifts.
  u_sd_spi : entity work.sd_spi
    port map (
      clk     => sdram_clk,
      rst_n   => sdram_rst_n,
      sel     => pico_spi_sel,
      we      => pico_spi_we,
      addr    => pico_spi_addr,
      wdata   => pico_spi_wd,
      rdata   => pico_spi_rd,
      sd_sclk => sd_sclk,
      sd_mosi => sd_mosi,
      sd_miso => sd_miso,
      sd_cs_n => sd_cs_n
    );

  -- Cassette deck 1 (mmio 0x30000). Motor is gated by the EI
  -- deck-select latch: only deck 1's transport advances when
  -- cas_deck_sel = 0. Both decks always exist in firmware-visible
  -- mmio so firmware can mount files into either one; the latch
  -- decides which is electrically wired.
  cas_motor_deck1 <= cas_motor_z80 and not cas_deck_sel;
  cas_motor_deck2 <= cas_motor_z80 and     cas_deck_sel;

  u_cas : entity work.cas_top
    port map (
      pico_clk   => sdram_clk,
      pico_rst_n => sdram_rst_n,
      sel        => pico_cas_sel,
      we         => pico_cas_we,
      addr       => pico_cas_addr,
      wdata      => pico_cas_wd,
      rdata      => pico_cas_rd,
      sys_clk    => pix_clk,
      sys_rst_n  => rst_n,
      motor_on   => cas_motor_deck1,
      cas_in_out => cas_in_deck1
    );

  -- Cassette deck 2 (mmio 0x31000). Faithful EI second-deck model
  -- per the Radio Shack EI Service Manual: only the selected deck
  -- is connected at all (K1 4PDT relay), so the muxed cas_in below
  -- gives the Z80 exactly one byte stream at a time.
  u_cas2 : entity work.cas_top
    port map (
      pico_clk   => sdram_clk,
      pico_rst_n => sdram_rst_n,
      sel        => pico_cas2_sel,
      we         => pico_cas2_we,
      addr       => pico_cas2_addr,
      wdata      => pico_cas2_wd,
      rdata      => pico_cas2_rd,
      sys_clk    => pix_clk,
      sys_rst_n  => rst_n,
      motor_on   => cas_motor_deck2,
      cas_in_out => cas_in_deck2
    );

  cas_in_z80 <= cas_in_deck2 when cas_deck_sel = '1' else cas_in_deck1;

  -- Button synchronisers (2-flop, pix_clk domain). No debounce in
  -- v1: the 8-cycle reset stretch below absorbs S1 bounce, and the
  -- S2/OSD edge detector lives downstream in kbd_mirror.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      btn_s1_sync <= btn_s1_sync(0) & btn_s1;
      btn_s2_sync <= btn_s2_sync(0) & btn_s2;
    end if;
  end process;

  -- S1 long-press detector. Counts pix_clk cycles while S1 is held;
  -- once it reaches FULL_RST_TICKS (~3 s) full_rst_req latches high and
  -- stays high until S1 is released (counter then clears). full_rst_req
  -- pulses both reset domains for a full emulation reboot.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if btn_s1_sync(1) = '0' then
        s1_hold_cnt  <= (others => '0');
        full_rst_req <= '0';
      elsif s1_hold_cnt = FULL_RST_TICKS then
        full_rst_req <= '1';            -- saturate; hold request asserted
      else
        s1_hold_cnt <= s1_hold_cnt + 1;
      end if;
    end if;
  end process;

  -- Firmware-driven reset pulse generators. Sync each GPIO request bit
  -- into pix_clk (2-flop + prev for edge detect), and on the rising edge
  -- load a stretch counter that holds the reset asserted for FW_RST_TICKS
  -- cycles. These flops are free-running (never reset) so the full-reset
  -- pulse outlives the sdram_rst it asks for.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      fw_z80_sync  <= fw_z80_sync(1 downto 0)  & pico_gpio_out(8);
      fw_full_sync <= fw_full_sync(1 downto 0) & pico_gpio_out(9);

      if fw_z80_sync(1) = '1' and fw_z80_sync(2) = '0' then   -- rising edge
        fw_z80_cnt <= to_unsigned(FW_RST_TICKS, fw_z80_cnt'length);
        fw_z80_rst <= '1';
      elsif fw_z80_cnt /= 0 then
        fw_z80_cnt <= fw_z80_cnt - 1;
      else
        fw_z80_rst <= '0';
      end if;

      if fw_full_sync(1) = '1' and fw_full_sync(2) = '0' then -- rising edge
        fw_full_cnt <= to_unsigned(FW_RST_TICKS, fw_full_cnt'length);
        fw_full_rst <= '1';
      elsif fw_full_cnt /= 0 then
        fw_full_cnt <= fw_full_cnt - 1;
      else
        fw_full_rst <= '0';
      end if;
    end if;
  end process;

  -- Combined full-reset request (long-press S1 OR firmware), crossed to
  -- the sdram_clk domain below.
  pix_full_rst <= full_rst_req or fw_full_rst;

  -- HDMI reset synchroniser: PLL-lock only. Stays high once the PLL
  -- has been locked for 8 pix_clk cycles regardless of S1, so the
  -- TMDS stream is continuous and the display sink keeps its lock
  -- across CPU resets.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pll_lock = '0' then
        hdmi_rst_q <= (others => '0');
      else
        hdmi_rst_q <= hdmi_rst_q(hdmi_rst_q'high - 1 downto 0) & '1';
      end if;
    end if;
  end process;
  hdmi_rst_n <= hdmi_rst_q(hdmi_rst_q'high);

  -- SoC reset synchroniser: PLLs + S1. rst_q clears on either PLL
  -- not-locked or pressed S1; fills with '1's otherwise, giving an
  -- 8-pix_clk stretch on release. PLLs and clocks keep running through
  -- an S1 press — only the SoC reset chain is pulsed. The HDMI core
  -- runs off hdmi_rst_n above so the TMDS link survives the reset.
  -- Gating on both pix and USB PLL locks ensures the USB host stays
  -- in reset until its 12 MHz clock is stable.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pll_lock = '0' or usb_clk_lock = '0'
         or btn_s1_sync(1) = '1' or full_rst_req = '1'
         or fw_z80_rst = '1' or fw_full_rst = '1' then
        rst_q <= (others => '0');
      else
        rst_q <= rst_q(rst_q'high - 1 downto 0) & '1';
      end if;
    end if;
  end process;
  rst_n <= rst_q(rst_q'high);

  -- USB-host reset chain: identical to rst_n but WITHOUT the Z80-only
  -- reset sources (S1 short-press, firmware Z80 reset). A Z80 reset must
  -- not clear the USB host's pressed-key state, or a key held across the
  -- reset is lost — in particular BREAK, which the boot ROM samples at
  -- $068B (read $3840, test bit 2) microseconds after reset to drop into
  -- Level 2 BASIC. Only power-on / full reboot resets the keyboard.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pll_lock = '0' or usb_clk_lock = '0'
         or full_rst_req = '1' or fw_full_rst = '1' then
        usb_rst_q <= (others => '0');
      else
        usb_rst_q <= usb_rst_q(usb_rst_q'high - 1 downto 0) & '1';
      end if;
    end if;
  end process;
  usb_rst_n <= usb_rst_q(usb_rst_q'high);

  -- OSD trigger (active-high), edge-detected by kbd_mirror in firmware.
  osd_button <= btn_s2_sync(1);

  -- Heartbeat counter (free-running once reset is released)
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if rst_n = '0' then
        heartbeat_cnt <= (others => '0');
      else
        heartbeat_cnt <= heartbeat_cnt + 1;
      end if;
    end if;
  end process;
  -- LED0 is active-LOW on the Tang Nano 20k (3V3 → R → LED → FPGA
  -- pin). Invert so the LED is dark while held in reset (counter=0)
  -- and blinks once the system is running.
  led_heartbeat <= not heartbeat_cnt(25);

  -- CPU clock enable, motor-gated. Two modes:
  --
  --   cassette motor OFF: authentic 1.77 MHz (74.25 MHz / 42, -0.36%).
  --     cpu_ce pulses 1-of-42 pix_clk cycles.
  --
  --   cassette motor ON: turbo — Z80 at pix_clk/2 = 37.125 MHz (~21×
  --     authentic). cas_drive's bit cell + DATA_END are dimensioned
  --     for this rate, predicated on sdram_z80_ram's deterministic
  --     stall (STALL_HOLD cpu_clks per RAM access) so the bit-sample
  --     point lands in a stable ~240 ns window regardless of SDRAM
  --     refresh contention. Without that determinism, the bridge's
  --     refresh-hit variability overflows the window and the load
  --     collapses after 2 asterisks.
  --
  -- The motor signal is `cas_motor_z80`, latched by trs80_top from
  -- port $FF bit 2. Gating reverts to the slow divider on the first
  -- pix_clk after the Z80 clears the motor bit, so a load that ends
  -- with the ROM writing $00 to port $FF returns the Z80 to authentic
  -- speed immediately.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if rst_n = '0' then
        cpu_ce_cnt <= 0;
        cpu_ce     <= '0';
      elsif cas_motor_z80 = '1' then
        -- Pulse cpu_ce every other pix_clk cycle → Z80 at 37.125 MHz.
        if cpu_ce_cnt = 1 then
          cpu_ce_cnt <= 0;
          cpu_ce     <= '1';
        else
          cpu_ce_cnt <= cpu_ce_cnt + 1;
          cpu_ce     <= '0';
        end if;
      else
        if cpu_ce_cnt = 41 then
          cpu_ce_cnt <= 0;
          cpu_ce     <= '1';
        else
          cpu_ce_cnt <= cpu_ce_cnt + 1;
          cpu_ce     <= '0';
        end if;
      end if;
    end if;
  end process;

  -- 48 kHz audio strobe (74.25 MHz / 1547 = 47.998 kHz)
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if rst_n = '0' then
        aud_cnt <= 0;
        aud_clk <= '0';
      else
        if aud_cnt = 1546 then
          aud_cnt <= 0;
          aud_clk <= '1';
        else
          aud_cnt <= aud_cnt + 1;
          aud_clk <= '0';
        end if;
      end if;
    end if;
  end process;

  -- ----------------------------------------------------------------
  -- SoC core (board-agnostic)
  -- ----------------------------------------------------------------
  u_soc : entity work.trs80_top
    port map (
      sys_clk       => pix_clk,
      rst_n         => rst_n,
      cpu_clk_en    => cpu_ce,
      kbd_matrix_in => kbd_matrix,
      kbd_freeze    => kbd_freeze,
      audio_sample  => audio_sample,
      cas_in        => cas_in_z80,
      cas_motor     => cas_motor_z80,
      cas_deck_sel  => cas_deck_sel,
      wide_mode     => wide_mode,
      pix_clk       => pix_clk,
      vram_b_addr   => vram_b_addr,
      vram_b_dout   => vram_b_dout,
      ram_req       => z80_ram_req,
      ram_we        => z80_ram_we,
      ram_addr      => z80_ram_addr,
      ram_din       => z80_ram_din,
      ram_dout      => z80_ram_dout,
      ram_wait_n    => z80_ram_wait_n,
      fdc_z_sel     => fdc_z_sel,
      fdc_z_addr    => fdc_z_addr,
      fdc_z_wr      => fdc_z_wr,
      fdc_z_rd      => fdc_z_rd,
      fdc_z_wdata   => fdc_z_wdata,
      fdc_z_rdata   => fdc_z_rdata,
      cpu_halt      => open
    );

  -- Floppy (WD1791) controller. One façade for all 4 drives: the Z80
  -- side (pix_clk) presents the WD179x registers at $37E0-3/$37EC-F;
  -- the PicoRV32 side (sdram_clk) is the firmware mailbox at 0x60000.
  u_fdc : entity work.fdc_wd1791
    port map (
      sys_clk    => pix_clk,
      sys_rst_n  => rst_n,
      z_sel      => fdc_z_sel,
      z_addr     => fdc_z_addr,
      z_wr       => fdc_z_wr,
      z_rd       => fdc_z_rd,
      z_wdata    => fdc_z_wdata,
      z_rdata    => fdc_z_rdata,
      z_intrq    => open,
      pico_clk   => sdram_clk,
      pico_rst_n => sdram_rst_n,
      p_sel      => pico_fdc_sel,
      p_we       => pico_fdc_we,
      p_addr     => pico_fdc_addr,
      p_wdata    => pico_fdc_wd,
      p_rdata    => pico_fdc_rd
    );

  -- ----------------------------------------------------------------
  -- Audio resampler & PCM-out
  -- ----------------------------------------------------------------
  u_resamp : entity work.pcm_resampler
    port map (
      cpu_clk    => pix_clk,
      rst_n      => rst_n,
      sample_in  => audio_sample,
      pcm_valid  => pcm_valid,
      pcm_left   => pcm_left,
      pcm_right  => pcm_right
    );

  -- ----------------------------------------------------------------
  -- Video: timing + scanout + char ROM
  -- ----------------------------------------------------------------
  u_timing : entity work.timing_gen
    port map (
      pix_clk => pix_clk,
      rst_n   => hdmi_rst_n,  -- in lock-step with HDMI core
      hsync   => hs_in,
      vsync   => vs_in,
      de      => de_in,
      x       => x_in,
      y       => y_in,
      frame   => frame_pulse
    );

  u_charrom : entity work.rom_charset
    port map (
      clk    => pix_clk,
      en     => '1',
      addr   => char_addr,
      dout   => char_data,
      clk_b  => pix_clk,
      en_b   => '1',
      addr_b => osd_char_addr,
      dout_b => osd_char_data
    );

  u_video : entity work.video_controller
    port map (
      pix_clk      => pix_clk,
      rst_n        => hdmi_rst_n,  -- in lock-step with timing_gen + HDMI core
      de_in        => de_in,
      hsync_in     => hs_in,
      vsync_in     => vs_in,
      x_in         => x_in,
      y_in         => y_in,
      wide_mode_in => wide_mode,
      vram_addr    => vram_b_addr,
      vram_data    => vram_b_dout,
      char_addr    => char_addr,
      char_data    => char_data,
      r_out        => vc_r,
      g_out        => vc_g,
      b_out        => vc_b,
      hsync_out    => vc_hs,
      vsync_out    => vc_vs,
      de_out       => vc_de
    );

  -- OSD pixels (raw white) replace the main video before crt_effect
  -- when the overlay is on, so look_mode recolours the OSD text too.
  pre_r <= osd_rgb(23 downto 16) when osd_enable = '1' else vc_r;
  pre_g <= osd_rgb(15 downto  8) when osd_enable = '1' else vc_g;
  pre_b <= osd_rgb( 7 downto  0) when osd_enable = '1' else vc_b;

  u_crt : entity work.crt_effect
    port map (
      pix_clk   => pix_clk,
      look_mode => look_mode,
      y_in      => y_in,
      r_in      => pre_r,
      g_in      => pre_g,
      b_in      => pre_b,
      r_out     => crt_r,
      g_out     => crt_g,
      b_out     => crt_b
    );

  -- OSD overlay. Lives at PicoRV32 0x40000–0x41FFF. Composited on top
  -- of the TRS-80 video when firmware raises osd_enable. Drives the
  -- look_mode bits the crt_effect post-processor consumes — power-on
  -- default is GREEN (firmware writes 01 to bits 5..4 of the control
  -- register at the smoke-test step).
  u_osd : entity work.osd_overlay
    port map (
      pico_clk      => sdram_clk,
      pico_rst_n    => sdram_rst_n,
      sel           => pico_osd_sel,
      we            => pico_osd_we,
      addr          => pico_osd_addr,
      wdata         => pico_osd_wd,
      wstrb         => pico_osd_wstrb,
      rdata         => pico_osd_rd,
      pix_clk       => pix_clk,
      pix_rst_n     => hdmi_rst_n,
      x_in          => x_in,
      y_in          => y_in,
      char_rom_addr => osd_char_addr,
      char_rom_data => osd_char_data,
      osd_rgb_o     => osd_rgb,
      osd_enable_o  => osd_enable,
      look_mode_o   => osd_look_mode
    );

  look_mode <= osd_look_mode;

  -- HDMI source: crt_effect output, which is either the OSD or the
  -- TRS-80 video depending on osd_enable (see pre_r/g/b mux above).
  rgb24 <= crt_r & crt_g & crt_b;

  -- ----------------------------------------------------------------
  -- HDMI core (video + audio)
  -- ----------------------------------------------------------------
  u_hdmi : entity work.hdmi_top
    generic map (
      VIDEO_ID_CODE => 4    -- 1280x720p60
    )
    port map (
      pix_clk    => pix_clk,
      pix_clk_5x => pix_clk_5x,
      audio_clk  => aud_clk,
      rst        => not hdmi_rst_n,
      rgb_in     => rgb24,
      audio_l    => pcm_left,
      audio_r    => pcm_right,
      tmds_data  => tmds_data_se,
      tmds_clk   => tmds_clk_se
    );

  -- ----------------------------------------------------------------
  -- HDMI differential output pads (Gowin TLVDS_OBUF, IO_TYPE=LVDS25
  -- in the CST). One per TMDS lane plus the TMDS clock.
  -- ----------------------------------------------------------------
  u_obuf_clk : TLVDS_OBUF
    port map (I => tmds_clk_se,      O => hdmi_clk_p, OB => hdmi_clk_n);
  u_obuf_d0  : TLVDS_OBUF
    port map (I => tmds_data_se(0),  O => hdmi_d0_p,  OB => hdmi_d0_n);
  u_obuf_d1  : TLVDS_OBUF
    port map (I => tmds_data_se(1),  O => hdmi_d1_p,  OB => hdmi_d1_n);
  u_obuf_d2  : TLVDS_OBUF
    port map (I => tmds_data_se(2),  O => hdmi_d2_p,  OB => hdmi_d2_n);

  -- ----------------------------------------------------------------
  -- USB host
  -- ----------------------------------------------------------------
  u_usb : entity work.usb_hid_host_wrap
    port map (
      usb_clk         => usb_clk,
      usb_rst_n       => usb_rst_n,
      usb_dm_i        => usb_dm_i,
      usb_dp_i        => usb_dp_i,
      usb_dm_o        => usb_dm_o,
      usb_dp_o        => usb_dp_o,
      usb_oe          => usb_oe,
      cpu_clk         => pix_clk,
      matrix_out      => kbd_matrix_usb,
      enum_ok         => usb_enum_ok
    );

  -- USB tristate IO. The conditional-assign sits on the same module
  -- that owns the .cst pin constraint (this top), which yosys-
  -- himbaechel reliably infers as a Gowin IOBUF. Wrapping the assign
  -- inside the shim caused nextpnr to flag the cell as a generic
  -- $_TBUF_ that no Gowin BEL can implement.
  usb_dn   <= usb_dm_o when usb_oe = '1' else 'Z';
  usb_dp   <= usb_dp_o when usb_oe = '1' else 'Z';
  usb_dm_i <= usb_dn;
  usb_dp_i <= usb_dp;

  -- SDRAM DQ tristate: same pattern. Controller's `sdram_dq_oen='1'`
  -- means "release the bus" (input mode).
  IO_sdram_dq <= sd_dq_o when sd_dq_oen = '0' else (others => 'Z');
  sd_dq_i     <= IO_sdram_dq;

  -- LED1 active-LOW: solid on after first USB keyboard report received.
  led_usb_ok <= not usb_enum_ok;

  -- LED2..5 active-LOW. Phase F-1 diagnostic split:
  --   LED2 = gpio_out(2) — boot stub sticky.
  --   LED3 = gpio_out(3) — main() reached sticky.
  --   LED4 = cas_in_z80  — LIVE cassette signal. When the drive is
  --                        emitting, this glows dim (12% duty cycle
  --                        per bit, ~750 Hz pulse rate). Off means
  --                        drive is silent.
  --   LED5 = cas_motor_z80 — LIVE motor sense from port $FF bit 2.
  led_gpio_2 <= not pico_gpio_out(2);
  led_gpio_3 <= not pico_gpio_out(3);
  led_gpio_0 <= not cas_in_z80;
  led_gpio_1 <= not cas_motor_z80;

  -- Keyboard mirror. Inserts between the USB-decoded matrix and the
  -- Z80 path so PicoRV32 can (a) read the live matrix for OSD nav,
  -- (b) see one-shot edge events for S2 and Shift+0 (the two OSD
  -- toggles), and (c) freeze the matrix to all-released while the
  -- OSD is open so navigation keys don't leak to BASIC.
  u_kbd_mirror : entity work.kbd_mirror
    port map (
      pico_clk    => sdram_clk,
      pico_rst_n  => sdram_rst_n,
      sel         => pico_kbd_sel,
      we          => pico_kbd_we,
      addr        => pico_kbd_addr,
      wdata       => pico_kbd_wd,
      wstrb       => pico_kbd_wstrb,
      rdata       => pico_kbd_rd,
      pix_clk     => pix_clk,
      pix_rst_n   => rst_n,
      matrix_in   => kbd_matrix_usb,
      osd_button  => osd_button,
      matrix_out  => kbd_matrix,
      kbd_freeze  => kbd_freeze
    );

  -- ----------------------------------------------------------------
  -- Keep on-board MAX98357A audio amp in shutdown so its I2S pins
  -- remain available for future M1 keyboard rows.
  -- ----------------------------------------------------------------
  amp_sd_n <= '0';

  -- ----------------------------------------------------------------
  -- Motherboard tie-offs (v0). The pins are exposed at the Tang J5/J6
  -- headers so the motherboard PCB can be brought up and verified
  -- before the real M1-keyboard scanner and cassette I/O logic land.
  -- Concurrent assignments (no process) per
  -- [[feedback_vhdl_partial_signal_override]].
  -- ----------------------------------------------------------------
  m1kbd_row    <= (others => '0');  -- no scan output; keyboard idle
  m1kbd_kybd_n <= '1';              -- deasserted (active-LOW); keyboard idle
  cas_pwm_out  <= '0';              -- line-out silent
  cas_motor_en <= '0';              -- SSR off (motor jack open-circuit)
  -- m1kbd_col, cas_in_n: read but unused at v0 — left unassigned.

end architecture;

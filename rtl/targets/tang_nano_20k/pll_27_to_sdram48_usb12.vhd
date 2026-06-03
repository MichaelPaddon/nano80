library ieee;
use ieee.std_logic_1164.all;

-- Gowin GW2A rPLL: 27 MHz → 48 MHz (SDRAM) + 12 MHz (USB) from one
-- PLL macro.
--
-- The GW2A-18C carries only two rPLLs. One is consumed by the
-- pixel-clock generator (74.25 MHz + 371.25 MHz); this module
-- produces the rest of the system clocks off the second.
--
-- Frequency derivation:
--   IDIV  = IDIV_SEL  + 1 = 9    →  pfd     = 27 / 9         =  3.0 MHz
--   FBDIV = FBDIV_SEL + 1 = 16   →  CLKOUT  = 27 × 16 / 9    = 48.0 MHz
--   ODIV  = ODIV_SEL      = 16   →  VCO     = CLKOUT × ODIV  = 768 MHz
--   SDIV  = DYN_SDIV_SEL  = 4    →  CLKOUTD = CLKOUT / 4     = 12.0 MHz
--
-- All four frequencies satisfy the GW2A-18C rPLL limits:
--   pfd     in [3.0,   400]  MHz   (3.0 ok — lower edge)
--   CLKOUT  in [3.91,  625]  MHz   (48 ok)
--   VCO     in [500,  1250]  MHz   (768 ok)
--   SDIV is restricted to even values 2..128 — 4 ok.
--
-- CLKOUTP is a 180°-phase-shifted copy of CLKOUT (PSDA_SEL="1000"),
-- routed to the SDRAM_CLK pin so the controller-issued setup edge
-- lands at the SDRAM die mid-cycle relative to the logic-side
-- launch edge (per the upstream sdram-tang-nano-20k example).
--
-- SDRAM controller fitness:
--   The upstream `sdram.v` is parameterised for ≤66.7 MHz with its
--   default T_RP/T_RCD/T_RC/T_WR values; 48 MHz sits comfortably
--   below that and the cycle-count delays still respect the SDRAM
--   die's nanosecond minimums.
--
-- USB LS path fitness:
--   The LS host core (`third_party/usb_hid_host_ls`) wants 12 MHz
--   exact (it does its own /8 prescale internally to reach 1.5 Mbps
--   LS bit rate). 12.0 MHz from CLKOUTD/4 is integer and drift-free.

entity pll_27_to_sdram48_usb12 is
  port (
    clk_in       : in  std_logic;        -- 27 MHz on-board oscillator
    rst_n        : in  std_logic;
    sdram_clk    : out std_logic;        -- 48 MHz, FPGA logic side
    sdram_clk_p  : out std_logic;        -- 48 MHz, 180°-shifted → SDRAM_CLK
    usb_clk_12   : out std_logic;        -- 12 MHz exact (CLKOUTD)
    locked       : out std_logic
  );
end entity;

architecture rtl of pll_27_to_sdram48_usb12 is

  component rPLL is
    generic (
      FCLKIN         : string := "27";
      DEVICE         : string := "GW2A-18C";
      DYN_IDIV_SEL   : string := "false";
      IDIV_SEL       : integer := 8;        -- IDIV = 9
      DYN_FBDIV_SEL  : string := "false";
      FBDIV_SEL      : integer := 15;       -- FBDIV = 16
      DYN_ODIV_SEL   : string := "false";
      ODIV_SEL       : integer := 16;       -- VCO = 48 × 16 = 768 MHz
      PSDA_SEL       : string := "1000";    -- CLKOUTP phase shift = 180°
      DYN_DA_EN      : string := "false";
      DUTYDA_SEL     : string := "1000";
      CLKOUT_FT_DIR  : bit := '1';
      CLKOUTP_FT_DIR : bit := '1';
      CLKOUT_DLY_STEP   : integer := 0;
      CLKOUTP_DLY_STEP  : integer := 0;
      CLKFB_SEL      : string := "internal";
      CLKOUT_BYPASS  : string := "false";
      CLKOUTP_BYPASS : string := "false";
      CLKOUTD_BYPASS : string := "false";
      DYN_SDIV_SEL   : integer := 4;        -- CLKOUTD = CLKOUT / 4 = 12 MHz
      CLKOUTD_SRC    : string := "CLKOUT";
      CLKOUTD3_SRC   : string := "CLKOUT"
    );
    port (
      CLKOUT  : out std_logic;
      LOCK    : out std_logic;
      CLKOUTP : out std_logic;
      CLKOUTD : out std_logic;
      CLKOUTD3: out std_logic;
      RESET   : in  std_logic;
      RESET_P : in  std_logic;
      CLKIN   : in  std_logic;
      CLKFB   : in  std_logic;
      FBDSEL  : in  std_logic_vector(5 downto 0);
      IDSEL   : in  std_logic_vector(5 downto 0);
      ODSEL   : in  std_logic_vector(5 downto 0);
      PSDA    : in  std_logic_vector(3 downto 0);
      DUTYDA  : in  std_logic_vector(3 downto 0);
      FDLY    : in  std_logic_vector(3 downto 0)
    );
  end component;

  signal reset_p : std_logic;

begin

  reset_p <= not rst_n;

  u_pll : rPLL
    port map (
      CLKOUT   => sdram_clk,
      LOCK     => locked,
      CLKOUTP  => sdram_clk_p,
      CLKOUTD  => usb_clk_12,
      CLKOUTD3 => open,
      RESET    => '0',
      RESET_P  => reset_p,
      CLKIN    => clk_in,
      CLKFB    => '0',
      FBDSEL   => (others => '0'),
      IDSEL    => (others => '0'),
      ODSEL    => (others => '0'),
      PSDA     => (others => '0'),
      DUTYDA   => (others => '0'),
      FDLY     => (others => '0')
    );

end architecture;

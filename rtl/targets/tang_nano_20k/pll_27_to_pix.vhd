library ieee;
use ieee.std_logic_1164.all;

-- Gowin GW2A rPLL wrapper: 27 MHz -> pix_clk_5x (371.25 MHz) ->
-- CLKDIV/5 -> pix_clk (74.25 MHz) for 720p60 HDMI.
--
-- Frequency derivation (apicula / Gowin rPLL convention):
--   IDIV   = IDIV_SEL  + 1 = 4   -> pfd     = 27 / 4         = 6.75 MHz
--   FBDIV  = FBDIV_SEL + 1 = 55  -> CLKOUT  = 27 * 55 / 4    = 371.25 MHz
--   ODIV   = ODIV_SEL      = 2   -> VCO     = CLKOUT * ODIV  = 742.5 MHz
--   CLKDIV by 5                  -> pix_clk = CLKOUT / 5     = 74.25 MHz
--
-- All three frequencies satisfy the GW2A-18C limits enforced by
-- apicula's gowin_pack:
--   pfd    in [3.0,   400]   MHz   (6.75 ok)
--   CLKOUT in [3.91,  625]   MHz   (371.25 ok)
--   VCO    in [320,   1280]  MHz   (742.5 ok)
--
-- For 480p (640x480@60) fallback: target CLKOUT = 125.875 MHz
-- (TMDS) and 25.175 MHz (pixel) -- adjust generics accordingly.

entity pll_27_to_pix is
  port (
    clk_in     : in  std_logic;        -- 27 MHz on-board oscillator
    rst_n      : in  std_logic;
    pix_clk    : out std_logic;        -- pixel clock (e.g. 74.25 MHz)
    pix_clk_5x : out std_logic;        -- TMDS serial clock (5× pix_clk)
    locked     : out std_logic
  );
end entity;

architecture rtl of pll_27_to_pix is

  -- Gowin rPLL primitive (declared in prim_syn.vhd of the toolchain or
  -- inferred by yosys-himbaechel). Generics shown are typical for the
  -- GW2A family.
  component rPLL is
    generic (
      FCLKIN         : string := "27";
      DEVICE         : string := "GW2A-18C";
      DYN_IDIV_SEL   : string := "false";
      IDIV_SEL       : integer := 3;        -- IDIV = 4 -> pfd = 27 / 4 = 6.75 MHz
      DYN_FBDIV_SEL  : string := "false";
      FBDIV_SEL      : integer := 54;       -- FBDIV = 55 -> CLKOUT = 6.75 * 55 = 371.25 MHz
      DYN_ODIV_SEL   : string := "false";
      ODIV_SEL       : integer := 2;        -- VCO = CLKOUT * 2 = 742.5 MHz
      PSDA_SEL       : string := "0000";
      DYN_DA_EN      : string := "false";
      DUTYDA_SEL     : string := "1000";
      CLKOUT_FT_DIR  : bit := '1';
      CLKOUTP_FT_DIR : bit := '1';
      CLKOUT_DLY_STEP: integer := 0;
      CLKOUTP_DLY_STEP : integer := 0;
      CLKFB_SEL      : string := "internal";
      CLKOUT_BYPASS  : string := "false";
      CLKOUTP_BYPASS : string := "false";
      CLKOUTD_BYPASS : string := "false";
      DYN_SDIV_SEL   : integer := 2;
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

  -- Gowin CLKDIV primitive — divide pll output to get pixel clock
  component CLKDIV is
    generic (
      DIV_MODE : string := "5";   -- divide pix_5x by 5 → pix
      GSREN    : string := "false"
    );
    port (
      CLKOUT : out std_logic;
      HCLKIN : in  std_logic;
      RESETN : in  std_logic;
      CALIB  : in  std_logic
    );
  end component;

  signal pll_out : std_logic;
  signal lock_i  : std_logic;
begin

  u_pll : rPLL
    port map (
      CLKOUT   => pll_out,
      LOCK     => lock_i,
      CLKOUTP  => open,
      CLKOUTD  => open,
      CLKOUTD3 => open,
      RESET    => '0',
      RESET_P  => '0',
      CLKIN    => clk_in,
      CLKFB    => '0',
      FBDSEL   => (others => '0'),
      IDSEL    => (others => '0'),
      ODSEL    => (others => '0'),
      PSDA     => (others => '0'),
      DUTYDA   => (others => '0'),
      FDLY     => (others => '0')
    );

  pix_clk_5x <= pll_out;
  locked     <= lock_i;

  u_div : CLKDIV
    port map (
      CLKOUT => pix_clk,
      HCLKIN => pll_out,
      RESETN => rst_n,
      CALIB  => '0'
    );

end architecture;

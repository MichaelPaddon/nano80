library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Generic CEA video timing generator.
-- Default generics target 1280x720@60Hz (CEA-861 mode 4):
--   pixel clock 74.25 MHz, line 1650, frame 750
--   H sync polarity: positive, V sync polarity: positive
--
-- Outputs are registered. (x, y) advance under hcnt < H_TOTAL etc.
-- HSYNC/VSYNC have the polarity set by HS_POL/VS_POL generics.

entity timing_gen is
  generic (
    H_ACTIVE  : integer := 1280;
    H_FP      : integer := 110;   -- front porch
    H_SYNC    : integer := 40;
    H_BP      : integer := 220;
    HS_POL    : std_logic := '1';

    V_ACTIVE  : integer := 720;
    V_FP      : integer := 5;
    V_SYNC    : integer := 5;
    V_BP      : integer := 20;
    VS_POL    : std_logic := '1'
  );
  port (
    pix_clk : in  std_logic;
    rst_n   : in  std_logic;
    hsync   : out std_logic;
    vsync   : out std_logic;
    de      : out std_logic;                       -- data enable
    x       : out unsigned(11 downto 0);           -- 0 .. H_ACTIVE-1 inside DE
    y       : out unsigned(11 downto 0);           -- 0 .. V_ACTIVE-1 inside DE
    frame   : out std_logic                        -- 1-cycle pulse at frame start
  );
end entity;

architecture rtl of timing_gen is
  constant H_TOTAL : integer := H_ACTIVE + H_FP + H_SYNC + H_BP;
  constant V_TOTAL : integer := V_ACTIVE + V_FP + V_SYNC + V_BP;

  signal hcnt : unsigned(11 downto 0) := (others => '0');
  signal vcnt : unsigned(11 downto 0) := (others => '0');
begin
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if rst_n = '0' then
        hcnt <= (others => '0');
        vcnt <= (others => '0');
      else
        if hcnt = to_unsigned(H_TOTAL - 1, hcnt'length) then
          hcnt <= (others => '0');
          if vcnt = to_unsigned(V_TOTAL - 1, vcnt'length) then
            vcnt <= (others => '0');
          else
            vcnt <= vcnt + 1;
          end if;
        else
          hcnt <= hcnt + 1;
        end if;
      end if;
    end if;
  end process;

  -- Horizontal sync window: [H_ACTIVE + H_FP, H_ACTIVE + H_FP + H_SYNC)
  hsync <= HS_POL when (hcnt >= to_unsigned(H_ACTIVE + H_FP, hcnt'length)) and
                       (hcnt <  to_unsigned(H_ACTIVE + H_FP + H_SYNC, hcnt'length))
                 else not HS_POL;
  vsync <= VS_POL when (vcnt >= to_unsigned(V_ACTIVE + V_FP, vcnt'length)) and
                       (vcnt <  to_unsigned(V_ACTIVE + V_FP + V_SYNC, vcnt'length))
                 else not VS_POL;

  de <= '1' when (hcnt < to_unsigned(H_ACTIVE, hcnt'length)) and
                 (vcnt < to_unsigned(V_ACTIVE, vcnt'length)) else '0';

  x <= hcnt;
  y <= vcnt;

  frame <= '1' when (hcnt = to_unsigned(0, hcnt'length)) and
                    (vcnt = to_unsigned(0, vcnt'length)) else '0';
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- True dual-port synchronous RAM.
-- Port A: CPU side, read/write, in cpu_clk domain.
-- Port B: video side, read-only, in pix_clk domain.
-- Used for the 1 KB video RAM at 0x3C00-0x3FFF.
--
-- Inferred as dual-port BRAM by yosys synth_gowin. Uses a regular
-- signal (not shared variable) so it's VHDL-2008-clean. Same-address
-- write/read race resolves to "old data" on the read port, which is
-- acceptable for video — worst case is a single-pixel transient that
-- the CRT-style scanout would never have caught either.

entity dp_ram is
  generic (
    ADDR_W : integer := 10;  -- 1 KB by default
    DATA_W : integer := 8
  );
  port (
    -- Port A (CPU)
    a_clk  : in  std_logic;
    a_we   : in  std_logic;
    a_addr : in  unsigned(ADDR_W - 1 downto 0);
    a_din  : in  std_logic_vector(DATA_W - 1 downto 0);
    a_dout : out std_logic_vector(DATA_W - 1 downto 0);
    -- Port B (video read-only)
    b_clk  : in  std_logic;
    b_addr : in  unsigned(ADDR_W - 1 downto 0);
    b_dout : out std_logic_vector(DATA_W - 1 downto 0)
  );
end entity;

architecture rtl of dp_ram is
  type ram_t is array (0 to 2**ADDR_W - 1) of std_logic_vector(DATA_W - 1 downto 0);
  signal mem : ram_t := (others => (others => '0'));
begin
  process(a_clk)
  begin
    if rising_edge(a_clk) then
      if a_we = '1' then
        mem(to_integer(a_addr)) <= a_din;
      end if;
      a_dout <= mem(to_integer(a_addr));
    end if;
  end process;

  process(b_clk)
  begin
    if rising_edge(b_clk) then
      b_dout <= mem(to_integer(b_addr));
    end if;
  end process;
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Generic single-port synchronous RAM. Read-then-write style.
-- Inferred as BRAM by yosys synth_gowin.
--
-- DEPTH is the number of words; needn't be a power of two. The address
-- port carries enough bits to index DEPTH-1.

entity sync_ram is
  generic (
    DEPTH  : integer := 49152;  -- 48 KB user RAM by default
    DATA_W : integer := 8
  );
  port (
    clk  : in  std_logic;
    we   : in  std_logic;
    addr : in  unsigned(15 downto 0);  -- sized for full 16-bit Z80 address
    din  : in  std_logic_vector(DATA_W - 1 downto 0);
    dout : out std_logic_vector(DATA_W - 1 downto 0)
  );
end entity;

architecture rtl of sync_ram is
  type ram_t is array (0 to DEPTH - 1) of std_logic_vector(DATA_W - 1 downto 0);
  signal mem : ram_t := (others => (others => '0'));
  signal idx : integer range 0 to DEPTH - 1;
begin
  idx <= to_integer(addr) when to_integer(addr) < DEPTH else 0;

  process(clk)
  begin
    if rising_edge(clk) then
      if we = '1' then
        mem(idx) <= din;
      end if;
      dout <= mem(idx);
    end if;
  end process;
end architecture;

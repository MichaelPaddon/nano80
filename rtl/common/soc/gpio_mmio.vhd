library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Single 32-bit GPIO register, memory-mapped. Phase B uses the low
-- two bits to drive LED4 / LED5 (active-LOW LEDs at the top), so
-- firmware can write 0/1/2/3 and see them blink.
--
-- Reads return the last value written (so firmware can use this
-- register for boolean state if it wants).

entity gpio_mmio is
  port (
    clk        : in  std_logic;
    rst_n      : in  std_logic;

    -- Bus interface (see picorv_bus.vhd)
    sel        : in  std_logic;
    we         : in  std_logic;
    wdata      : in  std_logic_vector(31 downto 0);
    rdata      : out std_logic_vector(31 downto 0);

    -- Outbound bits (active-HIGH; the top inverts for active-LOW LEDs)
    gpio_out   : out std_logic_vector(31 downto 0)
  );
end entity;

architecture rtl of gpio_mmio is
  signal reg : std_logic_vector(31 downto 0) := (others => '0');
begin

  process(clk)
  begin
    if rising_edge(clk) then
      if rst_n = '0' then
        reg <= (others => '0');
      elsif sel = '1' and we = '1' then
        reg <= wdata;
      end if;
    end if;
  end process;

  rdata    <= reg;
  gpio_out <= reg;

end architecture;

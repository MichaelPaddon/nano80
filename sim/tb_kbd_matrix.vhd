library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

use work.trs80_pkg.all;

-- Unit test for kbd_matrix: drive matrix_in with a known 8x8 pattern,
-- step rd_addr through every row-select combination, verify the
-- bus-OR-of-selected-rows behavior is correct.

entity tb_kbd_matrix is
end entity;

architecture sim of tb_kbd_matrix is
  signal clk    : std_logic := '0';
  signal addr   : unsigned(7 downto 0) := (others => '0');
  signal data   : std_logic_vector(7 downto 0);
  signal mtx    : kbd_matrix_t :=
    (0 => x"01", 1 => x"02", 2 => x"04", 3 => x"08",
     4 => x"10", 5 => x"20", 6 => x"40", 7 => x"80");
begin
  process
  begin
    clk <= '0'; wait for 5 ns;
    clk <= '1'; wait for 5 ns;
  end process;

  u : entity work.kbd_matrix
    port map (cpu_clk => clk, rd_addr => addr, rd_data => data, matrix_in => mtx);

  stim : process
    variable l        : line;
    variable expected : std_logic_vector(7 downto 0);
    variable pass     : boolean := true;
  begin
    -- Give the input one clock to register
    wait for 20 ns;

    for sel in 0 to 255 loop
      addr <= to_unsigned(sel, 8);
      wait for 20 ns;

      expected := (others => '0');
      for r in 0 to 7 loop
        if ((sel / 2**r) mod 2) = 1 then
          expected := expected or mtx(r);
        end if;
      end loop;

      if data /= expected then
        write(l, string'("sel=0x")); hwrite(l, std_logic_vector(to_unsigned(sel, 8)));
        write(l, string'("  got=0x")); hwrite(l, data);
        write(l, string'("  want=0x")); hwrite(l, expected);
        writeline(output, l);
        pass := false;
      end if;
    end loop;

    if pass then
      report "KBD_MATRIX TEST PASSED (256 row-select combos)" severity note;
    else
      report "KBD_MATRIX TEST FAILED" severity error;
    end if;
    wait;
  end process;
end architecture;

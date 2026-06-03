library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- 8x8 keyboard matrix register and read-port glue.
--
-- TRS-80 Model 1 maps the keyboard at 0x3800-0x3BFF. The address
-- bits A0..A7 select which rows are sensed; the data returned is the
-- bitwise OR of the selected rows. Multiple address bits may be set
-- simultaneously (the CPU may read 0x3801 = row 0 only, 0x3803 =
-- rows 0+1, ..., 0x38FF = all rows OR'd).
--
-- This module owns the live 8x8 matrix state in the CPU clock domain.
-- It is fed from `matrix_in` which is sourced upstream by hid_to_matrix
-- (USB) or, in the future, the real M1 keyboard GPIO interface. The
-- input is treated as already-synchronised: callers must hand off
-- through a register in the cpu_clk domain.

entity kbd_matrix is
  port (
    cpu_clk   : in  std_logic;
    -- Bus read: addr is the low 8 bits of the keyboard window
    rd_addr   : in  unsigned(7 downto 0);
    rd_data   : out std_logic_vector(7 downto 0);
    -- Live matrix in (cpu_clk domain)
    matrix_in : in  kbd_matrix_t
  );
end entity;

architecture rtl of kbd_matrix is
  signal matrix_r : kbd_matrix_t := (others => (others => '0'));
begin
  process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      matrix_r <= matrix_in;
    end if;
  end process;

  -- Combinational OR across rows selected by rd_addr
  process(rd_addr, matrix_r)
    variable acc : std_logic_vector(7 downto 0);
  begin
    acc := (others => '0');
    for r in 0 to 7 loop
      if rd_addr(r) = '1' then
        acc := acc or matrix_r(r);
      end if;
    end loop;
    rd_data <= acc;
  end process;
end architecture;

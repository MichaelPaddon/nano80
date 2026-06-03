library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- TRS-80 Model 1 cassette-port output DAC.
--
-- The Model 1 had no dedicated sound chip. Sound came from the
-- cassette write port at I/O address 0xFF. Bits 0..1 of D drove a
-- two-resistor ladder into the cassette out line, producing four
-- distinct output levels — programs that wanted audio bit-banged this
-- port.
--
-- Reported (programmer's reference) DAC levels for D1..D0:
--   00 = 0.46 V (idle)
--   01 = 0.85 V (positive)
--   10 = 0.00 V (negative)
--   11 = (not used by ROM, but software can produce it; intermediate)
--
-- We map to a signed 16-bit sample centered around 0. The mapping
-- below is a reasonable approximation; tune if real-program waveforms
-- look off.

entity cassette_dac is
  port (
    cpu_clk    : in  std_logic;
    rst_n      : in  std_logic;

    -- Z80 I/O write strobe at port 0xFF
    io_wr      : in  std_logic;        -- 1 cycle pulse on T-state
    io_addr    : in  std_logic_vector(7 downto 0);
    io_data    : in  std_logic_vector(7 downto 0);

    -- Sample output (cpu_clk-domain rate). The resampler upstreams
    -- this to 48 kHz.
    sample_out : out signed(15 downto 0)
  );
end entity;

architecture rtl of cassette_dac is
  signal bits_r : std_logic_vector(1 downto 0) := "00";
begin
  process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      if rst_n = '0' then
        bits_r <= "00";
      elsif io_wr = '1' and io_addr = x"FF" then
        bits_r <= io_data(1 downto 0);
      end if;
    end if;
  end process;

  -- Decode to a signed sample. Magnitudes chosen to be audible without
  -- clipping when mixed at unity gain.
  with bits_r select
    sample_out <=
      to_signed(     0, 16) when "00",    -- idle
      to_signed( 12000, 16) when "01",    -- positive
      to_signed(-12000, 16) when "10",    -- negative
      to_signed(  6000, 16) when others;  -- "11" mid-positive
end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- Resample the CPU-domain cassette DAC sample to a 48 kHz LPCM stream
-- suitable for the HDMI audio path.
--
-- Strategy:
--   1. The CPU clock (1.77408 MHz) and the audio sample rate (48 kHz)
--      are unrelated. We use a clock-enable counter to generate a
--      ~48 kHz strobe in the CPU domain:
--         1_774_080 / 48_000 ≈ 36.96
--   2. At each strobe, we sample the current DAC output. The cassette
--      DAC's update granularity is "whenever the CPU writes port FFh",
--      which is whatever the program wants — typically a few microseconds
--      between transitions, so audible content is well below 24 kHz.
--   3. A simple 2-tap moving average smooths step transitions. Real-
--      world high-frequency aliasing isn't a concern at typical M1
--      sound program rates (sub-10 kHz fundamentals).
--   4. The output is then handed off to the pix_clk-domain HDMI core
--      via a small async FIFO (instantiated in trs80_top).
--
-- A future revision can replace the 2-tap average with a proper FIR
-- low-pass and run at 96 kHz internally; not needed for v1.

entity pcm_resampler is
  generic (
    CPU_CLK_HZ_G  : integer := CPU_CLK_HZ;
    AUDIO_RATE_G  : integer := AUDIO_SR_HZ
  );
  port (
    cpu_clk     : in  std_logic;
    rst_n       : in  std_logic;
    sample_in   : in  signed(15 downto 0);

    pcm_valid   : out std_logic;    -- 1 cycle pulse at ~48 kHz
    pcm_left    : out signed(15 downto 0);
    pcm_right   : out signed(15 downto 0)
  );
end entity;

architecture rtl of pcm_resampler is
  constant TICK_N    : integer := CPU_CLK_HZ_G / AUDIO_RATE_G;  -- 36
  signal   tick_cnt  : integer range 0 to TICK_N - 1 := 0;
  signal   tick      : std_logic := '0';

  signal   prev      : signed(15 downto 0) := (others => '0');
  signal   avg       : signed(16 downto 0);
begin
  process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      if rst_n = '0' then
        tick_cnt <= 0;
        tick     <= '0';
        prev     <= (others => '0');
      else
        if tick_cnt = TICK_N - 1 then
          tick_cnt <= 0;
          tick     <= '1';
          prev     <= sample_in;
        else
          tick_cnt <= tick_cnt + 1;
          tick     <= '0';
        end if;
      end if;
    end if;
  end process;

  -- 2-tap moving average: (sample_in + prev) / 2
  avg <= resize(sample_in, 17) + resize(prev, 17);

  pcm_valid <= tick;
  pcm_left  <= resize(avg / 2, 16);
  pcm_right <= resize(avg / 2, 16);    -- mono → both channels
end architecture;

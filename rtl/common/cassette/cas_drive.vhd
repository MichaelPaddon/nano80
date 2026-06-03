library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- TRS-80 Model 1 cassette playback emulator (CLOAD / SYSTEM input).
--
-- Generates a cassette comparator-output waveform on the single-bit
-- `cas_in` line, which the SoC then exposes to the Z80 as bit 7 of
-- port $FF read.
--
-- *** Turbo cassette: ~18× authentic speed ***
--
-- nano80_tn20k.vhd switches the Z80 to 37.125 MHz when the cassette
-- motor is on. This driver's bit cell is sized for the Z80's actual
-- per-bit cycle time (which is 110 µs, not 100 µs as a naive 21×
-- scaling would suggest). A 16 KB game CLOADs in ~15 seconds vs
-- ~4 minutes authentic.
--
-- *** Why 110 µs and not 100 µs ***
--
-- The ROM's READ-BIT routine at $0241 isn't just "wait for pulse →
-- delay → sample". Disassembly shows it as:
--
--   $0241: PUSH BC               (2 RAM writes)
--   $0242: PUSH AF               (2 RAM writes)
--   $0243: IN A,(FF); RLA; JR NC,-5      (poll loop, no RAM)
--   $0248: LD B,96; DJNZ × 96    (delay, no RAM)
--   $024C: CALL $021E            (2 RAM writes + 1 read + 1 write + 2 reads = 6)
--   $024F: LD B,133; DJNZ × 133  (delay, no RAM)
--   $0253: IN A,(FF)             (SAMPLE)
--   $0255: LD B,A; POP AF; RL B; RLA; PUSH AF
--                                (POP+PUSH = 4 RAM accesses)
--   $025B: CALL $021E (AGAIN!)   (6 RAM accesses)
--   $025E: POP AF; POP BC; RET   (6 RAM accesses)
--
--   Plus the caller's CALL $0241 push: 2 RAM writes.
--
-- Per-bit total: 26 RAM accesses. With sdram_z80_ram's deterministic
-- STALL_HOLD = 48 cpu_clks (= 25 wait T per access), that's 650 wait
-- T = 17.5 µs added to the ~3925 base T-states per bit cycle.
-- Z80's nominal per-bit cycle ends up ~106 µs (excluding polling).
--
-- Cas_drive bit cell must be ≥ Z80 nominal cycle or Z80 falls behind
-- one polling iteration per bit and eventually skips pulses. At
-- 110 µs the polling loop self-adjusts to a stable lock (Z80 polls
-- a handful of times each cycle, catches each pulse in the 12 µs
-- pulse window).
--
-- Bit-cell layout:
--
--   |<------- 110 us (one bit at turbo) ------->|
--   _|‾|________________________|‾‾‾|___________   data bit = 1
--   _|‾|________________________ ___ ___________   data bit = 0
--    ^                       ^^^
--    clock pulse              ROM samples here
--    (0..12 us)               (~87..90 us; lock-dependent)
--
-- Sample at 87-90 µs (set by the 3082 T post-detection budget + the
-- 6 pre-sample RAM accesses' wait Ts), data pulse 80..100 µs (20 µs
-- wide), gap to 110 µs, then next clock pulse.
--
-- Source bytes come from a small async FIFO (cas_fifo.vhd) that the
-- PicoRV32 firmware fills from the mounted .CAS file. The drive
-- shifts each byte MSB-first and consumes one FIFO slot per byte.
-- When the FIFO is empty AND the motor is on, the line stays idle
-- (low) — the Z80 ROM tolerates gaps because the .CAS leader is 256
-- zero-bytes by convention. When the motor is off, the drive holds
-- the line low and doesn't drain the FIFO.
--
-- All logic is in the sys_clk (CPU) domain. CYCLES_PER_US is the
-- only timing parameter; default 74 matches the 74.25 MHz nano80
-- pix_clk that doubles as sys_clk.

entity cas_drive is
  generic (
    CYCLES_PER_US : integer := 74
  );
  port (
    sys_clk     : in  std_logic;
    rst_n       : in  std_logic;

    -- Motor sense (sys_clk domain). Drive only emits while high.
    motor_on    : in  std_logic;

    -- FIFO read port (sys_clk side of cas_fifo).
    fifo_data   : in  std_logic_vector(7 downto 0);
    fifo_empty  : in  std_logic;
    fifo_pop    : out std_logic;

    -- Cassette input line to the Z80 (port $FF bit 7).
    cas_in      : out std_logic
  );
end entity;

architecture rtl of cas_drive is

  -- Timing constants in sys_clk (= pix_clk) cycles. With bit_cell
  -- 110 µs >> Z80 nominal cycle 106 µs, the polling loop self-aligns
  -- and DATA_END just needs to be > max sample (~90 µs) and < min
  -- polling start of the NEXT bit (~106 µs) — a 16 µs window.
  constant CLOCK_W    : integer :=  12 * CYCLES_PER_US;   --  12.0 µs
  constant DATA_START : integer :=  80 * CYCLES_PER_US;   --  80.0 µs
  constant DATA_END   : integer :=  95 * CYCLES_PER_US;   --  95.0 µs
  constant FULL_BIT   : integer := 130 * CYCLES_PER_US;   -- 130.0 µs

  -- Counter is wide enough for FULL_BIT.
  signal tick    : unsigned(17 downto 0) := (others => '0');

  -- Bit cell position selectors. Both are computed combinationally
  -- from `tick` so the line follows the cell-time directly.
  signal in_clock_pulse : std_logic;
  signal in_data_pulse  : std_logic;

  -- Shift register and bit counter (8 bits per byte, MSB first).
  signal shift_r : std_logic_vector(7 downto 0) := (others => '0');
  signal bit_cnt : unsigned(2 downto 0) := (others => '0');
  signal active  : std_logic := '0';

  signal fifo_pop_r : std_logic := '0';

begin

  in_clock_pulse <= '1' when active = '1'
                          and tick < to_unsigned(CLOCK_W, tick'length)
                   else '0';
  in_data_pulse  <= '1' when active = '1'
                          and shift_r(7) = '1'
                          and tick >= to_unsigned(DATA_START, tick'length)
                          and tick <  to_unsigned(DATA_END,   tick'length)
                   else '0';

  -- The L2 BASIC CLOAD routine polls port $FF bit 7 in a "wait
  -- while 0" loop (`IN A,(FF); AND 80; JP Z`), i.e., it waits for
  -- the line to go HIGH = pulse arrived. So idle is LOW and pulses
  -- are HIGH — exactly the OR of our two pulse-window signals.
  cas_in   <= in_clock_pulse or in_data_pulse;
  fifo_pop <= fifo_pop_r;

  process(sys_clk)
  begin
    if rising_edge(sys_clk) then
      fifo_pop_r <= '0';

      if rst_n = '0' then
        tick    <= (others => '0');
        shift_r <= (others => '0');
        bit_cnt <= (others => '0');
        active  <= '0';
      elsif motor_on = '0' then
        -- Motor off: stop the transport, hold the line low. FIFO is
        -- untouched so the next play resumes mid-stream.
        tick    <= (others => '0');
        active  <= '0';
      elsif active = '0' then
        -- Idle between bytes. Try to load the next one.
        if fifo_empty = '0' then
          shift_r    <= fifo_data;
          fifo_pop_r <= '1';
          bit_cnt    <= (others => '0');
          tick       <= (others => '0');
          active     <= '1';
        end if;
      else
        -- Shifting through the current byte.
        if tick = to_unsigned(FULL_BIT - 1, tick'length) then
          tick    <= (others => '0');
          shift_r <= shift_r(6 downto 0) & '0';   -- left shift; next MSB next time
          if bit_cnt = 7 then
            -- Byte done. Drop back to S_IDLE; pop happens there.
            active <= '0';
          else
            bit_cnt <= bit_cnt + 1;
          end if;
        else
          tick <= tick + 1;
        end if;
      end if;
    end if;
  end process;

end architecture;

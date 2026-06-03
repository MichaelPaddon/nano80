library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

use work.trs80_pkg.all;

-- Boot sanity testbench.
--
-- Boots the real Level 2 ROM, waits for "MEM SIZE?", presses ENTER on
-- the emulated keyboard matrix, waits for "READY", then snapshots VRAM
-- and PASSes if "READY" is found.
--
-- The CPU is clocked at the full sim-clock rate (no CE gating) so BASIC
-- reaches the prompt in ~30 ms of simulated time. The audio path is
-- not exercised here.

entity tb_trs80_top is
end entity;

architecture sim of tb_trs80_top is

  constant CLK_PERIOD : time := 20 ns;       -- 50 MHz sim clock

  signal sys_clk    : std_logic := '0';
  signal rst_n      : std_logic := '0';
  signal cpu_ce     : std_logic := '0';

  signal kbd_matrix : kbd_matrix_t := (others => (others => '0'));
  signal audio      : signed(15 downto 0);

  signal pix_clk    : std_logic := '0';
  signal vram_b_addr: unsigned(9 downto 0) := (others => '0');
  signal vram_b_dout: std_logic_vector(7 downto 0);

  -- Z80 user RAM port. On hardware this is backed by SDRAM; in sim
  -- we hang a sync_ram off it so the testbench doesn't depend on
  -- the SDRAM controller. Wait_n is tied high (BRAM is single-cycle).
  signal ram_req    : std_logic;
  signal ram_we     : std_logic;
  signal ram_addr   : unsigned(15 downto 0);
  signal ram_din    : std_logic_vector(7 downto 0);
  signal ram_dout   : std_logic_vector(7 downto 0);
  signal ram_we_g   : std_logic;

  signal halted     : std_logic;
  signal done       : boolean := false;

  signal ce_count   : integer := 0;

begin

  -- 50 MHz sim clock
  process
  begin
    while not done loop
      sys_clk <= '0'; wait for CLK_PERIOD / 2;
      sys_clk <= '1'; wait for CLK_PERIOD / 2;
    end loop;
    wait;
  end process;

  pix_clk <= sys_clk;

  -- Run the CPU at the full sim-clock rate (no CE gating). BASIC boots
  -- ~28x faster in wall time than the real 1.77 MHz rate would.
  cpu_ce <= '1' when rst_n = '1' else '0';

  -- Progress ticker so a long run doesn't look like a hang.
  progress : process
    variable l : line;
  begin
    wait for 5 ms;
    while not done loop
      write(l, string'("  sim @ "));
      write(l, now);
      write(l, string'("  ce_count="));
      write(l, ce_count);
      writeline(output, l);
      wait for 5 ms;
    end loop;
    wait;
  end process;

  process(sys_clk)
  begin
    if rising_edge(sys_clk) then
      if cpu_ce = '1' then
        ce_count <= ce_count + 1;
      end if;
    end if;
  end process;

  u_soc : entity work.trs80_top
    port map (
      sys_clk       => sys_clk,
      rst_n         => rst_n,
      cpu_clk_en    => cpu_ce,
      kbd_matrix_in => kbd_matrix,
      audio_sample  => audio,
      cas_in        => '0',
      cas_motor     => open,
      cas_deck_sel  => open,
      wide_mode     => open,
      pix_clk       => pix_clk,
      vram_b_addr   => vram_b_addr,
      vram_b_dout   => vram_b_dout,
      ram_req       => ram_req,
      ram_we        => ram_we,
      ram_addr      => ram_addr,
      ram_din       => ram_din,
      ram_dout      => ram_dout,
      ram_wait_n    => '1',
      cpu_halt      => halted
    );

  -- BRAM-backed Z80 user RAM for sim (hardware uses SDRAM upstream).
  -- Gate the write enable with cpu_ce so a single Z80 write doesn't
  -- replicate across many sim cycles while ram_we stays asserted.
  ram_we_g <= ram_we and cpu_ce;
  u_ram : entity work.sync_ram
    generic map (
      DEPTH  => RAM_SIZE,
      DATA_W => 8
    )
    port map (
      clk  => sys_clk,
      we   => ram_we_g,
      addr => ram_addr,
      din  => ram_din,
      dout => ram_dout
    );

  stimulus : process
    variable l           : line;
    variable b           : std_logic_vector(7 downto 0);
    variable bv          : unsigned(7 downto 0);
    variable ready_found : boolean := false;
    variable nz_count    : integer := 0;
    variable printable   : integer := 0;
    variable vram_snap   : string(1 to 1024);
    variable c           : integer;
  begin
    rst_n <= '0';
    wait for 20 * CLK_PERIOD;
    rst_n <= '1';

    -- BASIC reaches the "MEM SIZE?" prompt within ~30 ms of sim time.
    wait for 30 ms;

    -- Press ENTER (M1 matrix row 6, col 0) to ack the MEM SIZE? prompt.
    -- BASIC then prints "READY".
    kbd_matrix(6)(0) <= '1';
    wait for 20 ms;
    kbd_matrix(6)(0) <= '0';
    wait for 50 ms;

    -- VRAM snapshot. The real Model 1 video hardware fixes char-ROM
    -- address bit 6 to NOT(VRAM bit 5), so a stored byte 0x0D displays
    -- as 0x4D ('M'). video_controller.vhd applies this on the FPGA;
    -- we apply the same transform here so the dumped grid is readable.
    for i in 0 to 1023 loop
      vram_b_addr <= to_unsigned(i, 10);
      wait for 4 * CLK_PERIOD;
      b := vram_b_dout;
      bv := unsigned(b);
      if bv /= 0 then
        nz_count := nz_count + 1;
      end if;
      bv(6) := not bv(5);
      c := to_integer(bv);
      if c >= 32 and c <= 126 then
        printable := printable + 1;
        vram_snap(i + 1) := character'val(c);
      else
        vram_snap(i + 1) := '.';
      end if;
    end loop;

    write(l, string'("--- VRAM snapshot (64x16, ASCII, bit-6 fixup applied) ---"));
    writeline(output, l);
    for row in 0 to 15 loop
      write(l, vram_snap(row * 64 + 1 to row * 64 + 64));
      writeline(output, l);
    end loop;

    write(l, string'("non-zero bytes: "));   write(l, nz_count);
    write(l, string'(" / 1024,  printable: ")); write(l, printable);
    write(l, string'(" / 1024"));            writeline(output, l);
    write(l, string'("CPU clock-enable pulses: ")); write(l, ce_count);
    writeline(output, l);
    write(l, string'("CPU halted? ")); write(l, halted); writeline(output, l);

    for i in 0 to 1024 - 5 loop
      if vram_snap(i + 1 to i + 5) = "READY" then
        ready_found := true;
      end if;
    end loop;

    if nz_count = 0 then
      report "BOOT TEST FAILED: VRAM is all zeros after sim - CPU not writing"
        severity error;
    elsif ready_found then
      report "BOOT TEST PASSED: 'READY' found in VRAM"
        severity note;
    else
      report "BOOT TEST INCOMPLETE: VRAM has activity but no READY prompt"
        severity warning;
    end if;

    done <= true;
    wait for 10 * CLK_PERIOD;
    wait;
  end process;

end architecture;

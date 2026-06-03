library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Focused testbench for sdram_z80_ram. Models:
--   * cpu_clk at 74.25 MHz, sdram_clk at 48 MHz (real ratio).
--   * Turbo Z80 timing as T80se actually drives it. Key fact from
--     T80se.vhd: MREQ_n goes back to '1' at the CLKEN edge in T2 when
--     Wait_n='1', so cpu_req=1 spans only T1+T2/TW — NOT T3.
--   * A fake sdram-bridge slave that responds with a configurable
--     latency (default 4 sdram_clks from m_valid=1 to m_ready=1).
--   * The stimulus mimics a Z80 in turbo: CLKEN every 2 pix_clks, with
--     mreq_n driven combinationally based on T-state and wait_n.
--
-- Tests:
--   1. Single read from address 0x1234.
--   2. Single write to address 0x5678 with data 0xAB.
--   3. Back-to-back reads (read 0x1000 then read 0x1001, no gap).
--   4. RAM read followed immediately by a non-RAM cycle (cpu_req=0
--      stays 0 — verify wait_n stays high so non-RAM completes).
--   5. RAM read followed by another RAM read with one internal T
--      between (typical inter-instruction spacing).
--
-- Each cycle we trace: cpu_state, cpu_req, cpu_wait_n, ack_cpu, plus
-- the SDRAM-side state and m_valid/m_ready. Failures call assert with
-- severity error so they show up clearly in the log.

entity tb_sdram_z80_ram is
end entity;

architecture sim of tb_sdram_z80_ram is

  -- 74.25 MHz pix_clk, 48 MHz sdram_clk.
  constant CPU_CLK_HALF   : time := 6.734 ns;   -- 74.25 MHz
  constant SDRAM_CLK_HALF : time := 10.417 ns;  -- 48 MHz

  signal cpu_clk    : std_logic := '0';
  signal sdram_clk  : std_logic := '0';
  signal cpu_rst_n  : std_logic := '0';
  signal sdram_rst_n: std_logic := '0';
  signal done       : boolean := false;

  -- Z80-side stimulus signals (driven by stimulus process).
  signal cpu_req    : std_logic := '0';
  signal cpu_we     : std_logic := '0';
  signal cpu_addr   : unsigned(15 downto 0) := (others => '0');
  signal cpu_din    : std_logic_vector(7 downto 0) := (others => '0');
  signal cpu_dout   : std_logic_vector(7 downto 0);
  signal cpu_wait_n : std_logic;

  -- SDRAM-side master signals (DUT drives these, fake slave responds).
  signal m_valid    : std_logic;
  signal m_ready    : std_logic := '0';
  signal m_addr     : std_logic_vector(22 downto 0);
  signal m_wdata    : std_logic_vector(31 downto 0);
  signal m_wstrb    : std_logic_vector(3 downto 0);
  signal m_rdata    : std_logic_vector(31 downto 0) := (others => '0');

  -- Fake-SDRAM: a small "memory" indexed by m_addr (low 8 bits for
  -- the test). Initialised so we can verify reads return the right
  -- data. We don't need full RAM_OFFSET handling — the bridge adds
  -- RAM_OFFSET (0x100000), but we just mod 256 to map into our
  -- small backing array.
  type byte_array_t is array (0 to 255) of std_logic_vector(7 downto 0);
  -- Only one driver allowed (fake_sdram below). Pre-init test data
  -- here rather than via a setup process.
  signal fake_ram : byte_array_t := (
    16#34# => x"DE",     -- for addr 0x1234 → byte index 0x34
    16#00# => x"11",     -- 0x1000 → 0x00
    16#01# => x"22",     -- 0x1001 → 0x01
    16#02# => x"33",     -- 0x1002 → 0x02
    others => x"00"
  );

begin

  -- -------- Clocks --------
  cpu_clk_proc : process
  begin
    while not done loop
      cpu_clk <= '0'; wait for CPU_CLK_HALF;
      cpu_clk <= '1'; wait for CPU_CLK_HALF;
    end loop;
    wait;
  end process;

  sdram_clk_proc : process
  begin
    while not done loop
      sdram_clk <= '0'; wait for SDRAM_CLK_HALF;
      sdram_clk <= '1'; wait for SDRAM_CLK_HALF;
    end loop;
    wait;
  end process;

  -- -------- DUT --------
  u_dut : entity work.sdram_z80_ram
    generic map (
      RAM_OFFSET => 16#100000#
    )
    port map (
      cpu_clk     => cpu_clk,
      cpu_rst_n   => cpu_rst_n,
      cpu_req     => cpu_req,
      cpu_we      => cpu_we,
      cpu_addr    => cpu_addr,
      cpu_din     => cpu_din,
      cpu_dout    => cpu_dout,
      cpu_wait_n  => cpu_wait_n,
      sdram_clk   => sdram_clk,
      sdram_rst_n => sdram_rst_n,
      m_valid     => m_valid,
      m_ready     => m_ready,
      m_addr      => m_addr,
      m_wdata     => m_wdata,
      m_wstrb     => m_wstrb,
      m_rdata     => m_rdata
    );

  -- -------- Fake SDRAM slave --------
  --
  -- Responds to m_valid with a fixed latency. For reads, returns the
  -- byte from fake_ram (placed in the proper byte lane of the 32-bit
  -- word based on m_addr(1:0)). For writes, applies wstrb to update
  -- fake_ram. Drops m_ready after one pulse.
  fake_sdram : process(sdram_clk)
    variable latency_ctr : integer := 0;
    variable in_op       : boolean := false;
    variable idx         : integer := 0;
    variable wb          : std_logic_vector(7 downto 0);
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        m_ready     <= '0';
        m_rdata     <= (others => '0');
        latency_ctr := 0;
        in_op       := false;
      else
        m_ready <= '0';                    -- pulse: default low
        if not in_op then
          if m_valid = '1' then
            in_op       := true;
            latency_ctr := 4;              -- 4-sdram-clk latency
          end if;
        else
          if latency_ctr > 0 then
            latency_ctr := latency_ctr - 1;
          else
            -- Service the op.
            idx := to_integer(unsigned(m_addr(7 downto 0)));
            if m_wstrb = "0000" then
              -- Read: pack the addressed byte into the right lane.
              m_rdata <= (others => '0');
              case m_addr(1 downto 0) is
                when "00"   => m_rdata( 7 downto  0) <= fake_ram(idx);
                when "01"   => m_rdata(15 downto  8) <= fake_ram(idx);
                when "10"   => m_rdata(23 downto 16) <= fake_ram(idx);
                when others => m_rdata(31 downto 24) <= fake_ram(idx);
              end case;
            else
              -- Write: apply wstrb. Only one strb bit should be set
              -- (single-byte writes).
              if m_wstrb(0) = '1' then
                fake_ram(idx) <= m_wdata( 7 downto  0);
              end if;
              if m_wstrb(1) = '1' then
                fake_ram(idx) <= m_wdata(15 downto  8);
              end if;
              if m_wstrb(2) = '1' then
                fake_ram(idx) <= m_wdata(23 downto 16);
              end if;
              if m_wstrb(3) = '1' then
                fake_ram(idx) <= m_wdata(31 downto 24);
              end if;
            end if;
            m_ready <= '1';
            in_op   := false;
          end if;
        end if;
      end if;
    end if;
  end process;

  -- -------- Per-edge trace --------
  --
  -- Print all interesting signals on every cpu_clk rising edge during
  -- stimulus. Lets us see exactly what cycle each transition lands on.
  trace_proc : process(cpu_clk)
    variable l : line;
    variable t : integer := 0;
  begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '1' then
        write(l, string'("t="));   write(l, t);
        write(l, string'("  req="));   write(l, cpu_req);
        write(l, string'(" we="));     write(l, cpu_we);
        write(l, string'(" addr="));   write(l, to_hstring(cpu_addr));
        write(l, string'(" wait_n=")); write(l, cpu_wait_n);
        write(l, string'(" dout="));   write(l, to_hstring(cpu_dout));
        write(l, string'("  m_v="));   write(l, m_valid);
        write(l, string'(" m_r="));    write(l, m_ready);
        writeline(output, l);
        t := t + 1;
      end if;
    end if;
  end process;

  -- -------- Stimulus --------
  --
  -- Mimics T80se's Z80 cycle in turbo mode. The Z80 has CLKEN pulses
  -- every 2 cpu_clks; we emulate that by transitioning cpu_req only
  -- on "CLKEN" edges. Each T-state lasts 2 cpu_clks.
  --
  -- Per T80se MREQ_n logic:
  --   T1 (CLKEN): MREQ_n <= 0    → cpu_req goes 1
  --   T2 (CLKEN): if wait_n=0    → MREQ_n stays 0, stay in T2 (TW)
  --               if wait_n=1    → MREQ_n <= 1, advance to T3
  --                             → cpu_req goes 0
  --   T3 (CLKEN): no bus activity (cpu_req stays 0)
  --
  -- We use a clocked process that on every CLKEN edge (every 2 cpu_clks
  -- when in stimulus mode) advances the simulated Z80 T-state and
  -- drives cpu_req accordingly.

  stimulus : process
    -- One Z80 mem cycle in turbo: assert cpu_req at T1, hold through
    -- T2/TW, release when wait_n=1 sampled at T2's CLKEN edge.
    procedure z80_cycle(constant addr  : in unsigned(15 downto 0);
                        constant we    : in std_logic;
                        constant data  : in std_logic_vector(7 downto 0)) is
      variable l : line;
    begin
      -- Align to a CLKEN edge (rising cpu_clk on an even pix_clk
      -- count). We simply wait one cpu_clk so a fresh edge starts T1.
      wait until rising_edge(cpu_clk);

      -- T1: assert cpu_req, drive address/we/din.
      cpu_addr <= addr;
      cpu_we   <= we;
      cpu_din  <= data;
      cpu_req  <= '1';
      wait until rising_edge(cpu_clk);  -- second cpu_clk of T1

      -- T2 and TW loop: sample wait_n at every CLKEN-equivalent edge
      -- (= every other cpu_clk). The Z80 advances T2→T3 when wait_n=1
      -- and drops mreq at the same edge.
      loop
        -- First cpu_clk of T2/TW.
        wait until rising_edge(cpu_clk);
        -- Second cpu_clk of T2/TW = CLKEN edge. wait_n sampled here.
        wait until rising_edge(cpu_clk);
        -- Sample wait_n at the CLKEN edge.
        exit when cpu_wait_n = '1';
        -- else loop = insert TW.
      end loop;

      -- T3: cpu_req goes low (Z80 already advanced).
      cpu_req <= '0';
      -- T3 takes 2 cpu_clks (one CLKEN pulse).
      wait until rising_edge(cpu_clk);
      wait until rising_edge(cpu_clk);

      write(l, string'("    cycle done: addr=")); write(l, to_hstring(addr));
      write(l, string'(" we="));   write(l, we);
      write(l, string'(" dout=")); write(l, to_hstring(cpu_dout));
      writeline(output, l);
    end procedure;

    procedure z80_idle(constant n_ts : in integer) is
    begin
      -- n_ts T-states of idle (cpu_req=0). Each T = 2 cpu_clks.
      for i in 1 to n_ts loop
        wait until rising_edge(cpu_clk);
        wait until rising_edge(cpu_clk);
      end loop;
    end procedure;

    variable l : line;
  begin
    -- Release reset.
    wait for 100 ns;
    cpu_rst_n   <= '1';
    sdram_rst_n <= '1';

    write(l, string'("--- Test 1: single read of 0x1234, expect DE ---"));
    writeline(output, l);
    z80_cycle(x"1234", '0', x"00");
    assert cpu_dout = x"DE"
      report "Test 1 FAIL: expected DE, got " & to_hstring(cpu_dout)
      severity error;

    z80_idle(2);

    write(l, string'("--- Test 2: write 0xAB to 0x5678 ---"));
    writeline(output, l);
    z80_cycle(x"5678", '1', x"AB");
    assert fake_ram(16#78#) = x"AB"
      report "Test 2 FAIL: fake_ram[0x78] should be AB, got "
             & to_hstring(fake_ram(16#78#))
      severity error;

    z80_idle(2);

    write(l, string'("--- Test 3: back-to-back reads 0x1000, 0x1001, 0x1002 ---"));
    writeline(output, l);
    z80_cycle(x"1000", '0', x"00");
    assert cpu_dout = x"11"
      report "Test 3a FAIL: expected 11 got " & to_hstring(cpu_dout)
      severity error;
    -- Immediately follow with another mem cycle (no inter-cycle gap)
    -- to simulate worst-case turbo back-to-back.
    z80_cycle(x"1001", '0', x"00");
    assert cpu_dout = x"22"
      report "Test 3b FAIL: expected 22 got " & to_hstring(cpu_dout)
      severity error;
    z80_cycle(x"1002", '0', x"00");
    assert cpu_dout = x"33"
      report "Test 3c FAIL: expected 33 got " & to_hstring(cpu_dout)
      severity error;

    z80_idle(2);

    write(l, string'("--- Test 4: read then non-RAM cycle (cpu_req stays 0) ---"));
    writeline(output, l);
    z80_cycle(x"1000", '0', x"00");
    assert cpu_dout = x"11" severity error;
    -- The "non-RAM" cycle is just cpu_req=0 for a while. Verify that
    -- cpu_wait_n=1 throughout (otherwise Z80 would deadlock waiting
    -- for an ack we'll never give).
    for i in 1 to 20 loop
      wait until rising_edge(cpu_clk);
      assert cpu_wait_n = '1'
        report "Test 4 FAIL: wait_n should be 1 during non-RAM idle at t="
               & integer'image(i) severity error;
    end loop;

    z80_idle(2);

    write(l, string'("--- Test 5: read with 1-T internal gap, then read ---"));
    writeline(output, l);
    z80_cycle(x"1001", '0', x"00");
    assert cpu_dout = x"22" severity error;
    z80_idle(1);                          -- 1 T-state internal
    z80_cycle(x"1002", '0', x"00");
    assert cpu_dout = x"33" severity error;

    write(l, string'("==== All tests done ===="));
    writeline(output, l);

    done <= true;
    wait;
  end process;

end architecture;

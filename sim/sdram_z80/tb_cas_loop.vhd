library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Simulates a stripped-down cassette READ-BIT loop on a real T80se
-- with our sdram_z80_ram + sdram_arb + real sdram_bridge. The point
-- is to measure cycle count between the "wait for clock pulse" sample
-- and the "bit-sample" point, so we know exactly how far the bridge's
-- wait penalty shifts the sample in turbo mode.
--
-- Program (loaded into a tiny ROM):
--   ORG 0
--   LD SP, 0xFFFF       ; 31 FF FF
--   LD H, 0xF0          ; 26 F0      -- HL = 0xF080 (in RAM)
--   LD L, 0x80          ; 2E 80
-- mark_start:
--   OUT (0xEE), A       ; D3 EE      -- timestamp: poll-detect at this point
--   LD B, 96            ; 06 60
-- dly1:
--   DJNZ dly1           ; 10 FE      (1243T)
--   CALL no_op          ; CD 1E 00   (CALL stack push x2)
--   LD B, 133           ; 06 85
-- dly2:
--   DJNZ dly2           ; 10 FE      (1724T)
--   IN A, (0xFE)        ; DB FE      -- timestamp: bit-sample at this point
--   HALT                ; 76
-- no_op:
--   OUT (0xFF), A       ; D3 FF
--   RET                 ; C9         (RET stack pop x2)
--
-- We watch the OUT-to-OUT delta on the IO bus (different ports for
-- start vs end), measured in cpu_clks at the cpu_ce edge where
-- IORQ_n falls. Compare with the original (3082T from clock detect to
-- bit sample) to compute the bridge's per-bit penalty.

entity tb_cas_loop is
end entity;

architecture sim of tb_cas_loop is

  constant CPU_CLK_HALF   : time := 6.734 ns;
  constant SDRAM_CLK_HALF : time := 10.417 ns;

  signal cpu_clk    : std_logic := '0';
  signal sdram_clk  : std_logic := '0';
  signal cpu_rst_n  : std_logic := '0';
  signal sdram_rst_n: std_logic := '0';
  signal cpu_ce     : std_logic := '0';
  signal cpu_ce_cnt : integer := 0;
  signal done       : boolean := false;

  signal t80_m1_n, t80_mreq_n, t80_iorq_n, t80_rd_n, t80_wr_n : std_logic;
  signal t80_rfsh_n, t80_halt_n, t80_busak_n : std_logic;
  signal t80_a  : std_logic_vector(15 downto 0);
  signal t80_do : std_logic_vector(7 downto 0);
  signal t80_di : std_logic_vector(7 downto 0);

  signal cpu_req, cpu_we, cpu_wait_n : std_logic;
  signal cpu_addr  : unsigned(15 downto 0);
  signal cpu_din   : std_logic_vector(7 downto 0);
  signal cpu_dout  : std_logic_vector(7 downto 0);

  signal b_valid, b_ready : std_logic;
  signal b_addr  : std_logic_vector(22 downto 0);
  signal b_wdata : std_logic_vector(31 downto 0);
  signal b_wstrb : std_logic_vector(3 downto 0);
  signal b_rdata : std_logic_vector(31 downto 0);

  signal a_valid : std_logic := '0';
  signal a_ready : std_logic;
  signal a_addr  : std_logic_vector(22 downto 0) := (others => '0');
  signal a_wdata : std_logic_vector(31 downto 0) := (others => '0');
  signal a_wstrb : std_logic_vector(3 downto 0)  := "0000";
  signal a_rdata : std_logic_vector(31 downto 0);

  signal m_valid : std_logic;
  signal m_ready : std_logic;
  signal m_addr  : std_logic_vector(22 downto 0);
  signal m_wdata : std_logic_vector(31 downto 0);
  signal m_wstrb : std_logic_vector(3 downto 0);
  signal m_rdata : std_logic_vector(31 downto 0);

  signal ctl_busy, ctl_data_ready : std_logic;
  signal ctl_dout32 : std_logic_vector(31 downto 0);
  signal ctl_rd, ctl_wr, ctl_refresh : std_logic;
  signal ctl_addr : std_logic_vector(22 downto 0);
  signal ctl_din  : std_logic_vector(7 downto 0);

  type byte_array_t is array (0 to 65535) of std_logic_vector(7 downto 0);
  signal fake_ram : byte_array_t := (others => x"00");

  type rom_array_t is array (0 to 63) of std_logic_vector(7 downto 0);
  signal rom : rom_array_t := (
    0  => x"31", 1  => x"FF", 2  => x"FF",     -- LD SP, FFFF
    3  => x"26", 4  => x"F0",                  -- LD H, F0
    5  => x"2E", 6  => x"80",                  -- LD L, 80
    -- mark_start:
    7  => x"D3", 8  => x"EE",                  -- OUT (EE), A   <- timestamp 1
    9  => x"06", 10 => x"60",                  -- LD B, 96
    -- dly1: (PC=11)
    11 => x"10", 12 => x"FE",                  -- DJNZ dly1
    13 => x"CD", 14 => x"1E", 15 => x"00",     -- CALL 001E
    16 => x"06", 17 => x"85",                  -- LD B, 133
    -- dly2: (PC=18)
    18 => x"10", 19 => x"FE",                  -- DJNZ dly2
    20 => x"DB", 21 => x"FE",                  -- IN A, (FE)    <- timestamp 2
    22 => x"76",                               -- HALT
    -- no_op subroutine at 001E:
    16#1E# => x"D3", 16#1F# => x"FF",          -- OUT (FF), A
    16#20# => x"C9",                           -- RET
    others => x"00"
  );

  signal sel_rom, sel_ram : std_logic;
  signal rom_dout : std_logic_vector(7 downto 0);

  -- Timestamp logic: watch IORQ_n drops on cpu_ce edges. When port is
  -- 0xEE, record cpu_clk count. When 0xFE, record again and report
  -- the delta in T-states.
  signal t_count       : integer := 0;
  signal t_start_at_ee : integer := -1;
  signal t_end_at_fe   : integer := -1;
  signal ram_access_count : integer := 0;
  signal wait_t_count     : integer := 0;

begin

  cpu_clk_proc : process begin
    while not done loop cpu_clk <= '0'; wait for CPU_CLK_HALF;
                       cpu_clk <= '1'; wait for CPU_CLK_HALF; end loop;
    wait;
  end process;

  sdram_clk_proc : process begin
    while not done loop sdram_clk <= '0'; wait for SDRAM_CLK_HALF;
                       sdram_clk <= '1'; wait for SDRAM_CLK_HALF; end loop;
    wait;
  end process;

  cpu_ce_gen : process(cpu_clk) begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '0' then cpu_ce_cnt <= 0; cpu_ce <= '0';
      else
        if cpu_ce_cnt = 1 then cpu_ce_cnt <= 0; cpu_ce <= '1';
        else cpu_ce_cnt <= cpu_ce_cnt + 1; cpu_ce <= '0';
        end if;
      end if;
    end if;
  end process;

  u_t80 : entity work.T80se
    generic map ( Mode => 0, T2Write => 1, IOWait => 1 )
    port map (
      RESET_n => cpu_rst_n, CLK_n => cpu_clk, CLKEN => cpu_ce,
      WAIT_n => cpu_wait_n, INT_n => '1', NMI_n => '1', BUSRQ_n => '1',
      M1_n => t80_m1_n, MREQ_n => t80_mreq_n, IORQ_n => t80_iorq_n,
      RD_n => t80_rd_n, WR_n => t80_wr_n, RFSH_n => t80_rfsh_n,
      HALT_n => t80_halt_n, BUSAK_n => t80_busak_n,
      A => t80_a, DI => t80_di, DO => t80_do
    );

  -- ROM at 0..63, RAM elsewhere. Stack at FFFF goes down into RAM.
  sel_rom <= '1' when unsigned(t80_a) < 64 else '0';
  sel_ram <= '1' when unsigned(t80_a) >= 64 else '0';
  rom_dout <= rom(to_integer(unsigned(t80_a(5 downto 0))))
              when sel_rom = '1' else x"00";
  t80_di <= cpu_dout when sel_ram = '1' else rom_dout;

  cpu_addr <= unsigned(t80_a) when sel_ram = '1' else (others => '0');
  cpu_req  <= '1' when sel_ram = '1' and t80_mreq_n = '0' and
                       (t80_rd_n = '0' or t80_wr_n = '0') else '0';
  cpu_we   <= '1' when sel_ram = '1' and t80_wr_n = '0' and t80_mreq_n = '0'
              else '0';
  cpu_din  <= t80_do;

  u_dut : entity work.sdram_z80_ram
    generic map ( RAM_OFFSET => 16#100000# )
    port map (
      cpu_clk => cpu_clk, cpu_rst_n => cpu_rst_n,
      cpu_req => cpu_req, cpu_we => cpu_we, cpu_addr => cpu_addr,
      cpu_din => cpu_din, cpu_dout => cpu_dout, cpu_wait_n => cpu_wait_n,
      sdram_clk => sdram_clk, sdram_rst_n => sdram_rst_n,
      m_valid => b_valid, m_ready => b_ready,
      m_addr => b_addr, m_wdata => b_wdata, m_wstrb => b_wstrb,
      m_rdata => b_rdata
    );

  u_arb : entity work.sdram_arb
    port map (
      clk => sdram_clk, rst_n => sdram_rst_n,
      a_valid => a_valid, a_ready => a_ready,
      a_addr => a_addr, a_wdata => a_wdata, a_wstrb => a_wstrb, a_rdata => a_rdata,
      b_valid => b_valid, b_ready => b_ready,
      b_addr => b_addr, b_wdata => b_wdata, b_wstrb => b_wstrb, b_rdata => b_rdata,
      m_valid => m_valid, m_ready => m_ready,
      m_addr => m_addr, m_wdata => m_wdata, m_wstrb => m_wstrb, m_rdata => m_rdata
    );

  u_bridge : entity work.sdram_bridge
    port map (
      clk => sdram_clk, rst_n => sdram_rst_n,
      mem_valid => m_valid, mem_ready => m_ready,
      mem_addr => m_addr, mem_wdata => m_wdata, mem_wstrb => m_wstrb,
      mem_rdata => m_rdata,
      sdram_busy => ctl_busy, sdram_data_ready => ctl_data_ready,
      sdram_dout32 => ctl_dout32, sdram_rd => ctl_rd, sdram_wr => ctl_wr,
      sdram_refresh => ctl_refresh, sdram_addr => ctl_addr, sdram_din => ctl_din
    );

  -- More-realistic stub: 5 cycles for read/write per the real
  -- controller datasheet (data_ready at cycle 4). Refresh also takes
  -- 5 cycles (mimicking real refresh latency).
  stub_ctl : process(sdram_clk)
    type cs_t is (CS_IDLE, CS_BUSY);
    variable st  : cs_t := CS_IDLE;
    variable cnt : integer := 0;
    variable cmd_was_rd : boolean := false;
    variable cmd_was_ref : boolean := false;
    variable lat_addr   : std_logic_vector(22 downto 0) := (others => '0');
    variable lat_din    : std_logic_vector(7 downto 0)  := (others => '0');
    variable idx        : integer := 0;
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        ctl_busy <= '0'; ctl_data_ready <= '0';
        ctl_dout32 <= (others => '0');
        st := CS_IDLE; cnt := 0;
      else
        ctl_data_ready <= '0';
        case st is
          when CS_IDLE =>
            if ctl_rd = '1' or ctl_wr = '1' or ctl_refresh = '1' then
              lat_addr := ctl_addr;
              lat_din  := ctl_din;
              cmd_was_rd := (ctl_rd = '1');
              cmd_was_ref := (ctl_refresh = '1');
              ctl_busy <= '1';
              cnt := 4;
              st  := CS_BUSY;
            end if;
          when CS_BUSY =>
            if cnt > 0 then
              cnt := cnt - 1;
            else
              ctl_busy <= '0';
              if cmd_was_ref then
                -- Refresh: just release busy.
                null;
              else
                idx := to_integer(unsigned(lat_addr(15 downto 0)));
                if cmd_was_rd then
                  ctl_dout32 <= (others => '0');
                  ctl_dout32( 7 downto  0) <= fake_ram(((idx / 4) * 4) + 0);
                  ctl_dout32(15 downto  8) <= fake_ram(((idx / 4) * 4) + 1);
                  ctl_dout32(23 downto 16) <= fake_ram(((idx / 4) * 4) + 2);
                  ctl_dout32(31 downto 24) <= fake_ram(((idx / 4) * 4) + 3);
                  ctl_data_ready <= '1';
                else
                  fake_ram(idx) <= lat_din;
                end if;
              end if;
              st := CS_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;

  a_valid <= '0';

  -- Timestamp on IORQ_n drop with port number selection.
  ts_proc : process(cpu_clk)
    variable prev_req : std_logic := '0';
  begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '1' then
        t_count <= t_count + 1;
        if t80_iorq_n = '0' and t80_wr_n = '0' and cpu_ce = '1' then
          if t80_a(7 downto 0) = x"EE" and t_start_at_ee = -1 then
            t_start_at_ee <= t_count;
          end if;
        end if;
        if t80_iorq_n = '0' and t80_rd_n = '0' and cpu_ce = '1' then
          if t80_a(7 downto 0) = x"FE" and t_end_at_fe = -1 then
            t_end_at_fe <= t_count;
          end if;
        end if;
        -- Count cpu_req rising edges = RAM access count.
        if cpu_req = '1' and prev_req = '0' then
          ram_access_count <= ram_access_count + 1;
        end if;
        prev_req := cpu_req;
        -- Count wait T-states (TW): Z80 advanced (cpu_ce=1) but
        -- wait_n was low.
        if cpu_ce = '1' and cpu_wait_n = '0' then
          wait_t_count <= wait_t_count + 1;
        end if;
      end if;
    end if;
  end process;

  -- (declared at top of architecture by adding here too for clarity)

  stimulus : process
    variable l : line;
    variable cyc : integer := 0;
    variable delta_cpu : integer;
    variable delta_t   : integer;
    variable delta_us  : real;
  begin
    wait for 200 ns;
    cpu_rst_n <= '1';
    sdram_rst_n <= '1';

    while t80_halt_n /= '0' and cyc < 200000 loop
      wait until rising_edge(cpu_clk);
      cyc := cyc + 1;
    end loop;
    for i in 1 to 10 loop wait until rising_edge(cpu_clk); end loop;

    write(l, string'("HALT at cyc="));
    write(l, cyc);
    writeline(output, l);
    write(l, string'("OUT-EE at cpu_clk t=")); write(l, t_start_at_ee);
    writeline(output, l);
    write(l, string'("IN-FE  at cpu_clk t=")); write(l, t_end_at_fe);
    writeline(output, l);
    if t_start_at_ee >= 0 and t_end_at_fe >= 0 then
      delta_cpu := t_end_at_fe - t_start_at_ee;
      delta_t   := delta_cpu / 2;
      delta_us  := real(delta_cpu) * 13.4680e-3;       -- ns per cpu_clk
      write(l, string'("Delta: "));
      write(l, delta_cpu); write(l, string'(" cpu_clks = "));
      write(l, delta_t);   write(l, string'(" T-states ~ "));
      write(l, integer(delta_us)); write(l, string'(" us"));
      writeline(output, l);
      write(l, string'("(ROM-only nominal: 3082 T = 83.04 us at 37.125 MHz)"));
      writeline(output, l);
      write(l, string'("Bridge extra T-states (vs 3082): "));
      write(l, delta_t - 3082);
      writeline(output, l);
    end if;
    write(l, string'("RAM access count: ")); write(l, ram_access_count);
    writeline(output, l);
    write(l, string'("Wait T-states counted: ")); write(l, wait_t_count);
    writeline(output, l);
    done <= true;
    wait;
  end process;

end architecture;

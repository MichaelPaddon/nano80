library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Full stack: T80se → sdram_z80_ram → sdram_arb → real sdram_bridge →
-- stub SDRAM controller. This is the closest sim to actual hardware.
--
-- The stub controller models:
--   * 5-sdram_clk delay from rd/wr pulse to busy fall + data_ready
--   * Latches sdram_addr/sdram_din on rd/wr pulse
--   * Reads return data from a small backing array
--   * Single-byte write applies one byte to backing array
--   * Refresh just stays idle (no real refresh action)

entity tb_z80_real_bridge is
end entity;

architecture sim of tb_z80_real_bridge is

  constant CPU_CLK_HALF   : time := 6.734 ns;
  constant SDRAM_CLK_HALF : time := 10.417 ns;

  signal cpu_clk    : std_logic := '0';
  signal sdram_clk  : std_logic := '0';
  signal cpu_rst_n  : std_logic := '0';
  signal sdram_rst_n: std_logic := '0';
  signal cpu_ce     : std_logic := '0';
  signal cpu_ce_cnt : integer := 0;
  signal done       : boolean := false;

  signal t80_mreq_n, t80_iorq_n, t80_rd_n, t80_wr_n : std_logic;
  signal t80_m1_n, t80_rfsh_n, t80_halt_n, t80_busak_n : std_logic;
  signal t80_a  : std_logic_vector(15 downto 0);
  signal t80_do : std_logic_vector(7 downto 0);
  signal t80_di : std_logic_vector(7 downto 0);

  signal cpu_req    : std_logic;
  signal cpu_we     : std_logic;
  signal cpu_addr   : unsigned(15 downto 0);
  signal cpu_din    : std_logic_vector(7 downto 0);
  signal cpu_dout   : std_logic_vector(7 downto 0);
  signal cpu_wait_n : std_logic;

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

  -- sdram_bridge ↔ stub controller
  signal ctl_busy       : std_logic;
  signal ctl_data_ready : std_logic;
  signal ctl_dout32     : std_logic_vector(31 downto 0);
  signal ctl_rd         : std_logic;
  signal ctl_wr         : std_logic;
  signal ctl_refresh    : std_logic;
  signal ctl_addr       : std_logic_vector(22 downto 0);
  signal ctl_din        : std_logic_vector(7 downto 0);

  type byte_array_t is array (0 to 4095) of std_logic_vector(7 downto 0);
  signal fake_ram : byte_array_t := (others => x"00");

  type rom_array_t is array (0 to 31) of std_logic_vector(7 downto 0);
  signal rom : rom_array_t := (
    0  => x"21", 1 => x"00", 2 => x"40",  -- LD HL,4000
    3  => x"3E", 4 => x"42",              -- LD A,42
    5  => x"77",                          -- LD (HL),A
    6  => x"7E",                          -- LD A,(HL)
    7  => x"23",                          -- INC HL
    8  => x"77",                          -- LD (HL),A
    9  => x"7E",                          -- LD A,(HL)
    10 => x"76",                          -- HALT
    others => x"00"
  );

  signal sel_ram, sel_rom : std_logic;
  signal rom_dout : std_logic_vector(7 downto 0);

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

  sel_rom <= '1' when unsigned(t80_a) < 16#4000# else '0';
  sel_ram <= '1' when unsigned(t80_a) >= 16#4000# else '0';
  rom_dout <= rom(to_integer(unsigned(t80_a(4 downto 0))))
              when sel_rom = '1' and to_integer(unsigned(t80_a)) < 32
              else x"00";
  t80_di <= cpu_dout when sel_ram = '1' else rom_dout;

  cpu_addr <= unsigned(t80_a) - 16#4000# when sel_ram = '1' else (others => '0');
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
      clk              => sdram_clk,
      rst_n            => sdram_rst_n,
      mem_valid        => m_valid,
      mem_ready        => m_ready,
      mem_addr         => m_addr,
      mem_wdata        => m_wdata,
      mem_wstrb        => m_wstrb,
      mem_rdata        => m_rdata,
      sdram_busy       => ctl_busy,
      sdram_data_ready => ctl_data_ready,
      sdram_dout32     => ctl_dout32,
      sdram_rd         => ctl_rd,
      sdram_wr         => ctl_wr,
      sdram_refresh    => ctl_refresh,
      sdram_addr       => ctl_addr,
      sdram_din        => ctl_din
    );

  -- Stub SDRAM controller. Idle: busy=0, data_ready=0. When rd/wr/
  -- refresh pulses, busy goes 1 for 5 sdram_clks. For reads, after
  -- busy falls, data_ready pulses 1 for 1 cycle with dout32.
  stub_ctl : process(sdram_clk)
    type cs_t is (CS_IDLE, CS_BUSY, CS_DATA);
    variable st  : cs_t := CS_IDLE;
    variable cnt : integer := 0;
    variable cmd_was_rd : boolean := false;
    variable lat_addr   : std_logic_vector(22 downto 0) := (others => '0');
    variable lat_din    : std_logic_vector(7 downto 0)  := (others => '0');
    variable idx        : integer := 0;
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        ctl_busy <= '0';
        ctl_data_ready <= '0';
        ctl_dout32 <= (others => '0');
        st  := CS_IDLE;
        cnt := 0;
      else
        ctl_data_ready <= '0';
        case st is
          when CS_IDLE =>
            if ctl_rd = '1' or ctl_wr = '1' or ctl_refresh = '1' then
              lat_addr := ctl_addr;
              lat_din  := ctl_din;
              cmd_was_rd := (ctl_rd = '1');
              ctl_busy <= '1';
              cnt := 4;
              st  := CS_BUSY;
            end if;
          when CS_BUSY =>
            if cnt > 0 then
              cnt := cnt - 1;
            else
              -- Done with the controller op. Drop busy.
              ctl_busy <= '0';
              idx := to_integer(unsigned(lat_addr(11 downto 0)));
              if cmd_was_rd then
                ctl_dout32 <= (others => '0');
                -- Real controller returns the whole 32-bit word.
                ctl_dout32( 7 downto  0) <= fake_ram(((idx / 4) * 4) + 0);
                ctl_dout32(15 downto  8) <= fake_ram(((idx / 4) * 4) + 1);
                ctl_dout32(23 downto 16) <= fake_ram(((idx / 4) * 4) + 2);
                ctl_dout32(31 downto 24) <= fake_ram(((idx / 4) * 4) + 3);
                ctl_data_ready <= '1';
              else
                fake_ram(idx) <= lat_din;
              end if;
              st := CS_IDLE;
            end if;
          when CS_DATA =>
            st := CS_IDLE;
        end case;
      end if;
    end if;
  end process;

  -- NO-CONTENTION MODE: PicoRV32 idle, port A never asserts. This
  -- models firmware-in-BRAM where PicoRV32 never hits SDRAM.
  a_valid <= '0';
  a_addr  <= (others => '0');
  a_wdata <= (others => '0');
  a_wstrb <= (others => '0');

  stimulus : process
    variable l : line;
    variable cyc : integer := 0;
  begin
    wait for 200 ns;
    cpu_rst_n <= '1';
    sdram_rst_n <= '1';

    while t80_halt_n /= '0' and cyc < 100000 loop
      wait until rising_edge(cpu_clk);
      cyc := cyc + 1;
    end loop;

    for i in 1 to 10 loop wait until rising_edge(cpu_clk); end loop;

    if cyc >= 100000 then
      write(l, string'("**** TIMEOUT: HALT not reached in 100000 cpu_clks (~1.3ms sim)"));
      writeline(output, l);
    else
      write(l, string'("HALT reached at cyc=")); write(l, cyc);
      writeline(output, l);
    end if;

    write(l, string'("fake_ram[0] = ")); write(l, to_hstring(fake_ram(0)));
    write(l, string'("  fake_ram[1] = ")); write(l, to_hstring(fake_ram(1)));
    writeline(output, l);

    assert fake_ram(0) = x"42" report "RAM[0x4000] != 42, got " &
      to_hstring(fake_ram(0)) severity error;
    assert fake_ram(1) = x"42" report "RAM[0x4001] != 42, got " &
      to_hstring(fake_ram(1)) severity error;

    done <= true;
    wait;
  end process;

end architecture;

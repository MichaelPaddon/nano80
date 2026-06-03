library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Like tb_z80_real but with sdram_arb in the middle and a PicoRV32-
-- style stim hammering port A. This mirrors the real hardware path:
-- T80se → sdram_z80_ram → arb port B → fake bridge ← arb port A ← pico_stim
--
-- Same Z80 program: write 42 to 4000 + 4001, read back, HALT.
--
-- If this test fails (data corruption or hang), we've found the bug.

entity tb_z80_real_arb is
end entity;

architecture sim of tb_z80_real_arb is

  constant CPU_CLK_HALF   : time := 6.734 ns;
  constant SDRAM_CLK_HALF : time := 10.417 ns;

  signal cpu_clk    : std_logic := '0';
  signal sdram_clk  : std_logic := '0';
  signal cpu_rst_n  : std_logic := '0';
  signal sdram_rst_n: std_logic := '0';
  signal cpu_ce     : std_logic := '0';
  signal cpu_ce_cnt : integer := 0;
  signal done       : boolean := false;

  -- T80se bus
  signal t80_m1_n   : std_logic;
  signal t80_mreq_n : std_logic;
  signal t80_iorq_n : std_logic;
  signal t80_rd_n   : std_logic;
  signal t80_wr_n   : std_logic;
  signal t80_rfsh_n : std_logic;
  signal t80_halt_n : std_logic;
  signal t80_busak_n: std_logic;
  signal t80_a      : std_logic_vector(15 downto 0);
  signal t80_do     : std_logic_vector(7 downto 0);
  signal t80_di     : std_logic_vector(7 downto 0);

  signal cpu_req    : std_logic;
  signal cpu_we     : std_logic;
  signal cpu_addr   : unsigned(15 downto 0);
  signal cpu_din    : std_logic_vector(7 downto 0);
  signal cpu_dout   : std_logic_vector(7 downto 0);
  signal cpu_wait_n : std_logic;

  -- bridge → arb port B
  signal b_valid, b_ready : std_logic;
  signal b_addr  : std_logic_vector(22 downto 0);
  signal b_wdata : std_logic_vector(31 downto 0);
  signal b_wstrb : std_logic_vector(3 downto 0);
  signal b_rdata : std_logic_vector(31 downto 0);

  -- arb port A (PicoRV32-like)
  signal a_valid : std_logic := '0';
  signal a_ready : std_logic;
  signal a_addr  : std_logic_vector(22 downto 0) := (others => '0');
  signal a_wdata : std_logic_vector(31 downto 0) := (others => '0');
  signal a_wstrb : std_logic_vector(3 downto 0)  := "0000";
  signal a_rdata : std_logic_vector(31 downto 0);

  -- arb → fake bridge
  signal m_valid : std_logic;
  signal m_ready : std_logic := '0';
  signal m_addr  : std_logic_vector(22 downto 0);
  signal m_wdata : std_logic_vector(31 downto 0);
  signal m_wstrb : std_logic_vector(3 downto 0);
  signal m_rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- Fake RAM
  type byte_array_t is array (0 to 4095) of std_logic_vector(7 downto 0);
  signal fake_ram : byte_array_t := (others => x"00");

  -- Fake ROM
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

  signal pico_acks : integer := 0;
  signal z80_acks  : integer := 0;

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

  -- Fake bridge with the S_DRAIN behaviour of real sdram_bridge.
  fake_bridge : process(sdram_clk)
    type bs_t is (BS_IDLE, BS_WAIT, BS_DRAIN);
    variable st : bs_t := BS_IDLE;
    variable lat : integer := 0;
    variable idx : integer := 0;
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        m_ready <= '0'; m_rdata <= (others => '0');
        st := BS_IDLE; lat := 0;
      else
        m_ready <= '0';
        case st is
          when BS_IDLE =>
            if m_valid = '1' then lat := 4; st := BS_WAIT; end if;
          when BS_WAIT =>
            if lat > 0 then lat := lat - 1;
            else
              idx := to_integer(unsigned(m_addr(11 downto 0)));
              if m_wstrb = "0000" then
                m_rdata <= (others => '0');
                case m_addr(1 downto 0) is
                  when "00"   => m_rdata( 7 downto  0) <= fake_ram(idx);
                  when "01"   => m_rdata(15 downto  8) <= fake_ram(idx);
                  when "10"   => m_rdata(23 downto 16) <= fake_ram(idx);
                  when others => m_rdata(31 downto 24) <= fake_ram(idx);
                end case;
              else
                if m_wstrb(0) = '1' then fake_ram(idx) <= m_wdata( 7 downto  0); end if;
                if m_wstrb(1) = '1' then fake_ram(idx) <= m_wdata(15 downto  8); end if;
                if m_wstrb(2) = '1' then fake_ram(idx) <= m_wdata(23 downto 16); end if;
                if m_wstrb(3) = '1' then fake_ram(idx) <= m_wdata(31 downto 24); end if;
              end if;
              m_ready <= '1';
              st := BS_DRAIN;
            end if;
          when BS_DRAIN =>
            if m_valid = '0' then st := BS_IDLE; end if;
        end case;
      end if;
    end if;
  end process;

  -- PicoRV32-like stim on port A: tight read loop.
  pico_stim : process(sdram_clk)
    type ps_t is (PS_REQ, PS_GAP);
    variable st : ps_t := PS_REQ;
    variable addr : unsigned(22 downto 0) := (others => '0');
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        a_valid <= '0'; addr := (others => '0'); st := PS_REQ;
      else
        case st is
          when PS_REQ =>
            a_valid <= '1';
            a_addr  <= std_logic_vector(addr);
            a_wstrb <= "0000";
            if a_ready = '1' then
              pico_acks <= pico_acks + 1;
              addr := addr + 4;
              a_valid <= '0';
              st := PS_GAP;
            end if;
          when PS_GAP =>
            st := PS_REQ;
        end case;
      end if;
    end if;
  end process;

  z80_count : process(sdram_clk) begin
    if rising_edge(sdram_clk) and sdram_rst_n = '1' and b_ready = '1' then
      z80_acks <= z80_acks + 1;
    end if;
  end process;

  -- Stimulus: release reset, wait for HALT.
  stimulus : process
    variable l : line;
    variable cyc : integer := 0;
  begin
    wait for 200 ns;
    cpu_rst_n <= '1';
    sdram_rst_n <= '1';

    while t80_halt_n /= '0' and cyc < 50000 loop
      wait until rising_edge(cpu_clk);
      cyc := cyc + 1;
    end loop;

    for i in 1 to 10 loop wait until rising_edge(cpu_clk); end loop;

    if cyc >= 50000 then
      write(l, string'("TIMEOUT: HALT not reached in 50000 cpu_clks"));
      writeline(output, l);
    else
      write(l, string'("HALT reached at cyc="));
      write(l, cyc); writeline(output, l);
    end if;

    write(l, string'("fake_ram[0] = ")); write(l, to_hstring(fake_ram(0)));
    write(l, string'("  fake_ram[1] = ")); write(l, to_hstring(fake_ram(1)));
    writeline(output, l);
    write(l, string'("pico_acks=")); write(l, pico_acks);
    write(l, string'("  z80_acks=")); write(l, z80_acks);
    writeline(output, l);

    assert fake_ram(0) = x"42" report "RAM[0x4000] != 42, got " &
      to_hstring(fake_ram(0)) severity error;
    assert fake_ram(1) = x"42" report "RAM[0x4001] != 42, got " &
      to_hstring(fake_ram(1)) severity error;

    done <= true;
    wait;
  end process;

end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Real-T80se testbench: drives an actual T80se from a tiny ROM-resident
-- program through trs80_top's RAM port wiring conventions, with our
-- sdram_z80_ram in the middle and a fake SDRAM slave behind it.
--
-- This bypasses trs80_top entirely — instead we wire T80se's bus
-- signals straight to sdram_z80_ram, with a small program in a fake
-- ROM (cpu_di mux: if sel_ram then ram_dout else rom_dout). Lets us
-- exercise turbo timing without the rest of the SoC.
--
-- Test program (hand-assembled bytes loaded into "rom"):
--   ORG 0
--   LD HL, 0x4000     ; 21 00 40
--   LD A, 0x42        ; 3E 42
--   LD (HL), A        ; 77            -- RAM write at 0x4000
--   LD A, (HL)        ; 7E            -- RAM read at 0x4000
--   INC HL            ; 23
--   LD (HL), A        ; 77            -- RAM write at 0x4001
--   LD A, (HL)        ; 7E            -- RAM read at 0x4001
--   HALT              ; 76
--
-- The Z80 runs in TURBO mode (CLKEN every other cpu_clk = 37 MHz).
-- We check post-run that fake_ram has 0x42 at both 0x00 and 0x01
-- (mapped from 0x4000 / 0x4001 via RAM_OFFSET).

entity tb_z80_real is
end entity;

architecture sim of tb_z80_real is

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

  -- Bridge signals
  signal cpu_req    : std_logic;
  signal cpu_we     : std_logic;
  signal cpu_addr   : unsigned(15 downto 0);
  signal cpu_din    : std_logic_vector(7 downto 0);
  signal cpu_dout   : std_logic_vector(7 downto 0);
  signal cpu_wait_n : std_logic;

  -- DUT → fake SDRAM
  signal m_valid : std_logic;
  signal m_ready : std_logic := '0';
  signal m_addr  : std_logic_vector(22 downto 0);
  signal m_wdata : std_logic_vector(31 downto 0);
  signal m_wstrb : std_logic_vector(3 downto 0);
  signal m_rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- Fake RAM
  type byte_array_t is array (0 to 255) of std_logic_vector(7 downto 0);
  signal fake_ram : byte_array_t := (others => x"00");

  -- Fake ROM (the program above)
  type rom_array_t is array (0 to 31) of std_logic_vector(7 downto 0);
  signal rom : rom_array_t := (
    0  => x"21",            -- LD HL, nn
    1  => x"00",
    2  => x"40",            --   HL = 0x4000
    3  => x"3E",            -- LD A, n
    4  => x"42",            --   A = 0x42
    5  => x"77",            -- LD (HL), A     ← RAM write 0x4000
    6  => x"7E",            -- LD A, (HL)     ← RAM read 0x4000
    7  => x"23",            -- INC HL
    8  => x"77",            -- LD (HL), A     ← RAM write 0x4001
    9  => x"7E",            -- LD A, (HL)     ← RAM read 0x4001
    10 => x"76",            -- HALT
    others => x"00"
  );

  -- Decode
  signal sel_ram  : std_logic;
  signal sel_rom  : std_logic;
  signal rom_dout : std_logic_vector(7 downto 0);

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

  -- cpu_ce: turbo mode (every other cpu_clk).
  cpu_ce_gen : process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '0' then
        cpu_ce_cnt <= 0;
        cpu_ce     <= '0';
      else
        if cpu_ce_cnt = 1 then
          cpu_ce_cnt <= 0;
          cpu_ce     <= '1';
        else
          cpu_ce_cnt <= cpu_ce_cnt + 1;
          cpu_ce     <= '0';
        end if;
      end if;
    end if;
  end process;

  -- -------- T80se --------
  u_t80 : entity work.T80se
    generic map (
      Mode    => 0,
      T2Write => 1,
      IOWait  => 1
    )
    port map (
      RESET_n => cpu_rst_n,
      CLK_n   => cpu_clk,
      CLKEN   => cpu_ce,
      WAIT_n  => cpu_wait_n,
      INT_n   => '1',
      NMI_n   => '1',
      BUSRQ_n => '1',
      M1_n    => t80_m1_n,
      MREQ_n  => t80_mreq_n,
      IORQ_n  => t80_iorq_n,
      RD_n    => t80_rd_n,
      WR_n    => t80_wr_n,
      RFSH_n  => t80_rfsh_n,
      HALT_n  => t80_halt_n,
      BUSAK_n => t80_busak_n,
      A       => t80_a,
      DI      => t80_di,
      DO      => t80_do
    );

  -- Address decode: 0x0000-0x3FFF = ROM, 0x4000-0xFFFF = RAM (relative
  -- to RAM_BASE=0x4000).
  sel_rom <= '1' when unsigned(t80_a) < 16#4000# else '0';
  sel_ram <= '1' when unsigned(t80_a) >= 16#4000# else '0';

  -- ROM combinational read.
  rom_dout <= rom(to_integer(unsigned(t80_a(4 downto 0))))
              when sel_rom = '1' and to_integer(unsigned(t80_a)) < 32
              else x"00";

  -- cpu_di mux: from RAM bridge or ROM.
  t80_di <= cpu_dout when sel_ram = '1' else rom_dout;

  -- RAM bridge plumbing (matches trs80_top).
  cpu_addr <= unsigned(t80_a) - 16#4000# when sel_ram = '1' else (others => '0');
  cpu_req  <= '1' when sel_ram = '1' and t80_mreq_n = '0' and
                       (t80_rd_n = '0' or t80_wr_n = '0')
              else '0';
  cpu_we   <= '1' when sel_ram = '1' and t80_wr_n = '0' and t80_mreq_n = '0'
              else '0';
  cpu_din  <= t80_do;

  -- -------- DUT --------
  u_dut : entity work.sdram_z80_ram
    generic map ( RAM_OFFSET => 16#100000# )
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

  -- -------- Fake SDRAM --------
  fake_sdram : process(sdram_clk)
    variable lat : integer := 0;
    variable st  : integer := 0;
    variable idx : integer := 0;
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        m_ready <= '0';
        m_rdata <= (others => '0');
        st      := 0;
        lat     := 0;
      else
        m_ready <= '0';
        case st is
          when 0 =>
            if m_valid = '1' then
              lat := 4;
              st  := 1;
            end if;
          when 1 =>
            if lat > 0 then
              lat := lat - 1;
            else
              idx := to_integer(unsigned(m_addr(7 downto 0)));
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
              st      := 2;
            end if;
          when 2 =>
            if m_valid = '0' then
              st := 0;
            end if;
          when others => st := 0;
        end case;
      end if;
    end if;
  end process;

  -- -------- Trace per cpu_clk --------
  trace : process(cpu_clk)
    variable l : line;
    variable t : integer := 0;
  begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '1' and t < 200 then
        write(l, string'("t="));    write(l, t);
        write(l, string'(" ce="));  write(l, cpu_ce);
        write(l, string'(" a="));   write(l, to_hstring(t80_a));
        write(l, string'(" mreq=")); write(l, t80_mreq_n);
        write(l, string'(" rd=")); write(l, t80_rd_n);
        write(l, string'(" wr=")); write(l, t80_wr_n);
        write(l, string'(" do="));  write(l, to_hstring(t80_do));
        write(l, string'(" di="));  write(l, to_hstring(t80_di));
        write(l, string'(" wt="));  write(l, cpu_wait_n);
        write(l, string'(" req=")); write(l, cpu_req);
        write(l, string'(" halt=")); write(l, t80_halt_n);
        writeline(output, l);
        t := t + 1;
      end if;
    end if;
  end process;

  -- -------- Stimulus --------
  stimulus : process
    variable l : line;
  begin
    wait for 200 ns;
    cpu_rst_n   <= '1';
    sdram_rst_n <= '1';

    -- Wait for Z80 to HALT (or timeout)
    while t80_halt_n /= '0' loop
      wait until rising_edge(cpu_clk);
    end loop;

    -- Give a few more cycles
    for i in 1 to 10 loop
      wait until rising_edge(cpu_clk);
    end loop;

    write(l, string'("HALT reached."));
    writeline(output, l);
    write(l, string'("fake_ram[0x00] = "));
    write(l, to_hstring(fake_ram(0)));
    write(l, string'(" (expected 42)"));
    writeline(output, l);
    write(l, string'("fake_ram[0x01] = "));
    write(l, to_hstring(fake_ram(1)));
    write(l, string'(" (expected 42)"));
    writeline(output, l);

    assert fake_ram(0) = x"42" report "RAM[0x4000] != 42" severity error;
    assert fake_ram(1) = x"42" report "RAM[0x4001] != 42" severity error;

    done <= true;
    wait;
  end process;

end architecture;

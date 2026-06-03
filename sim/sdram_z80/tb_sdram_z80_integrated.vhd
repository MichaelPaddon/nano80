library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

-- Integrated testbench: sdram_z80_ram → sdram_arb (port B) → fake
-- sdram_bridge. Also drives port A with a "PicoRV32-like" stimulus
-- that issues back-to-back reads, so we can verify priority and
-- starvation behaviour with both masters contending.
--
-- This is where I expect to see the real bug, since the standalone
-- sdram_z80_ram testbench passed all scenarios.

entity tb_sdram_z80_integrated is
end entity;

architecture sim of tb_sdram_z80_integrated is

  constant CPU_CLK_HALF   : time := 6.734 ns;   -- 74.25 MHz
  constant SDRAM_CLK_HALF : time := 10.417 ns;  -- 48 MHz

  signal cpu_clk    : std_logic := '0';
  signal sdram_clk  : std_logic := '0';
  signal cpu_rst_n  : std_logic := '0';
  signal sdram_rst_n: std_logic := '0';
  signal done       : boolean := false;

  -- Z80-side (port B of arb)
  signal cpu_req    : std_logic := '0';
  signal cpu_we     : std_logic := '0';
  signal cpu_addr   : unsigned(15 downto 0) := (others => '0');
  signal cpu_din    : std_logic_vector(7 downto 0) := (others => '0');
  signal cpu_dout   : std_logic_vector(7 downto 0);
  signal cpu_wait_n : std_logic;

  -- Z80 RAM bridge → arb port B
  signal b_valid : std_logic;
  signal b_ready : std_logic;
  signal b_addr  : std_logic_vector(22 downto 0);
  signal b_wdata : std_logic_vector(31 downto 0);
  signal b_wstrb : std_logic_vector(3 downto 0);
  signal b_rdata : std_logic_vector(31 downto 0);

  -- PicoRV32-like (port A)
  signal a_valid : std_logic := '0';
  signal a_ready : std_logic;
  signal a_addr  : std_logic_vector(22 downto 0) := (others => '0');
  signal a_wdata : std_logic_vector(31 downto 0) := (others => '0');
  signal a_wstrb : std_logic_vector(3 downto 0)  := "0000";
  signal a_rdata : std_logic_vector(31 downto 0);

  -- Arb → fake bridge
  signal m_valid : std_logic;
  signal m_ready : std_logic := '0';
  signal m_addr  : std_logic_vector(22 downto 0);
  signal m_wdata : std_logic_vector(31 downto 0);
  signal m_wstrb : std_logic_vector(3 downto 0);
  signal m_rdata : std_logic_vector(31 downto 0) := (others => '0');

  -- Fake SDRAM backing store
  type byte_array_t is array (0 to 255) of std_logic_vector(7 downto 0);
  signal fake_ram : byte_array_t := (
    16#00# => x"11", 16#01# => x"22", 16#02# => x"33",
    16#34# => x"DE",
    others => x"00"
  );

  -- Counters for diagnostics
  signal pico_acks_seen : integer := 0;
  signal z80_acks_seen  : integer := 0;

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

  -- -------- Z80 RAM bridge (DUT) --------
  u_z80_ram : entity work.sdram_z80_ram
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
      m_valid     => b_valid,
      m_ready     => b_ready,
      m_addr      => b_addr,
      m_wdata     => b_wdata,
      m_wstrb     => b_wstrb,
      m_rdata     => b_rdata
    );

  -- -------- Arbiter --------
  u_arb : entity work.sdram_arb
    port map (
      clk     => sdram_clk,
      rst_n   => sdram_rst_n,
      a_valid => a_valid,
      a_ready => a_ready,
      a_addr  => a_addr,
      a_wdata => a_wdata,
      a_wstrb => a_wstrb,
      a_rdata => a_rdata,
      b_valid => b_valid,
      b_ready => b_ready,
      b_addr  => b_addr,
      b_wdata => b_wdata,
      b_wstrb => b_wstrb,
      b_rdata => b_rdata,
      m_valid => m_valid,
      m_ready => m_ready,
      m_addr  => m_addr,
      m_wdata => m_wdata,
      m_wstrb => m_wstrb,
      m_rdata => m_rdata
    );

  -- -------- Fake SDRAM bridge --------
  --
  -- Models sdram_bridge's important behaviour: 4-sdram-clk read
  -- latency, mem_ready 1-cycle pulse, and S_DRAIN that waits for
  -- mem_valid=0 before accepting the next op. The S_DRAIN piece is
  -- the critical one — it's why sdram_arb needs the lockout pulse.

  fake_bridge : process(sdram_clk)
    type bs_t is (BS_IDLE, BS_WAIT, BS_ACK, BS_DRAIN);
    variable st       : bs_t := BS_IDLE;
    variable lat      : integer := 0;
    variable idx      : integer := 0;
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        m_ready <= '0';
        m_rdata <= (others => '0');
        st      := BS_IDLE;
        lat     := 0;
      else
        m_ready <= '0';
        case st is
          when BS_IDLE =>
            if m_valid = '1' then
              lat := 4;
              st  := BS_WAIT;
            end if;
          when BS_WAIT =>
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
              st      := BS_DRAIN;
            end if;
          when BS_ACK =>
            st := BS_DRAIN;
          when BS_DRAIN =>
            if m_valid = '0' then
              st := BS_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- -------- PicoRV32-like stimulus (port A) --------
  --
  -- Issues a fresh read every time the previous one is acked. Holds
  -- a_valid=1 between requests and bumps the address by 4. This
  -- mimics PicoRV32 instruction fetch: tight, always-asserted, hits
  -- a new word each ack. Drops a_valid for 1 cycle after each ack
  -- (PicoRV32 actually does drop, then reasserts with new addr).

  pico_stim : process(sdram_clk)
    type ps_t is (PS_REQ, PS_GAP);
    variable st   : ps_t := PS_REQ;
    variable addr : unsigned(22 downto 0) := (others => '0');
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        a_valid <= '0';
        a_addr  <= (others => '0');
        a_wstrb <= "0000";
        addr    := (others => '0');
        st      := PS_REQ;
      else
        case st is
          when PS_REQ =>
            a_valid <= '1';
            a_addr  <= std_logic_vector(addr);
            a_wstrb <= "0000";
            if a_ready = '1' then
              pico_acks_seen <= pico_acks_seen + 1;
              addr := addr + 4;
              a_valid <= '0';   -- 1-cycle gap
              st  := PS_GAP;
            end if;
          when PS_GAP =>
            st := PS_REQ;
        end case;
      end if;
    end if;
  end process;

  -- Count Z80 acks too.
  z80_count : process(sdram_clk)
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '1' and b_ready = '1' then
        z80_acks_seen <= z80_acks_seen + 1;
      end if;
    end if;
  end process;

  -- -------- Z80 stimulus --------
  stimulus : process
    procedure z80_cycle(constant addr  : in unsigned(15 downto 0);
                        constant we    : in std_logic;
                        constant data  : in std_logic_vector(7 downto 0)) is
      variable l           : line;
      variable wait_ts     : integer := 0;
    begin
      wait until rising_edge(cpu_clk);
      cpu_addr <= addr;
      cpu_we   <= we;
      cpu_din  <= data;
      cpu_req  <= '1';
      wait until rising_edge(cpu_clk);

      loop
        wait until rising_edge(cpu_clk);
        wait until rising_edge(cpu_clk);
        exit when cpu_wait_n = '1';
        wait_ts := wait_ts + 1;
        if wait_ts > 200 then
          write(l, string'("HANG: z80_cycle waited >200 T-states on addr "));
          write(l, to_hstring(addr));
          writeline(output, l);
          done <= true;
          wait;
        end if;
      end loop;

      cpu_req <= '0';
      wait until rising_edge(cpu_clk);
      wait until rising_edge(cpu_clk);

      write(l, string'("  z80 cycle: addr="));
      write(l, to_hstring(addr));
      write(l, string'(" we="));   write(l, we);
      write(l, string'(" dout=")); write(l, to_hstring(cpu_dout));
      write(l, string'(" waitTs=")); write(l, wait_ts);
      writeline(output, l);
    end procedure;

    variable l : line;
  begin
    wait for 200 ns;
    cpu_rst_n   <= '1';
    sdram_rst_n <= '1';

    write(l, string'("--- Test 1: Z80 read with PicoRV32 contending ---"));
    writeline(output, l);
    z80_cycle(x"1234", '0', x"00");
    assert cpu_dout = x"DE" report "FAIL: expected DE" severity error;

    write(l, string'("--- Test 2: 10 Z80 back-to-back reads ---"));
    writeline(output, l);
    for i in 0 to 9 loop
      z80_cycle(to_unsigned(16#1000# + (i mod 3), 16), '0', x"00");
    end loop;

    write(l, string'("--- Test 3: stress (50 Z80 reads, simulating turbo) ---"));
    writeline(output, l);
    for i in 0 to 49 loop
      z80_cycle(to_unsigned(16#1000# + (i mod 3), 16), '0', x"00");
    end loop;

    write(l, string'("==== DONE ====  pico_acks="));
    write(l, pico_acks_seen);
    write(l, string'("  z80_acks="));
    write(l, z80_acks_seen);
    writeline(output, l);

    done <= true;
    wait;
  end process;

end architecture;

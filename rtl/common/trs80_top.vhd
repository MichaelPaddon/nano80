library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- Board-agnostic TRS-80 Model 1 SoC.
--
-- This module owns the Z80 + memory + bus + keyboard + I/O stubs +
-- VRAM (with its video read port) + cassette DAC. It does NOT include
-- the HDMI encoder, the PLL, the USB host, or any FPGA-vendor-specific
-- primitive — those live in rtl/targets/<board>/.
--
-- Clocking model:
--   sys_clk: high-rate clock that the T80 core is gated by.
--   cpu_clk_en: 1-cycle pulse at the desired CPU rate (~1.77 MHz).
--     Target wrappers generate this from a PLL output.
--   pix_clk: separate pixel-clock domain (provided externally) used to
--     scan out video; only the VRAM dual-port-B read uses it here.

entity trs80_top is
  port (
    -- CPU/bus domain
    sys_clk       : in  std_logic;
    rst_n         : in  std_logic;
    cpu_clk_en    : in  std_logic;

    -- Keyboard matrix (sys_clk domain), filled upstream
    kbd_matrix_in : in  kbd_matrix_t;

    -- OSD keyboard isolation (sys_clk domain). When high, the Z80
    -- keyboard read (0x3800-0x3BFF) returns all-released, so OSD
    -- keystrokes never reach BASIC. Includes a drain (held until keys
    -- release) generated upstream in kbd_mirror.
    kbd_freeze    : in  std_logic;

    -- Audio sample (sys_clk-domain rate). Caller resamples this to the
    -- HDMI audio rate.
    audio_sample  : out signed(15 downto 0);

    -- Cassette interface. cas_in is bit 7 of port $FF read (the
    -- comparator output a real M1 saw from its tape jack); driven
    -- by the cas_drive transport upstream. cas_motor is bit 2 of
    -- port $FF *writes*, latched here so the upstream transport
    -- knows when the Z80 has asserted the motor relay.
    cas_in        : in  std_logic;
    cas_motor     : out std_logic;

    -- Expansion-Interface cassette deck-select latch. Faithful
    -- emulation of the EI's K1 4PDT relay latch at memory address
    -- 0x37E4, bit D0 (CSW signal in the Radio Shack EI Service
    -- Manual). 0 = deck 1 (default, K1 de-energized), 1 = deck 2.
    -- The upstream wrapper uses this to mux which cas_top's
    -- bit-7 output reaches the Z80 and which deck gets the motor
    -- gated through to its FIFO transport.
    cas_deck_sel  : out std_logic;

    -- 32/64 character mode select. Latched from cpu_do(3) on port $FF
    -- writes. 0 = 64-col (normal), 1 = 32-col (wide). On the M1,
    -- Shift+Right-arrow toggles this via the BASIC ROM. Routed to the
    -- video controller upstream.
    wide_mode     : out std_logic;

    -- Video RAM read port for the pixel-domain video controller
    pix_clk       : in  std_logic;
    vram_b_addr   : in  unsigned(9 downto 0);
    vram_b_dout   : out std_logic_vector(7 downto 0);

    -- Z80 user RAM port (0x4000–0xFFFF, 48 KB). Lifted out of the
    -- core during the BSRAM-relocation work so the storage backend
    -- (BRAM for sim / SDRAM for the tn20k target) lives upstream:
    --   ram_req  — '1' while the Z80 holds a RAM mem cycle
    --   ram_we   — '1' = write, '0' = read
    --   ram_addr — relative to RAM_BASE, 0..49151
    --   ram_din  — Z80 write data (valid while ram_req && ram_we)
    --   ram_dout — Z80 read data (latched by the backend on read complete)
    --   ram_wait_n — fed into the T80 WAIT_n; '0' = stall the Z80
    ram_req       : out std_logic;
    ram_we        : out std_logic;
    ram_addr      : out unsigned(15 downto 0);
    ram_din       : out std_logic_vector(7 downto 0);
    ram_dout      : in  std_logic_vector(7 downto 0);
    ram_wait_n    : in  std_logic := '1';

    -- Floppy (WD1791) façade Z80-side bus. The disk registers are
    -- decoded here from the memory-mapped iostub range ($37E0–$37E3
    -- drive-select latch, $37EC–$37EF FDC registers); the façade itself
    -- (and its PicoRV32-domain mailbox) is instantiated upstream.
    --   fdc_z_sel   — '1' while the Z80 addresses an FDC register
    --   fdc_z_addr  — cpu_a(3:0) (which register)
    --   fdc_z_wr/rd — 1-cycle write/read strobes (cpu_clk_en-gated)
    --   fdc_z_rdata — combinational read data, muxed onto cpu_di
    fdc_z_sel     : out std_logic;
    fdc_z_addr    : out std_logic_vector(3 downto 0);
    fdc_z_wr      : out std_logic;
    fdc_z_rd      : out std_logic;
    fdc_z_wdata   : out std_logic_vector(7 downto 0);
    fdc_z_rdata   : in  std_logic_vector(7 downto 0) := x"FF";

    -- Status outputs
    cpu_halt      : out std_logic
  );
end entity;

architecture rtl of trs80_top is

  -- T80 CPU bus
  signal cpu_a       : std_logic_vector(15 downto 0);
  signal cpu_do      : std_logic_vector(7 downto 0);
  signal cpu_di      : std_logic_vector(7 downto 0);
  signal cpu_mreq_n  : std_logic;
  signal cpu_iorq_n  : std_logic;
  signal cpu_rd_n    : std_logic;
  signal cpu_wr_n    : std_logic;
  signal cpu_m1_n    : std_logic;
  signal cpu_halt_n  : std_logic;
  signal cpu_rfsh_n  : std_logic;

  signal cpu_addr_u  : unsigned(15 downto 0);

  -- Memory bus selects
  signal sel_rom     : std_logic;
  signal sel_ram     : std_logic;
  signal sel_vram    : std_logic;
  signal sel_kbd     : std_logic;
  signal sel_iostub  : std_logic;
  signal sel_fdc     : std_logic;
  signal fdc_wr_pulse : std_logic;
  signal fdc_rd_pulse : std_logic;

  -- Memory data outputs
  signal rom_dout    : std_logic_vector(7 downto 0);
  signal vram_dout   : std_logic_vector(7 downto 0);
  signal kbd_dout    : std_logic_vector(7 downto 0);

  -- VRAM port A (CPU) address (offset from 0x3C00)
  signal vram_a_addr : unsigned(9 downto 0);
  signal vram_a_we   : std_logic;

  -- Z80 RAM port driver signals (combinational from cpu bus).
  signal ram_addr_i  : unsigned(15 downto 0);
  signal ram_req_i   : std_logic;
  signal ram_we_i    : std_logic;

  -- I/O strobes (1 sys_clk cycle pulses).
  signal io_wr_pulse : std_logic;
  signal io_rd_pulse : std_logic;

  -- IO-read decoded data (combinational from the Z80's IO address)
  signal io_rdata    : std_logic_vector(7 downto 0);

  -- Latched motor bit from the most-recent port $FF write.
  signal motor_r     : std_logic := '0';

  -- Latched 32/64 mode-select bit from the most-recent port $FF write.
  signal wide_mode_r : std_logic := '0';

  -- EI deck-select latch. Memory-mapped 1-bit register at 0x37E4 D0.
  -- Set on Z80 writes (cpu_mreq_n=0, cpu_wr_n=0) to that address.
  signal deck_sel_r  : std_logic := '0';

  -- IO-stub read data (combinational from cpu_a, includes the
  -- deck-select read-back at 0x37E4).
  signal iostub_dout : std_logic_vector(7 downto 0);

  -- Expansion-Interface ~40 Hz real-time-clock heartbeat. The EI OR's
  -- this onto the Z80 maskable INT; the DOS hooks RST 38 ($0038 →
  -- JP $4012) and uses the tick for disk-motor timing. Without it the
  -- DOS's "wait for the drive to spin up" never completes → DEVICE NOT
  -- AVAILABLE. The pending flag is reported in bit 7 of the interrupt
  -- latch ($37E0 read) and cleared when the Z80 reads that address.
  constant HB_PERIOD : integer := 1856250;  -- 74.25 MHz / 40 Hz
  signal hb_cnt      : unsigned(20 downto 0) := (others => '0');
  signal rtc_pending : std_logic := '0';
  signal cpu_int_n   : std_logic := '1';

begin

  cpu_addr_u <= unsigned(cpu_a);

  -- ----------------------------------------------------------------
  -- Z80 (T80) instance
  -- ----------------------------------------------------------------
  -- Port mapping uses the T80se synchronous wrapper's conventional
  -- names. The vendored T80 package must expose these.
  z80 : entity work.T80se
    generic map (
      Mode    => 0,    -- 0 = Z80
      T2Write => 1,    -- WR_n asserted from T2 (correct M1 timing)
      IOWait  => 1
    )
    port map (
      RESET_n => rst_n,
      CLK_n   => sys_clk,
      CLKEN   => cpu_clk_en,
      WAIT_n  => ram_wait_n,
      INT_n   => cpu_int_n,
      NMI_n   => '1',
      BUSRQ_n => '1',
      M1_n    => cpu_m1_n,
      MREQ_n  => cpu_mreq_n,
      IORQ_n  => cpu_iorq_n,
      RD_n    => cpu_rd_n,
      WR_n    => cpu_wr_n,
      RFSH_n  => cpu_rfsh_n,
      HALT_n  => cpu_halt_n,
      BUSAK_n => open,
      A       => cpu_a,
      DI      => cpu_di,
      DO      => cpu_do
    );

  cpu_halt <= not cpu_halt_n;

  -- ----------------------------------------------------------------
  -- Memory map decode
  -- ----------------------------------------------------------------
  sel_rom    <= '1' when in_range(cpu_addr_u, ROM_BASE,  ROM_SIZE)  else '0';
  sel_kbd    <= '1' when in_range(cpu_addr_u, KBD_BASE,  KBD_SIZE)  else '0';
  sel_vram   <= '1' when in_range(cpu_addr_u, VRAM_BASE, VRAM_SIZE) else '0';
  sel_ram    <= '1' when in_range(cpu_addr_u, RAM_BASE,  RAM_SIZE)  else '0';
  sel_iostub <= '1' when (cpu_addr_u >= IOSTUB_LO and cpu_addr_u <= IOSTUB_HI)
                else '0';

  -- Floppy register decode: $37E0–$37E3 (drive-select latch) and
  -- $37EC–$37EF (WD1791 registers). $37E4–$37EB stay with the cassette
  -- deck-select latch and open bus. cpu_a(3:2)="00" → 37E0-3,
  -- "11" → 37EC-F.
  sel_fdc <= '1' when cpu_a(15 downto 4) = x"37E"
                      and (cpu_a(3 downto 2) = "00" or cpu_a(3 downto 2) = "11")
             else '0';

  fdc_wr_pulse <= '1' when sel_fdc = '1' and cpu_mreq_n = '0' and
                           cpu_wr_n = '0' and cpu_clk_en = '1'
                  else '0';
  fdc_rd_pulse <= '1' when sel_fdc = '1' and cpu_mreq_n = '0' and
                           cpu_rd_n = '0' and cpu_clk_en = '1'
                  else '0';

  fdc_z_sel   <= sel_fdc;
  fdc_z_addr  <= cpu_a(3 downto 0);
  fdc_z_wr    <= fdc_wr_pulse;
  fdc_z_rd    <= fdc_rd_pulse;
  fdc_z_wdata <= cpu_do;

  -- ----------------------------------------------------------------
  -- ROM (Level 2, 12K)
  -- ----------------------------------------------------------------
  u_rom : entity work.rom_level2
    port map (
      clk  => sys_clk,
      en   => '1',
      addr => cpu_addr_u(13 downto 0),
      dout => rom_dout
    );

  -- ----------------------------------------------------------------
  -- 48K user RAM port (storage lives upstream — BRAM in sim, SDRAM
  -- in the tn20k target). ram_req is a level signal that stays high
  -- for the duration of the Z80 mem cycle (mreq_n=0); the upstream
  -- bridge can hold WAIT_n low while the SDRAM round-trip completes.
  -- We don't gate ram_we with cpu_clk_en here because the upstream
  -- bridge tracks the mem cycle's own start/end via cpu_req.
  -- ----------------------------------------------------------------
  ram_addr_i <= cpu_addr_u - RAM_BASE;
  ram_req_i  <= '1' when sel_ram = '1' and cpu_mreq_n = '0' and
                          (cpu_rd_n = '0' or cpu_wr_n = '0')
                else '0';
  ram_we_i   <= '1' when sel_ram = '1' and cpu_wr_n = '0' and
                          cpu_mreq_n = '0'
                else '0';

  ram_addr <= ram_addr_i;
  ram_req  <= ram_req_i;
  ram_we   <= ram_we_i;
  ram_din  <= cpu_do;

  -- ----------------------------------------------------------------
  -- Video RAM (1K, dual-port)
  -- ----------------------------------------------------------------
  vram_a_we   <= '1' when sel_vram = '1' and cpu_wr_n = '0' and
                          cpu_mreq_n = '0' and cpu_clk_en = '1'
                 else '0';
  vram_a_addr <= cpu_addr_u(9 downto 0);

  u_vram : entity work.dp_ram
    generic map (ADDR_W => 10, DATA_W => 8)
    port map (
      a_clk  => sys_clk,
      a_we   => vram_a_we,
      a_addr => vram_a_addr,
      a_din  => cpu_do,
      a_dout => vram_dout,
      b_clk  => pix_clk,
      b_addr => vram_b_addr,
      b_dout => vram_b_dout
    );

  -- ----------------------------------------------------------------
  -- Keyboard matrix decoder (3800-3BFF)
  -- ----------------------------------------------------------------
  u_kbd : entity work.kbd_matrix
    port map (
      cpu_clk    => sys_clk,
      rd_addr    => cpu_addr_u(7 downto 0),
      rd_data    => kbd_dout,
      matrix_in  => kbd_matrix_in
    );

  -- ----------------------------------------------------------------
  -- Read multiplexer back to CPU
  --
  -- IO reads (cpu_iorq_n=0, cpu_mreq_n=1) are routed to `io_rdata`;
  -- memory reads go through the memory-region mux. Without this
  -- split, IO reads at port $FF would return whatever the memory
  -- mux happens to put on the bus at "address 0x00FF" (= a ROM byte)
  -- and the Z80 would never see cas_in.
  -- ----------------------------------------------------------------
  -- IO-stub read mux. 0x37E4 returns the deck-select latch in bit 0,
  -- ones elsewhere (matches the open-bus convention the rest of the
  -- iostub range uses). Everything else in 0x37E0..0x37FF returns
  -- 0xFF as before.
  -- $37E0 read = EI interrupt-status latch (bit 7 = RTC heartbeat). It
  -- shares the address with the FDC drive-select latch, which is
  -- write-only, so reads come here. Other FDC reads ($37E1-3 intrq,
  -- $37EC-F registers) fall through to the FDC.
  iostub_dout <= (rtc_pending & "0000000")   when cpu_a = x"37E0"
                 else fdc_z_rdata            when sel_fdc = '1'
                 else "1111111" & deck_sel_r when cpu_a = x"37E4"
                 else x"FF";

  process(cpu_iorq_n, cpu_mreq_n,
          sel_rom, sel_ram, sel_vram, sel_kbd, sel_iostub,
          rom_dout, ram_dout, vram_dout, kbd_dout, io_rdata,
          iostub_dout, kbd_freeze)
  begin
    if cpu_iorq_n = '0' and cpu_mreq_n = '1' then
      cpu_di <= io_rdata;
    elsif sel_rom    = '1' then cpu_di <= rom_dout;
    elsif sel_ram    = '1' then cpu_di <= ram_dout;   -- driven by upstream bridge
    elsif sel_vram   = '1' then cpu_di <= vram_dout;
    elsif sel_kbd    = '1' then
      -- OSD open → present an all-released keyboard so navigation
      -- keystrokes never reach BASIC (source-agnostic choke point).
      if kbd_freeze = '1' then cpu_di <= x"00";
      else                     cpu_di <= kbd_dout;
      end if;
    elsif sel_iostub = '1' then cpu_di <= iostub_dout;
    else                        cpu_di <= x"FF";
    end if;
  end process;

  -- IO read mux. Port $FF returns the cassette comparator bit in [7]
  -- with zeros in the remaining bits. Everything else returns 0xFF.
  io_rdata <= (cas_in & "0000000") when cpu_a(7 downto 0) = x"FF"
              else x"FF";

  -- ----------------------------------------------------------------
  -- I/O write strobes
  -- ----------------------------------------------------------------
  io_wr_pulse <= '1' when cpu_iorq_n = '0' and cpu_wr_n = '0' and
                          cpu_m1_n = '1' and cpu_clk_en = '1'
                 else '0';
  io_rd_pulse <= '1' when cpu_iorq_n = '0' and cpu_rd_n = '0' and
                          cpu_m1_n = '1' and cpu_clk_en = '1'
                 else '0';

  -- Capture the cassette motor bit (port $FF, D2) and 32/64-col mode
  -- bit (port $FF, D3) on every write. Both stay latched between
  -- writes so downstream consumers see the steady-state value.
  process(sys_clk)
  begin
    if rising_edge(sys_clk) then
      if rst_n = '0' then
        motor_r     <= '0';
        wide_mode_r <= '0';
      elsif io_wr_pulse = '1' and cpu_a(7 downto 0) = x"FF" then
        motor_r     <= cpu_do(2);
        wide_mode_r <= cpu_do(3);
      end if;
    end if;
  end process;
  cas_motor <= motor_r;
  wide_mode <= wide_mode_r;

  -- EI deck-select latch (memory write to 0x37E4 D0). Default 0 on
  -- reset (deck 1, K1 de-energized), matching the relay's power-on
  -- state. Reads of the same address return the latched value via
  -- iostub_dout above; SYSTEM-load-forces-deck-1 is the ROM's job,
  -- not ours.
  process(sys_clk)
  begin
    if rising_edge(sys_clk) then
      if rst_n = '0' then
        deck_sel_r <= '0';
      elsif cpu_mreq_n = '0' and cpu_wr_n = '0' and cpu_clk_en = '1'
            and cpu_a = x"37E4" then
        deck_sel_r <= cpu_do(0);
      end if;
    end if;
  end process;
  cas_deck_sel <= deck_sel_r;

  -- EI real-time-clock heartbeat (~40 Hz) → Z80 maskable interrupt.
  -- Free-running real-time counter sets rtc_pending each period; the
  -- Z80's ISR (RST 38 → JP $4012, the DOS hook) reads $37E0 to clear
  -- it. INT_n is held low while pending so the Z80 takes it once
  -- interrupts are enabled.
  process(sys_clk)
  begin
    if rising_edge(sys_clk) then
      if rst_n = '0' then
        hb_cnt      <= (others => '0');
        rtc_pending <= '0';
      else
        if hb_cnt = to_unsigned(HB_PERIOD - 1, hb_cnt'length) then
          hb_cnt      <= (others => '0');
          rtc_pending <= '1';
        else
          hb_cnt <= hb_cnt + 1;
        end if;
        -- Reading the interrupt latch ($37E0) clears the heartbeat.
        if cpu_mreq_n = '0' and cpu_rd_n = '0' and cpu_clk_en = '1'
           and cpu_a = x"37E0" then
          rtc_pending <= '0';
        end if;
      end if;
    end if;
  end process;
  cpu_int_n <= not rtc_pending;

  u_dac : entity work.cassette_dac
    port map (
      cpu_clk    => sys_clk,
      rst_n      => rst_n,
      io_wr      => io_wr_pulse,
      io_addr    => cpu_a(7 downto 0),
      io_data    => cpu_do,
      sample_out => audio_sample
    );

end architecture;

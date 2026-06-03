library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- Keyboard mirror + OSD-event detector. PicoRV32 sees the live M1
-- 8x8 keyboard matrix here so the OSD firmware can read arrows /
-- ENTER / BREAK / digits / Shift directly from the existing matrix
-- translation (`hid_to_matrix.vhd`). One-shot event flags expose
-- "S2 pressed since last read" and "Shift+0 pressed since last read"
-- — those are the two OSD-toggle triggers the user spec calls for.
--
-- A write-only `matrix_freeze` register lets firmware request keyboard
-- isolation while the OSD is open. Rather than masking matrix_out here,
-- we export `kbd_freeze`, which the SoC core (trs80_top) uses to gate the
-- Z80 keyboard read (0x3800-0x3BFF) at its single choke point — so the
-- isolation is source-agnostic (USB now, a future M1 keyboard later).
-- `kbd_freeze` includes a drain: once asserted it stays high until every
-- matrix key is released, so a key still held when the OSD closes
-- (BREAK, Shift+0) can't leak into BASIC.
--
-- Memory map (within the 16-byte 0x50000 window):
--   0x00  read : rows[3..0] packed       (rdata = r3 r2 r1 r0, LSB=row0)
--   0x04  read : rows[7..4] packed       (rdata = r7 r6 r5 r4, LSB=row4)
--   0x08  read : event register
--                  bit 0 = S2 pressed since last read of this addr
--                  bit 1 = Shift+0 pressed since last read of this addr
--                Both are sticky one-shots cleared on read.
--   0x0C  write: control register
--                  bit 0 = matrix_freeze (1 = request keyboard isolation)
--
-- Edge detection runs in the PicoRV32 clock domain after a standard
-- 2-flop synchroniser; the source signals (osd_button, matrix bits)
-- live in the pix_clk domain.

entity kbd_mirror is
  port (
    -- PicoRV32 (pico_clk) side
    pico_clk    : in  std_logic;
    pico_rst_n  : in  std_logic;
    sel         : in  std_logic;
    we          : in  std_logic;
    addr        : in  std_logic_vector(3 downto 2);
    wdata       : in  std_logic_vector(31 downto 0);
    wstrb       : in  std_logic_vector(3 downto 0);
    rdata       : out std_logic_vector(31 downto 0);

    -- pix_clk side
    pix_clk     : in  std_logic;
    pix_rst_n   : in  std_logic;
    matrix_in   : in  kbd_matrix_t;            -- live USB-decoded matrix
    osd_button  : in  std_logic;               -- S2 sync'd to pix_clk

    -- Matrix output to the Z80 path (plain pass-through; isolation is
    -- applied downstream at the Z80 keyboard-read choke point).
    matrix_out  : out kbd_matrix_t;

    -- Keyboard-isolation request to the Z80 read mux (pix_clk domain):
    -- matrix_freeze plus a drain that holds until all keys are released.
    kbd_freeze  : out std_logic
  );
end entity;

architecture rtl of kbd_mirror is

  -- Matrix snapshot, two-flop sync into pico_clk.
  signal matrix_s0 : kbd_matrix_t := (others => (others => '0'));
  signal matrix_q  : kbd_matrix_t := (others => (others => '0'));

  -- Pre-sync edge sources (pix_clk domain).
  signal shift0_pix : std_logic;

  -- Pico-side synchronisers + previous-value flops for edge detect.
  signal s2_sync       : std_logic_vector(1 downto 0) := "00";
  signal s2_sync_prev  : std_logic := '0';
  signal s2_event_q    : std_logic := '0';

  signal sh0_sync      : std_logic_vector(1 downto 0) := "00";
  signal sh0_sync_prev : std_logic := '0';
  signal sh0_event_q   : std_logic := '0';

  -- Control register (matrix_freeze). pico_clk domain.
  signal freeze_pico   : std_logic := '0';

  -- Sync into pix_clk for the freeze/drain logic.
  signal freeze_sync   : std_logic_vector(1 downto 0) := "00";
  signal freeze_pix    : std_logic;

  -- Drain-held effective freeze (pix_clk domain).
  signal matrix_idle   : std_logic;
  signal freeze_held   : std_logic := '0';

  -- Read decoder helper.
  signal read_event_addr : std_logic;

begin

  -- ---------------------------------------------------------------
  -- pix_clk domain
  -- ---------------------------------------------------------------
  shift0_pix <= matrix_in(7)(0) and matrix_in(4)(0);

  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      freeze_sync <= freeze_sync(0) & freeze_pico;
    end if;
  end process;
  freeze_pix <= freeze_sync(1);

  -- matrix_out is a plain pass-through; keyboard isolation is applied at
  -- the Z80 read choke point (trs80_top) using kbd_freeze below.
  matrix_out <= matrix_in;

  -- All keys released? (OR-reduce every row.)
  matrix_idle <= '1' when (matrix_in(0) or matrix_in(1) or matrix_in(2) or
                           matrix_in(3) or matrix_in(4) or matrix_in(5) or
                           matrix_in(6) or matrix_in(7)) = x"00"
                 else '0';

  -- Drain-held freeze: assert while firmware requests it, then keep it
  -- asserted until all keys are released, so a key still down when the
  -- OSD closes can't leak into BASIC.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pix_rst_n = '0' then
        freeze_held <= '0';
      elsif freeze_pix = '1' then
        freeze_held <= '1';
      elsif matrix_idle = '1' then
        freeze_held <= '0';
      end if;
    end if;
  end process;
  kbd_freeze <= freeze_held;

  -- ---------------------------------------------------------------
  -- pico_clk domain
  -- ---------------------------------------------------------------

  -- Synchronise the full matrix into pico_clk (2-flop per bit).
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      matrix_s0 <= matrix_in;
      matrix_q  <= matrix_s0;
    end if;
  end process;

  -- Detect a read of the event register (0x08).
  read_event_addr <= '1' when sel = '1' and we = '0' and addr = "10" else '0';

  -- S2 edge detect + sticky event flag.
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      if pico_rst_n = '0' then
        s2_sync      <= "00";
        s2_sync_prev <= '0';
        s2_event_q   <= '0';
      else
        s2_sync      <= s2_sync(0) & osd_button;
        s2_sync_prev <= s2_sync(1);
        if s2_sync(1) = '1' and s2_sync_prev = '0' then
          s2_event_q <= '1';                 -- set takes priority over clear
        elsif read_event_addr = '1' then
          s2_event_q <= '0';
        end if;
      end if;
    end if;
  end process;

  -- Shift+0 edge detect + sticky event flag (same structure).
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      if pico_rst_n = '0' then
        sh0_sync      <= "00";
        sh0_sync_prev <= '0';
        sh0_event_q   <= '0';
      else
        sh0_sync      <= sh0_sync(0) & shift0_pix;
        sh0_sync_prev <= sh0_sync(1);
        if sh0_sync(1) = '1' and sh0_sync_prev = '0' then
          sh0_event_q <= '1';
        elsif read_event_addr = '1' then
          sh0_event_q <= '0';
        end if;
      end if;
    end if;
  end process;

  -- Control register write (matrix_freeze).
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      if pico_rst_n = '0' then
        freeze_pico <= '0';
      elsif sel = '1' and we = '1' and addr = "11" and wstrb(0) = '1' then
        freeze_pico <= wdata(0);
      end if;
    end if;
  end process;

  -- Combinational read mux. All sources are already in pico_clk so
  -- no read latency is needed; picorv_bus marks this region ready
  -- immediately.
  process(addr, matrix_q, s2_event_q, sh0_event_q, freeze_pico)
  begin
    case addr is
      when "00" =>
        rdata <= matrix_q(3) & matrix_q(2) & matrix_q(1) & matrix_q(0);
      when "01" =>
        rdata <= matrix_q(7) & matrix_q(6) & matrix_q(5) & matrix_q(4);
      when "10" =>
        rdata <= (31 downto 2 => '0') & sh0_event_q & s2_event_q;
      when others =>   -- "11"
        rdata <= (31 downto 1 => '0') & freeze_pico;
    end case;
  end process;

end architecture;

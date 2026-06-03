library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- VHDL wrapper around the LS-only Verilog `usb_hid_host` core
-- (third_party/usb_hid_host_ls/rtl/usb_hid_host.v — nand2mario 2023
-- predecessor to the m1nl dual-speed fork; LS-only at 12 MHz, no
-- internal prescaler), via the target-local shim
-- `usb_hid_host_shim_ls.v`.
--
-- Re-vendored 2026-05-29 after the m1nl LS path failed on two LS
-- keyboards in a row (Sanwa SKB-SL098K + TK-FCP096). The original
-- nand2mario core is proven to enumerate LS keyboards on Tang Nano
-- 20k (multiple NES-emulator projects ship with it). FS support is
-- given up by this switch — covered later if/when needed.
--
-- This wrapper:
--   - declares the Verilog shim as a VHDL component;
--   - translates the {key_modifiers, key_0..key_5} output (6-key
--     facade: the underlying core is 4KRO + 8 modifier bits; the
--     shim ties key_4/key_5 to 0) into a 256-bit `pressed` vector
--     keyed on HID Usage IDs;
--   - resynchronises that vector into the cpu_clk domain;
--   - drives the M1 kbd_matrix via the upstream hid_to_matrix module;
--   - exposes a sticky `enum_ok` flag for a board status LED.

entity usb_hid_host_wrap is
  port (
    usb_clk    : in  std_logic;          -- 12 MHz
    usb_rst_n  : in  std_logic;

    -- Split tristate USB pins. The target top owns the inout port and
    -- the conditional-assign that yosys infers as a Gowin IOBUF.
    usb_dm_i   : in  std_logic;          -- D- input level (from pad)
    usb_dp_i   : in  std_logic;          -- D+ input level (from pad)
    usb_dm_o   : out std_logic;
    usb_dp_o   : out std_logic;
    usb_oe     : out std_logic;

    -- cpu_clk-domain output: ready-to-mux 8x8 matrix
    cpu_clk    : in  std_logic;
    matrix_out : out kbd_matrix_t;

    -- Status: '1' once any keyboard report has been received.
    -- usb_clk domain — single-bit, safe to single-flop into other domains.
    enum_ok    : out std_logic
  );
end entity;

architecture rtl of usb_hid_host_wrap is

  component usb_hid_host_shim_ls
    port (
      usbclk         : in  std_logic;
      usbrst_n       : in  std_logic;
      usb_dm_i       : in  std_logic;
      usb_dp_i       : in  std_logic;
      usb_dm_o       : out std_logic;
      usb_dp_o       : out std_logic;
      usb_oe         : out std_logic;
      typ            : out std_logic_vector(1 downto 0);
      pkt_rdy        : out std_logic;
      conerr         : out std_logic;
      enum_ok        : out std_logic;
      dbg_hid_report : out std_logic_vector(63 downto 0);
      key_modifiers  : out std_logic_vector(7 downto 0);
      key_0          : out std_logic_vector(7 downto 0);
      key_1          : out std_logic_vector(7 downto 0);
      key_2          : out std_logic_vector(7 downto 0);
      key_3          : out std_logic_vector(7 downto 0);
      key_4          : out std_logic_vector(7 downto 0);
      key_5          : out std_logic_vector(7 downto 0)
    );
  end component;

  signal typ_w        : std_logic_vector(1 downto 0);
  signal report_w     : std_logic;
  signal key_mod_w    : std_logic_vector(7 downto 0);
  signal key_0_w, key_1_w, key_2_w : std_logic_vector(7 downto 0);
  signal key_3_w, key_4_w, key_5_w : std_logic_vector(7 downto 0);

  -- 256-bit pressed-keys bitmap rebuilt from the {keys, modifiers}.
  -- usb_clk domain.
  signal pressed_usb  : std_logic_vector(255 downto 0) := (others => '0');

  -- Two-flop synchronisers per kbd_matrix bit into cpu_clk domain.
  signal matrix_pre  : kbd_matrix_t := (others => (others => '0'));
  signal matrix_sync : kbd_matrix_t := (others => (others => '0'));
  signal matrix_q    : kbd_matrix_t := (others => (others => '0'));

  -- Modifier byte bits (HID standard):
  --   bit 0: LCTRL, 1: LSHIFT, 2: LALT, 3: LGUI,
  --   bit 4: RCTRL, 5: RSHIFT, 6: RALT, 7: RGUI.
  -- These map onto HID usage codes 0xE0..0xE7.
  constant MOD_BASE : integer := 16#E0#;

begin

  u_usb : usb_hid_host_shim_ls
    port map (
      usbclk         => usb_clk,
      usbrst_n       => usb_rst_n,
      usb_dm_i       => usb_dm_i,
      usb_dp_i       => usb_dp_i,
      usb_dm_o       => usb_dm_o,
      usb_dp_o       => usb_dp_o,
      usb_oe         => usb_oe,
      typ            => typ_w,
      pkt_rdy        => report_w,
      conerr         => open,
      enum_ok        => enum_ok,
      dbg_hid_report => open,
      key_modifiers  => key_mod_w,
      key_0          => key_0_w,
      key_1          => key_1_w,
      key_2          => key_2_w,
      key_3          => key_3_w,
      key_4          => key_4_w,
      key_5          => key_5_w
    );

  -- Rebuild pressed-keys vector in usb_clk domain. We only update when
  -- a fresh report arrives.
  process(usb_clk)
    variable v : std_logic_vector(255 downto 0);
  begin
    if rising_edge(usb_clk) then
      if usb_rst_n = '0' then
        pressed_usb <= (others => '0');
      elsif report_w = '1' and typ_w = "01" then  -- keyboard
        v := (others => '0');
        if to_integer(unsigned(key_0_w)) /= 0 then
          v(to_integer(unsigned(key_0_w))) := '1';
        end if;
        if to_integer(unsigned(key_1_w)) /= 0 then
          v(to_integer(unsigned(key_1_w))) := '1';
        end if;
        if to_integer(unsigned(key_2_w)) /= 0 then
          v(to_integer(unsigned(key_2_w))) := '1';
        end if;
        if to_integer(unsigned(key_3_w)) /= 0 then
          v(to_integer(unsigned(key_3_w))) := '1';
        end if;
        if to_integer(unsigned(key_4_w)) /= 0 then
          v(to_integer(unsigned(key_4_w))) := '1';
        end if;
        if to_integer(unsigned(key_5_w)) /= 0 then
          v(to_integer(unsigned(key_5_w))) := '1';
        end if;
        for i in 0 to 7 loop
          v(MOD_BASE + i) := key_mod_w(i);
        end loop;
        pressed_usb <= v;
      end if;
    end if;
  end process;

  -- Decode to matrix in usb_clk domain (combinational).
  u_decode : entity work.hid_to_matrix
    port map (
      pressed => pressed_usb,
      matrix  => matrix_pre
    );

  -- Cross-domain: two-stage synchroniser per bit. Matrix changes
  -- happen at human-scale rates (Hz), so metastability is negligible.
  process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      matrix_sync <= matrix_pre;
      matrix_q    <= matrix_sync;
    end if;
  end process;

  matrix_out <= matrix_q;
end architecture;

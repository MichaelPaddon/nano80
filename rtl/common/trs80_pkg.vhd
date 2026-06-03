library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Project-wide constants and types for the TRS-80 Model 1 emulator.
-- Anything here must be board-agnostic.
package trs80_pkg is

  -- ----------------------------------------------------------------
  -- Memory map (Model 1)
  -- ----------------------------------------------------------------
  -- 0000-2FFF  Level 2 ROM     (12 KB)
  -- 3000-37DF  unused
  -- 37E0-37FF  I/O stub        (returns 0xFF for now)
  -- 3800-3BFF  keyboard matrix (read-only, address-decoded rows)
  -- 3C00-3FFF  video RAM       (1 KB)
  -- 4000-FFFF  user RAM        (48 KB)
  constant ROM_BASE   : unsigned(15 downto 0) := x"0000";
  constant ROM_SIZE   : integer := 16#3000#;  -- 12 KB
  constant IOSTUB_LO  : unsigned(15 downto 0) := x"37E0";
  constant IOSTUB_HI  : unsigned(15 downto 0) := x"37FF";
  constant KBD_BASE   : unsigned(15 downto 0) := x"3800";
  constant KBD_SIZE   : integer := 16#0400#;  -- 1 KB window (mirrors)
  constant VRAM_BASE  : unsigned(15 downto 0) := x"3C00";
  constant VRAM_SIZE  : integer := 16#0400#;  -- 1 KB
  constant RAM_BASE   : unsigned(15 downto 0) := x"4000";
  constant RAM_SIZE   : integer := 16#C000#;  -- 48 KB

  -- ----------------------------------------------------------------
  -- Z80 timing
  -- ----------------------------------------------------------------
  -- Real Model 1: 10.6445 MHz / 6 = 1.77408 MHz.
  -- We derive cpu_clk by clock enable from a faster system clock so we
  -- can use a PLL output as the source. The actual divider value lives
  -- in the target wrapper.
  constant CPU_CLK_HZ : integer := 1_774_080;

  -- ----------------------------------------------------------------
  -- Video timing (TRS-80 native)
  -- ----------------------------------------------------------------
  constant TEXT_COLS  : integer := 64;
  constant TEXT_ROWS  : integer := 16;
  constant CELL_W     : integer := 6;   -- pixels per char cell, horizontal
  constant CELL_H     : integer := 12;  -- pixels per char cell, vertical
  constant NATIVE_W   : integer := TEXT_COLS * CELL_W;   -- 384
  constant NATIVE_H   : integer := TEXT_ROWS * CELL_H;   -- 192

  -- HDMI active area (1280x720) and 3x integer upscale of the TRS-80 image
  constant ACTIVE_W   : integer := 1280;
  constant ACTIVE_H   : integer := 720;
  constant SCALE      : integer := 3;
  constant SCALED_W   : integer := NATIVE_W * SCALE;     -- 1152
  constant SCALED_H   : integer := NATIVE_H * SCALE;     -- 576
  constant BORDER_L   : integer := (ACTIVE_W - SCALED_W) / 2;  -- 64
  constant BORDER_T   : integer := (ACTIVE_H - SCALED_H) / 2;  -- 72

  -- ----------------------------------------------------------------
  -- Keyboard matrix
  -- ----------------------------------------------------------------
  -- 8 rows x 8 cols. The CPU reads OR of rows selected by A0-A7.
  subtype kbd_row_t   is std_logic_vector(7 downto 0);
  type    kbd_matrix_t is array (0 to 7) of kbd_row_t;

  -- ----------------------------------------------------------------
  -- Audio
  -- ----------------------------------------------------------------
  constant AUDIO_SR_HZ : integer := 48_000;
  constant AUDIO_BITS  : integer := 16;

  -- ----------------------------------------------------------------
  -- Z80 bus helpers
  -- ----------------------------------------------------------------
  function in_range(addr : unsigned(15 downto 0);
                    base : unsigned(15 downto 0);
                    size : integer) return boolean;

end package trs80_pkg;

package body trs80_pkg is

  -- Use 17-bit arithmetic to avoid 16-bit overflow when (base + size)
  -- equals 0x10000. The previous version computed base + size in 16
  -- bits, which wrapped to 0 for the 48 KB user RAM at 0x4000-0xFFFF,
  -- silently breaking the read mux and write enable for that region.
  function in_range(addr : unsigned(15 downto 0);
                    base : unsigned(15 downto 0);
                    size : integer) return boolean is
    variable endp : unsigned(16 downto 0);
  begin
    endp := resize(base, 17) + to_unsigned(size, 17);
    return addr >= base and resize(addr, 17) < endp;
  end function;

end package body trs80_pkg;

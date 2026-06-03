library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- HID keyboard report → TRS-80 Model 1 8x8 matrix.
--
-- Input:  pressed(255 downto 0), a one-hot bitmap indexed by HID usage
--         code (HID Keyboard/Keypad Page 0x07). Built upstream from
--         the USB HID report bytes (keys array + modifier byte
--         mapped onto the corresponding shift/ctrl usage codes).
-- Output: 8 rows of 8 bits, matching the M1 keyboard wiring at
--         0x3800-0x3BFF.
--
-- Pure combinational. Caller registers the output in the cpu_clk
-- domain before feeding kbd_matrix.
--
-- Matrix layout (D7..D0 per row), per the TRS-80 Model 1 ROM source:
--   Row 0 (A0): G  F  E  D  C  B  A  @
--   Row 1 (A1): O  N  M  L  K  J  I  H
--   Row 2 (A2): W  V  U  T  S  R  Q  P
--   Row 3 (A3): -- -- -- -- -- Z  Y  X
--   Row 4 (A4): 7  6  5  4  3  2  1  0
--   Row 5 (A5): /  .  -  ,  ;  :  9  8
--   Row 6 (A6): SP RT LT DN UP BRK CLR ENT
--   Row 7 (A7): -- -- -- -- -- -- -- SHIFT

entity hid_to_matrix is
  port (
    pressed : in  std_logic_vector(255 downto 0);
    matrix  : out kbd_matrix_t
  );
end entity;

architecture rtl of hid_to_matrix is

  -- HID usage codes we care about (HID Usage Page 0x07)
  constant HID_A      : integer := 16#04#;
  constant HID_Z      : integer := 16#1D#;
  constant HID_1      : integer := 16#1E#;
  constant HID_0      : integer := 16#27#;
  constant HID_ENTER  : integer := 16#28#;
  constant HID_ESC    : integer := 16#29#;  -- → BREAK
  constant HID_BKSP   : integer := 16#2A#;  -- → LEFT (also CLEAR if Shift)
  constant HID_TAB    : integer := 16#2B#;
  constant HID_SPACE  : integer := 16#2C#;
  constant HID_MINUS  : integer := 16#2D#;
  constant HID_EQUAL  : integer := 16#2E#;
  constant HID_LBRK   : integer := 16#2F#;
  constant HID_RBRK   : integer := 16#30#;
  constant HID_BSLASH : integer := 16#31#;
  constant HID_SEMI   : integer := 16#33#;
  constant HID_QUOTE  : integer := 16#34#;
  constant HID_GRAVE  : integer := 16#35#;
  constant HID_COMMA  : integer := 16#36#;
  constant HID_DOT    : integer := 16#37#;
  constant HID_SLASH  : integer := 16#38#;
  constant HID_DEL    : integer := 16#4C#;  -- → CLEAR (forward-delete key)
  constant HID_RIGHT  : integer := 16#4F#;
  constant HID_LEFT   : integer := 16#50#;
  constant HID_DOWN   : integer := 16#51#;
  constant HID_UP     : integer := 16#52#;
  constant HID_LSHIFT : integer := 16#E1#;
  constant HID_RSHIFT : integer := 16#E5#;

  -- `impure` because it reads `pressed`, a signal not in its parameter list.
  impure function k(code : integer) return std_logic is
  begin
    return pressed(code);
  end function;

begin

  -- Row 0: G F E D C B A @     (codes 04..0A are A..G; @ via HID 0x2F)
  -- HID 0x2F is "US `[{`" and "JIS `@``", a layout difference. On the
  -- TRS-80 M1, `@` is its own key (no Shift+2 path: M1 Shift+2 = `"`).
  -- Mapping HID 0x2F → M1 `@` makes JIS keyboards type `@` natively
  -- and gives US keyboards a working `@` via their `[` key (US `[` has
  -- no M1 equivalent anyway, so the displaced `[` is no regression).
  matrix(0)(0) <= k(HID_LBRK);           -- @
  matrix(0)(1) <= k(HID_A);
  matrix(0)(2) <= k(HID_A + 1);          -- B
  matrix(0)(3) <= k(HID_A + 2);          -- C
  matrix(0)(4) <= k(HID_A + 3);          -- D
  matrix(0)(5) <= k(HID_A + 4);          -- E
  matrix(0)(6) <= k(HID_A + 5);          -- F
  matrix(0)(7) <= k(HID_A + 6);          -- G

  -- Row 1: O N M L K J I H
  matrix(1)(0) <= k(HID_A + 7);          -- H
  matrix(1)(1) <= k(HID_A + 8);          -- I
  matrix(1)(2) <= k(HID_A + 9);          -- J
  matrix(1)(3) <= k(HID_A + 10);         -- K
  matrix(1)(4) <= k(HID_A + 11);         -- L
  matrix(1)(5) <= k(HID_A + 12);         -- M
  matrix(1)(6) <= k(HID_A + 13);         -- N
  matrix(1)(7) <= k(HID_A + 14);         -- O

  -- Row 2: W V U T S R Q P
  matrix(2)(0) <= k(HID_A + 15);         -- P
  matrix(2)(1) <= k(HID_A + 16);         -- Q
  matrix(2)(2) <= k(HID_A + 17);         -- R
  matrix(2)(3) <= k(HID_A + 18);         -- S
  matrix(2)(4) <= k(HID_A + 19);         -- T
  matrix(2)(5) <= k(HID_A + 20);         -- U
  matrix(2)(6) <= k(HID_A + 21);         -- V
  matrix(2)(7) <= k(HID_A + 22);         -- W

  -- Row 3: -- -- -- -- -- Z Y X
  matrix(3)(0) <= k(HID_A + 23);         -- X
  matrix(3)(1) <= k(HID_A + 24);         -- Y
  matrix(3)(2) <= k(HID_Z);              -- Z
  matrix(3)(3) <= '0';
  matrix(3)(4) <= '0';
  matrix(3)(5) <= '0';
  matrix(3)(6) <= '0';
  matrix(3)(7) <= '0';

  -- Row 4: 7 6 5 4 3 2 1 0
  matrix(4)(0) <= k(HID_0);
  matrix(4)(1) <= k(HID_1);
  matrix(4)(2) <= k(HID_1 + 1);          -- 2
  matrix(4)(3) <= k(HID_1 + 2);          -- 3
  matrix(4)(4) <= k(HID_1 + 3);          -- 4
  matrix(4)(5) <= k(HID_1 + 4);          -- 5
  matrix(4)(6) <= k(HID_1 + 5);          -- 6
  matrix(4)(7) <= k(HID_1 + 6);          -- 7
  -- 8, 9 fall on row 5 below

  -- Row 5: / . - , ; : 9 8
  matrix(5)(0) <= k(HID_1 + 7);          -- 8
  matrix(5)(1) <= k(HID_1 + 8);          -- 9
  -- M1 has `;` and `:` as separate keys (matrix bits, no shift involved
  -- on the M1 side). To produce `;`/`+` and `:`/`*` correctly we must
  -- light exactly one of the two bits per HID key, not both.
  -- Row 5 bit positions per the M1 ROM scan: D2 = `:`, D3 = `;`.
  --   HID 0x33 SEMI  = US `;:`, JIS `;+`  → M1 `;` D3 (Shift gives `+`)
  --   HID 0x34 QUOTE = US `'"`, JIS `:*`  → M1 `:` D2 (Shift gives `*`)
  -- On JIS this matches the keycaps literally. On US, the `'"` key
  -- types `:` on M1 — M1 has no apostrophe key, so the displaced
  -- US-`'` is not a regression.
  matrix(5)(2) <= k(HID_QUOTE);          -- :  (Shift+: = M1 `*`)
  matrix(5)(3) <= k(HID_SEMI);           -- ;  (Shift+; = M1 `+`)
  matrix(5)(4) <= k(HID_COMMA);
  matrix(5)(5) <= k(HID_MINUS);
  matrix(5)(6) <= k(HID_DOT);
  matrix(5)(7) <= k(HID_SLASH);

  -- Row 6: SP RIGHT LEFT DOWN UP BREAK CLEAR ENTER
  matrix(6)(0) <= k(HID_ENTER);
  matrix(6)(1) <= k(HID_DEL);            -- CLEAR
  matrix(6)(2) <= k(HID_ESC);            -- BREAK
  matrix(6)(3) <= k(HID_UP);
  matrix(6)(4) <= k(HID_DOWN);
  matrix(6)(5) <= k(HID_LEFT) or k(HID_BKSP);  -- ← also via Backspace
  matrix(6)(6) <= k(HID_RIGHT);
  matrix(6)(7) <= k(HID_SPACE);

  -- Row 7: SHIFT (bit 0 — either physical shift)
  matrix(7)(0) <= k(HID_LSHIFT) or k(HID_RSHIFT);
  matrix(7)(1) <= '0';
  matrix(7)(2) <= '0';
  matrix(7)(3) <= '0';
  matrix(7)(4) <= '0';
  matrix(7)(5) <= '0';
  matrix(7)(6) <= '0';
  matrix(7)(7) <= '0';

end architecture;

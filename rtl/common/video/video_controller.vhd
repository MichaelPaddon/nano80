library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- Pixel-clock-domain TRS-80 scanout to a 1280x720 active region.
-- Centered 3x integer scaling of the native 384x192 image.
-- Outside the scaled image: black border.
--
-- Pipeline (3-cycle total from x_in to pixel out):
--   stage 0:  counters track (text_col, dot_x, text_row, cell_line)
--             combinationally from x_in/y_in via div/mod-by-3,6,12.
--   stage 0r: register the stage-0 results. vram_addr is driven from
--             the *registered* counters, not the combinational ones —
--             see the long comment further down for why.
--   stage 1:  VRAM read result lands; combinational char_addr feeds
--             char-ROM read.
--   stage 2:  char-ROM read result lands; pixel-select emits RGB.
--
-- The VRAM and char ROM are dual-port BRAMs with synchronous read;
-- each read costs one cycle of latency. de/hsync/vsync are held
-- through the same 3-stage pipeline so output aligns with the RGB.

entity video_controller is
  port (
    pix_clk    : in  std_logic;
    rst_n      : in  std_logic;

    -- From timing_gen
    de_in      : in  std_logic;
    hsync_in   : in  std_logic;
    vsync_in   : in  std_logic;
    x_in       : in  unsigned(11 downto 0);
    y_in       : in  unsigned(11 downto 0);

    -- 32/64-col mode select (port $FF D3, latched by trs80_top).
    -- 0 = 64-col normal; 1 = 32-col wide. Treated as already in this
    -- module's pix_clk domain (sys_clk == pix_clk in the tn20k build).
    wide_mode_in : in std_logic;

    -- VRAM read port (in pix_clk domain — port B of dp_ram)
    vram_addr  : out unsigned(9 downto 0);
    vram_data  : in  std_logic_vector(7 downto 0);

    -- Char ROM read port
    char_addr  : out unsigned(10 downto 0);
    char_data  : in  std_logic_vector(7 downto 0);

    -- RGB output (aligned with hsync_out/vsync_out/de_out)
    r_out      : out std_logic_vector(7 downto 0);
    g_out      : out std_logic_vector(7 downto 0);
    b_out      : out std_logic_vector(7 downto 0);
    hsync_out  : out std_logic;
    vsync_out  : out std_logic;
    de_out     : out std_logic
  );
end entity;

architecture rtl of video_controller is
  -- Stage-0 image-window flags
  signal in_image_h   : std_logic;
  signal in_image_v   : std_logic;

  -- Counter-based X-axis position (dot_x and text_col). Replaces the
  -- old `scaled_x mod 6` / `scaled_x / 6` combinational dividers,
  -- which yosys+ghdl-plugin synthesised into a wide reducer that
  -- returned deterministically wrong values at rare bit-transitions
  -- of scaled_x — verified via the Diag 4 test rig in
  -- nano80_tn20k.vhd, where a synthetic char-ROM with no rom_charset
  -- dependency still showed vertical-line pixel artifacts inside
  -- every rendered cell. Counter ticks once per native pixel
  -- (every 3 pix_clks in 64-col mode, every 6 in wide mode),
  -- resetting at line start.
  signal pix_phase_q  : unsigned(1 downto 0) := (others => '0');  -- 0..2 within /3 native scale
  signal wide_phase_q : std_logic := '0';                         -- 0..1 extra /2 in wide mode
  signal dot_x_cnt    : unsigned(2 downto 0) := (others => '0');  -- 0..5
  signal text_col_cnt : unsigned(5 downto 0) := (others => '0');  -- 0..63

  -- Counter-based Y-axis position (cell_line and text_row). Same
  -- rationale as the X counter — replaces `native_y mod 12` /
  -- `native_y / 12` to avoid the wide-mod synthesis trap (also
  -- removes the `img_y / 3` and `img_x / 3` divides, which were the
  -- last wide non-power-of-2 dividers in this module). Counter ticks
  -- once per /3-vertical native pixel, detected via de_in falling
  -- inside in_image_v.
  signal de_in_prev      : std_logic := '0';
  signal in_image_v_prev : std_logic := '0';
  signal line_end_q      : std_logic;
  signal frame_init_q    : std_logic;
  signal line_phase_q    : unsigned(1 downto 0) := (others => '0');  -- 0..2 within /3 vertical scale
  signal cell_line_cnt   : unsigned(3 downto 0) := (others => '0');  -- 0..11
  signal text_row_cnt    : unsigned(3 downto 0) := (others => '0');  -- 0..15

  signal vram_col_s0  : unsigned(5 downto 0);  -- VRAM column derived from text_col_cnt
  signal text_row_s0  : unsigned(3 downto 0);  -- alias for text_row_cnt
  signal cell_line_s0 : unsigned(3 downto 0);  -- alias for cell_line_cnt

  -- Stage 0r: REGISTERED position / window / sync. Now that dot_x /
  -- text_col / cell_line / text_row are all sourced from dedicated
  -- counters (already registered), this stage just re-times them
  -- alongside in_image / de / hs / vs so the whole bus advances
  -- through the pipeline in lockstep.
  signal vram_col_s0r  : unsigned(5 downto 0) := (others => '0');
  signal dot_x_s0r     : unsigned(2 downto 0) := (others => '0');
  signal text_row_s0r  : unsigned(3 downto 0) := (others => '0');
  signal cell_line_s0r : unsigned(3 downto 0) := (others => '0');
  signal in_image_s0r  : std_logic := '0';
  signal de_s0r, hs_s0r, vs_s0r : std_logic := '0';

  -- Stage 1 (after VRAM read posted). Initialised so the bit-6 fixup
  -- + char_addr concat sees defined values at t=0, before timing_gen
  -- has driven its first real output.
  signal dot_x_s1     : unsigned(2 downto 0) := (others => '0');
  signal cell_line_s1 : unsigned(3 downto 0) := (others => '0');
  signal in_image_s1  : std_logic := '0';
  signal de_s1, hs_s1, vs_s1 : std_logic := '0';

  -- Stage 2 (after char ROM read posted). All of char_data, dot_x_s2,
  -- cell_line_s2, in_image_s2, de_s2, hs_s2, vs_s2 carry the same
  -- 3-cycle delay from x_in (s0r → s1 → s2 for the held signals;
  -- s0r → BRAM read → BRAM read for char_data). vram_data_s1 also
  -- carries a 3-cycle delay (s0r → BRAM read → s1 register) so it
  -- lines up perfectly with char_data — the pixel-select uses it as
  -- both the graphics-mode selector (bit 7) and the 2x3 tile-bit
  -- source. An earlier revision had a vram_data_s2 register here too
  -- and consumed *that* in the pixel-select, putting the mode
  -- selector and tile bits one cycle behind char_data; in text mode
  -- that was invisible (bit 7 always 0) but in graphics mode (e.g.
  -- Defense Command) it lit the wrong cell's bits at every cell
  -- boundary, producing 1-pixel ghosting that looked "negative"
  -- where adjacent tiles had complementary patterns.
  signal dot_x_s2     : unsigned(2 downto 0) := (others => '0');
  signal cell_line_s2 : unsigned(3 downto 0) := (others => '0');
  signal in_image_s2  : std_logic := '0';
  signal de_s2, hs_s2, vs_s2 : std_logic := '0';

  -- VRAM byte carried alongside char_data so the pixel-select stage
  -- can pick between char-ROM lookup (bit 7 = 0) and 2x3 block-
  -- graphics generation (bit 7 = 1). One register stage suffices:
  -- vram_data[K] reflects x_in[K-2] (vram_addr was registered into
  -- s0r before the BRAM read), so vram_data_s1[K] reflects x_in[K-3],
  -- matching char_data exactly.
  signal vram_data_s1 : std_logic_vector(7 downto 0) := (others => '0');

  -- Stage 3 output
  signal pixel        : std_logic;

begin
  -- Image bounding box
  in_image_h <= '1' when (x_in >= to_unsigned(BORDER_L, x_in'length)) and
                          (x_in <  to_unsigned(BORDER_L + SCALED_W, x_in'length))
                else '0';
  in_image_v <= '1' when (y_in >= to_unsigned(BORDER_T, y_in'length)) and
                          (y_in <  to_unsigned(BORDER_T + SCALED_H, y_in'length))
                else '0';

  -- Counter-based dot_x / text_col. Replaces the old combinational
  -- `scaled_x mod 6` / `scaled_x / 6` dividers (see signal-declaration
  -- comment for the deterministic-wrong-output reason). Ticks once per
  -- native pixel (one tick per 3 pix_clks in 64-col mode, per 6 pix_clks
  -- in wide mode), resetting at line start (in_image_h going low).
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if rst_n = '0' or in_image_h = '0' then
        pix_phase_q  <= (others => '0');
        wide_phase_q <= '0';
        dot_x_cnt    <= (others => '0');
        text_col_cnt <= (others => '0');
      else
        if pix_phase_q = 2 then
          pix_phase_q <= (others => '0');
          -- End of a /3 native scale group. In 64-col mode advance now;
          -- in wide mode only advance every OTHER group (extra /2).
          if wide_mode_in = '0' or wide_phase_q = '1' then
            wide_phase_q <= '0';
            if dot_x_cnt = 5 then
              dot_x_cnt    <= (others => '0');
              text_col_cnt <= text_col_cnt + 1;
            else
              dot_x_cnt <= dot_x_cnt + 1;
            end if;
          else
            wide_phase_q <= '1';
          end if;
        else
          pix_phase_q <= pix_phase_q + 1;
        end if;
      end if;
    end if;
  end process;

  -- VRAM column index = on-screen text column in normal mode; in wide
  -- mode it's (text_col << 1) so display column N comes from VRAM
  -- column 2*N — the M1's "read every other VRAM column" behaviour.
  vram_col_s0 <= text_col_cnt(4 downto 0) & '0' when wide_mode_in = '1'
                 else text_col_cnt;

  -- Y-axis counter. line_end_q pulses for one pix_clk after each
  -- active-video region inside the image; frame_init_q pulses for
  -- one pix_clk at the start of the first image scanline of each
  -- frame and resets the Y counters there.
  frame_init_q <= '1' when in_image_v = '1' and in_image_v_prev = '0' else '0';
  line_end_q   <= '1' when de_in = '0' and de_in_prev = '1' and in_image_v = '1'
                  else '0';

  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      de_in_prev      <= de_in;
      in_image_v_prev <= in_image_v;

      if rst_n = '0' or frame_init_q = '1' then
        line_phase_q  <= (others => '0');
        cell_line_cnt <= (others => '0');
        text_row_cnt  <= (others => '0');
      elsif line_end_q = '1' then
        if line_phase_q = 2 then
          line_phase_q <= (others => '0');
          if cell_line_cnt = 11 then
            cell_line_cnt <= (others => '0');
            text_row_cnt  <= text_row_cnt + 1;
          else
            cell_line_cnt <= cell_line_cnt + 1;
          end if;
        else
          line_phase_q <= line_phase_q + 1;
        end if;
      end if;
    end if;
  end process;

  text_row_s0  <= text_row_cnt;
  cell_line_s0 <= cell_line_cnt;

  -- Pipeline registers stage 0 -> 0r. All position signals are
  -- already registered upstream (dot_x_cnt / text_col_cnt /
  -- cell_line_cnt / text_row_cnt come from their own counter
  -- processes), so the s0r flops just re-time them alongside the
  -- timing-gen signals (in_image / de / hs / vs).
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      vram_col_s0r  <= vram_col_s0;
      dot_x_s0r     <= dot_x_cnt;
      text_row_s0r  <= text_row_s0;
      cell_line_s0r <= cell_line_s0;
      in_image_s0r  <= in_image_h and in_image_v;
      de_s0r        <= de_in;
      hs_s0r        <= hsync_in;
      vs_s0r        <= vsync_in;
    end if;
  end process;

  -- VRAM address: text_row * 64 + vram_col, expressed as a 4+6 bit
  -- concat (avoids unsigned * natural width quirks). Driven from the
  -- *registered* counters so the BRAM sees a clean, glitch-free
  -- address each pix_clk edge.
  vram_addr <= text_row_s0r & vram_col_s0r;

  -- Pipeline registers stage 0r -> 1
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      dot_x_s1     <= dot_x_s0r;
      cell_line_s1 <= cell_line_s0r;
      in_image_s1  <= in_image_s0r;
      de_s1        <= de_s0r;
      hs_s1        <= hs_s0r;
      vs_s1        <= vs_s0r;
      vram_data_s1 <= vram_data;
    end if;
  end process;

  -- Char ROM address: char_code * 8 + cell_line[2:0]; if cell_line >= 8,
  -- we treat the row as blank (line spacing).
  --
  -- Lowercase-mod behaviour: char_code is the VRAM byte verbatim. The
  -- stock M1 hardware drove char-ROM bit 6 with NOT(VRAM bit 5), which
  -- intentionally mapped VRAM 0x60-0x7F (lowercase ASCII) into the
  -- punctuation glyph range 0x20-0x3F so the original 7-bit char ROM
  -- without lowercase glyphs still gave a sensible picture. Our char
  -- ROM (character_set_14.bin) has true lowercase glyphs at 0x60-0x7F,
  -- so the bit-6 quirk would be actively harmful — a VRAM byte 0x61
  -- ('a') would render as the '!' glyph. We pass the VRAM byte through
  -- as-is, matching the post-mod video hardware.
  char_code_fix : block
    signal char_code : unsigned(7 downto 0);
  begin
    char_code <= unsigned(vram_data);

    -- char_addr = char_code * 8 + cell_line[2:0] expressed as a bit
    -- concat: high 8 bits = char_code, low 3 bits = cell_line[2:0].
    -- Avoids the unsigned-multiply width inference and synthesises to
    -- straight wires.
    char_addr <= char_code & cell_line_s1(2 downto 0);
  end block;

  -- Pipeline registers stage 1 -> 2
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      dot_x_s2     <= dot_x_s1;
      cell_line_s2 <= cell_line_s1;
      in_image_s2  <= in_image_s1;
      de_s2        <= de_s1;
      hs_s2        <= hs_s1;
      vs_s2        <= vs_s1;
    end if;
  end process;

  -- Pixel select. Two cases:
  --
  -- Text mode (vram_data_s1(7) = '0'):
  --   bit (5 - dot_x_s2) of char_data; lines >= 8 are inter-cell spacing.
  --
  -- Graphics mode (vram_data_s1(7) = '1'):
  --   The character cell is a 2 column × 3 row block-graphics tile.
  --   The 12-line cell splits into three 4-line rows; the 6-dot cell
  --   splits into two 3-dot columns. The six tiles map to VRAM bits:
  --       bit 0 = top-left      bit 1 = top-right
  --       bit 2 = mid-left      bit 3 = mid-right
  --       bit 4 = bot-left      bit 5 = bot-right
  --   Bits 6 and 7 are ignored as glyph data (bit 7 selects this mode
  --   in the first place; the M1 video hardware tied bit 6 to "ignored"
  --   for graphics, which is why VRAM 0x80-0xBF and 0xC0-0xFF render
  --   the same block pattern). No line spacing is applied — the full
  --   12 lines display so the bottom row's blocks reach the floor.
  process(char_data, vram_data_s1, dot_x_s2, cell_line_s2, in_image_s2)
    variable bit_idx     : integer range 0 to 7;
    variable gfx_row     : integer range 0 to 2;
    variable gfx_col     : integer range 0 to 1;
    variable gfx_bit_idx : integer range 0 to 5;
  begin
    if in_image_s2 = '0' then
      pixel <= '0';
    elsif vram_data_s1(7) = '1' then
      -- Graphics mode: split the 12-line cell into 3 rows of 4 lines
      -- and the 6-dot cell into 2 columns of 3 dots.
      if cell_line_s2 < to_unsigned(4, 4) then
        gfx_row := 0;
      elsif cell_line_s2 < to_unsigned(8, 4) then
        gfx_row := 1;
      else
        gfx_row := 2;
      end if;
      if dot_x_s2 < to_unsigned(3, 3) then
        gfx_col := 0;
      else
        gfx_col := 1;
      end if;
      gfx_bit_idx := gfx_row * 2 + gfx_col;
      pixel <= vram_data_s1(gfx_bit_idx);
    elsif cell_line_s2 < to_unsigned(8, 4) then
      bit_idx := 5 - to_integer(dot_x_s2);
      pixel <= char_data(bit_idx);
    else
      pixel <= '0';
    end if;
  end process;

  -- White-on-black; the M1 had a P4 phosphor (white-ish). Could tint
  -- amber later via a config generic.
  r_out <= (others => pixel);
  g_out <= (others => pixel);
  b_out <= (others => pixel);

  hsync_out <= hs_s2;
  vsync_out <= vs_s2;
  de_out    <= de_s2;
end architecture;

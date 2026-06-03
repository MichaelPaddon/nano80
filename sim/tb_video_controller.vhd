library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;

use work.trs80_pkg.all;

-- Video pipeline rendering test.
--
-- Wires timing_gen -> video_controller -> rgb, feeding it from a small
-- hand-coded VRAM stub (just "READY" on row 2) and the real character
-- ROM (rom_charset). Captures one frame's native-resolution pixels
-- (one sample every 3 pix_clks H, every 3rd scanline V) and writes a
-- 384x192 P3 PPM to video_frame.ppm.
--
-- Passes if at least one white pixel was emitted somewhere in the
-- TRS-80 image region (proves the char-ROM lookup + bit-6 fixup
-- actually render glyphs, not just border / black).

entity tb_video_controller is
end entity;

architecture sim of tb_video_controller is

  constant PIX_PERIOD : time := 13468 ps;  -- 74.25 MHz

  signal pix_clk : std_logic := '0';
  signal rst_n   : std_logic := '0';
  signal done    : boolean   := false;

  -- timing_gen
  signal de_in, hs_in, vs_in : std_logic;
  signal x_in, y_in          : unsigned(11 downto 0);
  signal frame_pulse         : std_logic;

  -- VRAM stub
  signal vram_addr : unsigned(9 downto 0);
  signal vram_data : std_logic_vector(7 downto 0);

  -- Char ROM
  signal char_addr : unsigned(10 downto 0);
  signal char_data : std_logic_vector(7 downto 0);

  -- Video controller output
  signal vc_r, vc_g, vc_b    : std_logic_vector(7 downto 0);
  signal vc_de, vc_hs, vc_vs : std_logic;

  -- CRT post-processor output (the actual frame that reaches HDMI).
  constant LOOK_GREEN : std_logic_vector(1 downto 0) := "01";
  signal look_mode    : std_logic_vector(1 downto 0) := LOOK_GREEN;
  signal crt_r, crt_g, crt_b : std_logic_vector(7 downto 0);

  -- Hand-coded VRAM: rows 0..15 of 64 cols each. Row 2 col 0..4 holds
  -- "READY". Rest is space (0x20). The Model 1 video hardware bit-6
  -- fixup means ASCII codes 0x20-0x5F pass through unchanged, so
  -- storing ASCII directly here matches what BASIC writes.
  type vram_t is array (0 to 1023) of std_logic_vector(7 downto 0);
  signal vram : vram_t := (others => x"20");

  -- Stats
  signal fg_pixels : integer := 0;

begin

  process
  begin
    while not done loop
      pix_clk <= '0'; wait for PIX_PERIOD / 2;
      pix_clk <= '1'; wait for PIX_PERIOD / 2;
    end loop;
    wait;
  end process;

  u_timing : entity work.timing_gen
    port map (
      pix_clk => pix_clk,
      rst_n   => rst_n,
      hsync   => hs_in,
      vsync   => vs_in,
      de      => de_in,
      x       => x_in,
      y       => y_in,
      frame   => frame_pulse
    );

  -- Sync VRAM read (matches the real dp_ram timing).
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      vram_data <= vram(to_integer(vram_addr));
    end if;
  end process;

  u_charrom : entity work.rom_charset
    port map (
      clk  => pix_clk,
      en   => '1',
      addr => char_addr,
      dout => char_data
    );

  u_video : entity work.video_controller
    port map (
      pix_clk    => pix_clk,
      rst_n      => rst_n,
      de_in      => de_in,
      hsync_in   => hs_in,
      vsync_in   => vs_in,
      x_in       => x_in,
      y_in       => y_in,
      wide_mode_in => '0',          -- normal 64-column mode
      vram_addr  => vram_addr,
      vram_data  => vram_data,
      char_addr  => char_addr,
      char_data  => char_data,
      r_out      => vc_r,
      g_out      => vc_g,
      b_out      => vc_b,
      hsync_out  => vc_hs,
      vsync_out  => vc_vs,
      de_out     => vc_de
    );

  u_crt : entity work.crt_effect
    port map (
      pix_clk   => pix_clk,
      look_mode => look_mode,
      y_in      => y_in,
      r_in      => vc_r,
      g_in      => vc_g,
      b_in      => vc_b,
      r_out     => crt_r,
      g_out     => crt_g,
      b_out     => crt_b
    );

  -- Initialize VRAM (procedural so we can write text easily).
  init : process
    procedure put_str(row, col : integer; s : string) is
    begin
      for i in s'range loop
        vram(row * 64 + col + (i - s'low)) <= std_logic_vector(
          to_unsigned(character'pos(s(i)), 8));
      end loop;
    end procedure;
  begin
    put_str(0, 0, "MEM SIZE?");
    put_str(2, 0, "READY");
    put_str(3, 0, ">_");
    wait;
  end process;

  -- Stimulus + frame capture.
  capture : process
    file pgm            : text;
    variable l          : line;
    variable r_int      : integer;
    variable g_int      : integer;
    variable b_int      : integer;
    variable have_fg    : boolean := false;
    variable col_in_line  : integer := 0;
    variable row_in_frame : integer := 0;
    variable was_de       : std_logic := '0';
    variable samples_h    : integer := 0;
    variable samples_v    : integer := 0;
  begin
    -- Reset
    rst_n <= '0';
    wait for 20 * PIX_PERIOD;
    rst_n <= '1';

    -- Skip the first partial frame and wait for the start of a fresh one.
    wait until rising_edge(pix_clk) and frame_pulse = '1';
    wait until rising_edge(pix_clk) and frame_pulse = '0';
    wait until rising_edge(pix_clk) and frame_pulse = '1';

    file_open(pgm, "video_frame.ppm", write_mode);
    write(l, string'("P3"));            writeline(pgm, l);
    write(l, string'("# nano80 video pipeline capture (native 384x192)"));
    writeline(pgm, l);
    write(l, string'("384 192"));       writeline(pgm, l);
    write(l, string'("255"));           writeline(pgm, l);

    -- Walk one full frame. The PPM is 384x192 = the native TRS-80
    -- image area only (the 1280x720 active region's BORDER_L pixel
    -- left/right margins and BORDER_T pixel top/bottom margins are
    -- skipped). Sample every 3rd pixel H, every 3rd line V inside the
    -- image region.
    sample_loop : loop
      wait until rising_edge(pix_clk);

      if vc_de = '1' then
        if was_de = '0' then
          col_in_line := 0;
        end if;

        -- Inside image area horizontally?
        if col_in_line >= BORDER_L and col_in_line < BORDER_L + SCALED_W
           and row_in_frame >= BORDER_T and row_in_frame < BORDER_T + SCALED_H then
          -- Image-relative pixel coords
          if ((col_in_line - BORDER_L) mod 3) = 0
             and ((row_in_frame - BORDER_T) mod 3) = 0 then
            r_int := to_integer(unsigned(crt_r));
            g_int := to_integer(unsigned(crt_g));
            b_int := to_integer(unsigned(crt_b));

            write(l, r_int); write(l, string'(" "));
            write(l, g_int); write(l, string'(" "));
            write(l, b_int); write(l, string'(" "));
            samples_h := samples_h + 1;

            -- Foreground in GREEN mode is (0x33, 0xCC, 0x33) = (51,204,51).
            -- Only checking g_int = 204 is enough to distinguish from
            -- black background — saves wiring a palette lookup in sim.
            if g_int = 204 then
              have_fg   := true;
              fg_pixels <= fg_pixels + 1;
            end if;

            if samples_h = 384 then
              writeline(pgm, l);
              samples_h := 0;
            end if;
          end if;
        end if;
        col_in_line := col_in_line + 1;
      else
        if was_de = '1' then
          if row_in_frame >= BORDER_T and row_in_frame < BORDER_T + SCALED_H
             and ((row_in_frame - BORDER_T) mod 3) = 0 then
            samples_v := samples_v + 1;
          end if;
          row_in_frame := row_in_frame + 1;
          if samples_v >= 192 then
            exit sample_loop;
          end if;
        end if;
      end if;
      was_de := vc_de;
    end loop;

    file_close(pgm);

    if have_fg then
      report "VIDEO TEST PASSED: green glyph pixels rendered, PPM at video_frame.ppm"
        severity note;
    else
      report "VIDEO TEST FAILED: no green foreground pixels in frame"
        severity error;
    end if;

    report "green pixel count: " & integer'image(fg_pixels) severity note;

    done <= true;
    wait for 4 * PIX_PERIOD;
    wait;
  end process;

end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- CRT look-and-feel post-processor for the nano80 video pipeline.
-- Sits between `video_controller` (binary white-on-black) and the
-- HDMI core, remapping the foreground colour according to `look_mode`
-- and (for CRT modes) dimming every 3rd display row to fake the gap
-- between TV scan lines.
--
--   look_mode 00 CLEAN — white on black, no scan lines (flat-panel)
--             01 GREEN — green-filtered CRT (classic; default)
--             10 WHITE — original M1 monochrome monitor look
--             11 AMBER — amber-phosphor terminal look
--
-- With video_controller's 3x vertical scale and BORDER_T = 72 (a
-- multiple of 3), display row offset (y mod 3) == 2 lines up with
-- the "between scan lines" row of each native pixel. We dim that
-- row by right-shifting each RGB channel by 2 (= 25 % brightness)
-- instead of blanking to 0, so the gap row stays phosphor-tinted
-- rather than turning into a hard black stripe.

entity crt_effect is
  port (
    pix_clk   : in  std_logic;
    look_mode : in  std_logic_vector(1 downto 0);
    y_in      : in  unsigned(11 downto 0);
    r_in      : in  std_logic_vector(7 downto 0);
    g_in      : in  std_logic_vector(7 downto 0);
    b_in      : in  std_logic_vector(7 downto 0);
    r_out     : out std_logic_vector(7 downto 0);
    g_out     : out std_logic_vector(7 downto 0);
    b_out     : out std_logic_vector(7 downto 0)
  );
end entity;

architecture rtl of crt_effect is

  signal pixel_active        : std_logic;
  signal fg_r, fg_g, fg_b    : std_logic_vector(7 downto 0);
  signal pre_r, pre_g, pre_b : std_logic_vector(7 downto 0);
  -- Counter-based y mod 3. Replaces `y_in mod 3` to avoid the
  -- yosys+ghdl wide-mod synthesis trap; see [[reference-yosys-mod-
  -- synth-trap]]. Counter resets to 0 whenever y_in = 0 (which
  -- happens once per frame at vcnt rollover in timing_gen) so it
  -- stays in phase with y_in, then increments on each y_in change.
  signal y_in_prev           : unsigned(11 downto 0) := (others => '0');
  signal y_mod3              : unsigned(1 downto 0) := (others => '0');
  signal dim                 : std_logic;

begin

  -- video_controller drives all three channels identically (binary
  -- 0xFF / 0x00). Checking r_in is enough; g_in / b_in are accepted
  -- for forward-compatibility with a future grayscale or hires source.
  pixel_active <= '1' when r_in /= x"00" else '0';

  with look_mode select fg_r <=
    x"FF" when "00",   -- CLEAN
    x"33" when "01",   -- GREEN
    x"FF" when "10",   -- WHITE_CRT
    x"FF" when others; -- AMBER

  with look_mode select fg_g <=
    x"FF" when "00",
    x"CC" when "01",
    x"FF" when "10",
    x"B0" when others;

  with look_mode select fg_b <=
    x"FF" when "00",
    x"33" when "01",
    x"FF" when "10",
    x"00" when others;

  pre_r <= fg_r when pixel_active = '1' else x"00";
  pre_g <= fg_g when pixel_active = '1' else x"00";
  pre_b <= fg_b when pixel_active = '1' else x"00";

  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      y_in_prev <= y_in;
      if y_in = 0 then
        y_mod3 <= (others => '0');
      elsif y_in /= y_in_prev then
        if y_mod3 = "10" then
          y_mod3 <= (others => '0');
        else
          y_mod3 <= y_mod3 + 1;
        end if;
      end if;
    end if;
  end process;

  dim <= '1' when look_mode /= "00" and y_mod3 = "10" else '0';

  -- Register the output so the long combinational path
  --   y_in (12-bit) -> mod 3 -> mux -> top-level rgb24
  -- gets a flop in the middle of it. Adds 1 pix_clk of latency in
  -- the video pipeline (invisible — the HDMI core picks up rgb on
  -- its own internal cx/cy cadence).
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if dim = '1' then
        r_out <= "00" & pre_r(7 downto 2);
        g_out <= "00" & pre_g(7 downto 2);
        b_out <= "00" & pre_b(7 downto 2);
      else
        r_out <= pre_r;
        g_out <= pre_g;
        b_out <= pre_b;
      end if;
    end if;
  end process;

end architecture;

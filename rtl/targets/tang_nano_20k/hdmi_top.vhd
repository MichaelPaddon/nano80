library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- VHDL wrapper around the SystemVerilog `hdmi` core from
-- third_party/hdmi/. Exposes a clean VHDL port surface.
--
-- The vendored core's serializer produces 3 single-ended data lines
-- plus a single-ended clock line at the TMDS bit rate (5× pix_clk on
-- the input clk_pixel_x5). The Tang Nano 20k top instantiates Gowin
-- TLVDS_OBUF on each of those 4 lines to drive the HDMI differential
-- pairs.

entity hdmi_top is
  generic (
    -- CEA-861 VIDEO_ID_CODE values:
    --   1   = 640x480p60
    --   4   = 1280x720p60
    --   16  = 1920x1080p60
    VIDEO_ID_CODE : integer := 4
  );
  port (
    pix_clk     : in  std_logic;
    pix_clk_5x  : in  std_logic;
    audio_clk   : in  std_logic;       -- 48 kHz strobe (1-cycle every 1/48k)
    rst         : in  std_logic;       -- synchronous, active-high

    -- Video pixel feed (pix_clk domain).
    -- The hdmi.sv core drives cx/cy and we render based on those. To
    -- keep our existing video_controller (which uses timing_gen), we
    -- can either:
    --   (a) replace video_controller's timing with cx/cy from hdmi.sv,
    --       or
    --   (b) drive the core directly with our rgb output, ignoring its
    --       cx/cy outputs.
    -- We go with (b) here — pix_clk timing inside the core matches
    -- ours when the VIDEO_ID_CODE is set the same.
    rgb_in      : in  std_logic_vector(23 downto 0);

    -- Audio sample feed (resampled, signed 16-bit, stereo).
    audio_l     : in  signed(15 downto 0);
    audio_r     : in  signed(15 downto 0);

    -- TMDS outputs (single-ended; differential conversion done in top).
    tmds_data   : out std_logic_vector(2 downto 0);
    tmds_clk    : out std_logic
  );
end entity;

architecture rtl of hdmi_top is

  -- Bound to hdmi_shim (see hdmi_shim.sv). The shim hard-codes the
  -- HDMI mode (720p60 + 48 kHz 16-bit audio) because slang doesn't
  -- propagate SV parameters back through to a VHDL generic; the
  -- VIDEO_ID_CODE generic on this wrapper is therefore documentary
  -- only and currently unused.
  component hdmi_shim
    port (
      clk_pixel_x5 : in  std_logic;
      clk_pixel    : in  std_logic;
      clk_audio    : in  std_logic;
      reset        : in  std_logic;
      rgb          : in  std_logic_vector(23 downto 0);
      audio_l      : in  std_logic_vector(15 downto 0);
      audio_r      : in  std_logic_vector(15 downto 0);
      tmds         : out std_logic_vector(2 downto 0);
      tmds_clock   : out std_logic
    );
  end component;

begin

  u_hdmi : hdmi_shim
    port map (
      clk_pixel_x5 => pix_clk_5x,
      clk_pixel    => pix_clk,
      clk_audio    => audio_clk,
      reset        => rst,
      rgb          => rgb_in,
      audio_l      => std_logic_vector(audio_l),
      audio_r      => std_logic_vector(audio_r),
      tmds         => tmds_data,
      tmds_clock   => tmds_clk
    );

end architecture;

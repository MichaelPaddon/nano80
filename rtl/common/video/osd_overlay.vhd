library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.trs80_pkg.all;

-- OSD overlay plane. Composites a 72-col x 24-row text grid of
-- 16x24-pixel cells (1152 x 576 px) over the active HDMI frame, in
-- the same display window the TRS-80 video uses (BORDER_L=64,
-- BORDER_T=72). When osd_enable_o is high the top-level mux picks
-- this plane in place of the M1 video.
--
-- Char source: reuses the same 8x8 char-ROM data the TRS-80 video
-- consumes (255 ASCII-ish glyphs + block graphics). The top-level
-- gives us a dedicated read port on a duplicated rom_charset so we
-- never contend with the video pipeline.
--
-- Memory map (PicoRV32 view, byte addresses inside the 0x40000 base):
--   0x000..0x6BF  text plane (1728 bytes, one byte per cell, row-major
--                 with stride 72). Per-byte writable via mem_wstrb.
--   0x800         control register (32-bit):
--                    bit  0      osd_enable   (1 = composite OSD)
--                    bits 5..4   look_mode    (00 CLEAN, 01 GREEN,
--                                              10 WHITE, 11 AMBER)
--                    bits 12..8  selected_row (0..23; the row at this
--                                              index is rendered with
--                                              the foreground/background
--                                              swapped — the menu's
--                                              "current selection" cue)
--   0x804         scratch / future reserved.
--
-- All counter-based per [[reference-yosys-mod-synth-trap]] — no wide
-- mod/div for cell or sub-pixel position derivation.

entity osd_overlay is
  port (
    -- PicoRV32 / sdram_clk domain
    pico_clk     : in  std_logic;
    pico_rst_n   : in  std_logic;
    sel          : in  std_logic;
    we           : in  std_logic;
    addr         : in  std_logic_vector(12 downto 2);
    wdata        : in  std_logic_vector(31 downto 0);
    wstrb        : in  std_logic_vector(3 downto 0);
    rdata        : out std_logic_vector(31 downto 0);

    -- pix_clk domain (HDMI scanout)
    pix_clk      : in  std_logic;
    pix_rst_n    : in  std_logic;
    x_in         : in  unsigned(11 downto 0);
    y_in         : in  unsigned(11 downto 0);

    -- Dedicated read port on a second rom_charset instance (top wires
    -- this up). Driven combinationally to the ROM addr input; data
    -- returns one pix_clk later.
    char_rom_addr : out unsigned(10 downto 0);
    char_rom_data : in  std_logic_vector(7 downto 0);

    -- Pixel output and enable to the top-level mux.
    osd_rgb_o    : out std_logic_vector(23 downto 0);
    osd_enable_o : out std_logic;

    -- Look-mode register (synced to pix_clk for crt_effect).
    look_mode_o  : out std_logic_vector(1 downto 0)
  );
end entity;

architecture rtl of osd_overlay is

  -- Cell grid: 72 cols x 24 rows, cell 16 x 24 px, window 1152 x 576
  -- centered at (BORDER_L, BORDER_T) = (64, 72). Same display area
  -- the TRS-80 video uses, so the OSD reuses the same border math.
  constant COLS       : integer := 72;
  constant ROWS       : integer := 24;
  constant CELL_W_PX  : integer := 16;
  constant CELL_H_PX  : integer := 24;
  constant WIN_W      : integer := COLS * CELL_W_PX;  -- 1152
  constant WIN_H      : integer := ROWS * CELL_H_PX;  -- 576
  constant WIN_L      : integer := BORDER_L;          -- 64
  constant WIN_R      : integer := BORDER_L + WIN_W;  -- 1216
  constant WIN_T      : integer := BORDER_T;          -- 72
  constant WIN_B      : integer := BORDER_T + WIN_H;  -- 648
  constant N_CELLS    : integer := COLS * ROWS;       -- 1728
  constant N_WORDS    : integer := (N_CELLS + 3) / 4; -- 432

  -- Text plane storage: 32-bit-wide RAM with per-byte write strobes,
  -- depth 512 (covers 2048 bytes; we use the low 1728). Each word
  -- holds 4 consecutive cells (low byte = cell N, high byte = cell N+3).
  type word_array_t is array (0 to 511) of std_logic_vector(31 downto 0);
  signal text_mem : word_array_t := (others => x"20202020"); -- ASCII space

  -- Control register (pico_clk domain).
  signal ctrl_reg : std_logic_vector(31 downto 0) := (others => '0');

  -- Decoded fields from ctrl_reg (combinational).
  signal osd_enable_pico  : std_logic;
  signal look_mode_pico   : std_logic_vector(1 downto 0);
  signal selected_row_pico: unsigned(4 downto 0);

  -- Synchronizers into pix_clk for the render side.
  signal osd_enable_sync  : std_logic_vector(1 downto 0) := "00";
  signal selected_row_s   : unsigned(4 downto 0);
  signal selected_row_sx  : unsigned(4 downto 0) := (others => '0');
  signal selected_row_sy  : unsigned(4 downto 0) := (others => '0');

  signal look_mode_s      : std_logic_vector(1 downto 0);
  signal look_mode_sx     : std_logic_vector(1 downto 0) := (others => '0');
  signal look_mode_sy     : std_logic_vector(1 downto 0) := (others => '0');

  -- Position pipeline (pix_clk domain, counter-based — NO mod/div).
  --
  -- Stage P0: x_in / y_in arrive; we maintain cell_col, sub_x,
  -- cell_row, sub_y, plus a running row_base = cell_row * 72 so the
  -- text-byte index can be formed without a multiplier. sub_y has a
  -- companion char_line counter (0..7) that ticks every 3 sub_y
  -- advances (3x vertical scale of 8-line glyph).
  signal in_win_h     : std_logic;
  signal in_win_v     : std_logic;
  signal in_win_h_d   : std_logic := '0';
  signal in_win_v_d   : std_logic := '0';
  signal line_active  : std_logic;        -- in_win_h registered
  signal line_start_p : std_logic;        -- rising edge of in_win_h
  signal frame_start_p: std_logic;        -- rising edge of in_win_v

  signal sub_x_cnt     : unsigned(3 downto 0) := (others => '0');  -- 0..15
  signal cell_col      : unsigned(6 downto 0) := (others => '0');  -- 0..71

  signal sub_y_cnt     : unsigned(4 downto 0) := (others => '0');  -- 0..23
  signal sub_y_phase3  : unsigned(1 downto 0) := (others => '0');  -- 0..2 within /3 scale
  signal char_line     : unsigned(2 downto 0) := (others => '0');  -- 0..7 (glyph row)
  signal cell_row      : unsigned(4 downto 0) := (others => '0');  -- 0..23
  signal row_base      : unsigned(10 downto 0) := (others => '0'); -- cell_row * 72

  -- Stage P1: text-plane read launched.
  signal cell_idx_s0   : unsigned(10 downto 0);
  signal word_addr_s0  : unsigned(8 downto 0);
  signal byte_in_word_s0 : unsigned(1 downto 0);

  signal byte_in_word_s1 : unsigned(1 downto 0) := (others => '0');
  signal char_line_s1    : unsigned(2 downto 0) := (others => '0');
  signal sub_x_s1        : unsigned(3 downto 0) := (others => '0');
  signal cell_row_s1     : unsigned(4 downto 0) := (others => '0');
  signal in_win_s1       : std_logic := '0';
  signal text_word_s1    : std_logic_vector(31 downto 0) := (others => '0');

  -- Stage P2: char-ROM read launched (char_rom_addr driven here).
  signal char_byte_s2    : std_logic_vector(7 downto 0) := (others => '0');
  signal sub_x_s2        : unsigned(3 downto 0) := (others => '0');
  signal cell_row_s2     : unsigned(4 downto 0) := (others => '0');
  signal in_win_s2       : std_logic := '0';

  -- Stage P3: ROM byte present (char_rom_data is registered on the
  -- ROM's clock). One more flop to align sub_x / row / window flag.
  signal char_byte_s3    : std_logic_vector(7 downto 0) := (others => '0');
  signal sub_x_s3        : unsigned(3 downto 0) := (others => '0');
  signal cell_row_s3     : unsigned(4 downto 0) := (others => '0');
  signal in_win_s3       : std_logic := '0';

  signal pixel_on        : std_logic;

begin

  -- ---------------------------------------------------------------
  -- mmio side (PicoRV32 / pico_clk). One BSRAM with port A doing
  -- per-byte writes + synchronous read; rdata is the registered output
  -- of a mux between the BRAM read and the control register. picorv_bus
  -- delays mem_ready by one cycle for OSD reads (osd_phase) so the
  -- bus mux sees a settled value.
  -- ---------------------------------------------------------------
  process(pico_clk)
    variable widx : integer range 0 to 511;
  begin
    if rising_edge(pico_clk) then
      if pico_rst_n = '0' then
        ctrl_reg <= (others => '0');
        rdata    <= (others => '0');
      else
        widx := to_integer(unsigned(addr(10 downto 2)));

        -- Text-plane write: per-byte strobed (BSRAM port-A write).
        if sel = '1' and we = '1' and addr(12 downto 11) = "00" then
          if wstrb(0) = '1' then text_mem(widx)( 7 downto  0) <= wdata( 7 downto  0); end if;
          if wstrb(1) = '1' then text_mem(widx)(15 downto  8) <= wdata(15 downto  8); end if;
          if wstrb(2) = '1' then text_mem(widx)(23 downto 16) <= wdata(23 downto 16); end if;
          if wstrb(3) = '1' then text_mem(widx)(31 downto 24) <= wdata(31 downto 24); end if;
        end if;

        -- Control-register write (sub-addr 0x800 only).
        if sel = '1' and we = '1' and addr(12 downto 11) = "01"
           and addr(10 downto 2) = "000000000" then
          if wstrb(0) = '1' then ctrl_reg( 7 downto  0) <= wdata( 7 downto  0); end if;
          if wstrb(1) = '1' then ctrl_reg(15 downto  8) <= wdata(15 downto  8); end if;
          if wstrb(2) = '1' then ctrl_reg(23 downto 16) <= wdata(23 downto 16); end if;
          if wstrb(3) = '1' then ctrl_reg(31 downto 24) <= wdata(31 downto 24); end if;
        end if;

        -- Synchronous read path. Posted unconditionally so the BRAM
        -- read happens in the same process — this is what lets yosys
        -- map text_mem to a Gowin BSRAM (one port doing R+W on
        -- pico_clk, the other port — below — doing R on pix_clk).
        if addr(12 downto 11) = "00" then
          rdata <= text_mem(widx);
        elsif addr(12 downto 11) = "01" and addr(10 downto 2) = "000000000" then
          rdata <= ctrl_reg;
        else
          rdata <= (others => '0');
        end if;
      end if;
    end if;
  end process;

  osd_enable_pico   <= ctrl_reg(0);
  look_mode_pico    <= ctrl_reg(5 downto 4);
  selected_row_pico <= unsigned(ctrl_reg(12 downto 8));

  -- ---------------------------------------------------------------
  -- Clock-domain crossing of small control bits into pix_clk.
  -- 2-flop synchronisers; OK for slowly-changing config.
  -- ---------------------------------------------------------------
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      osd_enable_sync <= osd_enable_sync(0) & osd_enable_pico;
      selected_row_sx <= selected_row_pico;
      selected_row_sy <= selected_row_sx;
      look_mode_sx    <= look_mode_pico;
      look_mode_sy    <= look_mode_sx;
    end if;
  end process;
  osd_enable_o <= osd_enable_sync(1);
  selected_row_s <= selected_row_sy;
  look_mode_s    <= look_mode_sy;
  look_mode_o    <= look_mode_s;

  -- ---------------------------------------------------------------
  -- pix_clk render pipeline
  -- ---------------------------------------------------------------
  in_win_h <= '1' when (x_in >= to_unsigned(WIN_L, x_in'length)) and
                       (x_in <  to_unsigned(WIN_R, x_in'length))
              else '0';
  in_win_v <= '1' when (y_in >= to_unsigned(WIN_T, y_in'length)) and
                       (y_in <  to_unsigned(WIN_B, y_in'length))
              else '0';

  -- Rising-edge pulses derived from in_win_h / in_win_v.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      in_win_h_d <= in_win_h;
      in_win_v_d <= in_win_v;
    end if;
  end process;
  line_start_p  <= in_win_h and not in_win_h_d;
  frame_start_p <= in_win_v and not in_win_v_d;
  line_active   <= in_win_h_d;

  -- X-axis counters: sub_x ticks every pix_clk inside the window;
  -- wraps at 15->0 and advances cell_col. Both reset to 0 on line
  -- start (the cycle before active video begins).
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pix_rst_n = '0' or line_start_p = '1' or in_win_h = '0' then
        sub_x_cnt <= (others => '0');
        cell_col  <= (others => '0');
      else
        if sub_x_cnt = CELL_W_PX - 1 then
          sub_x_cnt <= (others => '0');
          if cell_col = COLS - 1 then
            cell_col <= cell_col;   -- saturate; shouldn't reach in active region
          else
            cell_col <= cell_col + 1;
          end if;
        else
          sub_x_cnt <= sub_x_cnt + 1;
        end if;
      end if;
    end if;
  end process;

  -- Y-axis counters. sub_y ticks once per scanline inside the window;
  -- wraps at 23->0 and advances cell_row. char_line = sub_y / 3 — done
  -- via the sub_y_phase3 counter and an explicit /3 step to avoid the
  -- yosys+ghdl wide-mod synthesis trap. row_base = cell_row * 72,
  -- maintained as a running add so we never need a multiplier.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      if pix_rst_n = '0' or frame_start_p = '1' or in_win_v = '0' then
        sub_y_cnt    <= (others => '0');
        sub_y_phase3 <= (others => '0');
        char_line    <= (others => '0');
        cell_row     <= (others => '0');
        row_base     <= (others => '0');
      elsif line_start_p = '1' then
        -- Advance the vertical counters once per scanline of active video.
        if sub_y_cnt = CELL_H_PX - 1 then
          sub_y_cnt    <= (others => '0');
          sub_y_phase3 <= (others => '0');
          char_line    <= (others => '0');
          if cell_row = ROWS - 1 then
            cell_row <= cell_row;
            row_base <= row_base;
          else
            cell_row <= cell_row + 1;
            row_base <= row_base + to_unsigned(COLS, row_base'length);
          end if;
        else
          sub_y_cnt <= sub_y_cnt + 1;
          if sub_y_phase3 = 2 then
            sub_y_phase3 <= (others => '0');
            if char_line = 7 then
              char_line <= char_line;
            else
              char_line <= char_line + 1;
            end if;
          else
            sub_y_phase3 <= sub_y_phase3 + 1;
          end if;
        end if;
      end if;
    end if;
  end process;

  -- Stage 0 -> 1: form cell_idx = row_base + cell_col, then word
  -- address (idx >> 2) and byte-in-word (idx & 3). Capture text_word
  -- on the next pix_clk so the BRAM read settles.
  cell_idx_s0     <= row_base + resize(cell_col, row_base'length);
  word_addr_s0    <= cell_idx_s0(10 downto 2);
  byte_in_word_s0 <= cell_idx_s0(1 downto 0);

  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      text_word_s1    <= text_mem(to_integer(word_addr_s0));
      byte_in_word_s1 <= byte_in_word_s0;
      char_line_s1    <= char_line;
      sub_x_s1        <= sub_x_cnt;
      cell_row_s1     <= cell_row;
      in_win_s1       <= line_active and in_win_v;
    end if;
  end process;

  -- Stage 1 -> 2: pick the right byte out of the 4-cell word; drive
  -- char_rom_addr combinationally so the ROM read launches this cycle
  -- and returns next cycle (matches our s2 stage).
  process(byte_in_word_s1, text_word_s1, char_line_s1)
    variable char_byte_v : std_logic_vector(7 downto 0);
  begin
    case byte_in_word_s1 is
      when "00"   => char_byte_v := text_word_s1( 7 downto  0);
      when "01"   => char_byte_v := text_word_s1(15 downto  8);
      when "10"   => char_byte_v := text_word_s1(23 downto 16);
      when others => char_byte_v := text_word_s1(31 downto 24);
    end case;
    char_rom_addr <= unsigned(char_byte_v) & char_line_s1;
  end process;

  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      sub_x_s2     <= sub_x_s1;
      cell_row_s2  <= cell_row_s1;
      in_win_s2    <= in_win_s1;
    end if;
  end process;

  -- Stage 2 -> 3: char_rom_data arrives this cycle; capture it and the
  -- remaining position signals.
  process(pix_clk)
  begin
    if rising_edge(pix_clk) then
      char_byte_s3 <= char_rom_data;
      sub_x_s3     <= sub_x_s2;
      cell_row_s3  <= cell_row_s2;
      in_win_s3    <= in_win_s2;
    end if;
  end process;

  -- Pixel select: 2x horizontal scaling of an 8-pixel glyph row.
  -- sub_x in 0..15 -> glyph bit (7 - sub_x[3:1]).
  process(in_win_s3, sub_x_s3, char_byte_s3)
    variable bit_idx : integer range 0 to 7;
  begin
    if in_win_s3 = '0' then
      pixel_on <= '0';
    else
      bit_idx := 7 - to_integer(sub_x_s3(3 downto 1));
      pixel_on <= char_byte_s3(bit_idx);
    end if;
  end process;

  -- RGB output. Selected-row inversion swaps foreground/background
  -- so the highlighted row reads as black-on-white. Outside the OSD
  -- window we emit black so the top-level mux can paint a clean frame.
  process(pixel_on, cell_row_s3, selected_row_s, in_win_s3)
    variable invert : std_logic;
    variable lit    : std_logic;
  begin
    invert := '0';
    if in_win_s3 = '1' and cell_row_s3 = selected_row_s then
      invert := '1';
    end if;
    lit := pixel_on xor invert;
    if in_win_s3 = '0' then
      osd_rgb_o <= (others => '0');
    elsif lit = '1' then
      osd_rgb_o <= x"FFFFFF";
    else
      osd_rgb_o <= x"000000";
    end if;
  end process;

end architecture;

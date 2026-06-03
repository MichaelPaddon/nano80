library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- 32-entry asynchronous byte FIFO used as the mailbox between the
-- PicoRV32 firmware (write side, sdram_clk = 48 MHz) and the
-- cas_drive transport (read side, sys_clk = pix_clk = 74.25 MHz).
--
-- Uses gray-coded pointers across the clock domain crossing so the
-- empty / full flags are glitch-free. Storage is a 32x8 array — small
-- enough that yosys / Gowin will infer LUT RAM, no BSRAM tile spent.
--
-- The 32-entry depth gives ~16 ms of headroom for the firmware to
-- service: each cassette bit is 2 ms, each byte is 8 bits = 16 ms,
-- so 32 bytes ≈ 0.5 s. Firmware just has to refill at least every
-- half-second, which the FatFs read loop trivially keeps up with.

entity cas_fifo is
  generic (
    DEPTH_LOG2 : integer := 5    -- 32 entries
  );
  port (
    -- Write side (PicoRV32 / sdram_clk domain)
    wr_clk     : in  std_logic;
    wr_rst_n   : in  std_logic;
    wr_data    : in  std_logic_vector(7 downto 0);
    wr_push    : in  std_logic;
    wr_full    : out std_logic;

    -- Read side (Z80 / sys_clk domain)
    rd_clk     : in  std_logic;
    rd_rst_n   : in  std_logic;
    rd_data    : out std_logic_vector(7 downto 0);
    rd_pop     : in  std_logic;
    rd_empty   : out std_logic
  );
end entity;

architecture rtl of cas_fifo is

  constant DEPTH : integer := 2 ** DEPTH_LOG2;

  type mem_t is array (0 to DEPTH - 1) of std_logic_vector(7 downto 0);
  signal mem : mem_t := (others => (others => '0'));

  -- Binary pointers, DEPTH_LOG2+1 bits so the MSB lets us tell apart
  -- "full" from "empty" (same low bits but different MSB).
  signal wr_ptr_bin : unsigned(DEPTH_LOG2 downto 0) := (others => '0');
  signal rd_ptr_bin : unsigned(DEPTH_LOG2 downto 0) := (others => '0');

  -- Gray-coded copies, ready to cross the CDC.
  signal wr_ptr_gray : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');
  signal rd_ptr_gray : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');

  -- Synchronizer stages (two flops on each side).
  signal rd_ptr_gray_w1 : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');
  signal rd_ptr_gray_w2 : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');
  signal wr_ptr_gray_r1 : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');
  signal wr_ptr_gray_r2 : std_logic_vector(DEPTH_LOG2 downto 0) := (others => '0');

  function bin_to_gray (b : unsigned) return std_logic_vector is
  begin
    return std_logic_vector(b xor ('0' & b(b'high downto 1)));
  end function;

  signal wr_ptr_next : unsigned(DEPTH_LOG2 downto 0);

begin

  -- Write side ----------------------------------------------------
  wr_ptr_next <= wr_ptr_bin + 1;

  process(wr_clk)
  begin
    if rising_edge(wr_clk) then
      if wr_rst_n = '0' then
        wr_ptr_bin  <= (others => '0');
        wr_ptr_gray <= (others => '0');
      else
        if wr_push = '1' and wr_full = '0' then
          mem(to_integer(wr_ptr_bin(DEPTH_LOG2 - 1 downto 0))) <= wr_data;
          wr_ptr_bin  <= wr_ptr_next;
          wr_ptr_gray <= bin_to_gray(wr_ptr_next);
        end if;
        rd_ptr_gray_w1 <= rd_ptr_gray;
        rd_ptr_gray_w2 <= rd_ptr_gray_w1;
      end if;
    end if;
  end process;

  -- Full when the gray-coded next-wr-ptr matches gray-rd-ptr with the
  -- top bit flipped — classic async-FIFO trick.
  wr_full <= '1' when bin_to_gray(wr_ptr_next) =
                      (not rd_ptr_gray_w2(DEPTH_LOG2)
                       & not rd_ptr_gray_w2(DEPTH_LOG2 - 1)
                       & rd_ptr_gray_w2(DEPTH_LOG2 - 2 downto 0))
             else '0';

  -- Read side -----------------------------------------------------
  process(rd_clk)
  begin
    if rising_edge(rd_clk) then
      if rd_rst_n = '0' then
        rd_ptr_bin  <= (others => '0');
        rd_ptr_gray <= (others => '0');
      else
        if rd_pop = '1' and rd_empty = '0' then
          rd_ptr_bin  <= rd_ptr_bin + 1;
          rd_ptr_gray <= bin_to_gray(rd_ptr_bin + 1);
        end if;
        wr_ptr_gray_r1 <= wr_ptr_gray;
        wr_ptr_gray_r2 <= wr_ptr_gray_r1;
      end if;
    end if;
  end process;

  rd_data  <= mem(to_integer(rd_ptr_bin(DEPTH_LOG2 - 1 downto 0)));
  rd_empty <= '1' when wr_ptr_gray_r2 = rd_ptr_gray else '0';

end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Cassette emulation subsystem (Phase F-1: CLOAD direction only).
--
-- Ties the PicoRV32 mmio bus to the async byte FIFO and the
-- cas_drive transport. The firmware streams .CAS-file bytes in
-- on the write side; the drive emits the 500-baud bit pattern on
-- `cas_in_out` (consumed by trs80_top as port $FF bit 7).
--
-- Memory-mapped at the bus offset assigned by picorv_bus
-- (currently 0x00030000):
--
--   0x00 DATA    : write — push wdata[7:0] into the playback FIFO.
--                  read  — returns 0 (no read-side data in Phase F-1).
--   0x04 STATUS  : bit 0 = FIFO full (firmware must wait).
--                  bit 1 = motor on (synced to write-clock domain).
--
-- Writes while FIFO is full are silently dropped; firmware is
-- expected to poll STATUS bit 0 first.
--
-- The motor input arrives in the sys_clk (Z80) domain. We sync it
-- into the write-clock domain (sdram_clk = PicoRV32) for the status
-- bit so firmware can poll it.

entity cas_top is
  port (
    -- PicoRV32 / sdram_clk domain
    pico_clk    : in  std_logic;
    pico_rst_n  : in  std_logic;
    sel         : in  std_logic;
    we          : in  std_logic;
    addr        : in  std_logic_vector(3 downto 2);
    wdata       : in  std_logic_vector(31 downto 0);
    rdata       : out std_logic_vector(31 downto 0);

    -- Z80 / sys_clk domain
    sys_clk     : in  std_logic;
    sys_rst_n   : in  std_logic;
    motor_on    : in  std_logic;
    cas_in_out  : out std_logic
  );
end entity;

architecture rtl of cas_top is

  -- FIFO signals
  signal fifo_wr_data : std_logic_vector(7 downto 0);
  signal fifo_wr_push : std_logic;
  signal fifo_wr_full : std_logic;
  signal fifo_rd_data : std_logic_vector(7 downto 0);
  signal fifo_rd_pop  : std_logic;
  signal fifo_rd_empty: std_logic;

  -- Motor synchronizer (sys_clk → pico_clk)
  signal motor_sync_q : std_logic_vector(1 downto 0) := "00";
  signal motor_pico   : std_logic;

begin

  -- Sync motor sense into the PicoRV32 clock domain for STATUS bit.
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      if pico_rst_n = '0' then
        motor_sync_q <= "00";
      else
        motor_sync_q <= motor_sync_q(0) & motor_on;
      end if;
    end if;
  end process;
  motor_pico <= motor_sync_q(1);

  -- mmio write path
  fifo_wr_data <= wdata(7 downto 0);
  fifo_wr_push <= '1' when sel = '1' and we = '1' and addr = "00" else '0';

  -- mmio read mux. STATUS word lives in [1:0]; everything above is
  -- reserved for future status bits (sector mailbox progress, EOF
  -- flags, etc. in later phases).
  with addr select
    rdata <= (others => '0')                                       when "00",
             (31 downto 2 => '0') & motor_pico & fifo_wr_full      when "01",
             (others => '0')                                       when others;

  -- FIFO reset is gated by motor_on: when the Z80 has the cassette
  -- motor relay OFF, the FIFO is held in reset (= empty) on both
  -- sides. This guarantees that the *first* byte cas_drive emits on
  -- the next motor-on transition comes from byte 0 of whatever the
  -- firmware is currently streaming — never a leftover from the
  -- previous load's tail (which would mis-frame the new load's
  -- leader / sync byte). Firmware mirrors this by f_lseek-ing the
  -- .CAS file to 0 every time it sees motor_pico go off→on.
  u_fifo : entity work.cas_fifo
    port map (
      wr_clk   => pico_clk,
      wr_rst_n => pico_rst_n and motor_pico,
      wr_data  => fifo_wr_data,
      wr_push  => fifo_wr_push,
      wr_full  => fifo_wr_full,
      rd_clk   => sys_clk,
      rd_rst_n => sys_rst_n and motor_on,
      rd_data  => fifo_rd_data,
      rd_pop   => fifo_rd_pop,
      rd_empty => fifo_rd_empty
    );

  u_drive : entity work.cas_drive
    port map (
      sys_clk    => sys_clk,
      rst_n      => sys_rst_n,
      motor_on   => motor_on,
      fifo_data  => fifo_rd_data,
      fifo_empty => fifo_rd_empty,
      fifo_pop   => fifo_rd_pop,
      cas_in     => cas_in_out
    );

end architecture;

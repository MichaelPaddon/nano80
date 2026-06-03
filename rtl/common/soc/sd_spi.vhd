library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Minimal SPI master for the nano80 SoC. SPI mode 0 (CPOL=0, CPHA=0):
-- MOSI changes on the falling edge of SCLK and MISO is sampled on the
-- rising edge. Targeted at SD/SDHC cards in SPI mode, but the
-- controller itself is card-agnostic — the firmware drives the
-- SD command protocol on top of byte-level shifts.
--
-- Memory-mapped register file at the bus offset assigned by the
-- decoder (Phase D maps it at 0x00020000):
--
--   0x00 DATA   : write triggers an 8-bit shift transaction using
--                 wdata[7:0] as the MOSI byte; the most-recent
--                 received MISO byte is returned on reads, in [7:0].
--   0x04 CTRL   : bit 0    = CS_n line (init '1' = deasserted)
--                 bit[15:8] = clock divider — SPI half-period is
--                 (DIV + 1) sys-clk cycles, so the SPI clock rate is
--                 sys_clk / (2 * (DIV + 1)). Initial DIV = 127 →
--                 ~188 kHz at 48 MHz (inside the SD spec's 100–400 kHz
--                 init window). Drop to a smaller value once the card
--                 is in data-transfer mode for faster I/O.
--   0x08 STATUS : bit 0 = busy (1 while a byte transfer is in flight).
--
-- Writes to DATA while busy=1 are ignored — the firmware is expected
-- to poll STATUS before issuing the next byte.

entity sd_spi is
  port (
    clk        : in  std_logic;
    rst_n      : in  std_logic;

    -- mmio bus interface (4-byte word address from bits[3:2]).
    sel        : in  std_logic;
    we         : in  std_logic;
    addr       : in  std_logic_vector(3 downto 2);
    wdata      : in  std_logic_vector(31 downto 0);
    rdata      : out std_logic_vector(31 downto 0);

    -- SD card SPI pads.
    sd_sclk    : out std_logic;
    sd_mosi    : out std_logic;
    sd_miso    : in  std_logic;
    sd_cs_n    : out std_logic
  );
end entity;

architecture rtl of sd_spi is

  -- Control register fields.
  signal cs_n_r    : std_logic := '1';
  signal divider_r : unsigned(7 downto 0) := to_unsigned(127, 8);

  -- Shift register and bit counter.
  signal shift_r   : std_logic_vector(7 downto 0) := (others => '1');
  signal bit_cnt   : unsigned(3 downto 0) := (others => '0');   -- 0..8
  signal busy_r    : std_logic := '0';
  signal sclk_r    : std_logic := '0';

  -- Half-period counter. Counts down from divider_r; when it hits 0
  -- the SCLK edge is taken.
  signal half_cnt  : unsigned(7 downto 0) := (others => '0');

  -- Most-recently-received byte (latched when a transaction finishes).
  signal rx_byte_r : std_logic_vector(7 downto 0) := (others => '0');

begin

  -- Outputs to the SD card.
  sd_sclk <= sclk_r;
  sd_mosi <= shift_r(7);
  sd_cs_n <= cs_n_r;

  -- Read-data mux for the three register slots.
  with addr select
    rdata <= x"000000" & rx_byte_r                                when "00",
             x"0000" & std_logic_vector(divider_r) & "0000000" & cs_n_r when "01",
             x"0000000" & "000" & busy_r                          when "10",
             (others => '0')                                      when others;

  process(clk)
  begin
    if rising_edge(clk) then
      if rst_n = '0' then
        cs_n_r    <= '1';
        divider_r <= to_unsigned(127, 8);
        shift_r   <= (others => '1');
        bit_cnt   <= (others => '0');
        busy_r    <= '0';
        sclk_r    <= '0';
        half_cnt  <= (others => '0');
        rx_byte_r <= (others => '0');
      else
        -- Bus writes.
        if sel = '1' and we = '1' then
          case addr is
            when "00" =>
              -- DATA write: kick off a byte transaction.
              if busy_r = '0' then
                shift_r  <= wdata(7 downto 0);
                bit_cnt  <= (others => '0');
                busy_r   <= '1';
                sclk_r   <= '0';
                half_cnt <= divider_r;
              end if;
            when "01" =>
              cs_n_r    <= wdata(0);
              divider_r <= unsigned(wdata(15 downto 8));
            when others =>
              null;
          end case;
        end if;

        -- Shift engine — only ticks while busy. MOSI is shift_r(7);
        -- initial value is TX byte[7] (loaded by the DATA write above).
        -- On each falling edge of SCLK we shift left, sampling MISO
        -- into the LSB at the same time. The slave already had a half
        -- period to settle MISO after its own falling edge, and our
        -- next MOSI bit (the new shift_r(7)) is stable a full half
        -- period before the slave samples on the next rising edge.
        if busy_r = '1' then
          if half_cnt = 0 then
            half_cnt <= divider_r;
            if sclk_r = '0' then
              -- Rising edge of SCLK. MOSI stays put.
              sclk_r <= '1';
            else
              -- Falling edge. Shift MOSI to the next bit, capture
              -- MISO into the LSB.
              sclk_r  <= '0';
              shift_r <= shift_r(6 downto 0) & sd_miso;
              if bit_cnt = 7 then
                busy_r    <= '0';
                rx_byte_r <= shift_r(6 downto 0) & sd_miso;
              else
                bit_cnt <= bit_cnt + 1;
              end if;
            end if;
          else
            half_cnt <= half_cnt - 1;
          end if;
        end if;
      end if;
    end if;
  end process;

end architecture;

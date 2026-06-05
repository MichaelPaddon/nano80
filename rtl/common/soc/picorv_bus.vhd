library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- PicoRV32 native-bus decoder for the nano80 SoC.
--
-- Memory map:
--   0x0000_0000 – 0x0000_BFFF   Boot RAM (48 KB, read/write)
--   0x0001_0000 – 0x0001_000F   GPIO/LED mmio
--   0x0002_0000 – 0x0002_000F   SD-SPI master mmio
--   0x0003_0000 – 0x0003_000F   Cassette deck 1 mailbox (cas_top)
--   0x0003_1000 – 0x0003_100F   Cassette deck 2 mailbox (cas_top)
--   0x0004_0000 – 0x0004_1FFF   OSD overlay (text plane + control)
--   0x0005_0000 – 0x0005_000F   Keyboard mirror + OSD event flags
--   0x0006_0000 – 0x0006_1FFF   Floppy (WD1791) mailbox + sector buffer
--   0x1000_0000 – 0x107F_FFFF   SDRAM (8 MB via sdram_bridge)
--
-- Later phases add flash SPI and the cassette / floppy mailboxes.
-- The decoder is structured to extend by adding more chip-selects
-- without disturbing existing ones.
--
-- PicoRV32 native bus semantics:
--   - CPU asserts mem_valid and presents addr / wstrb / wdata.
--   - Slave acknowledges with mem_ready for one cycle.
--   - On read, mem_rdata is valid on the cycle mem_ready=1.
--   - CPU drops mem_valid on the next cycle.

entity picorv_bus is
  port (
    clk         : in  std_logic;
    rst_n       : in  std_logic;

    -- CPU side
    mem_valid   : in  std_logic;
    mem_ready   : out std_logic;
    mem_addr    : in  std_logic_vector(31 downto 0);
    mem_wdata   : in  std_logic_vector(31 downto 0);
    mem_wstrb   : in  std_logic_vector(3 downto 0);
    mem_rdata   : out std_logic_vector(31 downto 0);

    -- Boot RAM (BRAM read+write, 1-cycle BRAM latency).
    rom_en      : out std_logic;
    rom_we      : out std_logic_vector(3 downto 0);
    rom_addr    : out unsigned(13 downto 0);
    rom_din     : out std_logic_vector(31 downto 0);
    rom_dout    : in  std_logic_vector(31 downto 0);

    -- GPIO mmio port.
    gpio_sel    : out std_logic;
    gpio_we     : out std_logic;
    gpio_wdata  : out std_logic_vector(31 downto 0);
    gpio_rdata  : in  std_logic_vector(31 downto 0);

    -- SD-SPI mmio port.
    spi_sel     : out std_logic;
    spi_we      : out std_logic;
    spi_addr    : out std_logic_vector(3 downto 2);
    spi_wdata   : out std_logic_vector(31 downto 0);
    spi_rdata   : in  std_logic_vector(31 downto 0);

    -- Cassette deck 1 mailbox mmio port (0x30000).
    cas_sel     : out std_logic;
    cas_we      : out std_logic;
    cas_addr    : out std_logic_vector(3 downto 2);
    cas_wdata   : out std_logic_vector(31 downto 0);
    cas_rdata   : in  std_logic_vector(31 downto 0);

    -- Cassette deck 2 mailbox mmio port (0x31000).
    cas2_sel    : out std_logic;
    cas2_we     : out std_logic;
    cas2_addr   : out std_logic_vector(3 downto 2);
    cas2_wdata  : out std_logic_vector(31 downto 0);
    cas2_rdata  : in  std_logic_vector(31 downto 0);

    -- OSD overlay mmio port (8 KB window).
    osd_sel     : out std_logic;
    osd_we      : out std_logic;
    osd_addr    : out std_logic_vector(12 downto 2);
    osd_wdata   : out std_logic_vector(31 downto 0);
    osd_wstrb   : out std_logic_vector(3 downto 0);
    osd_rdata   : in  std_logic_vector(31 downto 0);

    -- Keyboard-mirror mmio port (16-byte window).
    kbd_sel     : out std_logic;
    kbd_we      : out std_logic;
    kbd_addr    : out std_logic_vector(3 downto 2);
    kbd_wdata   : out std_logic_vector(31 downto 0);
    kbd_wstrb   : out std_logic_vector(3 downto 0);
    kbd_rdata   : in  std_logic_vector(31 downto 0);

    -- Floppy (WD1791) mailbox port (8 KB window: regs + sector buffer).
    fdc_sel     : out std_logic;
    fdc_we      : out std_logic;
    fdc_addr    : out std_logic_vector(12 downto 2);
    fdc_wdata   : out std_logic_vector(31 downto 0);
    fdc_rdata   : in  std_logic_vector(31 downto 0);

    -- SDRAM bridge port.
    sdram_valid : out std_logic;
    sdram_ready : in  std_logic;
    sdram_addr  : out std_logic_vector(22 downto 0);
    sdram_wdata : out std_logic_vector(31 downto 0);
    sdram_wstrb : out std_logic_vector(3 downto 0);
    sdram_rdata : in  std_logic_vector(31 downto 0)
  );
end entity;

architecture rtl of picorv_bus is

  signal sel_rom    : std_logic;
  signal sel_gpio   : std_logic;
  signal sel_spi    : std_logic;
  signal sel_cas    : std_logic;
  signal sel_cas2   : std_logic;
  signal sel_osd    : std_logic;
  signal sel_kbd    : std_logic;
  signal sel_fdc    : std_logic;
  signal sel_sdram  : std_logic;

  signal rom_phase  : std_logic := '0';
  signal osd_phase  : std_logic := '0';
  signal fdc_phase  : std_logic := '0';

begin

  -- Boot BRAM occupies 0x0000_0000–0x0000_BFFF (48 KB). Upper 16 bits
  -- zero and the top two of the low 16 not both set keeps it below
  -- 0xC000 without aliasing into the 0x0001_xxxx peripheral page.
  sel_rom   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0000"
                        and mem_addr(15 downto 14) /= "11"
               else '0';

  sel_gpio  <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0001"
                        and unsigned(mem_addr(15 downto 4)) = 0
               else '0';

  sel_spi   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0002"
                        and unsigned(mem_addr(15 downto 4)) = 0
               else '0';

  sel_cas   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0003"
                        and mem_addr(15 downto 12) = x"0"
                        and unsigned(mem_addr(11 downto 4)) = 0
               else '0';

  sel_cas2  <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0003"
                        and mem_addr(15 downto 12) = x"1"
                        and unsigned(mem_addr(11 downto 4)) = 0
               else '0';

  sel_osd   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0004"
                        and mem_addr(15 downto 13) = "000"
               else '0';

  sel_kbd   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0005"
                        and unsigned(mem_addr(15 downto 4)) = 0
               else '0';

  -- Floppy mailbox: 0x0006_0000 – 0x0006_1FFF (regs + 256 B sector buffer).
  sel_fdc   <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 16) = x"0006"
                        and mem_addr(15 downto 13) = "000"
               else '0';

  sel_sdram <= '1' when mem_valid = '1'
                        and mem_addr(31 downto 28) = x"1"
               else '0';

  -- Boot RAM.
  rom_en   <= sel_rom;
  rom_we   <= mem_wstrb when sel_rom = '1' else "0000";
  rom_addr <= unsigned(mem_addr(15 downto 2));
  rom_din  <= mem_wdata;

  process(clk)
  begin
    if rising_edge(clk) then
      if rst_n = '0' then
        rom_phase <= '0';
        osd_phase <= '0';
        fdc_phase <= '0';
      else
        rom_phase <= sel_rom and not rom_phase;
        -- OSD text-plane reads come through a registered BRAM-port-A
        -- output; defer mem_ready by one cycle so the bus mux sees a
        -- settled value. Writes also defer (harmless) so the slave's
        -- own write process completes before mem_valid drops.
        osd_phase <= sel_osd and not osd_phase;
        -- FDC sector-buffer reads (write-sector flush path) likewise come
        -- through a registered BRAM-port-A output, so defer FDC accesses
        -- one cycle as well. The mailbox register reads tolerate it.
        fdc_phase <= sel_fdc and not fdc_phase;
      end if;
    end if;
  end process;

  -- GPIO.
  gpio_sel   <= sel_gpio;
  gpio_we    <= '1' when sel_gpio = '1' and mem_wstrb /= "0000" else '0';
  gpio_wdata <= mem_wdata;

  -- SD-SPI master.
  spi_sel   <= sel_spi;
  spi_we    <= '1' when sel_spi = '1' and mem_wstrb /= "0000" else '0';
  spi_addr  <= mem_addr(3 downto 2);
  spi_wdata <= mem_wdata;

  -- Cassette deck 1 mailbox.
  cas_sel   <= sel_cas;
  cas_we    <= '1' when sel_cas = '1' and mem_wstrb /= "0000" else '0';
  cas_addr  <= mem_addr(3 downto 2);
  cas_wdata <= mem_wdata;

  -- Cassette deck 2 mailbox.
  cas2_sel   <= sel_cas2;
  cas2_we    <= '1' when sel_cas2 = '1' and mem_wstrb /= "0000" else '0';
  cas2_addr  <= mem_addr(3 downto 2);
  cas2_wdata <= mem_wdata;

  -- OSD overlay (text plane + control register). Carries wstrb so
  -- per-byte writes from PicoRV32 (sb instructions) hit individual
  -- cells of the text plane.
  osd_sel   <= sel_osd;
  osd_we    <= '1' when sel_osd = '1' and mem_wstrb /= "0000" else '0';
  osd_addr  <= mem_addr(12 downto 2);
  osd_wdata <= mem_wdata;
  osd_wstrb <= mem_wstrb;

  -- Keyboard mirror + OSD event flags.
  kbd_sel   <= sel_kbd;
  kbd_we    <= '1' when sel_kbd = '1' and mem_wstrb /= "0000" else '0';
  kbd_addr  <= mem_addr(3 downto 2);
  kbd_wdata <= mem_wdata;
  kbd_wstrb <= mem_wstrb;

  -- Floppy (WD1791) mailbox. Carries no wstrb — firmware writes whole
  -- 32-bit words to the mailbox regs and the sector buffer.
  fdc_sel   <= sel_fdc;
  fdc_we    <= '1' when sel_fdc = '1' and mem_wstrb /= "0000" else '0';
  fdc_addr  <= mem_addr(12 downto 2);
  fdc_wdata <= mem_wdata;

  -- SDRAM. The bridge owns the protocol — we just forward.
  sdram_valid <= sel_sdram;
  sdram_addr  <= mem_addr(22 downto 0);
  sdram_wdata <= mem_wdata;
  sdram_wstrb <= mem_wstrb;

  -- Ready logic.
  mem_ready <= rom_phase   when sel_rom   = '1' else
               '1'         when sel_gpio  = '1' else
               '1'         when sel_spi   = '1' else
               '1'         when sel_cas   = '1' else
               '1'         when sel_cas2  = '1' else
               osd_phase   when sel_osd   = '1' else
               '1'         when sel_kbd   = '1' else
               fdc_phase   when sel_fdc   = '1' else
               sdram_ready when sel_sdram = '1' else
               '0';

  -- Read-data mux.
  mem_rdata <= rom_dout    when rom_phase = '1' else
               gpio_rdata  when sel_gpio  = '1' else
               spi_rdata   when sel_spi   = '1' else
               cas_rdata   when sel_cas   = '1' else
               cas2_rdata  when sel_cas2  = '1' else
               osd_rdata   when osd_phase = '1' else
               kbd_rdata   when sel_kbd   = '1' else
               fdc_rdata   when fdc_phase = '1' else
               sdram_rdata when sel_sdram = '1' else
               (others => '0');

end architecture;

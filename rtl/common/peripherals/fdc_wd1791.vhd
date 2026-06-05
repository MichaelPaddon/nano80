library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- WD1791 floppy-disk-controller façade for the nano80 SoC.
--
-- Presents a Western Digital WD179x register interface to the Z80 (the
-- TRS-80 Model 1 disk system: memory-mapped $37E0–$37E3 drive-select
-- latch + $37EC–$37EF FDC registers) and answers sector requests via a
-- mailbox to the PicoRV32 firmware, which owns the disk-image files and
-- the per-format (JV1/JV3/DMK) geometry. See docs/fdc-interface.md.
--
-- One façade serves all four drives; the Z80 picks the active drive via
-- the select latch. Slice 0/1 scope: Type I seek/restore + Type II
-- single-record READ, poll-only (no INTRQ wiring to the Z80 yet),
-- read-only.
--
-- Two clock domains:
--   * sys_clk   — Z80 register interface + command FSM.
--   * pico_clk  — PicoRV32 mailbox (REQUEST/RESPONSE regs + sector buf).
-- A 4-phase req/ack handshake crosses between them; the request and
-- response payloads are held stable while their handshake flag is
-- asserted, so each side samples settled data (the classic "data with
-- handshake flag" CDC pattern). The 256-byte sector buffer is a
-- dual-port BRAM (pico writes, Z80 reads).
--
-- Z80 register map (z_addr = cpu_a(3 downto 0)):
--   0x0–0x3 write : drive-select latch (bits0-3 one-hot drive, bit4 side)
--   0x0      read : interrupt-status latch (bit7 = INTRQ)
--   0xC write/read: command / status
--   0xD r/w       : track register
--   0xE r/w       : sector register
--   0xF r/w       : data register (read = streamed sector byte)
--
-- PicoRV32 mailbox (p_addr = mem_addr(12 downto 2)):
--   p_addr(12)=0, (3:2)="00"  REQUEST  (read)
--   p_addr(12)=0, (3:2)="01"  RESPONSE (write)
--   p_addr(12)=0, (3:2)="10"  CONTROL  (read)
--   p_addr(12)=1              SECTOR BUFFER window (64 x 32-bit, write)

entity fdc_wd1791 is
  port (
    -- Z80 / sys_clk domain ------------------------------------------
    sys_clk    : in  std_logic;
    sys_rst_n  : in  std_logic;
    z_sel      : in  std_logic;                     -- FDC region selected
    z_addr     : in  std_logic_vector(3 downto 0);  -- cpu_a(3:0)
    z_wr       : in  std_logic;                     -- 1-cycle write strobe
    z_rd       : in  std_logic;                     -- 1-cycle read strobe
    z_wdata    : in  std_logic_vector(7 downto 0);
    z_rdata    : out std_logic_vector(7 downto 0);  -- combinational
    z_intrq    : out std_logic;                     -- (unused for now)

    -- PicoRV32 / pico_clk domain ------------------------------------
    pico_clk   : in  std_logic;
    pico_rst_n : in  std_logic;
    p_sel      : in  std_logic;
    p_we       : in  std_logic;
    p_addr     : in  std_logic_vector(12 downto 2);
    p_wdata    : in  std_logic_vector(31 downto 0);
    p_rdata    : out std_logic_vector(31 downto 0)
  );
end entity;

architecture rtl of fdc_wd1791 is

  -- WD179x status bit positions (Type II read flavour).
  constant ST_BUSY    : integer := 0;
  constant ST_DRQ     : integer := 1;   -- Type I: INDEX
  constant ST_TRK0    : integer := 2;   -- Type II: LOST DATA
  constant ST_CRC     : integer := 3;
  constant ST_RNF     : integer := 4;   -- Type I: SEEK ERROR
  constant ST_RECTYPE : integer := 5;   -- Type I: HEAD LOADED
  constant ST_WP      : integer := 6;
  constant ST_NOTRDY  : integer := 7;

  -- ---- sys_clk domain registers ----
  signal track_r    : unsigned(7 downto 0) := (others => '0');
  signal sector_r   : unsigned(7 downto 0) := (others => '0');
  signal data_out_r : std_logic_vector(7 downto 0) := (others => '0');
  signal status_r   : std_logic_vector(7 downto 0) := (others => '0');
  signal drive_r    : unsigned(1 downto 0) := (others => '0');
  signal side_r     : std_logic := '0';
  signal step_dir_r : std_logic := '1';   -- 1 = step in (toward higher track)
  signal intrq_r    : std_logic := '0';

  -- Type-I vs Type-II/III status flavour: the INDEX bit only appears in the
  -- Type-I idle status. last_type1 tracks which the held status reflects.
  signal last_type1 : std_logic := '1';

  -- Synthesised index pulse (~4.5 Hz). A real DOS watches it to confirm the
  -- disk is spinning before declaring the drive ready.
  signal index_cnt   : unsigned(23 downto 0) := (others => '0');
  signal index_pulse : std_logic;

  -- Read Address (Type III) returns a 6-byte synthesised ID field.
  signal is_ra      : std_logic := '0';
  signal ra_idx     : unsigned(2 downto 0) := (others => '0');  -- 0..5
  signal id_byte    : std_logic_vector(7 downto 0);

  type fsm_t is (S_IDLE, S_SEEK, S_REQ, S_STREAM, S_FINISH, S_RA, S_RAFIN,
                 S_WDATA, S_WREQ, S_WTRACK);
  signal fsm        : fsm_t := S_IDLE;

  signal buf_idx    : unsigned(7 downto 0) := (others => '0');  -- byte 0..255

  -- Write Track (format) consumes a whole track of streamed bytes which we
  -- discard; the track is synthesised by firmware. Terminate when either:
  --   * the Z80 stops feeding for WT_IDLE sys-clk cycles (counted feeders,
  --     which stop after their track buffer and poll for completion), or
  --   * WT_BYTES bytes have been consumed (continuous "while DRQ" feeders,
  --     which never stop on their own because we hold DRQ high). ~one track
  --     is well under WT_BYTES, so normal formats end on the idle timer; the
  --     cap only bounds a runaway. Either way firmware synthesises the track.
  constant WT_IDLE  : unsigned(16 downto 0) := to_unsigned(120000, 17);
  constant WT_BYTES : unsigned(12 downto 0) := to_unsigned(6400, 13);
  signal wt_timer   : unsigned(16 downto 0) := (others => '0');
  signal wt_count   : unsigned(12 downto 0) := (others => '0');

  -- request payload (latched at command, stable while req_pending)
  signal req_pending : std_logic := '0';
  signal req_drive   : unsigned(1 downto 0) := (others => '0');
  signal req_track   : unsigned(7 downto 0) := (others => '0');
  signal req_sector  : unsigned(7 downto 0) := (others => '0');
  signal req_side    : std_logic := '0';
  signal req_iswr    : std_logic := '0';
  signal req_isfmt   : std_logic := '0';   -- format-track (Write Track)
  signal req_deldam  : std_logic := '0';   -- Write Sector deleted (directory) DAM

  -- response payload (driven by pico, sampled in sys when ack rises)
  signal resp_ack_meta : std_logic := '0';
  signal resp_ack_sync : std_logic := '0';
  signal resp_ack_d    : std_logic := '0';

  -- ---- pico_clk domain ----
  signal req_pend_meta : std_logic := '0';
  signal req_pend_sync : std_logic := '0';
  signal resp_ack_p    : std_logic := '0';
  signal resp_status_p : std_logic_vector(1 downto 0) := "00";  -- 0 ok,1 RNF,2 CRC
  signal resp_dam_p    : std_logic := '0';
  signal resp_wp_p     : std_logic := '0';
  -- Per-drive write-protect mask, written by firmware (mailbox reg 0x6000C
  -- bits 3..0; 1 = that drive is read-only). Default all-protected so a
  -- disk reads as R/O until firmware confirms it is writable at mount.
  signal drive_wp_p    : std_logic_vector(3 downto 0) := "1111";

  -- Write-protect mask resampled into the sys domain (quasi-static: only
  -- changes at mount, long before the command that reads it) and the
  -- currently-selected drive's bit.
  signal drive_wp_meta : std_logic_vector(3 downto 0) := "1111";
  signal drive_wp_sync : std_logic_vector(3 downto 0) := "1111";
  signal cur_wp        : std_logic;

  -- Write-sector data accumulator: the Z80 streams bytes into the data
  -- register; we pack 4 into a word and write port B of the buffer every
  -- 4th byte (low byte first, matching how firmware unpacks it).
  signal wacc          : std_logic_vector(23 downto 0) := (others => '0');

  -- ---- sector buffer (dual-port BRAM, 64 x 32) ----
  signal buf_a_we   : std_logic;
  signal buf_a_addr : unsigned(5 downto 0);
  signal buf_a_dout : std_logic_vector(31 downto 0);   -- pico read-back
  signal buf_b_addr : unsigned(5 downto 0);
  signal buf_b_dout : std_logic_vector(31 downto 0);
  signal buf_b_we   : std_logic;                        -- Z80 word write
  signal buf_b_din  : std_logic_vector(31 downto 0);

  -- response fields resampled into sys domain
  signal r_status : std_logic_vector(1 downto 0) := "00";
  signal r_dam    : std_logic := '0';
  signal r_wp     : std_logic := '0';

  signal data_byte : std_logic_vector(7 downto 0);

begin

  z_intrq <= intrq_r;

  -- ================================================================
  -- Sector buffer: pico writes (port A), Z80 streams (port B)
  -- ================================================================
  -- Two single-write-port BRAMs, one per direction. GHDL synth can't
  -- infer a memory written from two processes, so we never share a write
  -- port: the read buffer is pico-write / Z80-read, and the write buffer
  -- is Z80-write / pico-read. Firmware writes the read buffer (read path)
  -- and reads the write buffer (write path) through the same mmio window;
  -- the Z80 reads the read buffer and writes the write buffer.
  buf_a_we   <= '1' when p_sel = '1' and p_we = '1' and p_addr(12) = '1' else '0';
  buf_a_addr <= unsigned(p_addr(7 downto 2));   -- pico-side word address
  buf_b_addr <= buf_idx(7 downto 2);            -- Z80-side word address

  -- Z80 write-sector data: commit one packed word on the 4th byte of each
  -- group. buf_b_din assembles {byte3, wacc[bytes0-2]} combinationally so
  -- the value is settled when the BRAM samples it.
  buf_b_we  <= '1' when z_sel = '1' and z_wr = '1' and z_addr = x"F"
                       and fsm = S_WDATA and buf_idx(1 downto 0) = "11"
               else '0';
  buf_b_din <= z_wdata & wacc;

  -- Read buffer: pico fills it (port A), Z80 streams it out (port B).
  u_rbuf : entity work.dp_ram
    generic map (ADDR_W => 6, DATA_W => 32)
    port map (
      a_clk  => pico_clk,
      a_we   => buf_a_we,
      a_addr => buf_a_addr,
      a_din  => p_wdata,
      a_dout => open,
      b_clk  => sys_clk,
      b_addr => buf_b_addr,
      b_dout => buf_b_dout
    );

  -- Write buffer: Z80 captures into it (port A), pico reads it back to
  -- flush to the image file (port B).
  u_wbuf : entity work.dp_ram
    generic map (ADDR_W => 6, DATA_W => 32)
    port map (
      a_clk  => sys_clk,
      a_we   => buf_b_we,
      a_addr => buf_b_addr,
      a_din  => buf_b_din,
      a_dout => open,
      b_clk  => pico_clk,
      b_addr => buf_a_addr,
      b_dout => buf_a_dout
    );

  -- Selected drive's write-protect state (sys domain).
  cur_wp <= drive_wp_sync(to_integer(drive_r));

  with buf_idx(1 downto 0) select
    data_byte <= buf_b_dout(7  downto 0)  when "00",
                 buf_b_dout(15 downto 8)  when "01",
                 buf_b_dout(23 downto 16) when "10",
                 buf_b_dout(31 downto 24) when others;

  -- Index pulse: high for ~1/16 of each ~225 ms revolution.
  index_pulse <= '1' when index_cnt(23 downto 20) = "0000" else '0';

  -- Read Address synthesised ID field: track, side, sector, length(256B), CRC.
  with ra_idx select
    id_byte <= std_logic_vector(track_r) when "000",
               x"00"                     when "001",   -- side
               x"00"                     when "010",   -- sector (0..9 valid)
               x"01"                     when "011",   -- length code: 256 bytes
               x"00"                     when "100",   -- CRC hi (DOS ignores)
               x"00"                     when others;  -- CRC lo

  -- ================================================================
  -- Z80 read mux (combinational — presented on cpu_di by trs80_top)
  -- ================================================================
  process(z_addr, status_r, track_r, sector_r, data_byte, intrq_r,
          fsm, last_type1, index_pulse, is_ra, id_byte)
  begin
    case z_addr is
      when x"0" | x"1" | x"2" | x"3" =>
        z_rdata <= intrq_r & "0000000";
      when x"C" =>
        -- Overlay the live INDEX pulse onto the held Type-I idle status.
        if fsm = S_IDLE and last_type1 = '1' then
          z_rdata <= status_r(7 downto 2) & (status_r(1) or index_pulse)
                     & status_r(0);
        else
          z_rdata <= status_r;
        end if;
      when x"D" => z_rdata <= std_logic_vector(track_r);
      when x"E" => z_rdata <= std_logic_vector(sector_r);
      when x"F" =>
        if is_ra = '1' then z_rdata <= id_byte;
        else                z_rdata <= data_byte;
        end if;
      when others => z_rdata <= x"FF";
    end case;
  end process;

  -- ================================================================
  -- sys_clk: register file + command FSM
  -- ================================================================
  process(sys_clk)
    variable cmd : std_logic_vector(7 downto 0);
    variable wt_fed : std_logic;        -- a track byte arrived this cycle
  begin
    if rising_edge(sys_clk) then
      wt_fed := '0';
      -- CDC: bring pico's resp_ack into sys domain
      resp_ack_meta <= resp_ack_p;
      resp_ack_sync <= resp_ack_meta;
      resp_ack_d    <= resp_ack_sync;

      -- CDC: bring the per-drive write-protect mask into sys. Quasi-static
      -- (changes only at mount), so a plain 2-FF register per bit suffices.
      drive_wp_meta <= drive_wp_p;
      drive_wp_sync <= drive_wp_meta;

      -- Free-running index timer (revolution counter).
      index_cnt <= index_cnt + 1;

      if sys_rst_n = '0' then
        index_cnt  <= (others => '0');
        last_type1 <= '1';
        is_ra      <= '0';
        ra_idx     <= (others => '0');
        track_r    <= (others => '0');
        sector_r   <= (others => '0');
        data_out_r <= (others => '0');
        -- Idle Type I status = TRACK 0 set. A real WD179x auto-RESTOREs
        -- on reset and parks at track 0, so its status reads 0x04 — not
        -- 0x00/0xFF. The Level 2 ROM boot probe ($0696: read $37EC,
        -- INC A, CP 2, JP C → BASIC) treats 0x00/0xFF as "no controller"
        -- and falls through to BASIC; 0x04 makes it boot the disk.
        -- Bit 6 = WRITE PROTECT (read-only image).
        status_r   <= x"44";
        drive_r    <= (others => '0');
        side_r     <= '0';
        step_dir_r <= '1';
        intrq_r    <= '0';
        fsm        <= S_IDLE;
        buf_idx    <= (others => '0');
        req_pending <= '0';
        req_isfmt  <= '0';
        req_deldam <= '0';
        wt_timer   <= (others => '0');
        wt_count   <= (others => '0');
      else
        ----------------------------------------------------------------
        -- Z80 register writes
        ----------------------------------------------------------------
        if z_sel = '1' and z_wr = '1' then
          case z_addr is
            when x"0" | x"1" | x"2" | x"3" =>      -- drive-select latch
              if    z_wdata(0) = '1' then drive_r <= "00";
              elsif z_wdata(1) = '1' then drive_r <= "01";
              elsif z_wdata(2) = '1' then drive_r <= "10";
              elsif z_wdata(3) = '1' then drive_r <= "11";
              end if;
              side_r <= z_wdata(4);
            when x"D" => track_r    <= unsigned(z_wdata);
            when x"E" => sector_r   <= unsigned(z_wdata);
            when x"F" =>
              data_out_r <= z_wdata;
              -- Write-sector data phase: pack the streamed byte. Bytes
              -- 0-2 of each group land in wacc; byte 3 is committed to
              -- buffer port B combinationally (buf_b_we/buf_b_din). After
              -- 256 bytes, hand off to firmware.
              if fsm = S_WDATA then
                case buf_idx(1 downto 0) is
                  when "00"   => wacc(7 downto 0)   <= z_wdata;
                  when "01"   => wacc(15 downto 8)  <= z_wdata;
                  when "10"   => wacc(23 downto 16) <= z_wdata;
                  when others => null;     -- byte 3 -> word write via buf_b_we
                end case;
                if buf_idx = to_unsigned(255, 8) then
                  req_pending <= '1';
                  fsm <= S_WREQ;
                end if;
                buf_idx <= buf_idx + 1;
              end if;
              -- Write Track: discard the byte, just note it arrived so the
              -- FSM reloads the idle timer (a plain wt_timer assignment here
              -- would lose to the FSM's decrement later in the process).
              if fsm = S_WTRACK then
                wt_fed := '1';
              end if;
            when x"C" =>                            -- command register
              intrq_r <= '0';                      -- writing command clears INTRQ
              cmd := z_wdata;
              if cmd(7) = '0' then
                -------------------------------------------------- Type I
                -- 0000 restore, 0001 seek, 001x step,
                -- 010x step-in, 011x step-out
                last_type1 <= '1';
                status_r <= (others => '0');
                status_r(ST_BUSY) <= '1';
                case cmd(6 downto 4) is
                  when "000" => track_r <= (others => '0');
                  when "001" => track_r <= unsigned(data_out_r);
                  when "010" | "011" =>            -- step (last direction)
                    if step_dir_r = '1' then track_r <= track_r + 1;
                    elsif track_r /= 0      then track_r <= track_r - 1;
                    end if;
                  when "100" | "101" =>            -- step-in
                    step_dir_r <= '1';
                    track_r <= track_r + 1;
                  when others =>                   -- step-out
                    step_dir_r <= '0';
                    if track_r /= 0 then track_r <= track_r - 1; end if;
                end case;
                fsm <= S_SEEK;
              elsif cmd(7 downto 5) = "100" then
                -------------------------------------------- Type II read
                last_type1 <= '0';
                req_drive  <= drive_r;
                req_track  <= track_r;
                req_sector <= sector_r;
                req_side   <= side_r;
                req_iswr   <= '0';
                req_isfmt  <= '0';
                req_pending <= '1';
                status_r <= (others => '0');
                status_r(ST_BUSY) <= '1';
                fsm <= S_REQ;
              elsif cmd(7 downto 4) = "1100" then
                ------------------------------------ Type III read address
                -- Synthesise a 6-byte ID field. Per the datasheet the
                -- track address is copied into the sector register.
                last_type1 <= '0';
                is_ra      <= '1';
                ra_idx     <= (others => '0');
                sector_r   <= track_r;
                status_r <= (others => '0');
                status_r(ST_BUSY) <= '1';
                status_r(ST_DRQ)  <= '1';
                fsm <= S_RA;
              elsif cmd(7 downto 4) = "1101" then
                -------------------------------------- Type IV force int
                -- Abort and revert to the Type I idle status, so a
                -- following status read sees the live INDEX pulse (via
                -- the idle overlay) and NOT READY=0 — i.e. a spinning,
                -- ready drive. Without the Type I flavour the status
                -- kept Type II bits and the DOS read it as "no disk" →
                -- DEVICE NOT AVAILABLE.
                is_ra      <= '0';
                last_type1 <= '1';
                req_pending <= '0';
                status_r <= (others => '0');
                if track_r = 0 then status_r(ST_TRK0) <= '1'; end if;
                status_r(ST_RECTYPE) <= '1';       -- head loaded
                status_r(ST_WP)      <= cur_wp;    -- reflect image R/O
                fsm <= S_IDLE;
              elsif cmd(7 downto 5) = "101" then
                ----------------------------------------- Type II write
                -- Write Sector ($Ax/$Bx). On a write-protected image,
                -- answer with WRITE PROTECT (a real WD179x does, and it
                -- is how NEWDOS probes R/O — an RNF would abort). On a
                -- writable image, accept the 256-byte data phase: the
                -- Z80 streams bytes into the data register, we pack them
                -- into the buffer, then hand the filled buffer to
                -- firmware to flush to the image file.
                last_type1 <= '0';
                if cur_wp = '1' then
                  status_r <= (others => '0');
                  status_r(ST_WP) <= '1';          -- WRITE PROTECT
                  intrq_r <= '1';
                  fsm <= S_IDLE;
                else
                  req_drive  <= drive_r;
                  req_track  <= track_r;
                  req_sector <= sector_r;
                  req_side   <= side_r;
                  req_iswr   <= '1';
                  req_isfmt  <= '0';
                  req_deldam <= cmd(0);            -- 1 = write deleted/dir DAM
                  buf_idx    <= (others => '0');
                  wacc       <= (others => '0');
                  status_r <= (others => '0');
                  status_r(ST_BUSY) <= '1';
                  status_r(ST_DRQ)  <= '1';        -- request first data byte
                  fsm <= S_WDATA;
                end if;
              elsif cmd(7 downto 4) = "1111" then
                ------------------------------------ Type III write track
                -- FORMAT. A real WD179x writes the streamed track image
                -- to the disk. We emulate at the image level: discard the
                -- stream (DRQ-handshaking so the DOS doesn't stall) and
                -- have firmware synthesise a standard 10x256 SD track.
                last_type1 <= '0';
                if cur_wp = '1' then
                  status_r <= (others => '0');
                  status_r(ST_WP) <= '1';
                  intrq_r <= '1';
                  fsm <= S_IDLE;
                else
                  req_drive <= drive_r;
                  req_track <= track_r;
                  req_side  <= side_r;
                  wt_timer  <= WT_IDLE;
                  wt_count  <= (others => '0');
                  status_r <= (others => '0');
                  status_r(ST_BUSY) <= '1';
                  status_r(ST_DRQ)  <= '1';        -- request track bytes
                  fsm <= S_WTRACK;
                end if;
              else
                -- Read Track and any other unimplemented command. On a
                -- protected image answer WRITE PROTECT; otherwise complete
                -- benignly so a write-protect probe sees it as writable.
                last_type1 <= '0';
                status_r <= (others => '0');
                status_r(ST_WP) <= cur_wp;
                intrq_r <= '1';
                fsm <= S_IDLE;
              end if;
            when others => null;
          end case;
        end if;

        ----------------------------------------------------------------
        -- Z80 register read side effects
        ----------------------------------------------------------------
        if z_sel = '1' and z_rd = '1' then
          if z_addr = x"C" then
            intrq_r <= '0';                        -- reading status clears INTRQ
          elsif z_addr = x"F" and fsm = S_STREAM then
            buf_idx <= buf_idx + 1;
            if buf_idx = to_unsigned(255, 8) then
              fsm <= S_FINISH;
            end if;
          elsif z_addr = x"F" and fsm = S_RA then
            ra_idx <= ra_idx + 1;
            if ra_idx = to_unsigned(5, 3) then
              is_ra <= '0';
              fsm <= S_RAFIN;
            end if;
          end if;
        end if;

        ----------------------------------------------------------------
        -- Command FSM
        ----------------------------------------------------------------
        case fsm is
          when S_IDLE => null;

          when S_SEEK =>
            -- Virtual head: seek completes immediately.
            status_r <= (others => '0');
            if track_r = 0 then status_r(ST_TRK0) <= '1'; end if;
            status_r(ST_RECTYPE) <= '1';           -- head loaded
            status_r(ST_WP)      <= cur_wp;        -- reflect image R/O
            intrq_r <= '1';
            fsm <= S_IDLE;

          when S_REQ =>
            -- Wait for firmware to fill the buffer and ack.
            if resp_ack_sync = '1' and resp_ack_d = '0' then
              r_status <= resp_status_p;
              r_dam    <= resp_dam_p;
              r_wp     <= resp_wp_p;
              req_pending <= '0';
              if resp_status_p = "00" then         -- ok
                buf_idx <= (others => '0');
                status_r <= (others => '0');
                status_r(ST_BUSY) <= '1';
                status_r(ST_DRQ)  <= '1';
                fsm <= S_STREAM;
              else                                 -- RNF / CRC
                status_r <= (others => '0');
                if resp_status_p = "10" then status_r(ST_CRC) <= '1';
                else                              status_r(ST_RNF) <= '1';
                end if;
                intrq_r <= '1';
                fsm <= S_IDLE;
              end if;
            end if;

          when S_STREAM =>
            status_r(ST_BUSY) <= '1';
            status_r(ST_DRQ)  <= '1';
            -- buf_idx advance + transition handled in the read side effect.

          when S_FINISH =>
            -- Type II READ status: bit 6 is NOT write-protect (that only
            -- applies to Type I and write commands). Leaving it set made
            -- NEWDOS treat every directory read as an error and retry.
            status_r <= (others => '0');
            status_r(ST_RECTYPE) <= r_dam;
            intrq_r <= '1';
            fsm <= S_IDLE;

          when S_RA =>
            status_r(ST_BUSY) <= '1';
            status_r(ST_DRQ)  <= '1';
            -- ra_idx advance + transition handled in the read side effect.

          when S_RAFIN =>
            status_r <= (others => '0');           -- no errors
            intrq_r <= '1';
            fsm <= S_IDLE;

          when S_WDATA =>
            -- Streaming the 256-byte sector in from the Z80. DRQ stays
            -- asserted to request each byte; buf_idx advance + the S_WREQ
            -- transition happen in the data-register write side effect.
            status_r(ST_BUSY) <= '1';
            status_r(ST_DRQ)  <= '1';

          when S_WTRACK =>
            -- Consuming (and discarding) the streamed track. Terminate on
            -- the byte cap (runaway feeder) or the idle timer (counted
            -- feeder stopped), then hand a format request to firmware.
            status_r(ST_BUSY) <= '1';
            status_r(ST_DRQ)  <= '1';
            if wt_count >= WT_BYTES then
              req_isfmt <= '1';
              req_iswr  <= '0';
              req_pending <= '1';
              status_r(ST_DRQ) <= '0';
              fsm <= S_WREQ;
            elsif wt_fed = '1' then
              wt_timer <= WT_IDLE;                -- still feeding
              wt_count <= wt_count + 1;
            elsif wt_timer = 0 then
              req_isfmt <= '1';
              req_iswr  <= '0';
              req_pending <= '1';
              status_r(ST_DRQ) <= '0';
              fsm <= S_WREQ;
            else
              wt_timer <= wt_timer - 1;
            end if;

          when S_WREQ =>
            -- Wait for firmware to flush the buffer to the image and ack.
            if resp_ack_sync = '1' and resp_ack_d = '0' then
              req_pending <= '0';
              status_r <= (others => '0');
              if    resp_status_p = "10" then status_r(ST_CRC) <= '1';
              elsif resp_status_p = "01" then status_r(ST_RNF) <= '1';
              end if;
              intrq_r <= '1';
              fsm <= S_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- ================================================================
  -- pico_clk: mailbox registers + sector-buffer write
  -- ================================================================
  process(pico_clk)
  begin
    if rising_edge(pico_clk) then
      -- CDC: bring sys's req_pending into pico domain
      req_pend_meta <= req_pending;
      req_pend_sync <= req_pend_meta;

      if pico_rst_n = '0' then
        resp_ack_p    <= '0';
        resp_status_p <= "00";
        resp_dam_p    <= '0';
        resp_wp_p     <= '0';
        drive_wp_p    <= "1111";
      else
        -- Auto-clear the ack once the request has retired, so the next
        -- request starts clean and firmware only ever writes ack=1.
        if req_pend_sync = '0' then
          resp_ack_p <= '0';
        end if;

        -- Firmware RESPONSE write (0x60004, p_addr(12)=0 & (3:2)="01").
        if p_sel = '1' and p_we = '1' and p_addr(12) = '0'
           and p_addr(3 downto 2) = "01" then
          resp_ack_p    <= p_wdata(0);
          resp_status_p <= p_wdata(2 downto 1);
          resp_dam_p    <= p_wdata(3);
          resp_wp_p     <= p_wdata(4);
        end if;

        -- Firmware DRIVE_WP write (0x6000C, p_addr(12)=0 & (3:2)="11").
        -- bits 3..0 = per-drive write-protect (1 = read-only).
        if p_sel = '1' and p_we = '1' and p_addr(12) = '0'
           and p_addr(3 downto 2) = "11" then
          drive_wp_p <= p_wdata(3 downto 0);
        end if;
      end if;
    end if;
  end process;

  -- pico mmio read mux. FDC reads are deferred one cycle by picorv_bus
  -- (fdc_phase), so the registered buffer port-A output has settled by the
  -- cycle the bus samples p_rdata.
  process(p_addr, req_pend_sync, req_iswr, req_isfmt, req_deldam, req_drive,
          req_side, req_track, req_sector, drive_r, side_r, buf_a_dout)
  begin
    if p_addr(12) = '1' then
      -- SECTOR BUFFER read-back (write-sector flush): the 32-bit word at
      -- p_addr(7:2), as filled by the Z80 write-data phase.
      p_rdata <= buf_a_dout;
    elsif p_addr(3 downto 2) = "00" then
      -- REQUEST
      p_rdata <= (others => '0');
      p_rdata(0)            <= req_pend_sync;
      p_rdata(1)            <= req_iswr;
      p_rdata(5)            <= req_isfmt;
      p_rdata(6)            <= req_deldam;
      p_rdata(3 downto 2)   <= std_logic_vector(req_drive);
      p_rdata(4)            <= req_side;
      p_rdata(15 downto 8)  <= std_logic_vector(req_track);
      p_rdata(23 downto 16) <= std_logic_vector(req_sector);
    elsif p_addr(3 downto 2) = "10" then
      -- CONTROL: selected drive/side (diagnostics).
      p_rdata <= (others => '0');
      p_rdata(1 downto 0) <= std_logic_vector(drive_r);
      p_rdata(2)          <= side_r;
    else
      p_rdata <= (others => '0');
    end if;
  end process;

end architecture;

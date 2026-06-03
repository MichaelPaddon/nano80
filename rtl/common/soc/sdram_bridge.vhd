library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Adapter between the PicoRV32 native memory bus and the
-- byte-port SDRAM controller (third_party/sdram_tn20k/src/sdram.v).
--
-- The controller is byte-oriented for writes (one byte per
-- transaction, selected via DQM masks) but returns the full 32-bit
-- word on reads via `dout32`. The bridge maps that to PicoRV32's
-- 32-bit `mem_*` interface:
--
--   - Reads (mem_wstrb = "0000"): one SDRAM read transaction,
--     `mem_rdata <= dout32`. ~5 cycles end-to-end.
--   - Writes (mem_wstrb /= "0000"): up to 4 sequential byte writes,
--     one per set bit in `mem_wstrb`. ~5 cycles per byte.
--
-- Refresh: independent 15 µs counter sets `refresh_pending`. The
-- FSM injects a `refresh` command between CPU transactions (only
-- when idle).
--
-- Pacing follows the same "wait for command pulse to deassert AND
-- busy to fall" pattern as the test FSM, so we don't race past
-- the controller on the cycle right after we pulse rd/wr/refresh.

entity sdram_bridge is
  generic (
    REFRESH_CYCLES : integer := 720    -- 15 µs at 48 MHz
  );
  port (
    clk             : in  std_logic;
    rst_n           : in  std_logic;

    -- CPU side (PicoRV32 native)
    mem_valid       : in  std_logic;
    mem_ready       : out std_logic;
    mem_addr        : in  std_logic_vector(22 downto 0);
    mem_wdata       : in  std_logic_vector(31 downto 0);
    mem_wstrb       : in  std_logic_vector(3 downto 0);
    mem_rdata       : out std_logic_vector(31 downto 0);

    -- SDRAM controller side
    sdram_busy      : in  std_logic;
    sdram_data_ready: in  std_logic;
    sdram_dout32    : in  std_logic_vector(31 downto 0);
    sdram_rd        : out std_logic;
    sdram_wr        : out std_logic;
    sdram_refresh   : out std_logic;
    sdram_addr      : out std_logic_vector(22 downto 0);
    sdram_din       : out std_logic_vector(7 downto 0)
  );
end entity;

architecture rtl of sdram_bridge is

  type state_t is (S_IDLE, S_DRAIN, S_REFRESH_WAIT,
                   S_READ_WAIT,
                   S_WRITE_ISSUE, S_WRITE_WAIT, S_WRITE_NEXT);
  signal state : state_t := S_IDLE;
  -- After acking a CPU transaction we must NOT accept the next one
  -- on the very next cycle, because PicoRV32's look-ahead bus updates
  -- `mem_addr` to the *next* op's address one cycle before it drops
  -- `mem_valid`. If we sampled there we'd start a transaction for
  -- the look-ahead address and deliver its data to the CPU's *next*
  -- mem_xfer — an off-by-one shift that breaks any tight loop with
  -- distinct fetch addresses. S_DRAIN waits for mem_valid to fall
  -- before returning to S_IDLE.

  -- Per-byte tracking for the write path. 3 bits wide so that the
  -- "all bytes done" sentinel (idx=4) doesn't alias back to byte 0
  -- when we increment past byte 3 in S_WRITE_NEXT — that aliasing
  -- caused next_byte() to keep finding byte 0 of a full-word store
  -- forever, hanging the CPU.
  signal wr_byte_idx : unsigned(2 downto 0) := (others => '0');

  -- Latched request — sampled at S_IDLE so the CPU can keep
  -- mem_valid asserted while we sequence multiple SDRAM ops.
  signal req_addr  : std_logic_vector(22 downto 0);
  signal req_wdata : std_logic_vector(31 downto 0);
  signal req_wstrb : std_logic_vector(3 downto 0);
  signal req_is_wr : std_logic;

  -- Refresh bookkeeping.
  signal refresh_timer   : unsigned(15 downto 0) := (others => '0');
  signal refresh_pending : std_logic := '0';

  -- Combinational copies of the controller pulses (one-cycle FSM
  -- outputs registered into the controller).
  signal rd_c       : std_logic := '0';
  signal wr_c       : std_logic := '0';
  signal refresh_c  : std_logic := '0';
  signal rd_q       : std_logic := '0';
  signal wr_q       : std_logic := '0';
  signal refresh_q  : std_logic := '0';

  -- Combinational helper: bit index of the next byte still needing
  -- a write (starting from wr_byte_idx). Returns "100" (==4) when
  -- no more bytes remain in this word.
  function next_byte (idx : unsigned(2 downto 0); wstrb : std_logic_vector(3 downto 0))
    return unsigned is
  begin
    for i in 0 to 3 loop
      if i >= to_integer(idx) and wstrb(i) = '1' then
        return to_unsigned(i, 3);
      end if;
    end loop;
    return to_unsigned(4, 3);
  end function;

  signal next_idx : unsigned(2 downto 0);

  signal mem_ready_r : std_logic := '0';

begin

  next_idx <= next_byte(wr_byte_idx, req_wstrb);

  -- Refresh timer.
  process(clk)
  begin
    if rising_edge(clk) then
      if rst_n = '0' then
        refresh_timer   <= (others => '0');
        refresh_pending <= '0';
      else
        if refresh_timer = to_unsigned(REFRESH_CYCLES - 1, refresh_timer'length) then
          refresh_timer   <= (others => '0');
          refresh_pending <= '1';
        else
          refresh_timer <= refresh_timer + 1;
        end if;
        if refresh_c = '1' then
          refresh_pending <= '0';
        end if;
      end if;
    end if;
  end process;

  -- Main FSM.
  process(clk)
  begin
    if rising_edge(clk) then
      -- Pulse defaults (overridden below if we're issuing).
      rd_c        <= '0';
      wr_c        <= '0';
      refresh_c   <= '0';
      mem_ready_r <= '0';

      -- Pulse history for the "command actually deasserted" check.
      rd_q       <= rd_c;
      wr_q       <= wr_c;
      refresh_q <= refresh_c;

      if rst_n = '0' then
        state       <= S_IDLE;
        wr_byte_idx <= (others => '0');
      else
        case state is

          when S_IDLE =>
            if sdram_busy = '0' then
              if refresh_pending = '1' then
                refresh_c <= '1';
                state <= S_REFRESH_WAIT;
              elsif mem_valid = '1' then
                req_addr  <= mem_addr;
                req_wdata <= mem_wdata;
                req_wstrb <= mem_wstrb;
                if mem_wstrb = "0000" then
                  -- Read: issue immediately; the request word-address
                  -- has bits 1:0 forced to 0 since the controller
                  -- returns dout32 for the whole word and PicoRV32
                  -- will internally select the wanted bytes.
                  req_is_wr <= '0';
                  sdram_addr <= mem_addr(22 downto 2) & "00";
                  rd_c <= '1';
                  state <= S_READ_WAIT;
                else
                  req_is_wr <= '1';
                  wr_byte_idx <= (others => '0');
                  state <= S_WRITE_ISSUE;
                end if;
              end if;
            end if;

          when S_DRAIN =>
            -- Wait for the CPU to drop mem_valid before going idle
            -- (see S_DRAIN comment at the top of the architecture).
            if mem_valid = '0' then
              state <= S_IDLE;
            end if;

          when S_REFRESH_WAIT =>
            if refresh_c = '0' and refresh_q = '0' and sdram_busy = '0' then
              state <= S_IDLE;
            end if;

          when S_READ_WAIT =>
            if sdram_data_ready = '1' then
              mem_rdata   <= sdram_dout32;
              mem_ready_r <= '1';
              state <= S_DRAIN;
            end if;

          when S_WRITE_ISSUE =>
            -- Find the next byte to write. If none, we're done.
            if next_idx(2) = '1' then
              -- All bytes done.
              mem_ready_r <= '1';
              state <= S_DRAIN;
            elsif sdram_busy = '0' then
              sdram_addr <= req_addr(22 downto 2) & std_logic_vector(next_idx(1 downto 0));
              case next_idx(1 downto 0) is
                when "00"   => sdram_din <= req_wdata(7 downto 0);
                when "01"   => sdram_din <= req_wdata(15 downto 8);
                when "10"   => sdram_din <= req_wdata(23 downto 16);
                when others => sdram_din <= req_wdata(31 downto 24);
              end case;
              wr_c <= '1';
              wr_byte_idx <= '0' & next_idx(1 downto 0);
              state <= S_WRITE_WAIT;
            end if;

          when S_WRITE_WAIT =>
            -- Wait for the controller to take the byte and finish.
            if wr_c = '0' and wr_q = '0' and sdram_busy = '0' then
              state <= S_WRITE_NEXT;
            end if;

          when S_WRITE_NEXT =>
            -- Advance past this byte, then check for more.
            wr_byte_idx <= wr_byte_idx + 1;
            state <= S_WRITE_ISSUE;

        end case;
      end if;
    end if;
  end process;

  sdram_rd      <= rd_c;
  sdram_wr      <= wr_c;
  sdram_refresh <= refresh_c;
  mem_ready     <= mem_ready_r;

end architecture;

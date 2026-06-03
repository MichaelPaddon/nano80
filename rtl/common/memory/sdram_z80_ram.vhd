library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- SDRAM-backed 48 KB Z80 user RAM (replaces the BRAM-inferred sync_ram
-- for the M1's 0x4000–0xFFFF region). Frees ~22 Gowin BSRAM tiles for
-- the OSD overlay, future floppy/HDV sector mailboxes, etc.
--
-- Two clock domains:
--   cpu_clk: Z80 sys_clk (pix_clk in the tn20k build). Z80 mem cycles
--            are observed here; WAIT_n is asserted from here.
--   sdram_clk: SDRAM controller's clock (48 MHz). The actual SDRAM
--              master interface lives here.
--
-- Z80 access timing:
--   Normal mode: cpu_clk_en ≈ 1.77 MHz → 564 ns / T-state. SDRAM
--                round-trip ~100 ns. Z80 finishes a 3-T memory cycle
--                in 1.7 µs with margin to spare — no WAIT_n in
--                practice (bridge returns ready before Z80 gets to
--                its WAIT_n sample point).
--   Turbo mode (cassette motor on): cpu_clk_en ≈ 37 MHz → 27 ns /
--                T-state. Single SDRAM access exceeds 1 T-state.
--                WAIT_n inserts wait T-states until ready.
--
-- CDC: 4-phase request/ack handshake with 2-flop synchronisers on
-- the level signals (`req_pending` cpu→sdram, `ack_pending` sdram→
-- cpu). Multi-bit request payload (addr/we/din) is captured into
-- cpu-domain holding regs before req_pending is asserted; sdram side
-- doesn't sample those regs until it sees the synced req_pending, by
-- which point they've been stable for ≥2 sdram_clk cycles. Same
-- pattern for rdata in the other direction.
--
-- One-byte SDRAM access is wasteful (3 of 4 bytes in the returned
-- 32-bit word are discarded for reads; ditto write-mask). At 1.77
-- MHz Z80 the SDRAM is loaded < 1% of its bandwidth, so this is
-- fine. A future caching layer could amortise.

entity sdram_z80_ram is
  generic (
    -- Byte offset into SDRAM where the Z80's 48 KB user RAM begins.
    -- 0x100000 (1 MB) puts it well past the firmware image at the
    -- bottom of SDRAM and leaves room for future expansion.
    RAM_OFFSET : integer := 16#100000#
  );
  port (
    -- Z80 side (cpu_clk = trs80_top.sys_clk = pix_clk in the tn20k build)
    cpu_clk    : in  std_logic;
    cpu_rst_n  : in  std_logic;
    cpu_req    : in  std_logic;                      -- '1' while Z80 holds a RAM mem cycle
    cpu_we     : in  std_logic;                      -- '1' = write, '0' = read
    cpu_addr   : in  unsigned(15 downto 0);          -- 0..49151 relative to RAM_BASE
    cpu_din    : in  std_logic_vector(7 downto 0);
    cpu_dout   : out std_logic_vector(7 downto 0);
    cpu_wait_n : out std_logic;                      -- to Z80 WAIT_n; '0' = stall

    -- SDRAM master interface (sdram_clk domain — connects to sdram_arb)
    sdram_clk    : in  std_logic;
    sdram_rst_n  : in  std_logic;
    m_valid      : out std_logic;
    m_ready      : in  std_logic;
    m_addr       : out std_logic_vector(22 downto 0);
    m_wdata      : out std_logic_vector(31 downto 0);
    m_wstrb      : out std_logic_vector(3 downto 0);
    m_rdata      : in  std_logic_vector(31 downto 0)
  );
end entity;

architecture rtl of sdram_z80_ram is

  -- =================== cpu_clk domain ===================
  -- S_IDLE   — wait_n=1 idle, no op in flight; cpu_req=1 fires a new
  --            op.
  -- S_STALL  — SDRAM op in flight; wait STALL_HOLD cpu_clks AND for
  --            ack_cpu=1, then latch rdata and release WAIT_n.
  -- S_RELEASE— wait_n stays at 1 until we observe cpu_req=0 (the
  --            Z80 has finished cycle A's T3 and dropped mreq).
  --            That confirms the Z80 saw our wait_n=1 long enough
  --            to exit T2 wait. Then we *drop wait_n back to 0*,
  --            pre-stalling any cycle B that arrives during the
  --            remaining handshake-settle window. We wait for
  --            ack_cpu=0 (4-phase complete), then go S_IDLE.
  type cpu_state_t is (S_IDLE, S_STALL, S_RELEASE);
  signal cpu_state : cpu_state_t := S_IDLE;

  -- Deterministic stall: every access spends EXACTLY STALL_HOLD+1
  -- cpu_clks in S_STALL. Must exceed the worst-case access time
  -- including SDRAM refresh contention so ack_cpu is always already
  -- asserted by the time the counter expires — otherwise the SDRAM
  -- finish time leaks into the wait time and refresh variability
  -- collapses the cassette bit-cell sample window in turbo.
  constant STALL_HOLD : integer := 48;
  signal stall_cnt : integer range 0 to 63 := 0;

  signal req_pending  : std_logic := '0';     -- level, cpu→sdram
  signal req_addr_q   : unsigned(15 downto 0) := (others => '0');
  signal req_we_q     : std_logic := '0';
  signal req_din_q    : std_logic_vector(7 downto 0) := (others => '0');

  signal ack_sync     : std_logic_vector(1 downto 0) := "00";
  signal ack_cpu      : std_logic;

  signal cpu_dout_q   : std_logic_vector(7 downto 0) := (others => '0');

  -- Sticky latch: 1 once cpu_req has been observed low since the most
  -- recent capture. Distinguishes "Z80 is still in cycle A's tail" from
  -- "Z80 has finished A and started B" — both can present as cpu_req=1
  -- in S_RELEASE but require opposite wait_n responses.
  signal req_seen_low : std_logic := '1';

  -- =================== sdram_clk domain ===================
  type sdram_state_t is (SS_IDLE, SS_ISSUE, SS_HOLD, SS_RELEASE);
  signal sdram_state  : sdram_state_t := SS_IDLE;

  signal req_sync     : std_logic_vector(1 downto 0) := "00";
  signal req_sd       : std_logic;
  signal ack_pending  : std_logic := '0';     -- level, sdram→cpu

  signal req_addr_sd  : unsigned(15 downto 0) := (others => '0');
  signal req_we_sd    : std_logic := '0';
  signal req_din_sd   : std_logic_vector(7 downto 0) := (others => '0');
  signal rdata_sd     : std_logic_vector(31 downto 0) := (others => '0');

  signal m_valid_q    : std_logic := '0';
  signal m_addr_q     : std_logic_vector(22 downto 0) := (others => '0');
  signal m_wdata_q    : std_logic_vector(31 downto 0) := (others => '0');
  signal m_wstrb_q    : std_logic_vector(3 downto 0) := (others => '0');

begin

  -- ===================================================================
  -- cpu_clk side: state machine, byte extraction, WAIT_n
  -- ===================================================================
  process(cpu_clk)
  begin
    if rising_edge(cpu_clk) then
      ack_sync <= ack_sync(0) & ack_pending;
    end if;
  end process;
  ack_cpu <= ack_sync(1);

  process(cpu_clk)
    variable byte_sel : std_logic_vector(7 downto 0);
  begin
    if rising_edge(cpu_clk) then
      if cpu_rst_n = '0' then
        cpu_state    <= S_IDLE;
        req_pending  <= '0';
        req_seen_low <= '1';
        stall_cnt    <= 0;
      else
        -- Sticky low-detect, runs every cycle so a 1-cycle dip is
        -- never missed.
        if cpu_req = '0' then
          req_seen_low <= '1';
        end if;

        case cpu_state is

          when S_IDLE =>
            -- Only capture on a *new* cpu_req. After S_RELEASE→S_IDLE
            -- the Z80 may still be holding mreq from the access we
            -- just serviced (cpu_req=1 lingering). Without the
            -- req_seen_low gate we'd re-fire the same cycle, looping
            -- until the Z80 finally releases — wasting SDRAM bandwidth
            -- and creating wait_n glitches that confuse the Z80's
            -- T2 sample in turbo (the cassette READ-BIT loop's timing
            -- can't survive that).
            if cpu_req = '1' and req_seen_low = '1' then
              req_addr_q   <= cpu_addr;
              req_we_q     <= cpu_we;
              req_din_q    <= cpu_din;
              req_pending  <= '1';
              req_seen_low <= '0';
              stall_cnt    <= 0;
              cpu_state    <= S_STALL;
            end if;

          when S_STALL =>
            -- Wait BOTH stall_cnt >= STALL_HOLD AND ack_cpu = '1'.
            -- STALL_HOLD sized to exceed worst-case access (incl.
            -- refresh hit) so ack_cpu is always already '1' by the
            -- time the counter expires → deterministic per-access
            -- wait. Counter advances independent of ack so the
            -- transition happens at exactly cpu_clk T + STALL_HOLD.
            if stall_cnt < STALL_HOLD then
              stall_cnt <= stall_cnt + 1;
            elsif ack_cpu = '1' then
              case req_addr_q(1 downto 0) is
                when "00"   => byte_sel := rdata_sd(7  downto 0);
                when "01"   => byte_sel := rdata_sd(15 downto 8);
                when "10"   => byte_sel := rdata_sd(23 downto 16);
                when others => byte_sel := rdata_sd(31 downto 24);
              end case;
              cpu_dout_q  <= byte_sel;
              req_pending <= '0';
              cpu_state   <= S_RELEASE;
            end if;

          when S_RELEASE =>
            -- 4-phase: wait for ack_cpu=0 (handshake fully settled)
            -- before accepting the next op. wait_n is combinational
            -- below — distinguishes "cycle A still wrapping up"
            -- (release) from "cycle B already started" (stall) via
            -- req_seen_low.
            if ack_cpu = '0' then
              cpu_state <= S_IDLE;
            end if;

        end case;
      end if;
    end if;
  end process;

  cpu_dout   <= cpu_dout_q;

  -- Combinational wait_n. Drive '0' (stall the Z80) exactly when the
  -- bridge owes the Z80 a response it can't give yet:
  --   S_STALL                        — op in flight, no data yet.
  --   Any state + cpu_req=1 + req_seen_low=1
  --                                  — a fresh RAM request is present
  --                                    that we haven't captured yet.
  --                                    req_seen_low=1 confirms this is
  --                                    a *new* cycle, not the lingering
  --                                    tail of one we already serviced
  --                                    (which would have req_seen_low=0).
  -- Anything else gets wait_n=1. Non-RAM Z80 cycles (cpu_req=0) never
  -- stall. Cycles we've already serviced (in S_RELEASE waiting for
  -- handshake to settle, still cpu_req=1 lingering) don't stall — the
  -- Z80 sees wait_n=1 and proceeds to T3 with the latched data.
  -- Combinational so there's no 1-cycle latency to race the Z80's
  -- turbo-mode T2 sample.
  cpu_wait_n <= '0' when (cpu_state = S_STALL) or
                         (cpu_req = '1' and req_seen_low = '1')
                else '1';

  -- ===================================================================
  -- sdram_clk side: state machine, SDRAM master signals
  -- ===================================================================
  process(sdram_clk)
  begin
    if rising_edge(sdram_clk) then
      req_sync <= req_sync(0) & req_pending;
    end if;
  end process;
  req_sd <= req_sync(1);

  process(sdram_clk)
  begin
    if rising_edge(sdram_clk) then
      if sdram_rst_n = '0' then
        sdram_state <= SS_IDLE;
        ack_pending <= '0';
        m_valid_q   <= '0';
        m_wstrb_q   <= "0000";
      else
        case sdram_state is

          when SS_IDLE =>
            m_valid_q <= '0';
            if req_sd = '1' then
              -- Capture the cpu-side request regs. They've been
              -- stable since cpu set req_pending; the 2-flop sync
              -- guarantees ≥2 sdram_clk cycles of stability before
              -- this sample.
              req_addr_sd <= req_addr_q;
              req_we_sd   <= req_we_q;
              req_din_sd  <= req_din_q;
              sdram_state <= SS_ISSUE;
            end if;

          when SS_ISSUE =>
            -- Drive the SDRAM master signals. Byte address is
            -- RAM_OFFSET + cpu-relative addr; wstrb / wdata position
            -- by (addr mod 4) — only the wanted byte is touched in
            -- the underlying 32-bit word (writes via DQM, reads
            -- discard the other three).
            m_addr_q <= std_logic_vector(
                          to_unsigned(RAM_OFFSET, 23) +
                          resize(req_addr_sd, 23));
            if req_we_sd = '1' then
              case req_addr_sd(1 downto 0) is
                when "00" =>
                  m_wdata_q <= x"000000" & req_din_sd;
                  m_wstrb_q <= "0001";
                when "01" =>
                  m_wdata_q <= x"0000" & req_din_sd & x"00";
                  m_wstrb_q <= "0010";
                when "10" =>
                  m_wdata_q <= x"00" & req_din_sd & x"0000";
                  m_wstrb_q <= "0100";
                when others =>
                  m_wdata_q <= req_din_sd & x"000000";
                  m_wstrb_q <= "1000";
              end case;
            else
              m_wdata_q <= (others => '0');
              m_wstrb_q <= "0000";
            end if;
            m_valid_q   <= '1';
            sdram_state <= SS_HOLD;

          when SS_HOLD =>
            if m_ready = '1' then
              if req_we_sd = '0' then
                rdata_sd <= m_rdata;
              end if;
              m_valid_q   <= '0';
              ack_pending <= '1';
              sdram_state <= SS_RELEASE;
            end if;

          when SS_RELEASE =>
            -- Wait for cpu side to drop req (4-phase). Clearing
            -- ack here means cpu will eventually see ack=0 and
            -- become ready to issue a new request.
            if req_sd = '0' then
              ack_pending <= '0';
              sdram_state <= SS_IDLE;
            end if;

        end case;
      end if;
    end if;
  end process;

  m_valid <= m_valid_q;
  m_addr  <= m_addr_q;
  m_wdata <= m_wdata_q;
  m_wstrb <= m_wstrb_q;

end architecture;

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

-- Two-master → one-slave SDRAM arbiter. Sits between two PicoRV32-style
-- request streams (port A = PicoRV32 firmware, port B = Z80 user RAM
-- bridge) and the single downstream sdram_bridge.
--
-- Arbitration: strict priority A > B. Once a port is granted, it owns
-- the slave until its `ready` strobes, then arbitration runs again.
-- This avoids tearing a multi-cycle SDRAM transaction by switching
-- ports mid-flight (sdram_bridge is single-issue and stateful).
--
-- Port A is preferred because PicoRV32 instruction fetch is ~25 MIPS
-- and stalls hard if a load takes too long. The Z80 RAM port issues
-- at most ~1 access per ~1.7 µs in normal mode (1.77 MHz Z80 × 3
-- T-states min); it can wait through a PicoRV32 burst without
-- visible regression.

entity sdram_arb is
  port (
    clk      : in  std_logic;
    rst_n    : in  std_logic;

    -- Port A (high priority)
    a_valid  : in  std_logic;
    a_ready  : out std_logic;
    a_addr   : in  std_logic_vector(22 downto 0);
    a_wdata  : in  std_logic_vector(31 downto 0);
    a_wstrb  : in  std_logic_vector(3 downto 0);
    a_rdata  : out std_logic_vector(31 downto 0);

    -- Port B (lower priority)
    b_valid  : in  std_logic;
    b_ready  : out std_logic;
    b_addr   : in  std_logic_vector(22 downto 0);
    b_wdata  : in  std_logic_vector(31 downto 0);
    b_wstrb  : in  std_logic_vector(3 downto 0);
    b_rdata  : out std_logic_vector(31 downto 0);

    -- Master (out to sdram_bridge)
    m_valid  : out std_logic;
    m_ready  : in  std_logic;
    m_addr   : out std_logic_vector(22 downto 0);
    m_wdata  : out std_logic_vector(31 downto 0);
    m_wstrb  : out std_logic_vector(3 downto 0);
    m_rdata  : in  std_logic_vector(31 downto 0)
  );
end entity;

architecture rtl of sdram_arb is
  type owner_t is (OWN_NONE, OWN_A, OWN_B);
  signal owner    : owner_t := OWN_NONE;
  signal eff_owner: owner_t;
  -- One-cycle "lockout" after each m_ready. sdram_bridge's S_DRAIN
  -- state requires mem_valid to drop to 0 for ≥1 cycle before it
  -- accepts a new request. With a single master (PicoRV32) the bus
  -- protocol guarantees that gap naturally — PicoRV32 drops mem_valid
  -- after mem_ready. With multiple masters arbitrated through this
  -- mux, master B's valid can stay high across a master-A transaction
  -- completing (or vice versa) and without the lockout the bridge
  -- would see mem_valid=1 continuously and stall in S_DRAIN forever
  -- (observed as the Z80 locking up on its very first RAM access,
  -- with VRAM left uninitialised — a screen of '@' chars at boot).
  signal lockout  : std_logic := '0';
begin

  -- Registered owner persists across the multi-cycle SDRAM op.
  process(clk)
  begin
    if rising_edge(clk) then
      if rst_n = '0' then
        owner   <= OWN_NONE;
        lockout <= '0';
      else
        -- One-cycle lockout pulse after every m_ready.
        if m_ready = '1' then
          lockout <= '1';
        else
          lockout <= '0';
        end if;

        case owner is
          when OWN_NONE =>
            if lockout = '0' then
              if a_valid = '1' then
                owner <= OWN_A;
              elsif b_valid = '1' then
                owner <= OWN_B;
              end if;
            end if;
          when OWN_A =>
            if m_ready = '1' then
              owner <= OWN_NONE;
            end if;
          when OWN_B =>
            if m_ready = '1' then
              owner <= OWN_NONE;
            end if;
        end case;
      end if;
    end if;
  end process;

  -- Same-cycle bypass for OWN_NONE → request (saves a cycle of arb
  -- latency on first grant). Once the registered owner takes hold,
  -- eff_owner sticks through the bridge's multi-cycle op. Suppressed
  -- during `lockout` so the bridge sees the mem_valid=0 gap it needs
  -- between back-to-back transactions from different masters.
  eff_owner <= OWN_NONE when lockout = '1'             else
               owner    when owner /= OWN_NONE         else
               OWN_A    when a_valid = '1'             else
               OWN_B    when b_valid = '1'             else
               OWN_NONE;

  m_valid <= a_valid when eff_owner = OWN_A else
             b_valid when eff_owner = OWN_B else
             '0';
  m_addr  <= a_addr  when eff_owner = OWN_A else b_addr;
  m_wdata <= a_wdata when eff_owner = OWN_A else b_wdata;
  m_wstrb <= a_wstrb when eff_owner = OWN_A else b_wstrb;

  a_ready <= m_ready when eff_owner = OWN_A else '0';
  b_ready <= m_ready when eff_owner = OWN_B else '0';

  -- rdata fans out to both; the receiver picks it up when its own
  -- ready pulses (it knows its own request was active then).
  a_rdata <= m_rdata;
  b_rdata <= m_rdata;

end architecture;

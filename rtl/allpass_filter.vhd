-- allpass_filter: one of the reverb's 4 all-pass filters (effect #7), in
-- series after the summed combs. A fixed delay of g_length samples, fed back
-- at 0.5 and fed forward, so each echo from the combs is smeared into a
-- burst of smaller ones: the tail gets denser without changing its tone
-- much (Freeverb's version; it subtracts the whole input, not input x 0.5,
-- so it is only close to a true all-pass).
--
--   bufout = buffer[wr_ptr - g_length]
--   write: buffer[wr_ptr] = in + bufout / 2                (saturated)
--   out    = bufout - in                                   (saturated)
--
--   sample_in  : Q1.23 (the summed combs, or the previous all-pass)
--   sample_out : Q1.23, saturated
--
-- No multiplier: / 2 is shift_right(bufout, 1), an arithmetic shift that
-- rounds down, as the model's >> 1 (a gain_stage at 0.5 would round to
-- nearest and differ by 1 LSB on odd samples). Both sums can go over full
-- scale (in + bufout / 2 up to 1.5x, bufout - in up to 2x), so both
-- saturate at 25 bits, as delay_stage's write_add.
--
-- Golden model: allpass_fixed in model/reverb_model.py (bit-exact).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1'):
--   edge 0: s_ram_rdata already holds bufout; both sums registered:
--           sample_out and sample_out_valid, s_wr_data and s_wr_en
--   edge 1: RAM written at s_wr_ptr; s_wr_ptr + 1
--   edge 2: s_ram_rdata reads the next sample's bufout
-- Latency 1 clock; samples at least 3 clocks apart (~2048 in the design).

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity allpass_filter is
    generic (
        g_length    : positive := 605; -- the delay, in samples (< 2**g_addr_bits)
        g_addr_bits : natural  := 10   -- buffer = 2**10 = 1024 samples (fits every all-pass)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity allpass_filter;

architecture rtl of allpass_filter is

    -- The buffer, in the block RAM pattern (as comb_filter).

    type t_ram is array (0 to 2 ** g_addr_bits - 1) of signed(23 downto 0);

    signal s_ram : t_ram := (others => (others => '0'));

    signal s_wr_ptr    : unsigned(g_addr_bits - 1 downto 0) := (others => '0'); -- where the next sample is written
    signal s_rd_addr   : unsigned(g_addr_bits - 1 downto 0);                    -- s_wr_ptr - g_length
    signal s_wr_en     : std_logic;                                             -- one clock: write s_wr_data
    signal s_wr_data   : signed(23 downto 0);                                   -- in + bufout / 2
    signal s_ram_rdata : signed(23 downto 0);                                   -- bufout: the sample g_length back

begin

    -- A g_length that doesn't fit the buffer stops the build (as comb_filter).
    assert g_length < 2 ** g_addr_bits
        report "allpass_filter: g_length must be less than the buffer, 2**g_addr_bits"
        severity failure;

-- ---- 1. Buffer --------------------------------------------------------
-- TODO: s_rd_addr, g_length behind s_wr_ptr, and the ram process: write
--   s_wr_data at s_wr_ptr when s_wr_en, read s_ram_rdata from s_rd_addr
--   every clock. The same as comb_filter's section 1.

-- ---- 2. The two sums --------------------------------------------------
-- TODO: process sums. Defaults every clock: sample_out_valid <= '0',
--   s_wr_en <= '0'. On sample_in_valid:
--     sample_out <= saturated s_ram_rdata - sample_in   (bufout - in:
--                   the order matters, the other way flips every output)
--     s_wr_data  <= saturated sample_in + shift_right(s_ram_rdata, 1)
--     sample_out_valid <= '1', s_wr_en <= '1'
--   Each sum at 25 bits (resize both sides first), then the clamp to
--   2**23 - 1 .. -2**23, as comb_filter's write_add. sample_in is only
--   needed on its valid clock, so no s_dry.

-- ---- 3. Pointer -------------------------------------------------------
-- TODO: process pointer, as comb_filter's: s_wr_ptr + 1 on s_wr_en
--   (wraps by itself); reset (the outer if) puts it back to 0.

end architecture rtl;

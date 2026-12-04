-- comb_filter: one of the reverb's 8 comb filters (effect #7). A fixed delay
-- of g_length samples with feedback, and a one-pole low-pass ("damping")
-- inside the loop, so treble dies away faster than bass, like a real room.
--
--   out    = buffer[wr_ptr - g_length]                       (sample_out)
--   store  = out x (1 - damp) + store x damp                 (saturated)
--   write: buffer[wr_ptr] = in + store x feedback            (saturated)
--
--   sample_in  : Q1.23 (the reverb input, already shifted down by 6)
--   feedback   : Q.15, 0 .. just below 1.0 (room size; 0.70 .. 0.98)
--   damp       : Q.15, 0 bright .. 0.4 dark (Freeverb's range)
--   sample_out : Q1.23, the sample read g_length back (not a mix)
--
-- Like delay_stage with a fixed delay, the mix replaced by the damping
-- filter, and the feedback taken from the filter's output, not the echo.
-- The reverb top clamps feedback and damp; this block trusts them.
--
-- Golden model: comb_fixed in model/reverb_model.py (bit-exact, same order
-- of operations and the same gain_stage rounding).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1'):
--   edge 0: s_ram_rdata already holds out; the two damping gain_stages
--           start (out and the OLD s_store); hold sample_in
--   edge 1: sample_out = out, sample_out_valid; damping products ready
--   edge 2: s_store = the saturated sum of the two products
--   edge 3: store x feedback ready (feedback gain_stage)
--   edge 4: write data = held input + that product (saturated); write
--   edge 5: RAM written at s_wr_ptr; s_wr_ptr + 1
-- Latency 1 clock; the whole update takes 5, against ~2048 per sample.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity comb_filter is
    generic (
        g_length    : positive := 1215; -- the delay, in samples (< 2**g_addr_bits)
        g_addr_bits : natural  := 11    -- buffer = 2**11 = 2048 samples (fits every comb)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        feedback         : in    signed(17 downto 0); -- Q.15, room size
        damp             : in    signed(17 downto 0); -- Q.15, damping
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity comb_filter;

architecture rtl of comb_filter is

    -- The buffer, in the block RAM pattern (as delay_stage).

    type t_ram is array (0 to 2 ** g_addr_bits - 1) of signed(23 downto 0);

    signal s_ram : t_ram := (others => (others => '0'));

    signal s_wr_ptr    : unsigned(g_addr_bits - 1 downto 0) := (others => '0'); -- where the next sample is written
    signal s_rd_addr   : unsigned(g_addr_bits - 1 downto 0);                    -- s_wr_ptr - g_length
    signal s_wr_en     : std_logic;                                             -- one clock: write s_wr_data at s_wr_ptr
    signal s_wr_data   : signed(23 downto 0);                                   -- in + store x feedback
    signal s_ram_rdata : signed(23 downto 0);                                   -- out: the sample g_length back

    signal s_dry : signed(23 downto 0); -- sample_in held until the write add

    signal s_keep_gain   : signed(17 downto 0);                    -- 1 - damp, Q.15
    signal s_out_part    : signed(23 downto 0);                    -- out x (1 - damp)
    signal s_store_part  : signed(23 downto 0);                    -- store x damp
    signal s_damp_valid  : std_logic;                              -- one clock: both parts are new
    signal s_store       : signed(23 downto 0) := (others => '0'); -- the low-pass's state (its output)
    signal s_store_valid : std_logic;                              -- one clock: s_store is new

    signal s_fb_store       : signed(23 downto 0); -- store x feedback
    signal s_fb_store_valid : std_logic;           -- one clock: s_fb_store is new

begin

-- ---- 1. Buffer --------------------------------------------------------
-- TODO: the read address (a fixed distance behind the write pointer:
--   g_length is a natural, so to_unsigned(g_length, g_addr_bits)), and
--   the ram process: write s_wr_data at s_wr_ptr when s_wr_en, read
--   s_ram_rdata from s_rd_addr every clock. Same as delay_stage.

-- ---- 2. Output --------------------------------------------------------
-- TODO: a process. On sample_in_valid: sample_out <= s_ram_rdata, and
--   hold sample_in in s_dry for the write add (section 5).
--   sample_out_valid: '1' for one clock, the clock after sample_in_valid
--   (default '0', as delay_stage's mix_add).

-- ---- 3. Damping: store = out x (1 - damp) + store x damp -------------
-- A crossfade between the new sample and the old store, the same shape
-- as delay_stage's mix (the weights add to 1.0, so the sum stays in
-- range; saturate anyway, rounding can put it 1 LSB over).
-- TODO:
--   s_keep_gain <= 32768 - damp (1.0 - damp in Q.15).
--   gain_stage out_damp:   s_ram_rdata x s_keep_gain -> s_out_part,
--                          started by sample_in_valid; its valid is
--                          s_damp_valid.
--   gain_stage store_damp: s_store x damp -> s_store_part, started by
--                          sample_in_valid (valid out: open).
--   process store_add: on s_damp_valid, s_store <= the saturated sum of
--                      the two parts (25 bits, as write_add);
--                      s_store_valid '1' for one clock.
--   Reset: s_store back to 0 (a held store is a held state, like the
--   pointer).

-- ---- 4. Feedback: store x feedback -----------------------------------
-- TODO: gain_stage fb_gain: s_store x feedback -> s_fb_store, started
--   by s_store_valid; its valid is s_fb_store_valid.

-- ---- 5. Write add and pointer ----------------------------------------
-- TODO: process write_add: on s_fb_store_valid, s_wr_data <= the
--   saturated s_dry + s_fb_store; s_wr_en '1' for one clock (as
--   delay_stage). Process pointer: s_wr_ptr + 1 on s_wr_en; reset to 0.

end architecture rtl;

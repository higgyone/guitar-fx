-- reverb_stage: the reverb (effect #7). Freeverb, mono, at 48 kHz.
--
--   dry ----------------------------------------------------+
--    |                                                      |
--    +-> >> 6 -+-> comb 1215 -+                             v
--              +-> comb 1293 -+                       dry x (1 - mix)
--              +-> ...        +-> sum (saturated) -> all-pass 605      +
--              +-> comb 1760 -+   -> 480 -> 371 -> 245 -> wet x mix -> sum -> out
--
-- 8 comb filters in parallel (comb_filter: a delay with damped feedback,
-- each a different length so their echoes don't line up) make the decay;
-- their sum goes through 4 all-passes in series (allpass_filter), which
-- smear each echo into many, so the tail sounds smooth, not like repeats.
-- Then a crossfade with the dry signal, as delay_stage's mix.
--
--   sample_in  : Q1.23
--   feedback   : Q.15, the combs' feedback: the room size (Freeverb 0.70
--                small .. 0.98 huge; clamped here to 0 .. 0.98)
--   damp       : Q.15, the combs' damping: 0 bright .. 0.4 dark (clamped
--                here to 0 .. 0.4)
--   mix        : Q.15, 0 dry only .. 1.0 (0x8000) reverb only (clamped
--                here to 0 .. 1.0)
--   sample_out : Q1.23, saturated
--
-- Why the input is shifted right by 6 (x 1/64, Freeverb's 0.015): 8 combs
-- are summed, and each rings up to many times its input at high feedback.
-- The shift keeps the sum inside full scale. It is an arithmetic shift
-- (rounds down), as the model's >> 6: no multiplier.
--
-- Why the clamps: feedback 1.0 or more never fades (and > 0.98 rings for
-- many seconds and saturates); damp above 0.5 can make a comb's store add
-- overflow (comb_filter_tb test 5); mix above 1.0 would make the dry gain
-- 1 - mix negative and flip the dry signal. comb_filter trusts its feedback
-- and damp, so this block has to clamp them.
--
-- Golden model: reverb_fixed in model/reverb_model.py (bit-exact).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1';
-- "edge n: x" = x is registered on edge n, ready after it):
--   edge 0:    s_dry <= sample_in; s_comb_in <= sample_in >> 6, valid
--   edge 1:    the 8 comb outputs, all on the same edge (latency 1)
--   edge 2:    s_ap_sample(0) = their saturated sum, valid
--   edge 3..6: the 4 all-passes, one edge each (latency 1):
--              s_ap_sample(4), the wet signal, after edge 6
--   edge 7:    both mix products (the two gain_stages)
--   edge 8:    sample_out, sample_out_valid
-- Latency 9 clocks (out 9 clocks after the input, as the comb's 1). The combs need samples at least 6 clocks apart, the
-- all-passes 3; in the design they are ~2048 apart.
--
-- Resources: 8 combs x 2048 + 4 all-passes x 1024 samples of 24 bits =
-- about 14.5 RAMB36 (the Arty has 50); 8 combs x 3 gain_stages + 2 for the
-- mix = 26 DSPs (90 on the chip).

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity reverb_stage is
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        feedback         : in    signed(17 downto 0); -- Q.15, room size (combs' feedback)
        damp             : in    signed(17 downto 0); -- Q.15, damping (combs' low-pass)
        mix              : in    signed(17 downto 0); -- Q.15, reverb level
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity reverb_stage;

architecture rtl of reverb_stage is

    -- Freeverb's lengths at 44.1 kHz, scaled to 48 kHz and rounded (as
    -- COMB_N and ALLPASS_N in model/reverb_model.py). Each length is a
    -- generic of its own comb or all-pass.

    type t_lengths is array (natural range <>) of positive;

    constant c_comb_lengths    : t_lengths(0 to 7) := (1215, 1293, 1390, 1476, 1548, 1623, 1695, 1760);
    constant c_allpass_lengths : t_lengths(0 to 3) := (605, 480, 371, 245);

    constant c_input_shift : natural := 6;     -- input x 1/64
    constant c_fb_max      : integer := 32113; -- 0.98 in Q.15 (Freeverb's largest room)
    constant c_damp_max    : integer := 13107; -- 0.4 in Q.15 (Freeverb's darkest)

    -- One sample signal per comb, and per all-pass stage.

    type t_samples is array (natural range <>) of signed(23 downto 0);

    -- 1. The input.
    signal s_dry           : signed(23 downto 0); -- sample_in held for the mix (9 clocks later)
    signal s_comb_in       : signed(23 downto 0); -- sample_in >> 6, to every comb
    signal s_comb_in_valid : std_logic;           -- one clock: s_comb_in is new

    -- 2. The clamps (use these, not the ports).
    signal s_feedback : signed(17 downto 0); -- 0 .. 0.98
    signal s_damp     : signed(17 downto 0); -- 0 .. 0.4
    signal s_mix      : signed(17 downto 0); -- 0 .. 1.0
    signal s_dry_gain : signed(17 downto 0); -- 1 - mix

    -- 3. The combs: one output and one valid each. The valids all come on
    -- the same clock (same input, same latency), so only index 0 is used.
    signal s_comb_out   : t_samples(0 to 7);
    signal s_comb_valid : std_logic_vector(0 to 7);

    -- 4 and 5. The all-pass chain: index 0 is the comb sum (into the first
    -- all-pass), index i + 1 the output of all-pass i, so index 4 is the
    -- wet signal. Chained by valid: each all-pass starts on the one before.
    signal s_ap_sample : t_samples(0 to 4);
    signal s_ap_valid  : std_logic_vector(0 to 4);

    -- 6. The mix.
    signal s_dry_mix   : signed(23 downto 0); -- dry x (1 - mix)
    signal s_wet_mix   : signed(23 downto 0); -- wet x mix
    signal s_mix_valid : std_logic;           -- one clock: both products are new

begin

    -- ---- 1. Input ---------------------------------------------------------

    -- On sample_in_valid: hold the input in s_dry for the mix (8 clocks
    -- later), and send it to the combs shifted right by 6 (x 1/64, an
    -- arithmetic shift: rounds down, as the model's >> 6, no multiplier).
    -- s_comb_in_valid is '1' for one clock.
    -- Reset: s_dry and s_comb_in hold no state (each sample overwrites
    -- them), so they aren't cleared. The reset branch only stops a valid
    -- going to the combs during reset. Nothing downstream could write then
    -- anyway (the combs' gain_stages and the all-passes' sums are held in
    -- reset), so this is belt and braces: no sample starts during reset.
    input_stage : process (clk) is
    begin

        if rising_edge(clk) then
            s_comb_in_valid <= '0';                                       -- default: no new sample

            if (reset = '1') then
                null;                                                     -- no sample starts during reset
            elsif (sample_in_valid = '1') then
                s_dry           <= sample_in;
                s_comb_in       <= shift_right(sample_in, c_input_shift); -- x 1/64, rounds down
                s_comb_in_valid <= '1';
            end if;
        end if;

    end process input_stage;

    -- ---- 2. Clamps --------------------------------------------------------

    -- The ports come straight from ctrl_regs, so any 16-bit value can
    -- arrive; everything below uses the clamped copies (reasons in the
    -- header). Combinational: a register write takes effect at once.

    -- Feedback (room size): at most 0.98, Freeverb's largest room. Higher
    -- rings for many seconds and saturates; 1.0 would never fade.
    s_feedback <= to_signed(c_fb_max, 18) when feedback >= c_fb_max else -- 0.98 or more: 0.98 (32113)
                  to_signed(0, 18) when feedback < 0 else                -- negative: no feedback
                  feedback;

    -- Damping: at most 0.4, Freeverb's darkest (from 0.5 up the combs'
    -- store add can overflow).
    s_damp <= to_signed(c_damp_max, 18) when damp >= c_damp_max else -- 0.4 or more: 0.4 (13107, 0x3333)
              to_signed(0, 18) when damp < 0 else                    -- negative: no damping
              damp;

    -- Mix: 0 .. 1.0. Exactly 1.0 is allowed (reverb only); above it the
    -- dry gain 1 - mix would go negative and flip the dry signal.
    s_mix <= to_signed(32768, 18) when mix >= 32768 else -- 1.0 or more: 1.0 (0x8000), reverb only
             to_signed(0, 18) when mix < 0 else          -- negative: 0, dry only
             mix;

    -- The mix is a crossfade: the dry gain is 1.0 - mix (32768 is 1.0 in
    -- Q.15), so the two gains always add up to 1.0.
    s_dry_gain <= to_signed(32768, 18) - s_mix;

-- ---- 3. The 8 combs ---------------------------------------------------
-- TODO: a for-generate, one comb_filter per length (new VHDL: see below).
--   combs : for i in c_comb_lengths'range generate
--       comb : entity work.comb_filter
--           generic map (g_length => c_comb_lengths(i), g_addr_bits => 11)
--           port map (... sample_in => s_comb_in, ... feedback => s_feedback,
--                     damp => s_damp, sample_out => s_comb_out(i),
--                     sample_out_valid => s_comb_valid(i));
--   end generate combs;
--   The loop runs when the design is built, not while it runs: it makes 8
--   separate comb_filters, each with its own length, buffer and DSPs, all
--   working at once. i is a constant inside each copy.

-- ---- 4. Comb sum ------------------------------------------------------
-- TODO: process comb_sum. On s_comb_valid(0): add the 8 outputs at 27
--   bits (8 x full scale needs 3 more bits than 24: resize each one, and
--   use a for loop over the 8 inside the process), saturate to Q1.23 into
--   s_ap_sample(0), s_ap_valid(0) '1' for one clock (default '0').
--   Same reset question as section 1.

-- ---- 5. The 4 all-passes ----------------------------------------------
-- TODO: a for-generate, as section 3, over c_allpass_lengths, with
--   g_addr_bits => 10. All-pass i reads s_ap_sample(i) / s_ap_valid(i)
--   and writes s_ap_sample(i + 1) / s_ap_valid(i + 1): that index shift
--   chains them in series.

-- ---- 6. Mix: out = dry x (1 - mix) + wet x mix -------------------------
-- TODO: as mod_delay_stage's mix (two gain_stages and mix_add):
--   gain_stage dry_gain: s_dry x s_dry_gain -> s_dry_mix, started by
--                        s_ap_valid(4) (valid out: open; same latency)
--   gain_stage wet_gain: s_ap_sample(4) x s_mix -> s_wet_mix, started by
--                        s_ap_valid(4); its valid is s_mix_valid
--   process mix_add:     on s_mix_valid, sample_out <= the saturated sum
--                        (25 bits); sample_out_valid '1' for one clock.

end architecture rtl;

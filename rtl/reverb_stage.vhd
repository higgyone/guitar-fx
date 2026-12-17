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
--   edge 2:    s_comb_sum_a / _b = two partial sums of 4 (Q3.23), valid
--   edge 3:    s_ap_sample(0) = their sum, saturated, valid
--   edge 4..7: the 4 all-passes, one edge each (latency 1):
--              s_ap_sample(4), the wet signal, after edge 7
--   edge 8:    both mix products (the two gain_stages)
--   edge 9:    sample_out, sample_out_valid
-- Latency 10 clocks (out 10 clocks after the input, as the comb's 1). The combs need samples at least 6 clocks apart, the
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
    signal s_dry           : signed(23 downto 0); -- sample_in held for the mix (read at edge 8)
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

    -- 4a. The comb sum, first half: two partial sums of four combs each.
    -- Q3.23 (26 bits): 4 x full scale can't wrap.
    signal s_comb_sum_a     : signed(25 downto 0); -- combs 0 .. 3
    signal s_comb_sum_b     : signed(25 downto 0); -- combs 4 .. 7
    signal s_comb_sum_valid : std_logic;           -- one clock: both partial sums are new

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

    -- One comb_filter per length, all in parallel: the same input, feedback
    -- and damping, each its own delay (c_comb_lengths(i)) and its own output
    -- s_comb_out(i). The for-generate runs when the design is built, not
    -- while it runs: it makes 8 separate combs (combs(0).comb ..
    -- combs(7).comb), each with its own buffer and DSPs; i is a constant in
    -- each copy. 11 address bits: a 2048-sample buffer fits the longest
    -- (1760).

    combs : for i in c_comb_lengths'range generate

        comb : entity work.comb_filter
            generic map (
                g_length    => c_comb_lengths(i),
                g_addr_bits => 11
            )
            port map (
                clk              => clk,
                reset            => reset,
                sample_in        => s_comb_in,
                sample_in_valid  => s_comb_in_valid,
                feedback         => s_feedback,
                damp             => s_damp,
                sample_out       => s_comb_out(i),
                sample_out_valid => s_comb_valid(i)
            );

    end generate combs;

    -- ---- 4. Comb sum ------------------------------------------------------

    -- In two clocks, for timing: all 8 added and saturated in one clock was
    -- the design's worst path (14 logic levels, +0.073 ns). As the model's
    -- sat24(sum(...)): everything added first, saturated once at the end, so
    -- the output is unchanged (bit-exact); only the latency grows by 1.

    -- 4a. On the combs' valid (all 8 arrive on the same clock, so index 0 is
    -- enough): two partial sums of four, Q3.23, and pulse s_comb_sum_valid.
    -- No saturation here: 26 bits hold 4 x full scale.
    -- Reset: as input_stage, no state to clear; it only stops a valid.
    comb_sum_halves : process (clk) is
    begin

        if rising_edge(clk) then
            s_comb_sum_valid <= '0';                                                                                                               -- default: no new sample

            if (reset = '1') then
                null;                                                                                                                              -- no sample starts during reset
            elsif (s_comb_valid(0) = '1') then                                                                                                     -- the 8 comb outputs are ready
                s_comb_sum_a     <= resize(s_comb_out(0), 26) + resize(s_comb_out(1), 26) + resize(s_comb_out(2), 26) + resize(s_comb_out(3), 26); -- Q3.23, 26 bits
                s_comb_sum_b     <= resize(s_comb_out(4), 26) + resize(s_comb_out(5), 26) + resize(s_comb_out(6), 26) + resize(s_comb_out(7), 26); -- Q3.23, 26 bits
                s_comb_sum_valid <= '1';
            end if;
        end if;

    end process comb_sum_halves;

    -- 4b. On s_comb_sum_valid: add the two partial sums (Q4.23, 27 bits: 8 x
    -- full scale can't wrap), saturate once to Q1.23 into s_ap_sample(0), the
    -- first all-pass's input, and pulse s_ap_valid(0).
    comb_sum : process (clk) is

        variable v_comb_sum : signed(26 downto 0); -- the sum, 3 bits wider: can't wrap

    begin

        if rising_edge(clk) then
            s_ap_valid(0) <= '0';                                                  -- default: no new sample

            if (reset = '1') then
                null;                                                              -- no sample starts during reset
            elsif (s_comb_sum_valid = '1') then                                    -- both partial sums are ready
                v_comb_sum := resize(s_comb_sum_a, 27) + resize(s_comb_sum_b, 27);

                if (v_comb_sum > to_signed(2 ** 23 - 1, 27)) then                  -- above the biggest Q1.23 value
                    v_comb_sum := to_signed(2 ** 23 - 1, 27);
                elsif (v_comb_sum < to_signed(-2 ** 23, 27)) then                  -- below the most negative
                    v_comb_sum := to_signed(-2 ** 23, 27);
                end if;

                s_ap_sample(0) <= v_comb_sum(23 downto 0);                         -- saturated, so it fits Q1.23
                s_ap_valid(0)  <= '1';
            end if;
        end if;

    end process comb_sum;

    -- ---- 5. The 4 all-passes ----------------------------------------------

    -- In series: all-pass i reads s_ap_sample(i) / s_ap_valid(i) and writes
    -- s_ap_sample(i + 1) / s_ap_valid(i + 1); that index shift chains them,
    -- from the comb sum (index 0) to the wet signal (index 4), so the arrays
    -- have one more entry than there are all-passes. Each starts on the valid
    -- of the one before (latency 1 each). 10 address bits: a 1024-sample
    -- buffer fits the longest (605).

    all_passes : for i in c_allpass_lengths'range generate

        allpass : entity work.allpass_filter
            generic map (
                g_length    => c_allpass_lengths(i),
                g_addr_bits => 10
            )
            port map (
                clk              => clk,
                reset            => reset,
                sample_in        => s_ap_sample(i),
                sample_in_valid  => s_ap_valid(i),
                sample_out       => s_ap_sample(i + 1),
                sample_out_valid => s_ap_valid(i + 1)
            );

    end generate all_passes;

    -- ---- 6. Mix: out = dry x (1 - mix) + wet x mix -------------------------

    -- A crossfade, as mod_delay_stage's mix (model: the last line of
    -- reverb_fixed). Both gains start on the wet signal's valid
    -- (s_ap_valid(4)); s_dry still holds this sample's input (written at
    -- edge 0, not again until the next sample, ~2048 clocks later).

    -- Dry x (1 - mix). Its valid is the "go" for the output add.
    dry_mix_gain : entity work.gain_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_dry,
            sample_in_valid  => s_ap_valid(4),
            gain             => s_dry_gain,
            sample_out       => s_dry_mix,
            sample_out_valid => s_mix_valid
        );

    -- Wet x mix: the same clock in and out as dry_mix_gain, so the two
    -- products arrive together (its own valid isn't needed).
    wet_mix_gain : entity work.gain_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_ap_sample(4),
            sample_in_valid  => s_ap_valid(4),
            gain             => s_mix,
            sample_out       => s_wet_mix,
            sample_out_valid => open
        );

    -- The output: s_dry_mix + s_wet_mix. The weights add up to 1.0, so the
    -- sum stays in range (each product is rounded, so it can be 1 LSB over:
    -- saturate anyway, as comb_sum does). Pulses sample_out_valid.
    mix_add : process (clk) is

        variable v_mix_sum : signed(24 downto 0); -- the sum, 1 bit wider: can't wrap

    begin

        if rising_edge(clk) then
            sample_out_valid <= '0';                                        -- default: no new sample

            if (reset = '1') then
                null;                                                       -- no sample goes out during reset
            elsif (s_mix_valid = '1') then                                  -- both products are ready
                v_mix_sum := resize(s_dry_mix, 25) + resize(s_wet_mix, 25);

                if (v_mix_sum > to_signed(2 ** 23 - 1, 24)) then            -- above the biggest Q1.23 value
                    sample_out <= to_signed(2 ** 23 - 1, 24);
                elsif (v_mix_sum < to_signed(-2 ** 23, 24)) then            -- below the most negative
                    sample_out <= to_signed(-2 ** 23, 24);
                else
                    sample_out <= resize(v_mix_sum, 24);                    -- fits: back to 24 bits
                end if;

                sample_out_valid <= '1';
            end if;
        end if;

    end process mix_add;

end architecture rtl;

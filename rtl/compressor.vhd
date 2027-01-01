-- compressor: evens out the level, loud notes turned down, quiet ones
-- left alone, then all of it turned back up (effect #8, with the gate).
-- In the chain: ADC -> hum_notch -> noise_gate -> compressor -> distortion -> ... -> reverb.
--
--   x --+----------------------------------------------------------> x g --> out
--       |                                                              ^
--       +--> abs --> envelope --> log2 --> gain curve --> exp2 --------+
--                   (the meter)  (dB-ish)      |
--                                              +--> gain_reduction (the GR meter)
--
-- Per sample, in this order (the same as comp_fixed in the model):
--   1. a     = abs(x) << g_env_frac_bits      (8 extra fraction bits)
--   2. env   = env + (a - env) >> attack_shift  if a > env  (attack, 8: 5.3 ms)
--      env   = env + (a - env) >> 13            otherwise   (release, 171 ms)
--   3. level = log2 of (env >> g_env_frac_bits), in log2 units x 1024,
--              0 = full scale (1 unit = 6.02 dB, 1 LSB = 0.006 dB):
--                env 0: -23 x 1024 (the lowest level)
--                else:  p = position of the leading 1 (0 .. 23)
--                       i = the 6 bits just below it
--                       level = (p - 23) x 1024 + c_log2_table(i)
--   4. over  = level - threshold, 0 if below (hard knee)
--      red   = (over x slope) >> 16          (the gain reduction: the meter)
--      gain  = makeup - red                  (log2 units x 1024)
--   5. g     = exp2(gain), Q.15 (32768 = 1.0, up to ~16.0 for +24 dB):
--                w = gain >> 10 (whole part, rounds down)
--                m = c_exp2_table(bits 9 .. 4 of gain)
--                g = m << w if w >= 0, m >> -w if not
--      out   = x g (gain_stage: round, saturate)
-- Everything starts at zero: env 0 (the lowest level, no gain reduction).
--
--   sample_in      : Q1.23
--   threshold      : log2 units x 1024, signed, 0 or below:
--                    round(dBFS / 6.0206 x 1024); -24 dBFS = -4082
--   slope          : 1 - 1/ratio, Q0.16: 1:1 = 0, 4:1 = 49152, inf:1 = 65535
--   makeup         : log2 units x 1024, 0 .. 4095 = 0 .. +24.07 dB; +6 dB = 1020
--   attack_shift   : n, 4 .. 8 (ctrl_regs clamps it): the envelope closes
--                    1/2**n of the gap per sample; 4 = 0.33 ms, 6 = 1.3 ms,
--                    8 = 5.3 ms. Smaller = faster.
--   gain_reduction : red, log2 units x 1024 (0 = none; 1024 = 6.02 dB)
--   sample_out     : Q1.23, saturated
--
-- Golden model: comp_fixed in model/compressor_model.py (bit-exact). The
-- tables are LOG2_TABLE and EXP2_TABLE from it (the middle of each slot).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1';
-- "edge n: x" = x is registered on edge n, ready after it). One step per
-- edge, as the gate; merge stages later only if timing allows:
--   edge 0:  s_abs (step 1: abs, << g_env_frac_bits), s_x <= sample_in
--   edge 1:  s_env (step 2: attack / release)
--   edge 2:  s_e, s_lead, s_zero (step 3: find the leading 1)
--   edge 3:  s_index (step 3: the 6 bits below it, a shift)
--   edge 4:  s_level (step 3: the table and the sum)
--   edge 5:  s_over (step 4: subtract, clamp at 0)
--   edge 6:  s_red (step 4: x slope, >> 16), also gain_reduction
--   edge 7:  s_gain_log (step 4: makeup - red)
--   edge 8:  s_whole, s_mant (step 5: exp2's whole part and table)
--   edge 9:  s_gain (step 5: exp2's shift)
--   edge 10: gain_stage: s_x x s_gain (step 5), sample_out_valid
-- The leading-1 search and its shift, and exp2's table and its shift, are
-- split over two edges each: each pair would be deep logic in one clock,
-- and the board has little timing margin (WNS +0.073 ns at 98.3 MHz on
-- 2026-12-16). abs and the envelope are split too (2026-12-17): the gate's
-- gain_stage rounds and saturates after its register, so its sample_out
-- is the end of a carry chain; abs + the envelope's subtract and add
-- after it in the same clock missed timing by 1.26 ns (11.3 ns path).
-- Latency 11 clocks. Samples must be at least 10 clocks apart (they are
-- about 2048 apart): s_x is read at edge 10 and overwritten at the next
-- sample's edge 0. No Block RAM (the tables are 64-entry LUT ROMs); two
-- multipliers (over x slope, and the gain_stage).
--
-- Needs gain_stage with a g_gain_width generic (default 18): g here goes
-- up to 521 456 (+24 dB), so 21 bits signed, Q6.15.
--
-- Skeleton (header, entity, signals, tables, process shells, the gain_stage
-- instance) by Claude, 2026-12-16; the datapath code in each process is the
-- user's.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity compressor is
    generic (
        g_release_shift : natural := 13; -- envelope falls 1/8192 per sample: 171 ms
        g_env_frac_bits : natural := 8   -- extra fraction bits in s_env
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        threshold        : in    signed(15 downto 0);   -- log2 units x 1024, 0 or below
        slope            : in    unsigned(15 downto 0); -- 1 - 1/ratio, Q0.16
        makeup           : in    unsigned(11 downto 0); -- log2 units x 1024, 0 .. +24 dB
        attack_shift     : in    unsigned(3 downto 0);  -- envelope rises 1/(2**attack_shift) per sample
        gain_reduction   : out   unsigned(15 downto 0); -- the meter: red, log2 units x 1024
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity compressor;

architecture rtl of compressor is

    -- ---- Fixed formats ------------------------------------------------------

    constant c_env_width : natural := 25 + g_env_frac_bits; -- s_env: 0 .. 2**(23 + frac), signed
    constant c_log_one   : natural := 1024;                 -- 1.0 log2 unit (6.02 dB)
    constant c_full_bit  : natural := 23;                   -- env (Q1.23) = 2**23 is full scale

    -- ---- The tables (from model/compressor_model.py, the middle of each slot)

    type t_table is array (0 to 63) of natural;

    -- round(log2(1 + (i + 0.5) / 64) x 1024): the fraction of the level
    constant c_log2_table : t_table :=
    (
        11,
        34,
        57,
        79,
        100,
        122,
        143,
        164, -- 0 .. 7
        184,
        204,
        224,
        244,
        264,
        283,
        302,
        320, -- 8 .. 15
        339,
        357,
        375,
        393,
        411,
        428,
        445,
        462, -- 16 .. 23
        479,
        495,
        512,
        528,
        544,
        560,
        576,
        591, -- 24 .. 31
        607,
        622,
        637,
        652,
        667,
        681,
        696,
        710, -- 32 .. 39
        724,
        738,
        752,
        766,
        780,
        793,
        807,
        820, -- 40 .. 47
        833,
        846,
        859,
        872,
        885,
        898,
        910,
        922, -- 48 .. 55
        935,
        947,
        959,
        971,
        983,
        995,
        1007,
        1018 -- 56 .. 63
    );

    -- round(2 ** ((i + 0.5) / 64) x 32768): the gain's mantissa, Q.15 (1.0 .. ~2.0)
    constant c_exp2_table : t_table :=
    (
        32946,
        33305,
        33667,
        34034,
        34405,
        34779,
        35158,
        35541, -- 0 .. 7
        35928,
        36319,
        36715,
        37114,
        37518,
        37927,
        38340,
        38757, -- 8 .. 15
        39180,
        39606,
        40037,
        40473,
        40914,
        41360,
        41810,
        42265, -- 16 .. 23
        42726,
        43191,
        43661,
        44137,
        44617,
        45103,
        45594,
        46091, -- 24 .. 31
        46593,
        47100,
        47613,
        48131,
        48655,
        49185,
        49721,
        50262, -- 32 .. 39
        50810,
        51363,
        51922,
        52488,
        53059,
        53637,
        54221,
        54811, -- 40 .. 47
        55408,
        56012,
        56622,
        57238,
        57861,
        58491,
        59128,
        59772, -- 48 .. 55
        60423,
        61081,
        61746,
        62419,
        63098,
        63785,
        64480,
        65182  -- 56 .. 63
    );

    -- 1-2. abs and the envelope (the meter)

    signal s_x         : signed(23 downto 0);                                 -- sample_in held for the gain_stage
    signal s_abs       : signed(c_env_width - 1 downto 0) := (others => '0'); -- a = abs(x) << frac: 0 .. 2**(23 + frac)
    signal s_abs_valid : std_logic;                                           -- one clock: s_abs is new
    signal s_env       : signed(c_env_width - 1 downto 0) := (others => '0'); -- the envelope, Q1.23 + g_env_frac_bits
    signal s_env_valid : std_logic;                                           -- one clock: s_env is new

    -- 3. log2 of the envelope

    signal s_e           : unsigned(23 downto 0) := (others => '0'); -- the envelope, Q1.23, held for the shift
    signal s_lead        : natural range 0 to 23 := 0;               -- p: position of the leading 1
    signal s_zero        : std_logic             := '1';             -- '1': env is 0 (no leading 1)
    signal s_find_valid  : std_logic;                                -- one clock: s_e / s_lead / s_zero are new
    signal s_index       : unsigned(5 downto 0)  := (others => '0'); -- i: the 6 bits below the leading 1
    signal s_index_valid : std_logic;                                -- one clock: s_index is new
    signal s_level       : signed(15 downto 0)   := (others => '0'); -- level: -23552 .. 1018
    signal s_level_valid : std_logic;                                -- one clock: s_level is new

    -- 4. The gain curve

    signal s_over           : unsigned(15 downto 0) := (others => '0'); -- level - threshold, 0 or more
    signal s_over_valid     : std_logic;                                -- one clock: s_over is new
    signal s_red            : unsigned(15 downto 0) := (others => '0'); -- (over x slope) >> 16: the meter
    signal s_red_valid      : std_logic;                                -- one clock: s_red is new
    signal s_gain_log       : signed(16 downto 0)   := (others => '0'); -- makeup - red: about -33786 .. 4095
    signal s_gain_log_valid : std_logic;                                -- one clock: s_gain_log is new

    -- 5. exp2: back to a linear gain

    signal s_whole      : integer range -64 to 3 := 0;               -- w: the whole part of the gain
    signal s_mant       : unsigned(16 downto 0)  := (others => '0'); -- m: the table's mantissa, Q.15 (1.0 .. ~2.0)
    signal s_mant_valid : std_logic;                                 -- one clock: s_whole / s_mant are new
    signal s_gain       : signed(20 downto 0)    := (others => '0'); -- g, Q6.15: 0 .. 521456
    signal s_gain_valid : std_logic;                                 -- one clock: s_gain is new

begin

    -- ---- 1. abs ------------------------------------------------------------

    -- On sample_in_valid: s_abs = abs(x) << g_env_frac_bits (edge 0). Hold
    -- sample_in in s_x for the gain_stage (edge 10). Its own stage: the
    -- input may come straight off another block's rounding and saturation
    -- (the gate's gain_stage), so only abs goes after it in this clock.
    abs_stage : process (clk) is
    begin

        if rising_edge(clk) then
            s_abs_valid <= '0';

            if (reset = '1') then
                s_abs <= (others => '0');
            elsif (sample_in_valid = '1') then
                -- Resize before abs: abs(-2**23) = +2**23 needs 25 bits.
                s_abs       <= shift_left(abs(resize(sample_in, c_env_width)), g_env_frac_bits);
                s_x         <= sample_in; -- held for the gain_stage at the end
                s_abs_valid <= '1';
            end if;
        end if;

    end process abs_stage;

    -- ---- 2. the envelope ---------------------------------------------------

    -- On s_abs_valid: move s_env towards s_abs, fast (attack) if it is above,
    -- slow (release) if not: the gate's envelope process with wider signals
    -- (edge 1). Reset: s_env back to 0.
    envelope : process (clk) is

        variable v_diff : signed(c_env_width - 1 downto 0); -- a - env

    begin

        if rising_edge(clk) then
            s_env_valid <= '0';

            if (reset = '1') then
                s_env <= (others => '0');
            elsif (s_abs_valid = '1') then
                v_diff := s_abs - s_env;
                -- Rising level: fast attack; falling: slow release.
                if (v_diff > 0) then
                    s_env <= s_env + shift_right(v_diff, to_integer(attack_shift));
                else
                    s_env <= s_env + shift_right(v_diff, g_release_shift);
                end if;
                s_env_valid <= '1';
            end if;
        end if;

    end process envelope;

    -- ---- 3a. log2: find the leading 1 -------------------------------------

    -- On s_env_valid: v_e = s_env >> g_env_frac_bits (Q1.23, 0 .. 2**23).
    -- If v_e = 0, set s_zero. Else find p, the highest bit that is '1'
    -- (a for loop from bit 23 down, stopping at the first '1': synthesis
    -- makes it a priority encoder). Hold v_e in s_e for the next stage.
    -- Only the search here: the shift that uses p is its own stage (3b),
    -- so the two deep blocks aren't in one clock (timing).
    find_lead : process (clk) is

        variable v_e : unsigned(23 downto 0); -- the envelope, Q1.23 (bit 23 = full scale)

    begin

        if rising_edge(clk) then
            s_find_valid <= '0';

            if (reset = '1') then
                s_zero <= '1';
            elsif (s_env_valid = '1') then
                -- env >> g_env_frac_bits, as Q1.23. The top bit of s_env is
                -- its sign (always 0); full scale 2**23 is bit 23: it fits.
                v_e := unsigned(s_env(23 + g_env_frac_bits downto g_env_frac_bits));

                -- Defaults: "no 1 found". The loop overrides them if it finds one
                -- (signals: the last assignment in the process wins).
                s_zero <= '1';
                s_lead <= 0;

                -- Search from the top bit down; the first '1' is the leading 1.
                for i in 23 downto 0 loop

                    if (v_e(i) = '1') then
                        s_lead <= i;
                        s_zero <= '0';
                        exit;
                    end if;

                end loop;

                s_e          <= v_e;
                s_find_valid <= '1';
            end if;
        end if;

    end process find_lead;

    -- ---- 3b. log2: the 6 bits below the leading 1 -------------------------

    -- On s_find_valid: i, the 6 bits just below the leading 1 (the model's
    -- ((env << 6) >> p) and 63). In VHDL the easy way: shift s_e LEFT by
    -- (23 - s_lead) so the leading 1 lands on bit 23; i is then bits
    -- 22 .. 17 (this also works when p < 6: zeros come in from the right).
    -- s_lead and s_zero hold their values for the next stage (they change
    -- only at the next sample's edge 1).
    find_index : process (clk) is

        variable v_shifted : unsigned(23 downto 0); -- s_e with its leading 1 on bit 23

    begin

        if rising_edge(clk) then
            s_index_valid <= '0';

            if (reset = '1') then
                s_index <= (others => '0');
            elsif (s_find_valid = '1') then
                v_shifted     := shift_left(s_e, 23 - s_lead);
                s_index       <= v_shifted(22 downto 17);
                s_index_valid <= '1';
            end if;
        end if;

    end process find_index;

    -- ---- 3c. log2: the table and the sum ----------------------------------

    -- On s_index_valid: s_level = (s_lead - 23) x 1024 + c_log2_table(s_index),
    -- or -23 x 1024 when s_zero. x 1024 is a shift (or just multiply by
    -- the constant: synthesis sees a power of two).
    log_level : process (clk) is
    begin

        if rising_edge(clk) then
            s_level_valid <= '0';

            if (reset = '1') then
                s_level <= (others => '0');
            elsif (s_index_valid = '1') then
                if (s_zero = '1') then
                    s_level <= to_signed(-23 * c_log_one, 16);
                else
                    s_level <= to_signed((s_lead - 23) * c_log_one, 16)
                               + to_signed(c_log2_table(to_integer(s_index)), 16);
                end if;
                s_level_valid <= '1';
            end if;
        end if;

    end process log_level;

    -- ---- 4a. Over the threshold -------------------------------------------

    -- On s_level_valid: over = s_level - threshold, or 0 if that is below 0
    -- (the hard knee). Work it out in a 17-bit signed variable (level up to
    -- 1018 minus a threshold down to -32768 needs it), then clamp.
    over_threshold : process (clk) is

        variable v_over : signed(16 downto 0); -- level - threshold before the clamp

    begin

        if rising_edge(clk) then
            s_over_valid <= '0';

            if (reset = '1') then
                s_over <= (others => '0');
            elsif (s_level_valid = '1') then
                v_over := s_level - resize(threshold, 17);
                if (v_over < 0) then
                    s_over <= (others => '0');
                else
                    -- Low 16 bits as unsigned: up to 33786 fits (not resize,
                    -- which on signed keeps the sign and drops bit 15).
                    s_over <= unsigned(v_over(15 downto 0));
                end if;
                s_over_valid <= '1';
            end if;
        end if;

    end process over_threshold;

    -- ---- 4b. The gain reduction: over x slope -----------------------------

    -- On s_over_valid: red = (s_over x slope) >> 16. unsigned x unsigned is
    -- 32 bits; red is its top 16 (bits 31 .. 16). One DSP48.
    reduction : process (clk) is

        variable v_prod : unsigned(31 downto 0); -- s_over x slope, 32 bits

    begin

        if rising_edge(clk) then
            s_red_valid <= '0';

            if (reset = '1') then
                s_red <= (others => '0');
            elsif (s_over_valid = '1') then
                v_prod      := s_over * slope;
                s_red       <= v_prod(31 downto 16); -- the top half: >> 16
                s_red_valid <= '1';
            end if;
        end if;

    end process reduction;

    gain_reduction <= s_red;

    -- ---- 4c. Make-up minus reduction --------------------------------------

    -- On s_red_valid: s_gain_log = makeup - red, signed 17 bits (both are
    -- unsigned: resize each to 17 bits and make them signed first, so the
    -- subtraction can go below 0).
    gain_log : process (clk) is
    begin

        if rising_edge(clk) then
            s_gain_log_valid <= '0';

            if (reset = '1') then
                s_gain_log <= (others => '0');
            elsif (s_red_valid = '1') then
                s_gain_log       <= signed(resize(makeup, 17)) - signed(resize(s_red, 17));
                s_gain_log_valid <= '1';
            end if;
        end if;

    end process gain_log;

    -- ---- 5a. exp2: the whole part and the table ---------------------------

    -- On s_gain_log_valid: w = s_gain_log >> 10 (shift_right on signed
    -- rounds down, as Python's >>: -0.3 gives -1) and m = c_exp2_table(bits
    -- 9 .. 4 of s_gain_log) (the fraction's top 6 bits: always 0 .. 63, even
    -- when s_gain_log is negative). The shift is its own stage (5b), so the
    -- table and the shifter aren't in one clock (timing).
    exp_table : process (clk) is
    begin

        if rising_edge(clk) then
            s_mant_valid <= '0';

            if (reset = '1') then
                s_whole <= 0;
                s_mant  <= (others => '0');
            elsif (s_gain_log_valid = '1') then
                s_whole <= to_integer(shift_right(s_gain_log, 10));
                -- unsigned(): the 6 bits are an index 0 .. 63, not a signed number.
                s_mant       <= to_unsigned(c_exp2_table(to_integer(unsigned(s_gain_log(9 downto 4)))), 17);
                s_mant_valid <= '1';
            end if;
        end if;

    end process exp_table;

    -- ---- 5b. exp2: the shift ----------------------------------------------

    -- On s_mant_valid: g = m << w (w >= 0, up to 3) or m >> -w (w < 0; more
    -- than about 17 gives 0). Resize s_mant to 21 bits first (and make it
    -- signed: it is never negative), so m << 3 still fits.
    exp_shift : process (clk) is

        variable v_m : signed(20 downto 0); -- s_mant, 21 bits signed

    begin

        if rising_edge(clk) then
            s_gain_valid <= '0';

            if (reset = '1') then
                s_gain <= (others => '0');
            elsif (s_mant_valid = '1') then
                v_m := resize(signed(s_mant), 21);
                if (s_whole >= 0) then
                    s_gain <= shift_left(v_m, s_whole);
                else
                    s_gain <= shift_right(v_m, -s_whole);
                end if;
                s_gain_valid <= '1';
            end if;
        end if;

    end process exp_shift;

    -- ---- 6. Output: x x g -------------------------------------------------

    -- x x g, rounded and saturated, 1 clock; its valid is the compressor's.
    -- g goes above 4.0 here, hence the 21-bit gain.

    output_gain : entity work.gain_stage
        generic map (
            g_gain_width => 21
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_x,
            sample_in_valid  => s_gain_valid,
            gain             => s_gain,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

end architecture rtl;

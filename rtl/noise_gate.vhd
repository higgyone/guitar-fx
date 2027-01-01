-- noise_gate: mutes the hiss between notes (effect #8).
-- In the chain: ADC -> hum_notch -> noise_gate -> compressor -> distortion -> ... -> reverb.
--
--   x --+-------------------------------------------------> x g --> out
--       |                                                     ^
--       +--> abs --> envelope --> state machine --> gain ramp +
--               (the meter)      (the decision)     (the fader)
--
-- Per sample, in this order (the same as the model):
--   1. a   = abs(x)
--   2. env = env + (a - env) >> 6    if a > env   (attack, 1.33 ms)
--      env = env + (a - env) >> 10   otherwise    (release, 21.3 ms)
--   3. state, with the NEW env:
--        CLOSED: env > open                 -> OPEN
--        OPEN:   env < close                -> HOLD (count starts at 0)
--        HOLD:   env > open                 -> OPEN
--                count = g_hold_samples - 1 -> CLOSED
--                else                       count + 1
--      open = threshold << 2; close = open >> 1 (6 dB lower).
--   4. g, with the NEW state: OPEN or HOLD -> g = min(g + 512, 32768)
--                             CLOSED       -> g = max(g - fade_step, 0)
--   5. out = x * g (gain_stage: round, saturate), with the NEW g.
-- Everything starts at zero: env 0, CLOSED, g 0 (the gate starts shut).
--
--   sample_in  : Q1.23
--   threshold  : open threshold in Q1.23 units / 4 (reg << 2): 0 .. 65535
--                covers about -126 .. -30 dBFS; 2097 = -60 dBFS
--   fade_step  : how far g falls per sample when shut, Q.15 units:
--                16 = 2048 samples = 42.7 ms from 1.0 to 0
--   sample_out : Q1.23, saturated
--
-- Golden model: gate_fixed in model/noise_gate_model.py (bit-exact).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1';
-- "edge n: x" = x is registered on edge n, ready after it):
--   edge 0: s_env (steps 1-2), s_x <= sample_in, s_env_valid
--   edge 1: s_state, s_count (step 3), s_state_valid
--   edge 2: s_gain (step 4), s_gain_valid
--   edge 3: gain_stage: s_x x s_gain (step 5), sample_out_valid
-- Latency 4 clocks. Samples must be at least 3 clocks apart (they are
-- about 2048 apart): the next sample overwrites s_x at its edge 0, which
-- may be this sample's edge 3, where the gain_stage still reads the old
-- s_x (noise_gate_tb: 2 apart fails). No Block RAM; one multiplier.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity noise_gate is
    generic (
        g_attack_shift    : natural  := 6;    -- envelope rises 1/64 per sample: 1.33 ms
        g_release_shift   : natural  := 10;   -- envelope falls 1/1024 per sample: 21.3 ms
        g_threshold_shift : natural  := 2;    -- open threshold = threshold << 2
        g_hold_samples    : positive := 2400; -- 50 ms open after env drops below close
        g_ramp_up_step    : natural  := 512   -- g 0 -> 32768 in 64 samples: 1.33 ms
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        threshold        : in    unsigned(15 downto 0); -- open threshold / 4, Q1.23 units
        fade_step        : in    unsigned(15 downto 0); -- g fall per sample when shut, Q.15 units
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity noise_gate;

architecture rtl of noise_gate is

    type t_state is (st_closed, st_open, st_hold); -- the gate's states

    -- Thresholds, in the same units as s_env (Q1.23, 25 bits signed).

    signal s_open_th  : signed(24 downto 0); -- threshold << g_threshold_shift
    signal s_close_th : signed(24 downto 0); -- s_open_th >> 1

    -- 1-2. abs and the envelope (the meter)

    signal s_x         : signed(23 downto 0);                    -- sample_in held for the gain_stage
    signal s_env       : signed(24 downto 0) := (others => '0'); -- the envelope, 0 .. 2**23
    signal s_env_valid : std_logic;                              -- one clock: s_env is new

    -- 3. The state machine (the decision)

    signal s_state       : t_state                               := st_closed; -- the current state
    signal s_count       : natural range 0 to g_hold_samples - 1 := 0;         -- samples in HOLD so far
    signal s_state_valid : std_logic;                                          -- one clock: s_state is new

    -- 4. The gain ramp (the fader)

    signal s_gain       : signed(17 downto 0) := (others => '0'); -- g, Q.15: 0 .. 32768
    signal s_gain_valid : std_logic;                              -- one clock: s_gain is new

begin

    -- ---- Thresholds -------------------------------------------------------

    -- In s_env's units: open = threshold << 2 (resized to 25 bits first, so
    -- nothing falls off the top); close = half of open, 6 dB lower.
    s_open_th  <= signed(shift_left(resize(threshold, 25), g_threshold_shift));
    s_close_th <= shift_right(s_open_th, 1);

    -- ---- 1-2. abs and the envelope ----------------------------------------

    -- On sample_in_valid: a = abs(x), then move s_env towards a, fast
    -- (attack) if a is above it, slow (release) if not. Hold sample_in in
    -- s_x for the gain_stage (edge 3). Reset: s_env back to 0 (it is state).
    envelope : process (clk) is

        variable v_abs  : signed(24 downto 0); -- abs(x): 0 .. 2**23, needs 25 bits signed
        variable v_diff : signed(24 downto 0); -- a - env: -2**23 .. 2**23

    begin

        if rising_edge(clk) then
            s_env_valid <= '0';                                               -- default: nothing new

            if (reset = '1') then
                s_env <= (others => '0');
            elsif (sample_in_valid = '1') then
                v_abs  := abs(resize(sample_in, 25));                         -- resize first: abs(-2**23) needs 25 bits
                v_diff := v_abs - s_env;
                -- shift_right on signed rounds down, as Python's >>
                if (v_abs > s_env) then                                       -- rising: attack
                    s_env <= s_env + shift_right(v_diff, g_attack_shift);
                else                                                          -- falling: release
                    s_env <= s_env + shift_right(v_diff, g_release_shift);
                end if;
                s_x         <= sample_in;
                s_env_valid <= '1';
            end if;
        end if;

    end process envelope;

    -- ---- 3. The state machine ---------------------------------------------

    -- On s_env_valid: compare the NEW s_env with the thresholds, as the
    -- model's step 3. Reset: back to st_closed, s_count 0.
    decide : process (clk) is
    begin

        if rising_edge(clk) then
            s_state_valid <= '0';                                  -- default: nothing new

            if (reset = '1') then
                s_state <= st_closed;
                s_count <= 0;
            elsif (s_env_valid = '1') then

                case s_state is

                    when st_closed =>

                        if (s_env > s_open_th) then                -- a note: open
                            s_state <= st_open;
                        end if;

                    when st_open =>

                        if (s_env < s_close_th) then               -- quiet: start the hold
                            s_state <= st_hold;
                            s_count <= 0;
                        end if;

                    when st_hold =>

                        if (s_env > s_open_th) then                -- the note came back: checked first
                            s_state <= st_open;
                        elsif (s_count = g_hold_samples - 1) then  -- last hold sample: shut
                            s_state <= st_closed;
                        else
                            s_count <= s_count + 1;
                        end if;

                end case;

                s_state_valid <= '1';                              -- whatever the state
            end if;
        end if;

    end process decide;

    -- ---- 4. The gain ramp -------------------------------------------------

    -- On s_state_valid: g up by g_ramp_up_step (stop at 32768) when open or
    -- holding, down by fade_step (stop at 0) when closed. Work it out in a
    -- variable 1 bit wider than s_gain, so g - fade_step can go below 0
    -- (and g + step above 32768) without wrapping, then clamp.
    -- Reset: g back to 0 (the gate starts shut).
    ramp : process (clk) is

        variable v_gain : signed(18 downto 0); -- g +- step before the clamp

    begin

        if rising_edge(clk) then
            s_gain_valid <= '0';                                                    -- default: nothing new

            if (reset = '1') then
                s_gain <= (others => '0');
            elsif (s_state_valid = '1') then
                if (s_state = st_closed) then
                    -- '0' on top: fade_step is unsigned, so it can't read as negative
                    v_gain := resize(s_gain, 19) - signed('0' & fade_step);
                    if (v_gain < 0) then                                            -- past 0: stop at 0
                        s_gain <= (others => '0');
                    else
                        s_gain <= resize(v_gain, 18);
                    end if;
                else
                    v_gain := resize(s_gain, 19) + to_signed(g_ramp_up_step, 19);
                    if (v_gain > 32768) then                                        -- past 1.0: stop at 1.0
                        s_gain <= to_signed(32768, 18);
                    else
                        s_gain <= resize(v_gain, 18);
                    end if;
                end if;
                s_gain_valid <= '1';                                                -- one clock: s_gain is new
            end if;
        end if;

    end process ramp;

    -- ---- 5. Output: x x g -------------------------------------------------

    -- x x g, rounded and saturated, 1 clock; its valid is the gate's.

    output_gain : entity work.gain_stage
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

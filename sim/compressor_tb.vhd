-- Self-checking testbench for compressor.
--
-- One compressor, default generics (release 13, 8 extra envelope fraction
-- bits), the same as model/compressor_model.py. attack_shift is 8, the
-- model's value, unless a test says otherwise. Samples come every
-- 10..15 clocks instead of ~2048 (the compressor counts samples, not
-- clocks). Every expected output goes into a queue with the clock it is
-- due on, and every clock of the run checks sample_out_valid against the
-- queue (tick). At each output, gain_reduction (the meter) is checked too.
--
-- Every output is compared bit for bit with a model in this file: the
-- same steps as comp_fixed, written with integers (floor division, not the
-- DUT's shift_right; its own log2 / exp2 tables, made here with math_real
-- and checked against four entries of the Python tables). On top of that,
-- named checks against numbers from comp_fixed itself:
--   1. Silence from reset: 200 zeros (env 0: the "no leading 1" path):
--      every output 0, gain_reduction 0.
--   2. Python golden: 6000 samples at -24 dBFS, 4:1, +6 dB (registers
--      -4082, 49152, 1020): 100 zeros, a +-4 000 000 square wave (flips
--      every 24 samples), -2**23 and 2**23 - 1 at 3000 and 3001, then
--      +-400 000. 17 named outputs and meter values: make-up alone at
--      first (7956787 = 4 000 000 x 65182 / 32768: exp2 table slot 63,
--      the signed-index trap), the attack pulling the gain down, the
--      release letting it back up.
--   3. Full scale: 3000 samples of -2**23 (the abs trap: abs(-2**23)
--      needs 25 bits), then 3000 alternating 2**23 - 1 / -2**23.
--   4. Settings at their edges:
--      a. threshold -32768, inf:1, make-up 4095: the biggest reduction
--         (32761 after 2000 samples of -2**23); gain far below 1 (w = -28):
--         output 0.
--      b. threshold 0, inf:1, make-up 0: nothing is ever over (the level
--         tops out at -6), so output = input.
--      c. 1:1 (slope 0), make-up 4095 (+24 dB, g = 63.6 x 2**13 > 4.0:
--         the 21-bit gain): +-100 000 -> +-1 591 357, +-1 000 000
--         saturates. gain_reduction always 0.
--      d. attack_shift 4 .. 8, settings as 4a: one sample of -2**23 from
--         reset puts env at 2**(23 - n), so by hand the level is
--         -1024 n + 11 and gain_reduction is 32778 - 1024 n.
--   5. Random: 40000 samples, bursts of random level (-96 .. 0 dBFS, now
--      and then exactly full scale), length and pitch, with random hiss
--      between; settings new every 4000 samples (threshold, slope and
--      make-up over their whole ranges, attack_shift 4 .. 8 in turn);
--      10..15 clocks apart; resets between samples. Must visit: all 64
--      slots of both tables, env 0, gain above and below 1.0 (w >= 0 and
--      < 0), the attack at every shift, the release, and a saturated output.
--   6. Reset in the middle of a sample, at edges 0..12, held 1..3 clocks,
--      after 300 loud samples (env well above 0). Every stage resets, so
--      the sample comes out only if no reset at edges 0..10; after any
--      reset env is 0. Random samples after each reset check that.
--   7. One output per input, exactly 11 clocks after it (latency 11).
--
-- The level never goes above -6 (log2 units x 1024): env rises by
-- (a - env) >> attack_shift, which is 0 once a - env < 2**attack_shift
-- (256 at most), so env >> 8 stops at
-- 2**23 - 1 (p = 22, slot 63: -1024 + 1018). So s_over is at most
-- 32762 (threshold -32768), and the leading-1 search never finds bit 23.
--
-- Samples must be at least 10 clocks apart: the next sample overwrites s_x
-- at its edge 0, which is this sample's edge 10, where the gain_stage reads
-- s_x (it still sees the old value on that edge). Tests 1-4 and 6 run at
-- that limit. Checked: 9 apart fails (test 2).
--
-- Checked that it catches (each put into a copy of the DUT, 2026-12-17):
-- the exp2 index read as signed (index -1 at the first sample), red from
-- the product's low half, abs before resize, s_gain_valid only on one
-- branch, a wrong log2 table entry, attack and release swapped.
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd rtl/compressor.vhd sim/compressor_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP compressor_tb
-- xsim: xvhdl -2008 (the same three files), xelab compressor_tb, xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity compressor_tb is
end entity compressor_tb;

architecture sim of compressor_tb is

    constant clk_period : time    := 10 ns;
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -(2 ** 23);  -- Q1.23 min
    constant c_latency  : natural := 11;          -- clocks from sample_in_valid to sample_out_valid
    constant c_min_gap  : natural := 9;           -- idle clocks after each sample, at least (10 apart)

    -- The design values, copied from model/compressor_model.py, not from
    -- the DUT's generics. c_attack is the attack_shift the model is fixed at.
    constant c_attack   : natural := 8;
    constant c_release  : natural := 13;
    constant c_env_frac : natural := 8;
    constant c_log_one  : natural := 1024;
    constant c_full_bit : natural := 23;

    type t_ints is array (natural range <>) of integer;

    -- The tables, made the way the model makes them:
    --   LOG2_TABLE[i] = round(log2(1 + (i + 0.5) / 64) x 1024)
    --   EXP2_TABLE[i] = round(2 ** ((i + 0.5) / 64) x 32768)
    -- (no ties: Python's round and math_real's round agree).

    function make_log2_table return t_ints is

        variable t : t_ints(0 to 63);

    begin

        for i in t'range loop

            t(i) := integer(round(log2(1.0 + (real(i) + 0.5) / 64.0) * 1024.0));

        end loop;

        return t;

    end function make_log2_table;

    function make_exp2_table return t_ints is

        variable t : t_ints(0 to 63);

    begin

        for i in t'range loop

            t(i) := integer(round(2.0 ** ((real(i) + 0.5) / 64.0) * 32768.0));

        end loop;

        return t;

    end function make_exp2_table;

    constant c_log2_tab : t_ints(0 to 63) := make_log2_table;
    constant c_exp2_tab : t_ints(0 to 63) := make_exp2_table;

    -- 2. comp_fixed(x, -4082, 49152, 1020) for golden_in below, at these
    -- sample numbers: y and red. Made with:
    --   y, env, red = comp_fixed([golden_in(k) for k in range(6000)], -4082, 49152, 1020)
    constant c_gold_k   : t_ints(0 to 16) :=
    (
        0,
        99,
        100,
        101,
        102,
        150,
        300,
        600,
        1000,
        2999,
        3000,
        3001,
        3002,
        3100,
        4000,
        5000,
        5999
    );
    constant c_gold_y   : t_ints(0 to 16) :=
    (
        0,
        0,
        7956787,
        7956787,
        7956787,
        6338135,
        2752808,
        -1967773,
        -1784912,
        1746704,
        -3663104,
        3623680,
        -172791,
        -176575,
        188428,
        203271,
        -221667
    );
    constant c_gold_red : t_ints(0 to 16) :=
    (
        0,
        0,
        0,
        0,
        0,
        348,
        1568,
        2068,
        2208,
        2244,
        2244,
        2253,
        2253,
        2235,
        2130,
        2014,
        1896
    );
    constant c_gold_len : natural         := 6000;

    -- The golden input: 100 zeros, a +-4 000 000 square wave (flips every
    -- 24 samples), -2**23 and 2**23 - 1 at 3000 and 3001, then +-400 000.

    function golden_in (
        k : natural
    ) return integer is
    begin

        if (k < 100) then
            return 0;
        elsif (k < 3000) then
            if ((k / 24) mod 2 = 0) then
                return 4000000;
            end if;
            return -4000000;
        elsif (k = 3000) then
            return c_min;
        elsif (k = 3001) then
            return c_max;
        elsif ((k / 24) mod 2 = 0) then
            return 400000;
        end if;

        return -400000;

    end function golden_in;

    signal clk              : std_logic             := '0';
    signal reset            : std_logic             := '1';
    signal sample_in        : signed(23 downto 0)   := (others => '0');
    signal sample_in_valid  : std_logic             := '0';
    signal threshold        : signed(15 downto 0)   := (others => '0');
    signal slope            : unsigned(15 downto 0) := (others => '0');
    signal makeup           : unsigned(11 downto 0) := (others => '0');
    signal attack_shift     : unsigned(3 downto 0)  := to_unsigned(c_attack, 4);
    signal gain_reduction   : unsigned(15 downto 0);
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

    signal sim_done : boolean := false;

    -- gain_stage: x * g (Q1.23 x Q.15, g up to 21 bits), + half an LSB,
    -- >> 15 (rounds down: arithmetic shift), saturated to Q1.23.

    function model_gain (
        x : integer;
        g : integer
    ) return integer is

        variable p : signed(44 downto 0);

    begin

        p := to_signed(x, 24) * to_signed(g, 21) + to_signed(2 ** 14, 45);
        p := shift_right(p, 15);

        if (p > to_signed(c_max, 45)) then
            return c_max;
        elsif (p < to_signed(c_min, 45)) then
            return c_min;
        end if;

        return to_integer(p);

    end function model_gain;

    -- x / 2**n, rounded down (floor), as Python's >> n, for integers.
    -- VHDL's mod is never negative for a positive divisor, so x - x mod 2**n
    -- is the floor.

    function floor_div (
        x : integer;
        n : natural
    ) return integer is
    begin

        return (x - x mod 2 ** n) / 2 ** n;

    end function floor_div;

    -- The same for the envelope, which needs more than 32 bits: "/" on
    -- signed rounds towards 0, so a negative d with a remainder goes one
    -- lower.

    function floor_shift (
        d : signed;
        n : natural
    ) return signed is

        constant c_div : signed(d'length - 1 downto 0) := to_signed(2 ** n, d'length);
        variable q     : signed(d'length - 1 downto 0);

    begin

        q := d / c_div;

        if (d < 0 and (d rem c_div) /= 0) then
            q := q - 1;
        end if;

        return q;

    end function floor_shift;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut : entity work.compressor
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            threshold        => threshold,
            slope            => slope,
            makeup           => makeup,
            attack_shift     => attack_shift,
            gain_reduction   => gain_reduction,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    stimulus : process is

        -- The model's state (comp_fixed's loop variable): env, Q1.23 with
        -- c_env_frac more fraction bits, 0 .. 2**31: 34 bits signed.
        variable env : signed(33 downto 0) := (others => '0');

        -- The settings on the ports.
        variable set_th     : integer := 0;
        variable set_slope  : integer := 0;
        variable set_makeup : integer := 0;
        variable set_attack : natural := c_attack;

        -- What the model's last step made (for the named checks).
        variable last_red : integer := 0;

        -- Paths taken (test 5 must visit each).

        type t_seen is array (0 to 63) of boolean;

        variable seen_log  : t_seen         := (others => false); -- log2 table slots
        variable seen_exp  : t_seen         := (others => false); -- exp2 table slots
        variable n_zero    : natural        := 0;                 -- env 0 (no leading 1)
        variable n_w_pos   : natural        := 0;                 -- gain >= 1.0 (w >= 0)
        variable n_w_neg   : natural        := 0;                 -- gain < 1.0 (w < 0)
        variable n_attack  : t_ints(4 to 8) := (others => 0);     -- rising samples at each attack_shift
        variable n_release : natural        := 0;
        variable n_sat     : natural        := 0;                 -- output clamped

        -- Expected outputs: value, meter, the clock it is due on, the sample number.
        constant c_q : natural := 16;

        type t_q is array (0 to c_q - 1) of integer;

        variable q_val   : t_q;
        variable q_red   : t_q;
        variable q_due   : t_q;
        variable q_n     : t_q;
        variable q_head  : natural := 0;
        variable q_count : natural := 0;

        variable cycle       : natural := 0;                      -- clocks since the start
        variable started     : boolean := false;                  -- past power-up reset (valid is U before)
        variable n_sent      : natural := 0;                      -- samples sent in the whole run
        variable test        : natural := 0;                      -- the test running (for messages)
        variable n_checks    : natural := 0;
        variable k           : natural := 0;                      -- sample number within the current test
        variable gap         : natural := c_min_gap;
        variable next_attack : natural := 4;                      -- random_settings' next attack_shift

        type t_hist is array (0 to c_gold_len - 1) of integer;

        variable hist_out : t_hist;                               -- model outputs of the current test
        variable hist_red : t_hist;                               -- model meter values of the current test

        variable seed1 : positive := 10;
        variable seed2 : positive := 2026;
        variable rnd   : real;

        -- One clock. Checks the output against the queue: an output must be
        -- the one at the head, on the clock it is due; no output may be late.

        procedure tick is
        begin

            wait until rising_edge(clk);
            cycle := cycle + 1;

            if (sample_out_valid = '1') then
                assert q_count > 0
                    report "test " & integer'image(test) & ": an output nobody sent, at clock "
                           & integer'image(cycle)
                    severity failure;
                -- 7. one output per input, c_latency clocks after it
                assert cycle = q_due(q_head)
                    report "test " & integer'image(test) & " sample " & integer'image(q_n(q_head))
                           & ": output at clock " & integer'image(cycle) & ", due at "
                           & integer'image(q_due(q_head))
                    severity failure;
                assert to_integer(sample_out) = q_val(q_head)
                    report "test " & integer'image(test) & " sample " & integer'image(q_n(q_head))
                           & ": output " & integer'image(to_integer(sample_out)) & ", model "
                           & integer'image(q_val(q_head))
                    severity failure;
                assert to_integer(gain_reduction) = q_red(q_head)
                    report "test " & integer'image(test) & " sample " & integer'image(q_n(q_head))
                           & ": gain_reduction " & integer'image(to_integer(gain_reduction))
                           & ", model " & integer'image(q_red(q_head))
                    severity failure;
                q_head   := (q_head + 1) mod c_q;
                q_count  := q_count - 1;
                n_checks := n_checks + 1;
            elsif (started) then
                assert sample_out_valid = '0'
                    report "sample_out_valid is " & std_logic'image(sample_out_valid)
                    severity failure;
            end if;

            if (q_count > 0) then
                assert q_due(q_head) > cycle
                    report "test " & integer'image(test) & " sample " & integer'image(q_n(q_head))
                           & ": no output by clock " & integer'image(cycle)
                    severity failure;
            end if;

        end procedure tick;

        -- The next tick is edge 0 of a sample: its output is due c_latency
        -- ticks after that one.

        procedure expect_output (
            value : integer;
            red   : integer
        ) is
        begin

            q_val((q_head + q_count) mod c_q) := value;
            q_red((q_head + q_count) mod c_q) := red;
            q_due((q_head + q_count) mod c_q) := cycle + 1 + c_latency;
            q_n((q_head + q_count) mod c_q)   := n_sent;
            q_count                           := q_count + 1;

        end procedure expect_output;

        -- log2_fixed: the level of e (Q1.23), log2 units x 1024.

        impure function model_log2 (
            e : natural
        ) return integer is

            variable p : natural;
            variable i : natural;

        begin

            if (e = 0) then
                n_zero := n_zero + 1;
                return -c_full_bit * c_log_one;
            end if;

            -- p: the leading 1 (the highest p with 2**p <= e)
            p := 0;

            for b in c_full_bit downto 0 loop

                if (e >= 2 ** b) then
                    p := b;
                    exit;
                end if;

            end loop;

            i           := ((e * 64) / 2 ** p) mod 64;            -- e < 2**24: e x 64 fits
            seen_log(i) := true;
            return (p - c_full_bit) * c_log_one + c_log2_tab(i);

        end function model_log2;

        -- exp2_fixed: 2 ** (v / 1024) in Q.15.

        impure function model_exp2 (
            v : integer
        ) return integer is

            variable w : integer;
            variable f : natural;
            variable m : natural;

        begin

            w                := floor_div(v, 10);
            f                := v - w * c_log_one;
            m                := c_exp2_tab(f / 16);
            seen_exp(f / 16) := true;

            if (w >= 0) then
                n_w_pos := n_w_pos + 1;
                return m * 2 ** w;
            end if;

            n_w_neg := n_w_neg + 1;

            if (-w > 20) then
                return 0;                                         -- m < 2**16: shifted out
            end if;

            return m / 2 ** (-w);

        end function model_exp2;

        -- One sample through the model: comp_fixed's loop body.

        impure function model_step (
            x : integer
        ) return integer is

            variable a     : signed(33 downto 0);
            variable level : integer;
            variable over  : integer;
            variable red   : integer;
            variable y     : integer;

        begin

            -- 1-2. abs, << 8, and the envelope
            a := shift_left(to_signed(abs x, 34), c_env_frac);

            if (a > env) then
                env                  := env + floor_shift(a - env, set_attack);
                n_attack(set_attack) := n_attack(set_attack) + 1;
            else
                env       := env + floor_shift(a - env, c_release);
                n_release := n_release + 1;
            end if;

            -- 3. the level of env, back to Q1.23
            level := model_log2(to_integer(env / to_signed(2 ** c_env_frac, 34)));

            -- 4. the hard knee, the reduction, make-up minus reduction
            over := maximum(level - set_th, 0);
            red  := to_integer((to_unsigned(over, 17) * to_unsigned(set_slope, 16)) / to_unsigned(65536, 33));

            -- 5. exp2 and the gain
            y := model_gain(x, model_exp2(set_makeup - red));

            if (y = c_max or y = c_min) then
                n_sat := n_sat + 1;
            end if;

            last_red := red;
            return y;

        end function model_step;

        -- The model's reset: env 0.

        procedure model_reset is
        begin

            env := (others => '0');

        end procedure model_reset;

        -- Sends one sample, queues the model's output, waits gap clocks.

        procedure send (
            x : integer
        ) is

            variable y : integer;

        begin

            y := model_step(x);
            expect_output(y, last_red);

            sample_in       <= to_signed(x, 24);
            sample_in_valid <= '1';
            tick;
            sample_in_valid <= '0';
            sample_in       <= (others => '0');

            for i in 1 to gap loop

                tick;

            end loop;

            if (k <= t_hist'high) then
                hist_out(k) := y;
                hist_red(k) := last_red;
            end if;

            k      := k + 1;
            n_sent := n_sent + 1;

        end procedure send;

        -- Waits until every queued output has come out.

        procedure drain is
        begin

            while q_count > 0 loop

                tick;

            end loop;

            tick;

        end procedure drain;

        -- New settings, between samples.

        procedure set (
            th_v     : integer;
            slope_v  : integer;
            makeup_v : integer;
            attack_v : natural := c_attack
        ) is
        begin

            drain;
            set_th       := th_v;
            set_slope    := slope_v;
            set_makeup   := makeup_v;
            set_attack   := attack_v;
            threshold    <= to_signed(th_v, 16);
            slope        <= to_unsigned(slope_v, 16);
            makeup       <= to_unsigned(makeup_v, 12);
            attack_shift <= to_unsigned(attack_v, 4);
            tick;

        end procedure set;

        -- Starts a new test: sample numbers from 0.

        procedure begin_test (
            test_n : natural
        ) is
        begin

            test := test_n;
            k    := 0;

        end procedure begin_test;

        -- A named check on the model output idx of the current test (the
        -- DUT's output equals the model's: tick checks that).

        procedure expect (
            idx        : natural;
            value      : integer;
            red        : integer;
            label_text : string
        ) is
        begin

            assert hist_out(idx) = value
                report label_text & ": output " & integer'image(idx) & " is "
                       & integer'image(hist_out(idx)) & ", expected " & integer'image(value)
                severity failure;
            assert hist_red(idx) = red
                report label_text & ": red " & integer'image(idx) & " is "
                       & integer'image(hist_red(idx)) & ", expected " & integer'image(red)
                severity failure;
            n_checks := n_checks + 1;

        end procedure expect;

        -- Reset between samples: env 0, the meter 0.

        procedure pulse_reset is
        begin

            drain;
            reset <= '1';
            tick;
            reset <= '0';
            tick;
            model_reset;
            assert gain_reduction = 0
                report "test " & integer'image(test) & ": gain_reduction not 0 after reset"
                severity failure;

        end procedure pulse_reset;

        -- 6. Reset in the middle of a sample: the sample is sent (edge 0 is
        -- the clock its valid is seen) and reset is '1' at edges first ..
        -- first + held - 1.

        procedure send_with_reset (
            x     : integer;
            first : natural;
            held  : positive
        ) is

            variable y : integer;

        begin

            drain;
            y := model_step(x);

            -- out only if no reset at edges 0 .. c_latency - 1
            if (first >= c_latency) then
                expect_output(y, last_red);
            end if;

            -- Clock by clock: the signals set here are seen at edge i.
            for i in 0 to first + held + c_latency + 2 loop

                if (i = 0) then
                    sample_in       <= to_signed(x, 24);
                    sample_in_valid <= '1';
                else
                    sample_in       <= (others => '0');
                    sample_in_valid <= '0';
                end if;

                if (i >= first and i < first + held) then
                    reset <= '1';
                else
                    reset <= '0';
                end if;

                tick;

            end loop;

            reset  <= '0';
            model_reset;
            n_sent := n_sent + 1;

        end procedure send_with_reset;

        -- A random integer lo .. hi.

        impure function rand_int (
            lo : integer;
            hi : integer
        ) return integer is
        begin

            uniform(seed1, seed2, rnd);
            return lo + integer(floor(rnd * real(hi - lo + 1)));

        end function rand_int;

        -- A random gap: 10..15 clocks apart.

        procedure new_gap is
        begin

            gap := rand_int(c_min_gap, c_min_gap + 5);

        end procedure new_gap;

        -- Random settings over the whole range of each register; the attack
        -- steps through 4 .. 8, so a run of five covers them all.

        procedure random_settings is
        begin

            set(rand_int(-32768, 0), rand_int(0, 65535), rand_int(0, 4095), next_attack);

            if (next_attack = 8) then
                next_attack := 4;
            else
                next_attack := next_attack + 1;
            end if;

        end procedure random_settings;

        -- An amplitude of db dBFS (-96 .. 0).

        function amp_of (
            db : real
        ) return integer is
        begin

            return minimum(c_max, integer(8388607.0 * 10.0 ** (db / 20.0)));

        end function amp_of;

        variable level   : integer;
        variable half    : integer;
        variable len     : integer;
        variable n_reset : natural;
        variable block_n : integer;

    begin

        -- The tables match the model's (first and last of each).
        assert c_log2_tab(0) = 11 and c_log2_tab(1) = 34 and c_log2_tab(62) = 1007
               and c_log2_tab(63) = 1018
            report "log2 table differs from LOG2_TABLE"
            severity failure;
        assert c_exp2_tab(0) = 32946 and c_exp2_tab(1) = 33305 and c_exp2_tab(62) = 64480
               and c_exp2_tab(63) = 65182
            report "exp2 table differs from EXP2_TABLE"
            severity failure;

        -- Power-up reset.
        reset   <= '1';
        tick;
        tick;
        reset   <= '0';
        tick;
        started := true;

        -- ---- 1. Silence from reset -------------------------------------------
        set(-4082, 49152, 1020);
        begin_test(1);

        for i in 0 to 199 loop

            send(0);

        end loop;

        drain;

        for i in 0 to 199 loop

            expect(i, 0, 0, "1. silence");

        end loop;

        -- ---- 2. Python golden -------------------------------------------------
        pulse_reset;
        set(-4082, 49152, 1020);
        begin_test(2);

        for i in 0 to c_gold_len - 1 loop

            send(golden_in(i));

        end loop;

        drain;

        for i in c_gold_k'range loop

            expect(c_gold_k(i), c_gold_y(i), c_gold_red(i), "2. golden");

        end loop;

        -- ---- 3. Full scale ----------------------------------------------------
        pulse_reset;
        set(-4082, 49152, 1020);
        begin_test(3);

        for i in 0 to 2999 loop

            send(c_min);

        end loop;

        for i in 0 to 2999 loop

            if (i mod 2 = 0) then
                send(c_max);
            else
                send(c_min);
            end if;

        end loop;

        drain;

        -- ---- 4. Settings at their edges ---------------------------------------
        -- a. threshold -32768, inf:1, make-up 4095: the biggest reduction
        pulse_reset;
        set(-32768, 65535, 4095);
        begin_test(4);

        for i in 0 to 1999 loop

            send(c_min);

        end loop;

        drain;
        expect(0, 0, 24586, "4a. biggest reduction, sample 0");
        expect(1, 0, 25593, "4a. biggest reduction, sample 1");
        expect(10, 0, 28092, "4a. biggest reduction, sample 10");
        expect(100, 0, 31112, "4a. biggest reduction, sample 100");
        expect(1999, 0, 32761, "4a. biggest reduction, sample 1999");

        -- b. threshold 0, inf:1, make-up 0: never over, output = input
        pulse_reset;
        set(0, 65535, 0);
        begin_test(4);

        for i in 0 to 2999 loop

            if (i mod 2 = 0) then
                send(c_max);
            else
                send(c_min);
            end if;

        end loop;

        drain;

        for i in 0 to 2999 loop

            if (i mod 2 = 0) then
                expect(i, c_max, 0, "4b. threshold 0: output = input");
            else
                expect(i, c_min, 0, "4b. threshold 0: output = input");
            end if;

        end loop;

        -- c. 1:1, make-up 4095 (+24 dB): the 21-bit gain
        pulse_reset;
        set(-4082, 0, 4095);
        begin_test(4);

        for i in 0 to 999 loop

            send(100000 * (1 - 2 * (i mod 2)));

        end loop;

        for i in 0 to 999 loop

            send(1000000 * (1 - 2 * (i mod 2)));

        end loop;

        drain;
        expect(0, 1591357, 0, "4c. +24 dB");
        expect(999, -1591357, 0, "4c. +24 dB");
        expect(1000, c_max, 0, "4c. +24 dB saturates");
        expect(1999, c_min, 0, "4c. +24 dB saturates");

        -- d. every attack_shift: one full-scale sample from reset
        for n in 4 to 8 loop

            pulse_reset;
            set(-32768, 65535, 4095, n);
            begin_test(4);
            send(c_min);
            drain;
            expect(0, 0, 32778 - 1024 * n, "4d. attack_shift " & integer'image(n));

        end loop;

        -- ---- 5. Random ---------------------------------------------------------
        pulse_reset;
        begin_test(5);
        n_reset := 0;
        block_n := -1;

        while k < 40000 loop

            if (k / 4000 /= block_n) then
                block_n := k / 4000;
                random_settings;
            end if;

            -- a burst: level, length, pitch (half a period, in samples)
            if (rand_int(0, 9) = 0) then
                level := c_max;               -- full scale now and then
            else
                level := amp_of(real(rand_int(-96, 0)));
            end if;

            len  := rand_int(20, 2500);
            half := rand_int(1, 48);

            for j in 0 to len - 1 loop

                new_gap;

                if ((j / half) mod 2 = 0) then
                    send(level);
                elsif (level = c_max and rand_int(0, 1) = 0) then
                    send(c_min);
                else
                    send(-level);
                end if;

            end loop;

            -- random hiss after it, short or long (sometimes silence)
            level := rand_int(0, 200) * rand_int(0, 1);

            for j in 0 to rand_int(0, 3000) loop

                new_gap;
                send(rand_int(-level, level));

            end loop;

            -- a reset between samples, now and then
            if (k / 9000 > n_reset) then
                n_reset := k / 9000;
                pulse_reset;
            end if;

        end loop;

        drain;

        for i in 0 to 63 loop

            assert seen_log(i)
                report "5. log2 table slot " & integer'image(i) & " never used"
                severity failure;
            assert seen_exp(i)
                report "5. exp2 table slot " & integer'image(i) & " never used"
                severity failure;

        end loop;

        assert n_zero > 0 and n_w_pos > 0 and n_w_neg > 0
               and n_release > 0 and n_sat > 0
            report "5. a path never taken: zero " & integer'image(n_zero) & ", w >= 0 "
                   & integer'image(n_w_pos) & ", w < 0 " & integer'image(n_w_neg)
                   & ", release "
                   & integer'image(n_release) & ", saturated " & integer'image(n_sat)
            severity failure;

        for n in n_attack'range loop

            assert n_attack(n) > 0
                report "5. attack_shift " & integer'image(n) & " never used"
                severity failure;

        end loop;

        -- ---- 6. Reset in the middle of a sample ------------------------------
        gap := c_min_gap;
        set(-4082, 49152, 1020);

        for first in 0 to c_latency + 1 loop

            for held in 1 to 3 loop

                pulse_reset;
                begin_test(6);

                for i in 0 to 299 loop

                    send(3000000 * (1 - 2 * (i mod 2)));

                end loop;

                send_with_reset(-3000000, first, held);

                for i in 0 to 49 loop

                    send(rand_int(c_min, c_max));

                end loop;

            end loop;

        end loop;

        drain;

        report integer'image(n_checks) & " checks; ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        finish;

    end process stimulus;

end architecture sim;

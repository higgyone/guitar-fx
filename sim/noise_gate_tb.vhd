-- Self-checking testbench for noise_gate.
--
-- One gate, with the default generics (attack 6, release 10, threshold
-- << 2, hold 2400, ramp up 512), the same as the Python model. Samples
-- come every 3..8 clocks instead of ~2048 (the gate counts samples, not
-- clocks). Every expected output goes into a queue with the clock it is
-- due on, and every clock of the run checks sample_out_valid against the
-- queue (tick).
--
-- Every output is compared bit for bit with a model in this file: the same
-- steps as gate_fixed in model/noise_gate_model.py, written with integers
-- (floor division, not the DUT's shift_right). On top of that, named checks
-- in plain numbers:
--   1. Starts shut: after reset, 500 samples of +-800 "hiss" (threshold
--      2097 = -60 dBFS: open 8388, close 4194): every output is 0.
--   2. Python golden: 14000 samples (hiss, a +-2 000 000 square wave with
--      -2**23 and 2**23 - 1 in it, then +-3000, below the close threshold);
--      33 outputs equal gate_fixed's, among them: the gate opens at 200
--      (31250 = 2 000 000 x 512 / 32768), is fully open at 263, env drops
--      below close at 8292, g starts to fall exactly 2400 samples later
--      (10692) and reaches 0 at 12739 (fade step 16: 2048 samples).
--   3. Full-scale negative (the abs trap): 100 samples of -2**23 from
--      reset. env must rise (abs(-2**23) = +2**23 needs 25 bits), so the
--      gate opens on the first sample (-131072, g = 512) and passes -2**23
--      untouched from sample 63 (g = 1.0).
--   4. Settings at their edges, each: a burst, then quiet past the hold:
--      threshold 0 (opens on env > 0; close 0, so it never closes),
--      threshold 65535 (open 262140), fade step 65535 (shut in one sample:
--      the output is 0 on the first sample after the hold), fade step
--      40000 (top bit set: must still subtract), fade step 0 (never fades);
--      and a note on the very last hold sample (the note wins over
--      time-up: g stays at 1.0, no dip).
--   5. Random: about 60000 samples, bursts of random level (-78 .. 0
--      dBFS) and length, each followed by random hiss, short or long;
--      threshold and fade step new every 4000 samples, a third of the
--      time from their whole 16-bit range; 3..8 clocks apart; two resets
--      between samples. The run must visit every path: open, hold, back to open
--      from hold, closed after a full hold (counted, each > 0).
--   6. Reset in the middle of a sample, at edges 0..5, held 1..3 clocks,
--      with the gate open. Every process resets env, state, count and g,
--      so after any reset the gate is shut and empty; the sample comes out
--      only if no reset at edges 0..3 (envelope, decide, ramp, gain_stage).
--      Random samples after each reset check that.
--   7. One output per input, exactly 4 clocks after it (latency 4).
--
-- Samples must be at least 3 clocks apart: the next sample overwrites s_x
-- at its edge 0, which is then this sample's edge 3, where the gain_stage
-- still reads the old s_x. Tests 1-4 and 6 run at that limit. Checked: 2
-- apart fails (test 2).
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd rtl/noise_gate.vhd sim/noise_gate_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP noise_gate_tb
-- xsim: xvhdl -2008 (the same three files), xelab noise_gate_tb, xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity noise_gate_tb is
end entity noise_gate_tb;

architecture sim of noise_gate_tb is

    constant clk_period : time    := 10 ns;
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -(2 ** 23);  -- Q1.23 min
    constant c_one      : integer := 32768;       -- 1.0 in Q.15
    constant c_latency  : natural := 4;           -- clocks from sample_in_valid to sample_out_valid
    constant c_min_gap  : natural := 2;           -- idle clocks after each sample, at least (3 apart)

    -- The design values, copied from model/noise_gate_model.py, not from
    -- the DUT's generics.
    constant c_attack  : natural := 6;
    constant c_release : natural := 10;
    constant c_hold    : natural := 2400;
    constant c_up      : natural := 512;

    type t_ints is array (natural range <>) of integer;

    -- 2. gate_fixed(x, 2097, 16) for golden_in below, at these sample
    -- numbers. Made with:
    --   y, env, g = gate_fixed([golden_in(k) for k in range(14000)], 2097, 16)
    constant c_gold_k   : t_ints(0 to 32) :=
    (
        0,
        1,
        199,
        200,
        201,
        202,
        230,
        262,
        263,
        264,
        499,
        500,
        501,
        502,
        700,
        999,
        1000,
        1001,
        3000,
        8291,
        8292,
        8293,
        10690,
        10691,
        10692,
        10693,
        10694,
        11692,
        12737,
        12738,
        12739,
        12740,
        13999
    );
    constant c_gold_y   : t_ints(0 to 32) :=
    (
        0,
        0,
        0,
        31250,
        62500,
        93750,
        -968750,
        1968750,
        2000000,
        -2000000,
        2000000,
        -8388608,
        8388607,
        2000000,
        -2000000,
        -2000000,
        3000,
        -3000,
        3000,
        -3000,
        3000,
        -3000,
        3000,
        -3000,
        2999,
        -2997,
        2996,
        1534,
        -3,
        1,
        0,
        0,
        0
    );
    constant c_gold_len : natural         := 14000;

    -- The golden input: +-800 hiss, a +-2 000 000 square wave (flips every
    -- 24 samples) with -2**23 and 2**23 - 1 at 500 and 501, then +-3000.

    function golden_in (
        k : natural
    ) return integer is
    begin

        if (k < 200) then
            if (k mod 2 = 0) then
                return 800;
            end if;
            return -800;
        elsif (k < 1000) then
            if (k = 500) then
                return c_min;
            elsif (k = 501) then
                return c_max;
            elsif ((k / 24) mod 2 = 0) then
                return 2000000;
            end if;
            return -2000000;
        end if;

        if (k mod 2 = 0) then
            return 3000;
        end if;

        return -3000;

    end function golden_in;

    signal clk              : std_logic             := '0';
    signal reset            : std_logic             := '1';
    signal sample_in        : signed(23 downto 0)   := (others => '0');
    signal sample_in_valid  : std_logic             := '0';
    signal threshold        : unsigned(15 downto 0) := (others => '0');
    signal fade_step        : unsigned(15 downto 0) := (others => '0');
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

    signal sim_done : boolean := false;

    -- gain_stage: x * g (Q1.23 x Q.15), + half an LSB, >> 15 (rounds
    -- down: arithmetic shift), saturated to Q1.23.

    function model_gain (
        x : integer;
        g : integer
    ) return integer is

        variable p : signed(41 downto 0);

    begin

        p := to_signed(x, 24) * to_signed(g, 18) + to_signed(2 ** 14, 42);
        p := shift_right(p, 15);

        if (p > to_signed(c_max, 42)) then
            return c_max;
        elsif (p < to_signed(c_min, 42)) then
            return c_min;
        end if;

        return to_integer(p);

    end function model_gain;

    -- x / 2**n, rounded down (floor), as Python's >> n. Done with integers
    -- so it doesn't copy the DUT's shift_right: VHDL's mod is never
    -- negative for a positive divisor, so x - x mod 2**n is the floor.

    function floor_div (
        x : integer;
        n : natural
    ) return integer is
    begin

        return (x - x mod 2 ** n) / 2 ** n;

    end function floor_div;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut : entity work.noise_gate
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            threshold        => threshold,
            fade_step        => fade_step,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    stimulus : process is

        -- The model's state (gate_fixed's loop variables).

        type t_state is (m_closed, m_open, m_hold);

        variable env   : integer := 0;
        variable state : t_state := m_closed;
        variable count : integer := 0;
        variable g     : integer := 0;

        -- The settings on the ports.
        variable set_th   : integer := 0;
        variable set_fade : integer := 0;

        -- Paths taken (test 5 must visit each).
        variable n_opens   : natural := 0;    -- closed -> open
        variable n_holds   : natural := 0;    -- open -> hold
        variable n_reopens : natural := 0;    -- hold -> open
        variable n_shuts   : natural := 0;    -- hold -> closed (a full hold)

        -- Expected outputs: value, the clock it is due on, the sample number.
        constant c_q : natural := 16;

        type t_q is array (0 to c_q - 1) of integer;

        variable q_val   : t_q;
        variable q_due   : t_q;
        variable q_n     : t_q;
        variable q_head  : natural := 0;
        variable q_count : natural := 0;

        variable cycle    : natural := 0;     -- clocks since the start
        variable started  : boolean := false; -- after the power-up reset (valid is 'U' before the first edge)
        variable n_sent   : natural := 0;     -- samples sent in the whole run
        variable test     : natural := 0;     -- the test running (for messages)
        variable n_checks : natural := 0;
        variable k        : natural := 0;     -- sample number within the current test
        variable gap      : natural := c_min_gap;

        type t_hist is array (0 to c_gold_len - 1) of integer;

        variable hist_out : t_hist;           -- model outputs of the current test

        variable seed1 : positive := 9;
        variable seed2 : positive := 2400;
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
            value : integer
        ) is
        begin

            q_val((q_head + q_count) mod c_q) := value;
            q_due((q_head + q_count) mod c_q) := cycle + 1 + c_latency;
            q_n((q_head + q_count) mod c_q)   := n_sent;
            q_count                           := q_count + 1;

        end procedure expect_output;

        -- The model's reset: the gate shut and empty.

        procedure model_reset is
        begin

            env   := 0;
            state := m_closed;
            count := 0;
            g     := 0;

        end procedure model_reset;

        -- One sample through the model: gate_fixed's loop body.

        impure function model_step (
            x : integer
        ) return integer is

            variable a        : integer;
            variable open_th  : integer;
            variable close_th : integer;

        begin

            open_th  := set_th * 4;
            close_th := open_th / 2;

            -- 1-2. abs and the envelope
            a := abs x;

            if (a > env) then
                env := env + floor_div(a - env, c_attack);
            else
                env := env + floor_div(a - env, c_release);
            end if;

            -- 3. the state machine, with the new env
            case state is

                when m_closed =>

                    if (env > open_th) then
                        state   := m_open;
                        n_opens := n_opens + 1;
                    end if;

                when m_open =>

                    if (env < close_th) then
                        state   := m_hold;
                        count   := 0;
                        n_holds := n_holds + 1;
                    end if;

                when m_hold =>

                    if (env > open_th) then
                        state     := m_open;
                        n_reopens := n_reopens + 1;
                    elsif (count = c_hold - 1) then
                        state   := m_closed;
                        n_shuts := n_shuts + 1;
                    else
                        count := count + 1;
                    end if;

            end case;

            -- 4. the gain ramp, with the new state
            if (state = m_closed) then
                g := maximum(g - set_fade, 0);
            else
                g := minimum(g + c_up, c_one);
            end if;

            -- 5. the output, with the new g
            return model_gain(x, g);

        end function model_step;

        -- Sends one sample, queues the model's output, waits gap clocks.

        procedure send (
            x : integer
        ) is

            variable y : integer;

        begin

            y := model_step(x);
            expect_output(y);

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

        -- New settings, between samples. Starts a new test.

        procedure set (
            th_v   : integer;
            fade_v : integer;
            test_n : natural
        ) is
        begin

            drain;
            set_th    := th_v;
            set_fade  := fade_v;
            threshold <= to_unsigned(th_v, 16);
            fade_step <= to_unsigned(fade_v, 16);
            tick;
            test      := test_n;
            k         := 0;

        end procedure set;

        -- A named check on the model output idx of the current test (the
        -- DUT's output equals the model's: tick checks that).

        procedure expect (
            idx        : natural;
            value      : integer;
            label_text : string
        ) is
        begin

            assert hist_out(idx) = value
                report label_text & ": output " & integer'image(idx) & " is "
                       & integer'image(hist_out(idx)) & ", expected " & integer'image(value)
                severity failure;
            n_checks := n_checks + 1;

        end procedure expect;

        -- Reset between samples: the gate shut and empty.

        procedure pulse_reset is
        begin

            drain;
            reset <= '1';
            tick;
            reset <= '0';
            tick;
            model_reset;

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
                expect_output(y);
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

        -- A random gap: 3..8 clocks apart.

        procedure new_gap is
        begin

            gap := rand_int(c_min_gap, c_min_gap + 5);

        end procedure new_gap;

        -- Random hiss: +-level.

        impure function hiss (
            level : integer
        ) return integer is
        begin

            return rand_int(-level, level);

        end function hiss;

        variable first_zero : integer;
        variable last_full  : integer;
        variable quiet_len  : integer;
        variable n_bursts   : natural;
        variable level      : integer;

    begin

        -- Power-up reset.
        reset   <= '1';
        tick;
        tick;
        reset   <= '0';
        tick;
        started := true;

        -- ---- 1. Starts shut -------------------------------------------------
        set(2097, 16, 1);

        for i in 0 to 499 loop

            if (i mod 2 = 0) then
                send(800);
            else
                send(-800);
            end if;

        end loop;

        drain;

        for i in 0 to 499 loop

            expect(i, 0, "1. starts shut");

        end loop;

        -- ---- 2. Python golden -----------------------------------------------
        pulse_reset;
        set(2097, 16, 2);

        for i in 0 to c_gold_len - 1 loop

            send(golden_in(i));

        end loop;

        drain;

        for i in c_gold_k'range loop

            expect(c_gold_k(i), c_gold_y(i), "2. golden");

        end loop;

        -- ---- 3. Full-scale negative -------------------------------------------
        pulse_reset;
        set(2097, 16, 3);

        for i in 0 to 99 loop

            send(c_min);

        end loop;

        drain;
        expect(0, -131072, "3. -2**23 opens the gate at once (g = 512)");
        expect(62, model_gain(c_min, 63 * c_up), "3. ramp, sample 62");
        expect(63, c_min, "3. g = 1.0 from sample 63");
        expect(99, c_min, "3. still open");

        -- ---- 4. Settings at their edges ---------------------------------------
        -- a. threshold 0: 64 is the smallest input that moves env (64 >> 6 = 1)
        pulse_reset;
        set(0, 16, 4);

        for i in 0 to 9 loop

            send(0);

        end loop;

        for i in 0 to 2999 loop

            send(64);

        end loop;

        for i in 0 to 2999 loop

            send(0);

        end loop;

        drain;
        expect(9, 0, "4a. threshold 0: env 0 is not > 0, still shut");
        expect(10, model_gain(64, c_up), "4a. threshold 0: opens on env 1");
        expect(5000, 0, "4a. threshold 0: input 0 gives 0");

        -- b. threshold 65535 (open 262140): +-200 000 opens it, +-100 000 doesn't
        pulse_reset;
        set(65535, 16, 4);

        for i in 0 to 999 loop

            send(100000 * (1 - 2 * (i mod 2)));

        end loop;

        for i in 0 to 999 loop

            send(300000 * (1 - 2 * (i mod 2)));

        end loop;

        drain;
        expect(999, 0, "4b. threshold 65535: +-100 000 stays shut");
        expect(1999, -300000, "4b. threshold 65535: +-300 000 opens it");

        -- c, d, e: fade steps 65535, 40000 and 0: a burst opens the gate, then
        -- +-1000 (far below close) until well after the hold.
        for f in 0 to 2 loop

            pulse_reset;

            case f is

                when 0 =>

                    set(2097, 65535, 4);

                when 1 =>

                    set(2097, 40000, 4);

                when others =>

                    set(2097, 0, 4);

            end case;

            for i in 0 to 199 loop

                send(2000000 * (1 - 2 * (i mod 2)));

            end loop;

            for i in 0 to 11999 loop

                send(1000 * (1 - 2 * (i mod 2)));

            end loop;

            drain;

            -- the last full-gain output and the first 0 after it
            last_full  := -1;
            first_zero := -1;

            for i in 200 to 12199 loop

                if (abs hist_out(i) = 1000) then
                    last_full := i;
                elsif (hist_out(i) = 0 and first_zero < 0) then
                    first_zero := i;
                end if;

            end loop;

            case f is

                when 0 | 1 =>

                    -- one step from 1.0 to 0: no output between 1000 and 0
                    assert last_full > 0 and first_zero = last_full + 1
                        report "4. fade step " & integer'image(set_fade) & ": last full output "
                               & integer'image(last_full) & ", first 0 " & integer'image(first_zero)
                        severity failure;

                when others =>

                    assert first_zero < 0 and last_full = 12199
                        report "4e. fade step 0: the gate faded (first 0 at "
                               & integer'image(first_zero) & ")"
                        severity failure;

            end case;

            n_checks := n_checks + 1;

        end loop;

        -- f. a note on the very last hold sample: the note wins, the gate
        -- stays open (no dip in g). Fade step 2000, so a dip would show.
        pulse_reset;
        set(2097, 2000, 4);

        for i in 0 to 199 loop

            send(2000000 * (1 - 2 * (i mod 2)));

        end loop;

        -- quiet until the next sample is the last of the hold
        while not (state = m_hold and count = c_hold - 1) loop

            send(1000 * (1 - 2 * (k mod 2)));

        end loop;

        last_full := k;
        send(2000000);                        -- env jumps above open on this sample

        for i in 0 to 9 loop

            send(2000000 * (1 - 2 * (i mod 2)));

        end loop;

        drain;
        expect(last_full - 1, 1000 * (1 - 2 * ((last_full - 1) mod 2)), "4f. full gain on the sample before");
        expect(last_full, 2000000, "4f. a note on the last hold sample keeps g at 1.0");
        expect(last_full + 1, 2000000, "4f. and after it");

        -- ---- 5. Random --------------------------------------------------------
        pulse_reset;
        n_opens   := 0;
        n_holds   := 0;
        n_reopens := 0;
        n_shuts   := 0;
        n_bursts  := 0;

        for block_n in 0 to 14 loop

            -- a third of the time small settings, so the gate opens and shuts often
            if (block_n mod 3 = 0) then
                set(rand_int(0, 65535), rand_int(0, 65535), 5);
            else
                set(rand_int(500, 8000), rand_int(1, 200), 5);
            end if;

            if (block_n = 5 or block_n = 10) then
                pulse_reset;
            end if;

            while k < 4000 loop

                new_gap;

                -- a burst: a level from about -78 to 0 dBFS (2**10 .. 2**23),
                -- random length, a random sign and size each sample
                level    := rand_int(1000, 2 ** rand_int(10, 23) - 1);
                n_bursts := n_bursts + 1;

                for i in 0 to rand_int(10, 400) loop

                    send(hiss(level));

                end loop;

                -- then hiss: short (a new note during the hold, or before
                -- env has fallen) or long (a full hold and the fade)
                level := rand_int(0, 1000);

                if (rand_int(0, 1) = 0) then
                    quiet_len := rand_int(10, 3000);
                else
                    quiet_len := rand_int(3000, 12000);
                end if;

                for i in 0 to quiet_len loop

                    send(hiss(level));

                end loop;

            end loop;

        end loop;

        drain;
        report "5. random: " & integer'image(n_bursts) & " bursts; opened " & integer'image(n_opens)
               & ", held " & integer'image(n_holds) & ", reopened in hold " & integer'image(n_reopens)
               & ", shut after a full hold " & integer'image(n_shuts);
        assert n_opens > 0 and n_holds > 0 and n_reopens > 0 and n_shuts > 0
            report "5. random: a path was never taken"
            severity failure;

        -- ---- 6. Reset in the middle of a sample -------------------------------
        set(2097, 16, 6);
        gap := c_min_gap;

        for first in 0 to 5 loop

            for held in 1 to 3 loop

                pulse_reset;

                -- open the gate
                for i in 0 to 99 loop

                    send(2000000 * (1 - 2 * (i mod 2)));

                end loop;

                send_with_reset(1500000, first, held);

                -- after the reset: shut and empty, so hiss stays out and a
                -- burst ramps up from 0 again
                for i in 0 to 49 loop

                    send(hiss(3000));

                end loop;

                for i in 0 to 99 loop

                    send(hiss(2000000));

                end loop;

            end loop;

        end loop;

        drain;

        report "noise_gate_tb: all tests passed, " & integer'image(n_checks) & " checks, "
               & integer'image(n_sent) & " samples";
        sim_done <= true;
        wait;

    end process stimulus;

end architecture sim;

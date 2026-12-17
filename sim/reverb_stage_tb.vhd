-- Self-checking testbench for reverb_stage.
--
-- One reverb (the real one: 8 combs, 4 all-passes, the mix). Samples come
-- every 8..15 clocks instead of ~2048 (the blocks count samples, not
-- clocks), so up to two samples are in the pipeline at once: every expected
-- output goes into a queue with the clock it is due on, and every clock of
-- the run checks sample_out_valid against the queue (tick).
--
-- Every output is compared bit for bit with a model in this file: the same
-- sums as reverb_fixed in model/reverb_model.py (input >> 6, 8 combs as
-- comb_fixed, their sum saturated, 4 all-passes as allpass_fixed, the
-- crossfade), with the clamps on feedback, damp and mix. On top of that,
-- named checks in plain numbers:
--   1. Impulse (wet only, empty buffers): nothing for 1215 samples, then the
--      click x 1/64 (65536) at 1215, from the first comb, through the 4
--      all-passes (each inverts it, so it comes out positive); nothing
--      again until the second comb's at 1293.
--   2. Python golden: 2600 samples (the click, full-scale steps, two odd
--      values) at feedback 0.84, damp 0.2, wet only; 40 outputs equal
--      reverb_fixed's. Ties this model to the Python one.
--   3. Mix 0 (dry only): the output is the input, exactly.
--   4. Saturation: feedback 0xFFFF (clamped to 0.98), mix 0.5, a
--      full-scale square wave (flips every 1000 samples) for 8000 samples,
--      then full-scale DC for 14000. The square wave saturates the mix sum
--      (dry and wet both at full scale), the DC rings the combs up until
--      their sum saturates (reverb_fixed from empty buffers: 138 and 486
--      times). Both counted.
--   5. Clamps: feedback, damp and mix each too big, then each negative
--      (the others in range, the mix not 0, so the wet signal is heard),
--      random samples: 1800 for feedback and damp (they change what the
--      combs write, heard 1215..1760 samples later), 300 for the mix (heard
--      at once); the model clamps them as reverb_stage's
--      header says, so a missing or wrong clamp fails the compare. Test 6
--      also takes a third of its settings from the whole 18-bit range.
--   6. Random: 3000 samples, full-range values, settings changed every 250
--      samples, 8..15 clocks apart; two resets between samples (every
--      pointer and comb store back to 0, buffers kept: block RAM isn't
--      cleared).
--   7. Reset in the middle of a sample, at edges 0..11, held 1..3 clocks.
--      The model works out, from the timing in reverb_stage's header, which
--      blocks still do their part: a reset at edge 0 drops the sample; the
--      combs write only if no reset at edges 0..5 (their store chain); the
--      sum and all-pass i pass the sample on only if no reset at edges 2, 3
--      and 4..4 + i; the output only if none at 8, 9 either. A reset at edge 1
--      alone lets the comb outputs through (comb_filter's output register
--      has no reset) but puts the all-pass pointers to 0 before they read.
--      Random samples after each reset check every pointer and store.
--   8. One output per input, exactly 10 clocks after it (latency 10).
--
-- Samples must be at least 8 clocks apart: s_dry is overwritten by the
-- next sample at its edge 0, and the dry gain reads it at edge 8. Checked:
-- 7 apart fails.
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd rtl/comb_filter.vhd rtl/allpass_filter.vhd rtl/reverb_stage.vhd sim/reverb_stage_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP reverb_stage_tb
-- xsim: xvhdl -2008 (the same five files), xelab reverb_stage_tb, xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity reverb_stage_tb is
end entity reverb_stage_tb;

architecture sim of reverb_stage_tb is

    constant clk_period : time    := 10 ns;
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -(2 ** 23);  -- Q1.23 min
    constant c_one      : integer := 32768;       -- 1.0 in Q.15
    constant c_latency  : natural := 10;          -- clocks from sample_in_valid to sample_out_valid
    constant c_min_gap  : natural := 7;           -- idle clocks after each sample, at least (8 apart)

    -- The lengths, copied from model/reverb_model.py (COMB_N, ALLPASS_N),
    -- not from the DUT.

    type t_ints is array (natural range <>) of integer;

    constant c_comb_n : t_ints(0 to 7) := (1215, 1293, 1390, 1476, 1548, 1623, 1695, 1760);
    constant c_ap_n   : t_ints(0 to 3) := (605, 480, 371, 245);
    constant c_comb_b : natural        := 2048; -- comb buffer
    constant c_ap_b   : natural        := 1024; -- all-pass buffer

    -- 2. reverb_fixed(x, 27525, 6554, 32768) for golden_in below, at these
    -- sample numbers (0.84, 0.2, wet only). Made with:
    --   y = reverb_fixed(x, 27525, 6554, 32768)   (model/reverb_model.py)
    constant c_gold_k   : t_ints(0 to 39) :=
    (
        0,
        1214,
        1215,
        1216,
        1292,
        1293,
        1294,
        1390,
        1460,
        1586,
        1721,
        1793,
        1820,
        1880,
        1956,
        1995,
        2035,
        2092,
        2131,
        2154,
        2195,
        2228,
        2253,
        2283,
        2327,
        2350,
        2370,
        2389,
        2420,
        2433,
        2437,
        2456,
        2484,
        2498,
        2515,
        2524,
        2555,
        2572,
        2587,
        2592
    );
    constant c_gold_y   : t_ints(0 to 39) :=
    (
        0,
        0,
        65536,
        0,
        0,
        65536,
        0,
        65536,
        -65536,
        -65536,
        -65536,
        -65536,
        -65536,
        -32768,
        -65536,
        -65536,
        -32768,
        65536,
        -65536,
        32768,
        -8192,
        -65536,
        -32768,
        -16384,
        65536,
        -32768,
        -8192,
        -65536,
        98304,
        352,
        1,
        -8192,
        32768,
        32768,
        163839,
        65536,
        16384,
        -65536,
        8808,
        3
    );
    constant c_gold_len : natural         := 2600;

    -- The golden input: a click of 0.5, then zeros, three full-scale steps,
    -- and two odd values.

    function golden_in (
        k : natural
    ) return integer is
    begin

        case k is

            when 0 =>

                return 2 ** 22;

            when 1300 =>

                return c_max;

            when 1301 =>

                return c_min;

            when 1302 =>

                return c_max;

            when 1400 =>

                return 1234567;

            when 2000 =>

                return -7654321;

            when others =>

                return 0;

        end case;

    end function golden_in;

    signal clk              : std_logic           := '0';
    signal reset            : std_logic           := '1';
    signal sample_in        : signed(23 downto 0) := (others => '0');
    signal sample_in_valid  : std_logic           := '0';
    signal feedback         : signed(17 downto 0) := (others => '0');
    signal damp             : signed(17 downto 0) := (others => '0');
    signal mix              : signed(17 downto 0) := (others => '0');
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

    signal sim_done : boolean := false;

    -- gain_stage: x * g (Q1.23 x Q.15), + half an LSB, >> 15 (rounds
    -- down: arithmetic shift), saturated to Q1.23.

    function model_gain (
        x : signed(23 downto 0);
        g : integer
    ) return signed is

        variable p : signed(41 downto 0);

    begin

        p := x * to_signed(g, 18) + to_signed(2 ** 14, 42);
        p := shift_right(p, 15);

        if (p > to_signed(c_max, 42)) then
            return to_signed(c_max, 24);
        elsif (p < to_signed(c_min, 42)) then
            return to_signed(c_min, 24);
        end if;

        return resize(p, 24);

    end function model_gain;

    -- An integer limited to Q1.23 (what the saturating adds do).

    function sat24 (
        v : integer
    ) return signed is
    begin

        if (v > c_max) then
            return to_signed(c_max, 24);
        elsif (v < c_min) then
            return to_signed(c_min, 24);
        end if;

        return to_signed(v, 24);

    end function sat24;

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

    -- The clamps, as reverb_stage's header says.

    function clamp (
        v  : integer;
        hi : integer
    ) return integer is
    begin

        if (v < 0) then
            return 0;
        elsif (v > hi) then
            return hi;
        end if;

        return v;

    end function clamp;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut : entity work.reverb_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            feedback         => feedback,
            damp             => damp,
            mix              => mix,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    stimulus : process is

        -- The model: 8 comb buffers, pointers and stores; 4 all-pass
        -- buffers and pointers.

        type t_cbuf is array (0 to c_comb_b - 1) of signed(23 downto 0);

        type t_cbufs is array (0 to 7) of t_cbuf;

        type t_abuf is array (0 to c_ap_b - 1) of signed(23 downto 0);

        type t_abufs is array (0 to 3) of t_abuf;

        type t_stores is array (0 to 7) of signed(23 downto 0);

        variable cbuf  : t_cbufs        := (others => (others => (others => '0')));
        variable cptr  : t_ints(0 to 7) := (others => 0);
        variable store : t_stores       := (others => (others => '0'));
        variable abuf  : t_abufs        := (others => (others => (others => '0')));
        variable aptr  : t_ints(0 to 3) := (others => 0);

        -- The settings on the ports (the model clamps them).
        variable set_fb   : integer := 0;
        variable set_damp : integer := 0;
        variable set_mix  : integer := 0;

        -- Expected outputs: value, the clock it is due on, the sample number.
        constant c_q : natural := 16;

        type t_q is array (0 to c_q - 1) of integer;

        variable q_val   : t_q;
        variable q_due   : t_q;
        variable q_n     : t_q;
        variable q_head  : natural := 0;
        variable q_count : natural := 0;

        variable cycle    : natural := 0;            -- clocks since the start
        variable started  : boolean := false;        -- after the power-up reset (valid is 'U' before the first edge)
        variable n_sent   : natural := 0;            -- samples sent in the whole run
        variable test     : natural := 0;            -- the test running (for messages)
        variable n_checks : natural := 0;
        variable k        : natural := 0;            -- sample number within the current test
        variable gap      : natural := c_min_gap;

        type t_hist is array (0 to 2999) of integer;

        variable hist_in  : t_hist;                  -- inputs of the current test
        variable hist_out : t_hist;                  -- model outputs of the current test

        variable n_comb_sat : natural := 0;          -- comb sums that saturated
        variable n_mix_sat  : natural := 0;          -- mix sums that saturated

        variable seed1 : positive := 7;
        variable seed2 : positive := 1215;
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
                -- 8. one output per input, c_latency clocks after it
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

        -- One sample through the model (reverb_fixed's loop body, with the
        -- clamps), with an optional reset at edges first .. first + held - 1
        -- of it (held 0: no reset). Which blocks still act is in the header,
        -- test 7. Returns the output and whether one comes out.

        procedure model_step (
            x        : integer;
            first    : natural;
            held     : natural;
            y        : out integer;
            produced : out boolean
        ) is

            variable fb      : integer;
            variable dmp     : integer;
            variable mx      : integer;
            variable inp     : signed(23 downto 0);
            variable o       : signed(23 downto 0);
            variable bufout  : signed(23 downto 0);
            variable sum     : integer;
            variable w       : signed(23 downto 0);
            variable runs    : boolean;
            variable ran     : boolean;
            variable comb_wr : boolean;

            -- Is there a reset at edge e of this sample?

            impure function in_w (
                e : natural
            ) return boolean is
            begin

                return held > 0 and e >= first and e < first + held;

            end function in_w;

        begin

            fb       := clamp(set_fb, 32113);
            dmp      := clamp(set_damp, 13107);
            mx       := clamp(set_mix, c_one);
            y        := 0;
            produced := false;

            if (not in_w(0)) then
                inp     := to_signed(floor_div(x, 6), 24);
                comb_wr := not (in_w(1) or in_w(2) or in_w(3) or in_w(4) or in_w(5));
                sum     := 0;

                for c in 0 to 7 loop

                    o   := cbuf(c)((cptr(c) - c_comb_n(c)) mod c_comb_b);
                    sum := sum + to_integer(o);

                    if (comb_wr) then
                        store(c)         := sat24(to_integer(model_gain(o, c_one - dmp))
                                                  + to_integer(model_gain(store(c), dmp)));
                        cbuf(c)(cptr(c)) := sat24(to_integer(inp) + to_integer(model_gain(store(c), fb)));
                        cptr(c)          := (cptr(c) + 1) mod c_comb_b;
                    end if;

                end loop;

                if (sum > c_max or sum < c_min) then
                    n_comb_sat := n_comb_sat + 1;
                end if;

                w    := sat24(sum);
                runs := not in_w(2) and not in_w(3); -- the comb sum: edges 2 and 3

                for a in 0 to 3 loop

                    runs := runs and not in_w(4 + a);

                    if (runs) then
                        if (in_w(1)) then
                            aptr(a) := 0;            -- reset before this all-pass read its buffer
                        end if;

                        bufout           := abuf(a)((aptr(a) - c_ap_n(a)) mod c_ap_b);
                        abuf(a)(aptr(a)) := sat24(to_integer(w) + floor_div(to_integer(bufout), 1));
                        aptr(a)          := (aptr(a) + 1) mod c_ap_b;
                        w                := sat24(to_integer(bufout) - to_integer(w));
                    end if;

                end loop;

                produced := runs and not in_w(8) and not in_w(9);
                sum      := to_integer(model_gain(to_signed(x, 24), c_one - mx)) + to_integer(model_gain(w, mx));

                if (sum > c_max or sum < c_min) then
                    n_mix_sat := n_mix_sat + 1;
                end if;

                y := to_integer(sat24(sum));
            end if;

            -- After a reset: every comb pointer and store is 0; an all-pass
            -- pointer too, unless the all-pass ran and the reset was over
            -- before its write (edge 5 + a), which then moved it on.
            if (held > 0) then
                cptr  := (others => 0);
                store := (others => (others => '0'));

                runs := not in_w(0) and not in_w(2) and not in_w(3);

                for a in 0 to 3 loop

                    runs := runs and not in_w(4 + a);
                    ran  := runs;

                    if (not ran or first + held - 1 >= 5 + a) then
                        aptr(a) := 0;
                    end if;

                end loop;

            end if;

        end procedure model_step;

        -- Sends one sample, queues the model's output, waits gap clocks.

        procedure send (
            x : integer
        ) is

            variable y        : integer;
            variable produced : boolean;

        begin

            model_step(x, 0, 0, y, produced);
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
                hist_in(k)  := x;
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

        -- New settings, between samples (the combs and the mix read them
        -- while a sample goes through). Starts a new test.

        procedure set (
            fb_v   : integer;
            damp_v : integer;
            mix_v  : integer;
            test_n : natural
        ) is
        begin

            drain;
            set_fb   := fb_v;
            set_damp := damp_v;
            set_mix  := mix_v;
            feedback <= to_signed(fb_v, 18);
            damp     <= to_signed(damp_v, 18);
            mix      <= to_signed(mix_v, 18);
            tick;
            test     := test_n;
            k        := 0;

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

        -- 6. Reset between samples: pointers and stores to 0, buffers kept.

        procedure pulse_reset is
        begin

            drain;
            reset <= '1';
            tick;
            reset <= '0';
            tick;
            -- the model's reset, with no sample in flight
            cptr  := (others => 0);
            store := (others => (others => '0'));
            aptr  := (others => 0);

        end procedure pulse_reset;

        -- 7. Reset in the middle of a sample: the sample is sent (edge 0 is
        -- the clock its valid is seen) and reset is '1' at edges first ..
        -- first + held - 1.

        procedure send_with_reset (
            x     : integer;
            first : natural;
            held  : positive
        ) is

            variable y        : integer;
            variable produced : boolean;

        begin

            drain;
            model_step(x, first, held, y, produced);

            if (produced) then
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

            assert q_count = 0
                report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                       & ": the output didn't come"
                severity failure;
            n_checks := n_checks + 1;
            n_sent   := n_sent + 1;

        end procedure send_with_reset;

        -- A random integer lo .. hi.

        impure function random (
            lo : integer;
            hi : integer
        ) return integer is
        begin

            uniform(seed1, seed2, rnd);
            return lo + integer(floor(rnd * real(hi - lo + 1)));

        end function random;

        variable sat_before : natural;

    begin

        for i in 1 to 3 loop

            tick;

        end loop;

        reset   <= '0';
        started := true;
        tick;

        -- 1, 2. Impulse and Python golden, from empty buffers.
        set(27525, 6554, c_one, 1);

        for i in 0 to c_gold_len - 1 loop

            send(golden_in(i));

        end loop;

        drain;

        for i in 0 to 1214 loop

            expect(i, 0, "1 impulse: nothing before the first comb");

        end loop;

        expect(1215, 65536, "1 impulse: the click / 64 from comb 1215");

        for i in 1216 to 1292 loop

            expect(i, 0, "1 impulse: nothing between the first two combs");

        end loop;

        expect(1293, 65536, "1 impulse: the click / 64 from comb 1293");
        report "1 impulse: 0 until 1215, then 65536 at 1215 and 1293, 0 between"
            severity note;

        for i in c_gold_k'range loop

            expect(c_gold_k(i), c_gold_y(i), "2 golden (reverb_fixed)");

        end loop;

        report "2 golden: 40 outputs equal reverb_fixed's"
            severity note;

        -- 3. Mix 0: dry only, the output is the input.
        set(27525, 6554, 0, 3);

        for i in 0 to 199 loop

            send(random(c_min, c_max));

        end loop;

        drain;

        for i in 0 to 199 loop

            expect(i, hist_in(i), "3 mix 0: output = input");

        end loop;

        report "3 mix 0: 200 outputs equal their inputs"
            severity note;

        -- 4. Saturation: a full-scale square wave, then DC. Feedback
        -- 0xFFFF (clamped to 0.98), damp -1 (clamped to 0), mix 0.5.
        set(65535, -1, 16384, 4);
        sat_before := n_comb_sat;

        for i in 0 to 21999 loop

            if (i >= 8000 or (i / 1000) mod 2 = 0) then
                send(c_max);
            else
                send(c_min);
            end if;

        end loop;

        drain;
        assert n_comb_sat > sat_before
            report "4 saturation: the comb sum never saturated"
            severity failure;
        assert n_mix_sat > 0
            report "4 saturation: the mix sum never saturated"
            severity failure;
        report "4 saturation: comb sum saturated " & integer'image(n_comb_sat - sat_before)
               & " times, mix sum " & integer'image(n_mix_sat) & " times"
            severity note;

        -- 5. Clamps: each setting too big, then each negative.
        for c in 0 to 5 loop

            case c is

                when 0 =>

                    set(40000, 6554, 20000, 5);                                             -- feedback above 0.98

                when 1 =>

                    set(30000, 30000, 20000, 5);                                            -- damp above 0.4

                when 2 =>

                    set(30000, 6554, 50000, 5);                                             -- mix above 1.0

                when 3 =>

                    set(-5000, 6554, 20000, 5);                                             -- feedback negative

                when 4 =>

                    set(30000, -5000, 20000, 5);                                            -- damp negative

                when others =>

                    set(30000, 6554, -5000, 5);                                             -- mix negative

            end case;

            -- Feedback and damp only change what the combs write, which
            -- comes out 1215..1760 samples later: run past the longest
            -- comb. The mix acts at once.
            for i in 1 to 1800 loop

                if ((c /= 2 and c /= 5) or i <= 300) then
                    send(random(c_min, c_max));
                end if;

            end loop;

        end loop;

        drain;
        report "5 clamps: feedback, damp, mix each too big and negative"
            severity note;

        -- 6. Random samples, gaps and settings (a third of the settings
        -- from the whole 18-bit range, so the clamps work); resets between
        -- samples.
        for block_n in 0 to 11 loop

            if (random(0, 2) = 0) then
                set(random(-2 ** 17, 2 ** 17 - 1), random(-2 ** 17, 2 ** 17 - 1),
                    random(-2 ** 17, 2 ** 17 - 1), 6);
            else
                set(random(22938, 32113), random(0, 13107), random(0, c_one), 6);
            end if;

            if (block_n = 4 or block_n = 9) then
                -- 6. reset between samples
                pulse_reset;
            end if;

            for i in 1 to 250 loop

                gap := c_min_gap + random(0, 7);
                send(random(c_min, c_max));

            end loop;

        end loop;

        gap := c_min_gap;
        drain;
        report "6 random: 3000 samples, settings changed every 250, two resets"
            severity note;

        -- 7. Reset in the middle of a sample. Before each: random samples,
        -- so every pointer is away from 0. After each: random samples,
        -- checked against the model (a pointer or store left wrong shows up
        -- at once: the buffers are full of random values).
        set(30000, 6554, 20000, 7);

        for first in 0 to 11 loop

            for held in 1 to 3 loop

                for i in 1 to 20 loop

                    send(random(c_min, c_max));

                end loop;

                send_with_reset(random(c_min, c_max), first, held);

                for i in 1 to 30 loop

                    send(random(c_min, c_max));

                end loop;

            end loop;

        end loop;

        drain;
        report "7 reset mid-sample: edges 0..11, held 1..3 clocks"
            severity note;

        report integer'image(n_checks) & " checks; ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        finish;

    end process stimulus;

end architecture sim;

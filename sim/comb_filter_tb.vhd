-- Self-checking testbench for comb_filter.
--
-- Two combs fed the same samples: a small one (g_length 5, a 16-sample
-- buffer) so the pointer wraps every 16 samples, and a real one (g_length
-- 1215, the reverb's first comb, 2048 samples). sample_in_valid comes every
-- 6..11 clocks instead of ~2048 (the block counts samples, not clocks).
--
-- Every output of both is compared bit for bit with a model in this file:
-- the same sums as comb_fixed in model/reverb_model.py (gain_stage: round
-- half up, then saturate; the adds saturate), each on its own buffer,
-- pointer and store. On top of that, named checks in plain numbers:
--   1. Real comb, impulse: a click comes back exactly 1215 samples later,
--      unchanged (feedback 0.84, damp 0.2).
--   2. Echoes (small): feedback 0.5, damp 0: a click of 0.5 comes back at
--      5, 10, 15 samples as 0.5, 0.25, 0.125, and nothing in between.
--   3. Feedback 0 (small): the output is the input 5 samples late,
--      exactly, whatever the damping.
--   4. Python golden (small): after a reset on an empty buffer, 40 outputs
--      equal comb_fixed's for the same input (feedback 0.84, damp 0.2, full
--      scale both ways). Ties this model to the Python one.
--   5. Saturation (small): full-scale input, feedback just below 1.0: the
--      write add saturates instead of wrapping, so the output stays
--      positive and reaches full scale. Then damp 0.5, the only damp at
--      which the store add can go over (both products round up at full
--      scale): it saturates too.
--   6. Random: 3000 samples, full-range values, feedback 0.70..0.98 and
--      damp 0..0.4 changed every 250 samples, 7..12 clocks apart.
--   7. Reset between samples: store and pointer back to 0, the buffer
--      kept (block RAM isn't cleared); both models do the same.
--   8. One output per input, 1 clock after it (latency 1).
--   9. Reset in the middle of a sample, at every edge of the update and
--      held 1..3 clocks: pointer and store are 0 afterwards, the write
--      happens only if reset came after write_add had fired, and the
--      sample's own output still comes out.
--
-- Samples must be at least 7 clocks apart (the update takes 6); checked:
-- 6 apart fails (the next out is read before the write lands).
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd rtl/comb_filter.vhd sim/comb_filter_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP comb_filter_tb
-- xsim: xvhdl -2008 (the same three files), xelab comb_filter_tb, xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity comb_filter_tb is
end entity comb_filter_tb;

architecture sim of comb_filter_tb is

    constant clk_period : time    := 10 ns;
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -(2 ** 23);  -- Q1.23 min
    constant c_half     : integer := 2 ** 22;     -- 0.5 full scale
    constant c_one      : integer := 32768;       -- 1.0 in Q.15
    constant c_min_gap  : natural := 6;           -- idle clocks after each sample, at least (7 apart)

    -- The two combs.
    constant c_len_s  : natural := 5;    -- small: g_length
    constant c_bits_s : natural := 4;    -- small: 16-sample buffer
    constant c_len_r  : natural := 1215; -- real: the reverb's first comb
    constant c_bits_r : natural := 11;   -- real: 2048-sample buffer

    -- comb_fixed's output for c_golden_in, g_length 5, feedback 27525
    -- (0.84), damp 6554 (0.2), from an empty buffer.

    type t_ints is array (natural range <>) of integer;

    constant c_golden_in  : t_ints(0 to 39) :=
    (
        4194304,
        0,
        0,
        0,
        0,
        0,
        0,
        -3000000,
        0,
        0,
        0,
        0,
        0,
        8388607,
        8388607,
        0,
        0,
        0,
        0,
        0,
        -8388608,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0,
        0
    );
    constant c_golden_out : t_ints(0 to 39) :=
    (
        0,
        0,
        0,
        0,
        0,
        4194304,
        0,
        0,
        0,
        0,
        2818517,
        563738,
        -2887246,
        22552,
        4511,
        1894908,
        757830,
        -1788617,
        8046016,
        8323116,
        1260254,
        761318,
        -1049654,
        5196873,
        6632462,
        -6215160,
        946311,
        -516079,
        3389008,
        5134770,
        -3149489,
        5972,
        -345604,
        2208244,
        3892173,
        -1337933,
        -263589,
        -284962,
        1426914,
        2900890
    );

    signal clk             : std_logic           := '0';
    signal reset           : std_logic           := '1';
    signal sample_in       : signed(23 downto 0) := (others => '0');
    signal sample_in_valid : std_logic           := '0';
    signal feedback        : signed(17 downto 0) := (others => '0');
    signal damp            : signed(17 downto 0) := (others => '0');
    signal out_s           : signed(23 downto 0);
    signal valid_s         : std_logic;
    signal out_r           : signed(23 downto 0);
    signal valid_r         : std_logic;

    signal sim_done : boolean := false;

    -- A model buffer, big enough for either comb.

    type t_buf is array (0 to 2 ** c_bits_r - 1) of signed(23 downto 0);

    -- gain_stage: x * g (Q1.23 x Q.15), + half an LSB, >> 15 (rounds
    -- down: arithmetic shift), saturated to Q1.23.

    function model_gain (
        x : signed(23 downto 0);
        g : signed(17 downto 0)
    ) return signed is

        variable p : signed(41 downto 0);

    begin

        p := x * g + to_signed(2 ** 14, 42);
        p := shift_right(p, 15);

        if (p > to_signed(c_max, 42)) then
            return to_signed(c_max, 24);
        elsif (p < to_signed(c_min, 42)) then
            return to_signed(c_min, 24);
        end if;

        return resize(p, 24);

    end function model_gain;

    -- a + b, saturated to Q1.23.

    function model_add (
        a : signed(23 downto 0);
        b : signed(23 downto 0)
    ) return signed is

        variable s : signed(24 downto 0);

    begin

        s := resize(a, 25) + resize(b, 25);

        if (s > to_signed(c_max, 25)) then
            return to_signed(c_max, 24);
        elsif (s < to_signed(c_min, 25)) then
            return to_signed(c_min, 24);
        end if;

        return resize(s, 24);

    end function model_add;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut_small : entity work.comb_filter
        generic map (
            g_length    => c_len_s,
            g_addr_bits => c_bits_s
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            feedback         => feedback,
            damp             => damp,
            sample_out       => out_s,
            sample_out_valid => valid_s
        );

    dut_real : entity work.comb_filter
        generic map (
            g_length    => c_len_r,
            g_addr_bits => c_bits_r
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            feedback         => feedback,
            damp             => damp,
            sample_out       => out_r,
            sample_out_valid => valid_r
        );

    stimulus : process is

        -- The two models: buffer, pointer, store.
        variable buf_s   : t_buf               := (others => (others => '0'));
        variable buf_r   : t_buf               := (others => (others => '0'));
        variable ptr_s   : natural             := 0;
        variable ptr_r   : natural             := 0;
        variable store_s : signed(23 downto 0) := (others => '0');
        variable store_r : signed(23 downto 0) := (others => '0');

        variable n_checks : natural := 0;
        variable k        : natural := 0; -- sample number within the current test
        variable gap      : natural := c_min_gap;

        type t_hist is array (0 to 3999) of integer;

        variable hist_s : t_hist;         -- small comb's outputs in the current test
        variable hist_r : t_hist;         -- real comb's outputs in the current test

        variable seed1 : positive := 7;
        variable seed2 : positive := 1215;
        variable rnd   : real;

        -- One comb step (comb_fixed's loop body): returns out, updates the
        -- buffer, the store and the pointer.

        procedure model_step (
            variable buf   : inout t_buf;
            variable ptr   : inout natural;
            variable store : inout signed(23 downto 0);
            len            : natural;
            size           : natural;
            x              : signed(23 downto 0);
            out_v          : out signed(23 downto 0)
        ) is

            variable o : signed(23 downto 0);

        begin

            o        := buf((ptr - len) mod size);
            store    := model_add(model_gain(o, to_signed(c_one, 18) - damp), model_gain(store, damp));
            buf(ptr) := model_add(x, model_gain(store, feedback));
            ptr      := (ptr + 1) mod size;
            out_v    := o;

        end procedure model_step;

        -- Sends one sample to both combs, runs both models, and checks both
        -- outputs bit for bit, 1 clock after the input, once each.

        procedure send (
            value      : integer;
            label_text : string
        ) is

            variable exp_s : signed(23 downto 0);
            variable exp_r : signed(23 downto 0);
            variable got_s : boolean := false;
            variable got_r : boolean := false;

        begin

            model_step(buf_s, ptr_s, store_s, c_len_s, 2 ** c_bits_s, to_signed(value, 24), exp_s);
            model_step(buf_r, ptr_r, store_r, c_len_r, 2 ** c_bits_r, to_signed(value, 24), exp_r);

            sample_in       <= to_signed(value, 24);
            sample_in_valid <= '1';
            wait until rising_edge(clk);
            sample_in_valid <= '0';
            sample_in       <= (others => '0');

            for i in 1 to gap loop

                wait until rising_edge(clk);

                -- 8. one output each, on the first clock after the input
                if (valid_s = '1') then
                    assert i = 1 and not got_s
                        report label_text & " sample " & integer'image(k) & ": small comb output at clock "
                               & integer'image(i) & " (expected one, at clock 1)"
                        severity failure;
                    assert out_s = exp_s
                        report label_text & " sample " & integer'image(k) & ": small comb "
                               & integer'image(to_integer(out_s)) & ", model " & integer'image(to_integer(exp_s))
                        severity failure;
                    got_s := true;
                end if;

                if (valid_r = '1') then
                    assert i = 1 and not got_r
                        report label_text & " sample " & integer'image(k) & ": real comb output at clock "
                               & integer'image(i) & " (expected one, at clock 1)"
                        severity failure;
                    assert out_r = exp_r
                        report label_text & " sample " & integer'image(k) & ": real comb "
                               & integer'image(to_integer(out_r)) & ", model " & integer'image(to_integer(exp_r))
                        severity failure;
                    got_r := true;
                end if;

            end loop;

            assert got_s and got_r
                report label_text & " sample " & integer'image(k) & ": an output is missing"
                severity failure;

            if (k <= t_hist'high) then
                hist_s(k) := to_integer(exp_s);
                hist_r(k) := to_integer(exp_r);
            end if;

            k        := k + 1;
            n_checks := n_checks + 2;

        end procedure send;

        -- A named check on the small comb's output k of the current test.

        procedure expect_s (
            idx        : natural;
            value      : integer;
            label_text : string
        ) is
        begin

            assert hist_s(idx) = value
                report label_text & ": small comb output " & integer'image(idx) & " is "
                       & integer'image(hist_s(idx)) & ", expected " & integer'image(value)
                severity failure;
            n_checks := n_checks + 1;

        end procedure expect_s;

        -- Sets the two controls between samples, and starts a new test.

        procedure set (
            fb : integer;
            d  : integer
        ) is
        begin

            feedback <= to_signed(fb, 18);
            damp     <= to_signed(d, 18);
            wait until rising_edge(clk);
            k        := 0;

        end procedure set;

        -- Reset between samples: the DUTs clear store and pointer, not the
        -- buffer, and so do the models.

        procedure pulse_reset is
        begin

            reset   <= '1';
            wait until rising_edge(clk);
            reset   <= '0';
            wait until rising_edge(clk);
            ptr_s   := 0;
            ptr_r   := 0;
            store_s := (others => '0');
            store_r := (others => '0');

        end procedure pulse_reset;

        -- Silence through the small comb with feedback 0: empties its buffer
        -- (the real one only partly).

        procedure flush_small is
        begin

            set(0, 0);

            for i in 1 to 2 ** c_bits_s loop

                send(0, "flush");

            end loop;

        end procedure flush_small;

        -- 9. Reset in the middle of a sample. The sample is sent (valid at
        -- edge 0) and reset is '1' at edges first .. first + held - 1. The
        -- update runs: edge 0 the damping products (gain_stages), edge 1
        -- them registered (damp_regs), edge 2 the store, edge 3 store x
        -- feedback, edge 4 write_add (s_wr_en), edge 5 the RAM write and the
        -- pointer. Whatever the timing, after
        -- the reset the pointer and the store must be 0, as after a reset
        -- between samples. The write lands at the old pointer only if
        -- reset misses edges 0..4 (write_add fired before the reset came);
        -- a write that reset interrupts is dropped. The sample's own output
        -- (read before the update) still comes out, unchanged, 1 clock
        -- later.

        procedure send_with_reset (
            value : integer;
            first : natural;
            held  : positive
        ) is

            variable o_s   : signed(23 downto 0);
            variable o_r   : signed(23 downto 0);
            variable st    : signed(23 downto 0);
            variable w_s   : signed(23 downto 0);
            variable w_r   : signed(23 downto 0);
            variable got_s : boolean := false;
            variable got_r : boolean := false;

        begin

            -- The model of the interrupted sample: model_step's sums.
            o_s := buf_s((ptr_s - c_len_s) mod 2 ** c_bits_s);
            st  := model_add(model_gain(o_s, to_signed(c_one, 18) - damp), model_gain(store_s, damp));
            w_s := model_add(to_signed(value, 24), model_gain(st, feedback));
            o_r := buf_r((ptr_r - c_len_r) mod 2 ** c_bits_r);
            st  := model_add(model_gain(o_r, to_signed(c_one, 18) - damp), model_gain(store_r, damp));
            w_r := model_add(to_signed(value, 24), model_gain(st, feedback));

            if (first >= 5) then          -- reset missed edges 0..4: the write happens
                buf_s(ptr_s) := w_s;
                buf_r(ptr_r) := w_r;
            end if;

            ptr_s   := 0;
            ptr_r   := 0;
            store_s := (others => '0');
            store_r := (others => '0');

            -- Clock by clock: the signals set here are seen at edge i.
            for i in 0 to first + held + 6 loop

                if (i = 0) then
                    sample_in       <= to_signed(value, 24);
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

                wait until rising_edge(clk);

                if (i >= 1) then
                    if (valid_s = '1') then
                        assert i = 1 and not got_s
                            report "9 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": small comb output at clock " & integer'image(i) & " (expected one, at clock 1)"
                            severity failure;
                        assert out_s = o_s
                            report "9 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": small comb output " & integer'image(to_integer(out_s))
                                   & ", model " & integer'image(to_integer(o_s))
                            severity failure;
                        got_s := true;
                    end if;

                    if (valid_r = '1') then
                        assert i = 1 and not got_r
                            report "9 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": real comb output at clock " & integer'image(i) & " (expected one, at clock 1)"
                            severity failure;
                        assert out_r = o_r
                            report "9 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": real comb output " & integer'image(to_integer(out_r))
                                   & ", model " & integer'image(to_integer(o_r))
                            severity failure;
                        got_r := true;
                    end if;
                end if;

            end loop;

            assert got_s and got_r
                report "9 reset at edge " & integer'image(first) & " for " & integer'image(held)
                       & ": the interrupted sample's output is missing"
                severity failure;
            n_checks := n_checks + 2;

        end procedure send_with_reset;

        variable v : integer;

    begin

        for i in 1 to 3 loop

            wait until rising_edge(clk);

        end loop;

        reset <= '0';
        wait until rising_edge(clk);

        -- 1. Real comb: a click comes back 1215 samples later, unchanged
        -- (the buffer starts as zeros, the store at 0).
        set(27525, 6554);
        send(c_half, "1 impulse");

        for i in 1 to c_len_r + 20 loop

            send(0, "1 impulse");

        end loop;

        for i in 0 to c_len_r + 20 loop

            if (i = c_len_r) then
                assert hist_r(i) = c_half
                    report "1 impulse: real comb output " & integer'image(i) & " is "
                           & integer'image(hist_r(i)) & ", expected the click " & integer'image(c_half)
                    severity failure;
            else
                assert hist_r(i) = 0
                    report "1 impulse: real comb output " & integer'image(i) & " is "
                           & integer'image(hist_r(i)) & ", expected 0 (only the click at 1215)"
                    severity failure;
            end if;

        end loop;

        n_checks := n_checks + c_len_r + 21;
        report "1 real comb: click back after exactly 1215 samples"
            severity note;

        -- 2. Echoes: feedback 0.5, damp 0.
        flush_small;
        pulse_reset;
        set(c_one / 2, 0);
        send(c_half, "2 echoes");

        for i in 1 to 20 loop

            send(0, "2 echoes");

        end loop;

        for i in 0 to 20 loop

            if (i = 5) then
                expect_s(i, c_half, "2 first echo (0.5)");
            elsif (i = 10) then
                expect_s(i, c_half / 2, "2 second echo (0.25)");
            elsif (i = 15) then
                expect_s(i, c_half / 4, "2 third echo (0.125)");
            elsif (i = 20) then
                expect_s(i, c_half / 8, "2 fourth echo (0.0625)");
            else
                expect_s(i, 0, "2 nothing between the echoes");
            end if;

        end loop;

        report "2 echoes: 0.5, 0.25, 0.125, 0.0625 every 5 samples"
            severity note;

        -- 3. Feedback 0: the input 5 samples late, exactly, damped or not.
        flush_small;
        set(0, 13107);

        for i in 0 to 29 loop

            send((i * 1234567) mod 16777216 - 2 ** 23, "3 feedback 0");

        end loop;

        for i in 5 to 29 loop

            expect_s(i, ((i - 5) * 1234567) mod 16777216 - 2 ** 23, "3 feedback 0 (input 5 samples late)");

        end loop;

        report "3 feedback 0: output = input 5 samples late (damp 0.4)"
            severity note;

        -- 4. Python golden values.
        flush_small;
        pulse_reset;
        set(27525, 6554);

        for i in c_golden_in'range loop

            send(c_golden_in(i), "4 golden");

        end loop;

        for i in c_golden_out'range loop

            expect_s(i, c_golden_out(i), "4 golden (comb_fixed)");

        end loop;

        report "4 golden: 40 outputs equal comb_fixed's"
            severity note;

        -- 5. Saturation: 0.99 full scale in, feedback just below 1.0.
        flush_small;
        set(c_one - 1, 0);

        for i in 0 to 99 loop

            send(8300000, "5 saturation");

        end loop;

        for i in 0 to 99 loop

            assert hist_s(i) >= 0
                report "5 saturation: small comb output " & integer'image(i) & " went negative: "
                       & integer'image(hist_s(i)) & " (the write add wrapped)"
                severity failure;

        end loop;

        expect_s(99, c_max, "5 saturation: full scale reached");

        -- The store add: with out and store both at full scale it can only
        -- go over at damp 0.5 exactly (both products round up; any damp up
        -- to Freeverb's 0.4 stays in range). Without its saturation the
        -- store wraps to full scale negative.
        set(c_one - 1, c_one / 2);

        for i in 0 to 99 loop

            send(8300000, "5 store saturation");

        end loop;

        for i in 0 to 99 loop

            assert hist_s(i) >= 0
                report "5 store saturation: small comb output " & integer'image(i) & " went negative: "
                       & integer'image(hist_s(i)) & " (the store add wrapped)"
                severity failure;

        end loop;

        expect_s(99, c_max, "5 store saturation: full scale held");
        report "5 saturation: write add and store add saturate, output stays positive at full scale"
            severity note;

        -- 6 and 7. Random samples, controls and gaps; resets between samples.
        for block_n in 0 to 11 loop

            uniform(seed1, seed2, rnd);
            -- feedback 0.70 .. 0.98
            v := 22938 + integer(rnd * 9175.0);
            uniform(seed1, seed2, rnd);
            -- damp 0 .. 0.4
            set(v, integer(rnd * 13107.0));

            if (block_n = 4 or block_n = 9) then
                -- 7. mid-run reset
                pulse_reset;
            end if;

            for i in 1 to 250 loop

                uniform(seed1, seed2, rnd);
                -- 7 .. 12 clocks apart
                gap := c_min_gap + integer(rnd * 5.0);
                uniform(seed1, seed2, rnd);
                v   := integer(rnd * 16777215.0) - 2 ** 23;
                send(v, "6 random");

            end loop;

        end loop;

        gap := c_min_gap;
        report "6, 7 random: 3000 samples, 12 settings, two resets"
            severity note;

        -- 9. Reset in the middle of a sample: at every edge of the update
        -- (0..6), held 1..3 clocks. Before each: random samples, so the
        -- pointer and the store aren't 0. After each: 40 random samples,
        -- checked against the model (a pointer or store left wrong after
        -- the reset shows up here).
        set(27525, 6554);

        for first in 0 to 6 loop

            for held in 1 to 3 loop

                for i in 1 to 7 loop

                    uniform(seed1, seed2, rnd);
                    send(integer(rnd * 16777215.0) - 2 ** 23, "9 before the reset");

                end loop;

                uniform(seed1, seed2, rnd);
                send_with_reset(integer(rnd * 16777215.0) - 2 ** 23, first, held);

                for i in 1 to 40 loop

                    uniform(seed1, seed2, rnd);
                    send(integer(rnd * 16777215.0) - 2 ** 23,
                         "9 after reset at edge " & integer'image(first) & " for " & integer'image(held));

                end loop;

            end loop;

        end loop;

        report "9 reset mid-sample: every edge 0..6, held 1..3 clocks; pointer and store 0 after"
            severity note;

        report integer'image(n_checks) & " checks; ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        finish;

    end process stimulus;

end architecture sim;

-- Self-checking testbench for allpass_filter.
--
-- Two all-passes fed the same samples: a small one (g_length 5, a 16-sample
-- buffer) so the pointer wraps every 16 samples, and a real one (g_length
-- 605, the reverb's first all-pass, 1024 samples). sample_in_valid comes
-- every 3..8 clocks instead of ~2048 (the block counts samples, not clocks).
--
-- Every output of both is compared bit for bit with a model in this file:
-- the same sums as allpass_fixed in model/reverb_model.py (bufout - in and
-- in + bufout >> 1, both saturated), each on its own buffer and pointer.
-- On top of that, named checks in plain numbers:
--   1. Real all-pass, impulse: a click of 0.5 comes out at once inverted
--      (-0.5), then 605 samples later as +0.5, then 0.25 and 0.125 every
--      605 samples, and nothing in between.
--   2. Python golden (small): from an empty buffer, 40 outputs equal
--      allpass_fixed's for the same input (full scale both ways, so both
--      sums saturate).
--   3. Rounding (small, inside the golden run): -5 in the buffer halves to
--      -3 (an arithmetic shift rounds down); a gain_stage at 0.5 would
--      round to -2. And -3 halves to -2, not -1.
--   4. Saturation (inside the golden run): bufout = full scale, in = -1.0
--      gives full scale, not a wrap; in = full scale on top of a positive
--      bufout writes full scale; -1.0 on a negative bufout writes -1.0.
--   5. Random: 3000 samples, full-range values, 3..8 clocks apart.
--   6. Reset between samples (inside the random run): pointer back to 0,
--      the buffer kept (block RAM isn't cleared); the models do the same.
--   7. Reset in the middle of a sample, at edges 0..3, held 1..2 clocks:
--      pointer 0 afterwards; a reset at the valid edge drops the sample
--      (no output, no write); a later one lets the write land at the old
--      pointer.
--   8. One output per input, 1 clock after it (latency 1).
--
-- Samples must be at least 3 clocks apart (write at edge 1, the next
-- bufout read at edge 2); checked: 2 apart fails.
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/allpass_filter.vhd sim/allpass_filter_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP allpass_filter_tb
-- xsim: xvhdl -2008 (the same two files), xelab allpass_filter_tb, xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity allpass_filter_tb is
end entity allpass_filter_tb;

architecture sim of allpass_filter_tb is

    constant clk_period : time    := 10 ns;
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -(2 ** 23);  -- Q1.23 min
    constant c_half     : integer := 2 ** 22;     -- 0.5 full scale
    constant c_min_gap  : natural := 2;           -- idle clocks after each sample, at least (3 apart)

    -- The two all-passes.
    constant c_len_s  : natural := 5;   -- small: g_length
    constant c_bits_s : natural := 4;   -- small: 16-sample buffer
    constant c_len_r  : natural := 605; -- real: the reverb's first all-pass
    constant c_bits_r : natural := 10;  -- real: 1024-sample buffer

    -- allpass_fixed's output for c_golden_in, g_length 5, from an empty
    -- buffer.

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
        -3,
        0,
        0,
        0,
        0,
        -3,
        0,
        0,
        8388607,
        0,
        0,
        0,
        0,
        -8388608,
        8388607,
        0,
        0,
        0,
        0,
        8388607,
        0,
        0,
        1234567,
        -8388608,
        0,
        -7654321,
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
        -4194304,
        0,
        0,
        0,
        0,
        4194304,
        0,
        3,
        0,
        0,
        2097152,
        0,
        0,
        0,
        0,
        -7340031,
        0,
        -5,
        0,
        0,
        8388607,
        -8388607,
        -3,
        0,
        0,
        -4194305,
        0,
        -2,
        0,
        -1234567,
        6291455,
        8388607,
        7654320,
        0,
        1234567,
        -8388608,
        4194303,
        -7654322,
        0,
        617283
    );

    signal clk             : std_logic           := '0';
    signal reset           : std_logic           := '1';
    signal sample_in       : signed(23 downto 0) := (others => '0');
    signal sample_in_valid : std_logic           := '0';
    signal out_s           : signed(23 downto 0);
    signal valid_s         : std_logic;
    signal out_r           : signed(23 downto 0);
    signal valid_r         : std_logic;

    signal sim_done : boolean := false;

    -- A model buffer, big enough for either all-pass.

    type t_buf is array (0 to 2 ** c_bits_r - 1) of signed(23 downto 0);

    -- a + b and a - b, saturated to Q1.23.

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

    function model_sub (
        a : signed(23 downto 0);
        b : signed(23 downto 0)
    ) return signed is

        variable s : signed(24 downto 0);

    begin

        s := resize(a, 25) - resize(b, 25);

        if (s > to_signed(c_max, 25)) then
            return to_signed(c_max, 24);
        elsif (s < to_signed(c_min, 25)) then
            return to_signed(c_min, 24);
        end if;

        return resize(s, 24);

    end function model_sub;

    -- x / 2, rounded down (floor), as Python's >> 1. Done with integers so
    -- it doesn't copy the DUT's shift_right: VHDL's / rounds towards zero,
    -- so an odd negative needs one more step down.

    function model_half (
        x : signed(23 downto 0)
    ) return signed is

        variable v : integer;

    begin

        v := to_integer(x);

        if (v < 0 and v mod 2 /= 0) then
            return to_signed(v / 2 - 1, 24);
        end if;

        return to_signed(v / 2, 24);

    end function model_half;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut_small : entity work.allpass_filter
        generic map (
            g_length    => c_len_s,
            g_addr_bits => c_bits_s
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            sample_out       => out_s,
            sample_out_valid => valid_s
        );

    dut_real : entity work.allpass_filter
        generic map (
            g_length    => c_len_r,
            g_addr_bits => c_bits_r
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            sample_out       => out_r,
            sample_out_valid => valid_r
        );

    stimulus : process is

        -- The two models: buffer and pointer.
        variable buf_s : t_buf   := (others => (others => '0'));
        variable buf_r : t_buf   := (others => (others => '0'));
        variable ptr_s : natural := 0;
        variable ptr_r : natural := 0;

        variable n_checks : natural := 0;
        variable k        : natural := 0; -- sample number within the current test
        variable gap      : natural := c_min_gap;

        type t_hist is array (0 to 3999) of integer;

        variable hist_s : t_hist;         -- small all-pass's outputs in the current test
        variable hist_r : t_hist;         -- real all-pass's outputs in the current test

        variable seed1 : positive := 11;
        variable seed2 : positive := 605;
        variable rnd   : real;

        -- One all-pass step (allpass_fixed's loop body): returns out,
        -- updates the buffer and the pointer.

        procedure model_step (
            variable buf : inout t_buf;
            variable ptr : inout natural;
            len          : natural;
            size         : natural;
            x            : signed(23 downto 0);
            out_v        : out signed(23 downto 0)
        ) is

            variable bufout : signed(23 downto 0);

        begin

            bufout   := buf((ptr - len) mod size);
            buf(ptr) := model_add(x, model_half(bufout));
            ptr      := (ptr + 1) mod size;
            out_v    := model_sub(bufout, x);

        end procedure model_step;

        -- Sends one sample to both all-passes, runs both models, and checks
        -- both outputs bit for bit, 1 clock after the input, once each.

        procedure send (
            value      : integer;
            label_text : string
        ) is

            variable exp_s : signed(23 downto 0);
            variable exp_r : signed(23 downto 0);
            variable got_s : boolean := false;
            variable got_r : boolean := false;

        begin

            model_step(buf_s, ptr_s, c_len_s, 2 ** c_bits_s, to_signed(value, 24), exp_s);
            model_step(buf_r, ptr_r, c_len_r, 2 ** c_bits_r, to_signed(value, 24), exp_r);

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
                        report label_text & " sample " & integer'image(k) & ": small all-pass output at clock "
                               & integer'image(i) & " (expected one, at clock 1)"
                        severity failure;
                    assert out_s = exp_s
                        report label_text & " sample " & integer'image(k) & ": small all-pass "
                               & integer'image(to_integer(out_s)) & ", model " & integer'image(to_integer(exp_s))
                        severity failure;
                    got_s := true;
                end if;

                if (valid_r = '1') then
                    assert i = 1 and not got_r
                        report label_text & " sample " & integer'image(k) & ": real all-pass output at clock "
                               & integer'image(i) & " (expected one, at clock 1)"
                        severity failure;
                    assert out_r = exp_r
                        report label_text & " sample " & integer'image(k) & ": real all-pass "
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

        -- A named check on output idx of the current test.

        procedure expect (
            small      : boolean;
            idx        : natural;
            value      : integer;
            label_text : string
        ) is

            variable got : integer;

        begin

            if (small) then
                got := hist_s(idx);
            else
                got := hist_r(idx);
            end if;

            assert got = value
                report label_text & ": output " & integer'image(idx) & " is " & integer'image(got)
                       & ", expected " & integer'image(value)
                severity failure;
            n_checks := n_checks + 1;

        end procedure expect;

        -- Reset between samples: the DUTs clear the pointer, not the buffer,
        -- and so do the models. Starts a new test.

        procedure pulse_reset is
        begin

            reset <= '1';
            wait until rising_edge(clk);
            reset <= '0';
            wait until rising_edge(clk);
            ptr_s := 0;
            ptr_r := 0;
            k     := 0;

        end procedure pulse_reset;

        -- Empties the small buffer. Zeros alone can't: a write is in +
        -- bufout / 2, and floor-halving a negative stops at -1. So each
        -- input is -(bufout / 2), taken from the model, which makes the
        -- write exactly 0; 16 samples clear all 16 slots. (The real
        -- all-pass gets the same inputs; its model follows along.)
        -- Starts a new test.

        procedure flush_small is

            variable bufout : signed(23 downto 0);

        begin

            for i in 1 to 2 ** c_bits_s loop

                bufout := buf_s((ptr_s - c_len_s) mod 2 ** c_bits_s);
                send(-to_integer(model_half(bufout)), "flush");

            end loop;

            for i in 0 to 2 ** c_bits_s - 1 loop

                assert buf_s(i) = 0
                    report "flush: the small model's buffer isn't empty"
                    severity failure;

            end loop;

            k := 0;

        end procedure flush_small;

        -- 7. Reset in the middle of a sample. The sample is sent (valid at
        -- edge 0) and reset is '1' at edges first .. first + held - 1. The
        -- sums process registers the output and s_wr_en at edge 0; the RAM
        -- write and the pointer follow at edge 1. A reset at edge 0 drops
        -- the sample: the sums process's reset wins, so no output and no
        -- write. A reset from edge 1 on is too late to stop the write: it
        -- lands at the old pointer, and the output comes out as usual.
        -- Either way the pointer is 0 afterwards.

        procedure send_with_reset (
            value : integer;
            first : natural;
            held  : positive
        ) is

            variable o_s    : signed(23 downto 0);
            variable o_r    : signed(23 downto 0);
            variable got_s  : boolean := false;
            variable got_r  : boolean := false;
            variable passes : boolean;    -- the sample gets through

        begin

            passes := first >= 1;

            if (passes) then
                model_step(buf_s, ptr_s, c_len_s, 2 ** c_bits_s, to_signed(value, 24), o_s);
                model_step(buf_r, ptr_r, c_len_r, 2 ** c_bits_r, to_signed(value, 24), o_r);
            end if;

            ptr_s := 0;
            ptr_r := 0;

            -- Clock by clock: the signals set here are seen at edge i.
            for i in 0 to first + held + 4 loop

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
                        assert passes and i = 1 and not got_s
                            report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": unexpected small all-pass output at clock " & integer'image(i)
                            severity failure;
                        assert out_s = o_s
                            report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": small all-pass output " & integer'image(to_integer(out_s))
                                   & ", model " & integer'image(to_integer(o_s))
                            severity failure;
                        got_s := true;
                    end if;

                    if (valid_r = '1') then
                        assert passes and i = 1 and not got_r
                            report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": unexpected real all-pass output at clock " & integer'image(i)
                            severity failure;
                        assert out_r = o_r
                            report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                                   & ": real all-pass output " & integer'image(to_integer(out_r))
                                   & ", model " & integer'image(to_integer(o_r))
                            severity failure;
                        got_r := true;
                    end if;
                end if;

            end loop;

            assert got_s = passes and got_r = passes
                report "7 reset at edge " & integer'image(first) & " for " & integer'image(held)
                       & ": output " & boolean'image(got_s) & " / " & boolean'image(got_r)
                       & ", expected " & boolean'image(passes)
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

        -- 1. Real all-pass: a click comes out inverted at once, then back
        -- after 605 samples, halving every 605 (the buffer starts as zeros).
        k := 0;
        send(c_half, "1 impulse");

        for i in 1 to 3 * c_len_r + 20 loop

            send(0, "1 impulse");

        end loop;

        for i in 0 to 3 * c_len_r + 20 loop

            if (i = 0) then
                expect(false, i, -c_half, "1 impulse: the click, inverted");
            elsif (i = c_len_r) then
                expect(false, i, c_half, "1 impulse: the click back after 605");
            elsif (i = 2 * c_len_r) then
                expect(false, i, c_half / 2, "1 impulse: half after 1210");
            elsif (i = 3 * c_len_r) then
                expect(false, i, c_half / 4, "1 impulse: a quarter after 1815");
            else
                expect(false, i, 0, "1 impulse: nothing in between");
            end if;

        end loop;

        report "1 real all-pass: -0.5 at once, then 0.5, 0.25, 0.125 every 605 samples"
            severity note;

        -- 2, 3, 4. Python golden values, from an empty buffer.
        flush_small;

        for i in c_golden_in'range loop

            send(c_golden_in(i), "2 golden");

        end loop;

        for i in c_golden_out'range loop

            expect(true, i, c_golden_out(i), "2 golden (allpass_fixed)");

        end loop;

        -- 3. Rounding: -5 halves to -3, -3 to -2 (a gain_stage gives -2, -1).
        expect(true, 22, -3, "3 rounding: -5 / 2 rounds down to -3");
        expect(true, 27, -2, "3 rounding: -3 / 2 rounds down to -2");
        -- 4. Saturation: bufout - in at sample 20 (full scale - (-1.0)),
        -- the write at 15 (full scale + positive bufout), read back at 20.
        expect(true, 20, c_max, "4 saturation: bufout - in clamps at full scale");
        expect(true, 35, c_min, "4 saturation: a write of -1.0 + negative clamps at -1.0");

        report "2, 3, 4 golden: 40 outputs equal allpass_fixed's; rounds down; both sums saturate"
            severity note;

        -- 5 and 6. Random samples and gaps; resets between samples.
        for block_n in 0 to 11 loop

            if (block_n = 4 or block_n = 9) then
                -- 6. reset between samples
                pulse_reset;
            end if;

            for i in 1 to 250 loop

                uniform(seed1, seed2, rnd);
                -- 3 .. 8 clocks apart
                gap := c_min_gap + integer(rnd * 5.0);
                uniform(seed1, seed2, rnd);
                v   := integer(rnd * 16777215.0) - 2 ** 23;
                send(v, "5 random");

            end loop;

        end loop;

        gap := c_min_gap;
        report "5, 6 random: 3000 samples, two resets"
            severity note;

        -- 7. Reset in the middle of a sample: at edges 0..3, held 1..2
        -- clocks. Before each: random samples, so the pointer isn't 0.
        -- After each: 40 random samples, checked against the model (a
        -- pointer left wrong after the reset shows up here).
        for first in 0 to 3 loop

            for held in 1 to 2 loop

                for i in 1 to 7 loop

                    uniform(seed1, seed2, rnd);
                    send(integer(rnd * 16777215.0) - 2 ** 23, "7 before the reset");

                end loop;

                uniform(seed1, seed2, rnd);
                send_with_reset(integer(rnd * 16777215.0) - 2 ** 23, first, held);

                for i in 1 to 40 loop

                    uniform(seed1, seed2, rnd);
                    send(integer(rnd * 16777215.0) - 2 ** 23,
                         "7 after reset at edge " & integer'image(first) & " for " & integer'image(held));

                end loop;

            end loop;

        end loop;

        report "7 reset mid-sample: edges 0..3, held 1..2 clocks; pointer 0 after"
            severity note;

        report integer'image(n_checks) & " checks; ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        finish;

    end process stimulus;

end architecture sim;

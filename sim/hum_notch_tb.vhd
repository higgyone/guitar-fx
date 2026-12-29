-- Self-checking testbench for hum_notch (three notches in a chain: 50, 100
-- and 150 Hz).
--
-- A model runs alongside the DUT, written from the maths (model/
-- notch_model.py), not from the DUT: per notch, the direct five-product
-- form b0*x + b1*x1 + b2*x2 - a1*y1 - a2*y2, where the DUT uses two shared
-- multiplies. Every output is compared bit for bit. Two responses are also
-- compared with numbers printed by the Python model itself, so a mistake
-- shared by the DUT and this model still fails.
--
-- Checked on every clock: sample_out_valid pulses exactly c_latency clocks
-- after each sample_in_valid (one output per input), and a reset drops the
-- sample in flight.
--
-- Tests:
--   1. Impulse (0.5 full scale): 16 outputs = Python's.
--   2. Full-scale 50 Hz square wave: 15 outputs = Python's, and it clips at
--      both ends.
--   3. Reset with a sample in flight: the impulse again gives Python's
--      numbers (history cleared).
--   4. 50 + 100 + 150 Hz hum: once settled (0.4 s), at least 30 dB down.
--      Then a 1 kHz sine passes at about 0 dB.
--   5. 2000 random samples, 26 to 40 clocks apart (26 is the minimum: a
--      sample that arrives sooner finds the block busy and is lost).
--
-- Run (xsim): xvhdl -2008 rtl/hum_notch.vhd sim/hum_notch_tb.vhd ->
-- xelab hum_notch_tb -> xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

entity hum_notch_tb is
end entity hum_notch_tb;

architecture sim of hum_notch_tb is

    constant clk_period    : time    := 10 ns;
    constant c_width_hz    : real    := 5.0;
    constant c_sample_rate : real    := 48000.0;
    constant c_latency     : natural := 26; -- clocks, sample_in_valid to sample_out_valid
    constant c_gap         : natural := 26; -- fewest clocks between samples
    constant c_max         : integer := 2 ** 23 - 1;
    constant c_min         : integer := -(2 ** 23);

    type t_ints is array (natural range <>) of integer;

    -- Printed by model/notch_model.py (hum_notch_fixed).
    constant c_py_impulse   : t_ints(0 to 15) :=
    (
        4190189,
        -8223,
        -8210,
        -8195,
        -8179,
        -8160,
        -8141,
        -8119,
        -8097,
        -8072,
        -8046,
        -8018,
        -7989,
        -7959,
        -7926,
        -7893
    );
    constant c_square_index : t_ints(0 to 14) :=
    (
        0,
        100,
        300,
        479,
        480,
        481,
        700,
        959,
        960,
        1200,
        1439,
        1440,
        1900,
        1920,
        2399
    );
    constant c_py_square    : t_ints(0 to 14) :=
    (
        8380378,
        7286956,
        8021862,
        8366975,
        -8388608,
        -8351539,
        -6799428,
        -8337162,
        8388607,
        6094197,
        8313102,
        -8388608,
        -7357212,
        8388607,
        8270461
    );

    subtype t_wide is signed(37 downto 0); -- Q3.35

    type t_history is array (0 to 2) of t_wide;

    subtype t_coeff is signed(24 downto 0); -- Q2.23

    type t_coeffs is array (0 to 2) of t_coeff;

    -- The model's coefficients: Cookbook notch / a0. b2 = b0, b1 = a1.

    function coeffs (
        name : string
    ) return t_coeffs is

        variable w0     : real;
        variable alpha  : real;
        variable v      : real;
        variable result : t_coeffs;

    begin

        for i in 0 to 2 loop

            w0    := 2.0 * MATH_PI * 50.0 * real(i + 1) / c_sample_rate;
            alpha := sin(w0) * c_width_hz / (2.0 * 50.0 * real(i + 1));

            if (name = "b0") then
                v := 1.0;
            else
                v := -2.0 * cos(w0);
            end if;

            result(i) := to_signed(integer(round(v / (1.0 + alpha) * 2.0 ** 23)), 25);

        end loop;

        return result;

    end function coeffs;

    constant m_b0 : t_coeffs := coeffs("b0");
    constant m_a1 : t_coeffs := coeffs("a1");

    signal clk              : std_logic           := '0';
    signal reset            : std_logic           := '1';
    signal sample_in        : signed(23 downto 0) := (others => '0');
    signal sample_in_valid  : std_logic           := '0';
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

    signal sim_done : boolean := false;

    -- Outputs as they arrive (written by the checker only).
    signal out_log : t_ints(0 to 39999) := (others => 0);
    signal n_out   : natural            := 0;
    signal n_fail  : natural            := 0;

begin

    clk <= not clk after clk_period / 2 when not sim_done;

    dut : entity work.hum_notch
        generic map (
            g_width_hz    => c_width_hz,
            g_sample_rate => c_sample_rate
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    -- The model and the checks, on every clock edge.
    checker : process is

        variable x1        : t_history                        := (others => (others => '0'));
        variable x2        : t_history                        := (others => (others => '0'));
        variable y1        : t_history                        := (others => (others => '0'));
        variable y2        : t_history                        := (others => (others => '0'));
        variable x, y      : t_wide;
        variable a2        : t_coeff;
        variable acc       : signed(66 downto 0);
        variable expected  : integer                          := 0;               -- the output on its way
        variable exp_valid : std_logic_vector(1 to c_latency) := (others => '0'); -- input valid, delayed
        variable started   : boolean                          := false;

    begin

        wait until rising_edge(clk);

        -- Checks against what the DUT shows after the previous edge (from
        -- the second edge on: its outputs have no value before the first).
        assert not started or sample_out_valid = exp_valid(c_latency)
            report "sample_out_valid is " & std_logic'image(sample_out_valid)
                   & ", expected " & std_logic'image(exp_valid(c_latency)) & " ("
                   & integer'image(c_latency) & " clocks after each input)"
            severity failure;

        if (sample_out_valid = '1') then
            if (to_integer(sample_out) /= expected) then
                if (n_fail < 5) then
                    report "output " & integer'image(n_out) & ": " & integer'image(to_integer(sample_out))
                           & ", model " & integer'image(expected)
                        severity error;
                end if;
                n_fail <= n_fail + 1;
            end if;
            out_log(n_out) <= to_integer(sample_out);
            n_out          <= n_out + 1;
        end if;

        started := true;

        -- The model steps on this edge, like the DUT.
        if (reset = '1') then
            x1        := (others => (others => '0'));
            x2        := (others => (others => '0'));
            y1        := (others => (others => '0'));
            y2        := (others => (others => '0'));
            exp_valid := (others => '0');
        else
            exp_valid := sample_in_valid & exp_valid(1 to c_latency - 1);
            if (sample_in_valid = '1') then
                x := shift_left(resize(sample_in, 38), 12);

                for i in 0 to 2 loop

                    a2    := resize(shift_left(resize(m_b0(i), 27), 1) - 2 ** 23, 25);                     -- 2*b0 - 1
                    acc   := resize(m_b0(i) * x, 67) + m_a1(i) * x1(i) + m_b0(i) * x2(i)
                             - m_a1(i) * y1(i) - a2 * y2(i);
                    y     := resize(shift_right(acc + 2 ** 22, 23), 38);
                    x2(i) := x1(i);
                    x1(i) := x;
                    y2(i) := y1(i);
                    y1(i) := y;
                    -- Into the next notch.
                    x := y;

                end loop;

                x := shift_right(x + 2 ** 11, 12);

                if (x > c_max) then
                    expected := c_max;
                elsif (x < c_min) then
                    expected := c_min;
                else
                    expected := to_integer(x);
                end if;
            end if;
        end if;

    end process checker;

    stimulus : process is

        variable seed1, seed2 : positive := 11;
        variable r            : real;
        variable gap          : natural;
        variable first        : natural;
        variable peak         : integer;
        variable gain_db      : real;

        -- One sample, then wait so the next comes gap_clk clocks later.

        procedure send (
            constant v       : in integer;
            constant gap_clk : in natural := c_gap
        ) is
        begin

            sample_in       <= to_signed(v, 24);
            sample_in_valid <= '1';
            wait until rising_edge(clk);
            sample_in_valid <= '0';

            for i in 2 to gap_clk loop

                wait until rising_edge(clk);

            end loop;

        end procedure send;

        -- Lets the last output come out.

        procedure drain is
        begin

            for i in 1 to c_latency + 4 loop

                wait until rising_edge(clk);

            end loop;

        end procedure drain;

        procedure pulse_reset is
        begin

            reset <= '1';
            wait until rising_edge(clk);
            reset <= '0';
            wait until rising_edge(clk);

        end procedure pulse_reset;

        -- An impulse; its outputs must be Python's.

        procedure impulse (
            constant name : in string
        ) is
        begin

            first := n_out;
            send(2 ** 22);

            for i in 1 to 15 loop

                send(0);

            end loop;

            drain;

            for i in c_py_impulse'range loop

                assert out_log(first + i) = c_py_impulse(i)
                    report name & " output " & integer'image(i) & ": " & integer'image(out_log(first + i))
                           & ", Python " & integer'image(c_py_impulse(i))
                    severity failure;

            end loop;

        end procedure impulse;

        -- The largest output, ignoring sign, from output number from to the last.

        procedure find_peak (
            constant from : in natural
        ) is
        begin

            peak := 0;

            for i in from to n_out - 1 loop

                if (abs (out_log(i)) > peak) then
                    peak := abs (out_log(i));
                end if;

            end loop;

        end procedure find_peak;

        variable clipped_high, clipped_low : natural := 0;
        variable t                         : real;

    begin

        for i in 1 to 3 loop

            wait until rising_edge(clk);

        end loop;

        reset <= '0';
        wait until rising_edge(clk);

        -- 1. Impulse.
        impulse("impulse");
        report "1 impulse: ok"
            severity note;

        -- 2. Full-scale 50 Hz square wave.
        pulse_reset;
        first := n_out;

        for i in 0 to 2399 loop

            if ((i / 480) mod 2 = 0) then
                send(c_max);
            else
                send(c_min);
            end if;

        end loop;

        drain;

        for i in c_square_index'range loop

            assert out_log(first + c_square_index(i)) = c_py_square(i)
                report "square output " & integer'image(c_square_index(i)) & ": "
                       & integer'image(out_log(first + c_square_index(i)))
                       & ", Python " & integer'image(c_py_square(i))
                severity failure;

        end loop;

        for i in first to n_out - 1 loop

            if (out_log(i) = c_max) then
                clipped_high := clipped_high + 1;
            elsif (out_log(i) = c_min) then
                clipped_low := clipped_low + 1;
            end if;

        end loop;

        assert clipped_high > 0 and clipped_low > 0
            report "square: expected clipping at both ends"
            severity failure;
        report "2 full-scale square: ok (clipped " & integer'image(clipped_high) & " high, "
               & integer'image(clipped_low) & " low)"
            severity note;

        -- 3. Reset with a sample in flight, then the impulse again.
        send(3000000, 10);
        pulse_reset;
        drain;
        impulse("impulse after reset");
        report "3 reset mid-sample: ok"
            severity note;

        -- 4. Hum, 0.1 full scale each, 0.4 s to settle + 0.05 s measured.
        pulse_reset;
        first := n_out;

        for n in 0 to 21599 loop

            t := 2.0 * MATH_PI * 50.0 * real(n) / c_sample_rate;
            send(integer(round(0.1 * 2.0 ** 23 * (sin(t) + sin(2.0 * t) + sin(3.0 * t)))));

        end loop;

        drain;
        find_peak(first + 19200);
        gain_db := 20.0 * log10(real(peak + 1) / (0.1 * 2.0 ** 23)); -- + 1: never log10(0)
        assert gain_db < -30.0
            report "hum left at " & real'image(gain_db) & " dB, expected under -30"
            severity failure;
        report "4 hum 50 + 100 + 150 Hz: " & real'image(gain_db) & " dB"
            severity note;

        pulse_reset;
        first := n_out;

        for n in 0 to 959 loop

            send(integer(round(0.5 * 2.0 ** 23 * sin(2.0 * MATH_PI * 1000.0 * real(n) / c_sample_rate))));

        end loop;

        drain;
        find_peak(first + 480);
        gain_db := 20.0 * log10(real(peak + 1) / (0.5 * 2.0 ** 23));
        assert abs (gain_db) < 0.2
            report "1 kHz gain " & real'image(gain_db) & " dB, expected about 0"
            severity failure;
        report "4 sine 1 kHz: " & real'image(gain_db) & " dB"
            severity note;

        -- 5. Random samples, random spacing.
        pulse_reset;

        for i in 1 to 2000 loop

            uniform(seed1, seed2, r);
            gap := c_gap + integer(trunc(r * 15.0));
            uniform(seed1, seed2, r);
            send(integer(trunc((r - 0.5) * 2.0 ** 24)), gap);

        end loop;

        drain;
        report "5 random: 2000 samples, 26 to 40 clocks apart"
            severity note;

        assert n_fail = 0
            report integer'image(n_fail) & " outputs differ from the model"
            severity failure;
        report integer'image(n_out) & " outputs checked bit for bit. ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        wait;

    end process stimulus;

end architecture sim;

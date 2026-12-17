-- Self-checking testbench for gain_stage.
--
-- Each test sends one sample (one-clock sample_in_valid pulse), waits for
-- sample_out_valid, and compares sample_out with the expected value.
-- Latency-tolerant: works for any pipeline depth up to timeout_cycles, and
-- reports the measured latency.
--
-- Number formats (see docs/learning/01_fixed_point.md):
--   sample_in / sample_out : Q1.23, integer k = value * 2**23
--   gain                   : g_gain_width bits, 15 fraction, k = value * 2**15
--                            (18 = Q3.15, the default; 21 = Q6.15)
--   expected               = round(sample * gain / 2**15), then saturated
--   round                  = round half up: floor(value + 0.5)
--
-- Test groups:
--   1. Exact results: no rounding, no overflow. Pass with v1 (truncate).
--   2. Saturation (v2). Exact products, so rounding does not affect them.
--   3. Rounding (v3). Products with a fraction; truncation fails these.
--   4. Wide gain (only when g_gain_width >= 21): gains above 4.0, as the
--      compressor uses (up to +32.0 - 2^-15).
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/gain_stage.vhd sim/gain_stage_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP gain_stage_tb
--   ghdl -r --std=08 --workdir=$env:TEMP gain_stage_tb -gg_gain_width=21

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity gain_stage_tb is
    generic (
        g_gain_width : natural := 18 -- DUT gain width; 21 also runs group 4
    );
end entity gain_stage_tb;

architecture sim of gain_stage_tb is

    constant clk_period     : time    := 10 ns; -- 100 MHz
    constant timeout_cycles : natural := 20;    -- max latency accepted

    -- Q3.15 gain constants (integer form)
    constant gain_0_00  : integer := 0;
    constant gain_0_25  : integer := 2 ** 13;
    constant gain_0_50  : integer := 2 ** 14;
    constant gain_0_75  : integer := 3 * 2 ** 13;
    constant gain_1_00  : integer := 2 ** 15;
    constant gain_2_00  : integer := 2 ** 16;
    constant gain_m1_00 : integer := -(2 ** 15);
    constant gain_m2_00 : integer := -(2 ** 16);
    constant gain_3_50  : integer := 7 * 2 ** 14;
    constant gain_max   : integer := 2 ** 17 - 1; -- just under 4.0
    constant gain_2_lo  : integer := 2 ** 16 - 1; -- just under 2.0

    -- Wide gains (group 4, g_gain_width >= 21 only)
    constant gain_8_00     : integer := 2 ** 18;
    constant gain_15_875   : integer := 127 * 2 ** 12;
    constant gain_24_50    : integer := 49 * 2 ** 14;
    constant gain_31_50    : integer := 63 * 2 ** 14;
    constant gain_m32_00   : integer := -(2 ** 20);
    constant gain_wide_max : integer := 2 ** 20 - 1; -- just under 32.0

    -- Q1.23 limits (integer form)
    constant sample_max : integer := 2 ** 23 - 1;
    constant sample_min : integer := -(2 ** 23);

    signal clk              : std_logic                         := '0';
    signal reset            : std_logic                         := '1';
    signal sample_in        : signed(23 downto 0)               := (others => '0');
    signal sample_in_valid  : std_logic                         := '0';
    signal gain             : signed(g_gain_width - 1 downto 0) := (others => '0');
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

begin

    clk <= not clk after clk_period / 2;

    dut : entity work.gain_stage
        generic map (
            g_gain_width => g_gain_width
        )
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            gain             => gain,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    stimulus : process is

        -- Sends sample x with gain g, waits for the output, checks it.
        -- x, g and expected are integer forms (Q1.23, Q3.15, Q1.23).

        procedure check_sample (
            constant name     : in string;
            constant x        : in integer;
            constant g        : in integer;
            constant expected : in integer
        ) is

            variable cycles : natural := 0;

        begin

            -- Present the sample with a one-clock valid pulse.
            wait until rising_edge(clk);
            sample_in       <= to_signed(x, sample_in'length);
            gain            <= to_signed(g, gain'length);
            sample_in_valid <= '1';
            wait until rising_edge(clk);
            sample_in_valid <= '0';

            -- Wait for the result. cycles ends equal to the latency.
            while sample_out_valid /= '1' loop

                wait until rising_edge(clk);
                cycles := cycles + 1;
                assert cycles <= timeout_cycles
                    report name & ": no sample_out_valid within "
                           & integer'image(timeout_cycles) & " clocks"
                    severity failure;

            end loop;

            assert sample_out = to_signed(expected, sample_out'length)
                report name & ": expected " & integer'image(expected)
                       & ", got " & integer'image(to_integer(sample_out))
                severity failure;

            -- sample_out_valid must be a single-clock pulse.
            wait until rising_edge(clk);
            assert sample_out_valid = '0'
                report name & ": sample_out_valid longer than one clock"
                severity failure;

            report name & ": ok, latency " & integer'image(cycles) & " clock(s)"
                severity note;

            -- Idle gap between samples (real system: 2083 clocks).
            for i in 1 to 5 loop

                wait until rising_edge(clk);

            end loop;

        end procedure check_sample;

    begin

        -- Reset for 3 clocks. Output valid must stay low.
        for i in 1 to 3 loop

            wait until rising_edge(clk);
            assert sample_out_valid /= '1'
                report "sample_out_valid high during reset"
                severity failure;

        end loop;

        reset <= '0';

        -- Group 1: exact results (no rounding, no overflow).
        check_sample("unity +",          1000,        gain_1_00, 1000);
        check_sample("unity -",          -1000,       gain_1_00, -1000);
        check_sample("unity max",        sample_max,  gain_1_00, sample_max);
        check_sample("unity min",        sample_min,  gain_1_00, sample_min);
        check_sample("half +",           2000,        gain_0_50, 1000);
        check_sample("half -",           -2000,       gain_0_50, -1000);
        check_sample("three quarters",   4000,        gain_0_75, 3000);
        check_sample("double +",         1000,        gain_2_00, 2000);
        check_sample("double -",         -1000,       gain_2_00, -2000);
        check_sample("double quarter fs", 2 ** 21,    gain_2_00, 2 ** 22);
        check_sample("zero gain",        sample_max,  gain_0_00, 0);
        check_sample("invert",           1000,        gain_m1_00, -1000);

        -- Group 2: saturation. Result outside Q1.23 must clamp to
        -- sample_max / sample_min, never wrap. All products are exact
        -- (no fractional bits dropped), so rounding does not affect them.
        check_sample("sat max x2",        sample_max,     gain_2_00,  sample_max);
        check_sample("sat min x2",        sample_min,     gain_2_00,  sample_min);
        check_sample("sat edge +",        2 ** 22,        gain_2_00,  sample_max);         -- 0.5 x 2 = 1.0
        check_sample("fit edge +",        2 ** 22 - 1,    gain_2_00,  2 ** 23 - 2);
        check_sample("fit edge -",        -(2 ** 22),     gain_2_00,  sample_min);         -- -1.0 fits exactly
        check_sample("sat invert min",    sample_min,     gain_m1_00, sample_max);         -- -1 x -1 = +1
        check_sample("sat neg gain",      sample_max,     gain_m2_00, sample_min);
        check_sample("sat sign trap",     sample_min,     gain_3_50,  sample_min);         -- bit 39 = 0 here
        check_sample("sat max gain",      sample_max,     gain_max,   sample_max);

        -- Group 3: rounding. Results are given in output LSBs (k); the
        -- comment shows the exact value. Truncation (v1/v2) rounds every
        -- one of these down, so most fail until v3.
        check_sample("round +0.5 up",     1001,           gain_0_50,  501);                -- 500.5
        check_sample("round -0.5 up",     -1001,          gain_0_50,  -500);               -- -500.5
        check_sample("round +0.75",       3,              gain_0_25,  1);                  -- 0.75
        check_sample("round +0.25",       1,              gain_0_25,  0);                  -- 0.25
        check_sample("round -0.25",       -1,             gain_0_25,  0);                  -- -0.25
        check_sample("round -0.75",       -3,             gain_0_25,  -1);                 -- -0.75
        check_sample("round tiny -",      -1,             gain_0_50,  0);                  -- -0.5
        -- Rounding pushes a just-in-range value over the top: must saturate,
        -- not wrap. Catches an overflow check done on the unrounded product.
        check_sample("round to top",      2 ** 22 + 64,   gain_2_lo,  sample_max);         -- 2^23 - 0.002

        -- Group 4: wide gains. Overflow is now bits 44..38 (7 bits at 21).
        if (g_gain_width >= 21) then
            check_sample("wide x8 sat",       2 ** 20,        gain_8_00,     sample_max);  -- 0.125 x 8 = 1.0
            check_sample("wide x8 fit",       2 ** 20 - 1,    gain_8_00,     2 ** 23 - 8);
            check_sample("wide x15.875",      2 ** 19,        gain_15_875,   8323072);     -- 1/16 x 15.875
            check_sample("wide max +",        sample_max,     gain_wide_max, sample_max);
            check_sample("wide max -",        sample_min,     gain_wide_max, sample_min);
            check_sample("wide -32 fit",      2 ** 18,        gain_m32_00,   sample_min);  -- 1/32 x -32 = -1.0
            check_sample("wide -32 sat",      -(2 ** 18),     gain_m32_00,   sample_max);  -- +1.0
            check_sample("wide -32 x min",    sample_min,     gain_m32_00,   sample_max);  -- +32
            check_sample("wide sign trap",    sample_min,     gain_31_50,    sample_min);  -- -31.5
            check_sample("wide round +",      1,              gain_24_50,    25);          -- 24.5
            check_sample("wide round -",      -1,             gain_24_50,    -24);         -- -24.5
        end if;

        report "ALL TESTS PASSED"
            severity note;
        std.env.finish;

    end process stimulus;

end architecture sim;

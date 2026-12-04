-- Self-checking testbench for mod_delay_stage (chorus / flanger).
--
-- Every output is compared bit for bit with a model in this file. The model
-- works the sums out its own way (real arithmetic, exact here because every
-- product is below 2**53, and floor for the shifts), on its own 2048-entry
-- buffer, write pointer and LFO phase:
--   u     = position rising, 65535 - position falling
--   D     = base x 256 + floor(depth x u / 256), clamped to 8192 .. 0xFFDFFF
--   wet   = a + floor((b - a) x f / 8192)       a = i back, b = i + 1 back
--   write = sat(in + gain(wet, feedback))
--   out   = sat(gain(in, 1 - mix) + gain(wet, mix))
--   gain  = gain_stage: round half up, then saturate
-- Each sample also checks the latency (7 clocks) and the held delay s_delay
-- (read through a VHDL-2008 external name), so a wrong delay shows up as a
-- wrong D, not only as a wrong output. On top of that, named checks in
-- plain numbers:
--   1. Whole delay, 10 samples, mix 1.0: out = the input 10 samples ago.
--   2. Half sample, 10.5: out = a + floor((b - a) / 2).
--   3. Biggest gaps: inputs alternate full scale + and -, f = 31/32: the
--      output always lies between a and b (b - a needs 25 bits).
--   4. Delay clamps: base 0 -> 1 sample; base 0xFFFF -> 0xFFDFFF.
--   5. Flanger sweep 1 .. 6 ms (base 0x0600, depth 0x1E00), feedback and
--      mix 0.5, 2200 samples: the pointer wraps; D reaches both ends.
--   6. Chorus 15 .. 20 ms (base 0x5A00): D stays in 720 .. 960 samples.
--   7. Feedback / mix clamps: 40000 -> 32767 / 32768; mix -3 -> dry only
--      (out = in exactly); feedback -5 -> 0.
--   8. Saturation: 0.9 in, feedback 1.0 (clamped): the buffer fills to
--      full scale and the output ends exactly at full scale, never wraps.
--   9. Reset mid-run: pointer and LFO restart; the buffer keeps its
--      contents (block RAM has no reset).
--  10. One output per input.
--
-- xsim (from a scratch folder):
--   xvhdl -2008 rtl/gain_stage.vhd rtl/mod_delay_stage.vhd sim/mod_delay_stage_tb.vhd
--   xelab mod_delay_stage_tb -s mod_delay_tb
--   xsim mod_delay_tb -R

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

library std;
    use std.env.all;

entity mod_delay_stage_tb is
end entity mod_delay_stage_tb;

architecture sim of mod_delay_stage_tb is

    constant clk_period : time    := 10 ns;
    constant c_gap      : natural := 6;           -- clocks waited before each sample (>= 4: the delay pipeline)
    constant c_max      : integer := 2 ** 23 - 1; -- Q1.23 max
    constant c_min      : integer := -2 ** 23;    -- Q1.23 min
    constant c_one      : integer := 32768;       -- 1.0 in Q.15
    constant c_d_min    : integer := 8192;        -- 1 sample, UQ11.13
    constant c_d_max    : integer := 16#FFDFFF#;  -- 2046 + 8191/8192 samples

    signal clk              : std_logic             := '0';
    signal reset            : std_logic             := '1';
    signal sample_in        : signed(23 downto 0)   := (others => '0');
    signal sample_in_valid  : std_logic             := '0';
    signal rate_step        : unsigned(31 downto 0) := (others => '0');
    signal base             : unsigned(15 downto 0) := (others => '0');
    signal depth            : unsigned(15 downto 0) := (others => '0');
    signal feedback         : signed(17 downto 0)   := (others => '0');
    signal mix              : signed(17 downto 0)   := (others => '0');
    signal sample_out       : signed(23 downto 0);
    signal sample_out_valid : std_logic;

    signal sim_done : boolean := false;
    signal n_out    : natural := 0; -- sample_out_valid pulses seen

    -- Clamp to lo .. hi.

    function clamp (
        x : integer;
        lo : integer;
        hi : integer
    ) return integer is
    begin

        if (x < lo) then
            return lo;
        elsif (x > hi) then
            return hi;
        else
            return x;
        end if;

    end function clamp;

    -- gain_stage: x (Q1.23) x g (Q.15), round half up, saturate.

    function gain_m (
        x : integer;
        g : integer
    ) return integer is
    begin

        return clamp(integer(floor((real(x) * real(g) + 16384.0) / 32768.0)), c_min, c_max);

    end function gain_m;

begin

    clk <= not clk after clk_period / 2 when not sim_done else
           '0';

    dut : entity work.mod_delay_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => sample_in,
            sample_in_valid  => sample_in_valid,
            rate_step        => rate_step,
            base             => base,
            depth            => depth,
            feedback         => feedback,
            mix              => mix,
            sample_out       => sample_out,
            sample_out_valid => sample_out_valid
        );

    -- Counts the output pulses (check 10).
    count_out : process (clk) is
    begin

        if rising_edge(clk) then
            if (sample_out_valid = '1') then
                n_out <= n_out + 1;
            end if;
        end if;

    end process count_out;

    stimulus : process is

        -- The held delay inside the DUT (after the DUT, so it exists).
        alias dut_delay is << signal .mod_delay_stage_tb.dut.s_delay : unsigned(23 downto 0) >>;

        type t_buf is array (0 to 2047) of integer;

        type t_hist is array (0 to 4095) of integer;

        variable m_buf   : t_buf                 := (others => 0); -- the model's buffer (the RAM starts as zeros)
        variable m_wr    : natural               := 0;             -- the model's write pointer
        variable m_phase : unsigned(31 downto 0) := (others => '0');
        variable hist    : t_hist;                                 -- inputs of the current check
        variable seed1   : positive              := 7;
        variable seed2   : positive              := 11;
        variable n_sent  : natural               := 0;
        variable n_check : natural               := 0;
        variable y       : integer;                                -- the output of the last sample
        variable d       : integer;                                -- its delay, UQ11.13
        variable d_lo    : integer;
        variable d_hi    : integer;
        variable expect  : integer;

        -- A random Q1.23 sample.

        impure function rnd return integer is

            variable r : real;

        begin

            uniform(seed1, seed2, r);
            return integer(floor(r * 16777216.0)) - 2 ** 23;

        end function rnd;

        procedure tick (
            n : natural
        ) is
        begin

            for k in 1 to n loop

                wait until rising_edge(clk);

            end loop;

        end procedure tick;

        -- Sends one sample, checks everything about it against the model,
        -- then steps the model. Returns the output and the delay used.

        procedure send (
            x  : in integer;
            yo : out integer;
            do : out integer
        ) is

            variable pos   : integer;
            variable u     : integer;
            variable dm    : integer;
            variable i     : integer;
            variable f     : integer;
            variable a     : integer;
            variable b     : integer;
            variable wet   : integer;
            variable fbc   : integer;
            variable mixc  : integer;
            variable y_exp : integer;
            variable t0    : time;

        begin

            -- The model. The delay uses the phase from before this sample's step.
            pos := to_integer(m_phase(30 downto 15));

            if (m_phase(31) = '0') then
                u := pos;
            else
                u := 65535 - pos;
            end if;

            dm    := clamp(to_integer(base) * 256 + integer(floor(real(to_integer(depth)) * real(u) / 256.0)),
                           c_d_min, c_d_max);
            i     := dm / 8192;
            f     := dm mod 8192;
            a     := m_buf((m_wr - i) mod 2048);
            b     := m_buf((m_wr - i - 1) mod 2048);
            wet   := a + integer(floor(real(b - a) * real(f) / 8192.0));
            fbc   := clamp(to_integer(feedback), 0, c_one - 1);
            mixc  := clamp(to_integer(mix), 0, c_one);
            y_exp := clamp(gain_m(x, c_one - mixc) + gain_m(wet, mixc), c_min, c_max);

            -- Drive it: valid for one clock; t0 = the edge that sees it.
            tick(c_gap);
            sample_in       <= to_signed(x, 24);
            sample_in_valid <= '1';
            wait until rising_edge(clk);
            t0              := now;
            sample_in_valid <= '0';

            wait until sample_out_valid = '1' for 40 * clk_period;
            assert sample_out_valid = '1'
                report "no output for sample " & integer'image(n_sent)
                severity failure;
            assert now - t0 = 7 * clk_period
                report "sample " & integer'image(n_sent) & ": output " & time'image(now - t0)
                       & " after the input, expected 7 clocks"
                severity failure;
            assert to_integer(dut_delay) = dm
                report "sample " & integer'image(n_sent) & ": delay " & integer'image(to_integer(dut_delay))
                       & ", model " & integer'image(dm) & " (UQ11.13, 8192 = 1 sample)"
                severity failure;
            assert to_integer(sample_out) = y_exp
                report "sample " & integer'image(n_sent) & ": output " & integer'image(to_integer(sample_out))
                       & ", model " & integer'image(y_exp) & " (in " & integer'image(x) & ", a "
                       & integer'image(a) & ", b " & integer'image(b) & ", f " & integer'image(f) & ")"
                severity failure;

            -- Step the model.
            m_buf(m_wr) := clamp(x + gain_m(wet, fbc), c_min, c_max);
            m_wr        := (m_wr + 1) mod 2048;
            m_phase     := m_phase + rate_step;
            n_sent      := n_sent + 1;
            n_check     := n_check + 3;
            yo          := y_exp;
            do          := dm;

        end procedure send;

        procedure check (
            ok  : boolean;
            msg : string
        ) is
        begin

            assert ok
                report msg
                severity failure;
            n_check := n_check + 1;

        end procedure check;

    begin

        tick(4);
        reset <= '0';
        tick(4);

        -- 1. Whole delay: 10 samples, wet only.
        base     <= to_unsigned(10 * 32, 16);
        depth    <= (others => '0');
        feedback <= to_signed(0, 18);
        mix      <= to_signed(c_one, 18);
        tick(4);

        for n in 0 to 39 loop

            hist(n) := rnd;
            send(hist(n), y, d);

            if (n >= 10) then
                check(y = hist(n - 10), "1. sample " & integer'image(n) & " is not the input 10 samples ago");
            else
                check(y = 0, "1. sample " & integer'image(n) & " should be silence (buffer starts empty)");
            end if;

        end loop;

        report "1. D = 10: out = the input 10 samples ago";

        -- 2. Half a sample: D = 10.5 (base 336 = 10.5 x 32).
        base <= to_unsigned(336, 16);
        tick(4);

        for n in 0 to 39 loop

            hist(n) := rnd;
            send(hist(n), y, d);

            if (n >= 11) then
                expect := hist(n - 10) + integer(floor(real(hist(n - 11) - hist(n - 10)) / 2.0));
                check(y = expect, "2. sample " & integer'image(n) & " is not halfway between its neighbours");
            end if;

        end loop;

        report "2. D = 10.5: out = a + floor((b - a) / 2)";

        -- 3. Biggest gaps: + and - full scale in turn, D = 1 + 31/32.
        base <= to_unsigned(63, 16);
        tick(4);

        for n in 0 to 39 loop

            if (n mod 2 = 0) then
                hist(n) := c_max;
            else
                hist(n) := c_min;
            end if;

            send(hist(n), y, d);

            if (n >= 3) then
                check(y >= c_min and y <= c_max and ((y >= hist(n - 1) and y <= hist(n - 2)) or
                                                     (y <= hist(n - 1) and y >= hist(n - 2))),
                      "3. sample " & integer'image(n) & " is outside its neighbours");
            end if;

        end loop;

        report "3. gaps of +-2.0 (25 bits): out always between a and b";

        -- 4. Delay clamps.
        base      <= (others => '0');
        tick(4);
        send(rnd, y, d);
        check(d = c_d_min, "4. base 0 should clamp to 1 sample");
        base      <= (others => '1');
        tick(4);
        send(rnd, y, d);
        check(d = c_d_max, "4. base 0xFFFF should clamp to 0xFFDFFF");
        depth     <= (others => '1');
        rate_step <= to_unsigned(2 ** 30, 32);                                                                      -- a quarter turn a sample: u all over the place

        for n in 0 to 9 loop

            send(rnd, y, d);
            check(d = c_d_max, "4. base + depth 0xFFFF should clamp to 0xFFDFFF");

        end loop;

        report "4. delay clamps: 0 -> 1 sample, too long -> 2046.99 samples";

        -- 5. Flanger: 1 .. 6 ms at 500 samples a turn, feedback and mix 0.5.
        base      <= x"0600";
        depth     <= x"1E00";
        rate_step <= to_unsigned(8589935, 32);                                                                      -- 2**32 / 500
        feedback  <= to_signed(16384, 18);
        mix       <= to_signed(16384, 18);
        tick(4);
        d_lo      := integer'high;
        d_hi      := integer'low;

        for n in 0 to 2199 loop

            send(rnd, y, d);
            d_lo := minimum(d_lo, d);
            d_hi := maximum(d_hi, d);

        end loop;

        check(d_lo >= 48 * 8192 and d_lo < 49 * 8192, "5. flanger never reached 1 ms: " & integer'image(d_lo));
        check(d_hi <= 288 * 8192 and d_hi > 287 * 8192, "5. flanger never reached 6 ms: " & integer'image(d_hi));
        report "5. flanger sweep 48 .. 288 samples, 2200 samples (pointer wrapped)";

        -- 6. Chorus: 15 .. 20 ms, no feedback.
        base      <= x"5A00";
        rate_step <= to_unsigned(21474836, 32);                                                                     -- 2**32 / 200
        feedback  <= to_signed(0, 18);
        tick(4);
        d_lo      := integer'high;
        d_hi      := integer'low;

        for n in 0 to 399 loop

            send(rnd, y, d);
            d_lo := minimum(d_lo, d);
            d_hi := maximum(d_hi, d);

        end loop;

        check(d_lo >= 720 * 8192 and d_lo < 721 * 8192 and d_hi <= 960 * 8192 and d_hi > 959 * 8192,
              "6. chorus outside 720 .. 960 samples");
        report "6. chorus sweep 720 .. 960 samples";

        -- 7. Feedback and mix clamps (the model clamps; the DUT must too).
        feedback <= to_signed(40000, 18);
        mix      <= to_signed(40000, 18);
        tick(4);

        for n in 0 to 199 loop

            send(rnd, y, d);

        end loop;

        feedback <= to_signed(-5, 18);
        mix      <= to_signed(-3, 18);
        tick(4);

        for n in 0 to 49 loop

            hist(n) := rnd;
            send(hist(n), y, d);
            check(y = hist(n), "7. mix -3 should pass the input exactly");

        end loop;

        report "7. feedback / mix clamps: 40000 -> 32767 / 32768, -5 -> 0, -3 -> dry only";

        -- 8. Saturation: 0.9 in, feedback 1.0 (clamped to just below), wet only.
        base      <= to_unsigned(5 * 32, 16);
        depth     <= (others => '0');
        rate_step <= (others => '0');
        feedback  <= to_signed(c_one, 18);
        mix       <= to_signed(c_one, 18);
        tick(4);

        -- The buffer still holds test 7's random audio: with feedback ~1.0 a
        -- negative old value takes a few rounds of 5 samples to wash out
        -- (0.9 - 1.0 = -0.1, then 0.9 - 0.1 = 0.8), so check from 20 on.
        for n in 0 to 199 loop

            send(7549747, y, d);

            if (n >= 20) then
                check(y >= 0, "8. output wrapped negative: " & integer'image(y));
            end if;

        end loop;

        check(y = c_max, "8. output should end at full scale: " & integer'image(y));
        report "8. saturation: fills to full scale, never wraps";

        -- 9. Reset mid-run: the pointer and LFO restart, the buffer keeps its
        --    contents.
        base      <= x"0600";
        depth     <= x"1E00";
        rate_step <= to_unsigned(8589935, 32);
        feedback  <= to_signed(24576, 18);
        mix       <= to_signed(16384, 18);
        tick(2);
        reset     <= '1';
        tick(3);
        reset     <= '0';
        m_wr      := 0;
        m_phase   := (others => '0');
        tick(4);

        for n in 0 to 99 loop

            send(rnd, y, d);

        end loop;

        report "9. reset: pointer and LFO restart, buffer kept";

        -- 10. One output per input.
        tick(20);
        check(n_out = n_sent, "10. " & integer'image(n_out) & " outputs for " & integer'image(n_sent) & " inputs");

        report "mod_delay_stage TB: ALL TESTS PASSED (" & integer'image(n_check) & " checks, "
               & integer'image(n_sent) & " samples)";
        sim_done <= true;
        finish;

    end process stimulus;

end architecture sim;

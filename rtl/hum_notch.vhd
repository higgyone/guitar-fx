-- hum_notch: removes mains hum with three notch filters in a chain, at 50,
-- 100 and 150 Hz. model/notch_model.py is the bit-exact reference.
--
-- Each notch is a biquad (Audio EQ Cookbook notch). b1 = a1, b2 = b0 and
-- a2 = 2*b0 - 1, so it needs two multiplies instead of five:
--
--   y[n] = b0*(x[n] + x[n-2] - 2*y[n-2]) + a1*(x[n-1] - y[n-1]) + y[n-2]
--
-- One multiplier does all six products in turn, fed by a state machine that
-- runs once per notch; each notch's output is the next one's input.
--
-- Coefficients Q2.23 (in Q2.16 the 50 Hz notch lands at 59.7 Hz). State
-- Q3.35: the rounding error goes round the feedback, and with Q1.23 state
-- it would be -77 dBFS of noise. Only the end rounds and saturates to Q1.23.
--
-- Latency: 26 clocks. Samples must be at least 26 clocks apart (2048 in the
-- real design): one that arrives sooner is ignored. Reset clears the
-- history and drops a sample in flight. Testbench: sim/hum_notch_tb.vhd.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

entity hum_notch is
    generic (
        g_width_hz    : real := 5.0;    -- width of each notch between its -3 dB points, Hz
        g_sample_rate : real := 48000.0 -- samples per second (sample_in_valid pulses)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;           -- synchronous, active high
        sample_in        : in    signed(23 downto 0); -- Q1.23
        sample_in_valid  : in    std_logic;
        sample_out       : out   signed(23 downto 0); -- Q1.23
        sample_out_valid : out   std_logic            -- one clock per sample
    );
end entity hum_notch;

architecture rtl of hum_notch is

    -- The state machine: st_prepare .. st_store run once per notch.

    type t_state is (st_idle, st_prepare, st_mult_b0, st_mult_a1, st_wait, st_sum_b0, st_sum_a1, st_store, st_done);

    signal s_state : t_state := st_idle;

    -- Which notch is running: 0 = 50 Hz, 1 = 100 Hz, 2 = 150 Hz.
    signal s_notch : natural range 0 to 2 := 0;

    -- Samples inside the filter: Q3.35, 12 more fraction bits than Q1.23.

    subtype t_wide is signed(37 downto 0);

    -- Each notch's history, one entry per notch.

    type t_history is array (0 to 2) of t_wide;

    signal s_x1 : t_history := (others => (others => '0')); -- x[n-1]
    signal s_x2 : t_history := (others => (others => '0')); -- x[n-2]
    signal s_y1 : t_history := (others => (others => '0')); -- y[n-1]
    signal s_y2 : t_history := (others => (others => '0')); -- y[n-2]

    -- The current notch's input.
    signal s_x : t_wide := (others => '0');

    -- Coefficients: Q2.23, 25 bits, 1.0 = 2**23. Worked out at build time.

    subtype t_coeff is signed(24 downto 0);

    type t_coeffs is array (0 to 2) of t_coeff;

    -- alpha for a notch at f0 Hz (Audio EQ Cookbook): sets its width.

    function notch_alpha (
        f0 : real
    ) return real is

        constant c_q  : real := f0 / g_width_hz;
        constant c_w0 : real := 2.0 * MATH_PI * f0 / g_sample_rate;

    begin

        return sin(c_w0) / (2.0 * c_q);

    end function notch_alpha;

    -- b0 = 1 / a0 (b2 is the same number, and a2 = 2*b0 - 1).

    function notch_b0 (
        f0 : real
    ) return t_coeff is
    begin

        return to_signed(integer(round(1.0 / (1.0 + notch_alpha(f0)) * 2.0 ** 23)), 25);

    end function notch_b0;

    -- a1 = -2*cos(w0) / a0 (b1 is the same number).

    function notch_a1 (
        f0 : real
    ) return t_coeff is

        constant c_w0      : real := 2.0 * MATH_PI * f0 / g_sample_rate;
        constant c_a1_real : real := -2.0 * cos(c_w0);

    begin

        return to_signed(integer(round(c_a1_real / (1.0 + notch_alpha(f0)) * 2.0 ** 23)), 25);

    end function notch_a1;

    -- One entry per notch: 50, 100, 150 Hz.
    constant c_b0 : t_coeffs := (notch_b0(50.0), notch_b0(100.0), notch_b0(150.0));
    constant c_a1 : t_coeffs := (notch_a1(50.0), notch_a1(100.0), notch_a1(150.0));

    -- The two brackets, ready for the multiplier.
    signal s_p : signed(39 downto 0) := (others => '0'); -- x[n] + x[n-2] - 2*y[n-2], 40 bits
    signal s_q : signed(38 downto 0) := (others => '0'); -- x[n-1] - y[n-1], 39 bits

    -- The shared multiplier: two inputs, then three registers for the product
    -- (a pipeline: a new pair can go in every clock). A product is in s_prod_3
    -- three clocks after its inputs load.
    signal s_mult_x   : signed(39 downto 0)  := (others => '0');
    signal s_mult_c   : t_coeff              := (others => '0');
    signal s_prod_1   : signed(64 downto 0)  := (others => '0'); -- 40 + 25 bits
    signal s_prod_2   : signed(64 downto 0)  := (others => '0');
    signal s_prod_3   : signed(64 downto 0)  := (others => '0');
    signal s_wait_cnt : natural range 0 to 1 := 0;

    -- The running total, and half an output LSB (rounds to nearest).
    constant c_half : signed(64 downto 0) := to_signed(2 ** 22, 65);
    signal   s_acc  : signed(64 downto 0) := (others => '0');
    signal   s_y    : t_wide; -- y[n]: the total without its 23 lowest bits

    -- The finished sample plus half an output LSB (rounds to nearest).
    signal s_rounded : signed(37 downto 0);

begin

    s_y       <= s_acc(60 downto 23);
    s_rounded <= s_x + to_signed(2 ** 11, 38);

    notch_proc : process (clk) is
    begin

        if rising_edge(clk) then
            s_prod_1         <= s_mult_x * s_mult_c;
            s_prod_2         <= s_prod_1;
            s_prod_3         <= s_prod_2;
            sample_out_valid <= '0'; -- a one-clock pulse unless set below

            if (reset = '1') then
                s_state    <= st_idle;
                s_notch    <= 0;
                s_x1       <= (others => (others => '0'));
                s_x2       <= (others => (others => '0'));
                s_y1       <= (others => (others => '0'));
                s_y2       <= (others => (others => '0'));
                sample_out <= (others => '0');
            else

                case s_state is

                    -- Wait for a sample. Q1.23 -> Q3.35: 12 zero bits underneath.
                    when st_idle =>

                        if (sample_in_valid = '1') then
                            s_x     <= shift_left(resize(sample_in, 38), 12);
                            s_notch <= 0;
                            s_state <= st_prepare;
                        end if;

                    -- Work out both brackets for the current notch.
                    when st_prepare =>

                        s_p     <= resize(s_x, 40) + s_x2(s_notch) - shift_left(resize(s_y2(s_notch), 40), 1);
                        s_q     <= resize(s_x1(s_notch), 39) - s_y1(s_notch);
                        s_state <= st_mult_b0;

                    -- Into the multiplier: p * b0.
                    when st_mult_b0 =>

                        s_mult_x <= s_p;
                        s_mult_c <= c_b0(s_notch);
                        s_state  <= st_mult_a1;

                    -- Then q * a1, one clock behind it.
                    when st_mult_a1 =>

                        s_mult_x   <= resize(s_q, 40);
                        s_mult_c   <= c_a1(s_notch);
                        s_wait_cnt <= 0;
                        s_state    <= st_wait;

                    -- Two clocks, until p * b0 reaches s_prod_3.
                    when st_wait =>

                        if (s_wait_cnt = 1) then
                            s_state <= st_sum_b0;
                        else
                            s_wait_cnt <= s_wait_cnt + 1;
                        end if;

                    -- p * b0, plus y[n-2] lined up with it, plus the rounding half.
                    when st_sum_b0 =>

                        s_acc   <= s_prod_3 + shift_left(resize(s_y2(s_notch), 65), 23) + c_half;
                        s_state <= st_sum_a1;

                    -- Plus q * a1.
                    when st_sum_a1 =>

                        s_acc   <= s_acc + s_prod_3;
                        s_state <= st_store;

                    -- Move this notch's history along; y is the next notch's input.
                    when st_store =>

                        s_x2(s_notch) <= s_x1(s_notch);
                        s_x1(s_notch) <= s_x;
                        s_y2(s_notch) <= s_y1(s_notch);
                        s_y1(s_notch) <= s_y;
                        s_x           <= s_y;

                        if (s_notch = 2) then
                            s_state <= st_done;
                        else
                            s_notch <= s_notch + 1;
                            s_state <= st_prepare;
                        end if;

                    -- Q3.35 -> Q1.23: drop 12 bits, or full scale if it doesn't fit.
                    when st_done =>

                        if (s_rounded(37 downto 35) = "000" or s_rounded(37 downto 35) = "111") then
                            sample_out <= s_rounded(35 downto 12);
                        elsif (s_rounded(37) = '0') then
                            sample_out <= to_signed(2 ** 23 - 1, 24);
                        else
                            sample_out <= to_signed(-2 ** 23, 24);
                        end if;

                        sample_out_valid <= '1';
                        s_state          <= st_idle;

                end case;

            end if;
        end if;

    end process notch_proc;

end architecture rtl;

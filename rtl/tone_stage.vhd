-- tone_stage: tone control, a biquad low-pass filter (effect #4). Cuts the
-- treble above the cutoff, 12 dB per octave: darker, less fizz (most
-- useful after the distortion). cutoff_row moves the cutoff while it plays.
--
--   y[n] = b0*x[n] + b1*x[n-1] + b2*x[n-2] - a1*y[n-1] - a2*y[n-2]
--
-- An IIR filter: the last two outputs feed back, so one biquad does the
-- work of a long average. Coefficients from the Audio EQ Cookbook
-- (low-pass), divided by a0 and rounded to Q2.16 (18 bits, -2 .. just under
-- +2: a1 approaches -2 at low cutoffs).
--
-- The cutoff: the coefficients of 64 cutoffs are worked out when the design is
-- built and stored in a table (a ROM, in LUTs). The filter walks to the row
-- asked for, one row every 4 samples, because a jump clicks.
-- model/tone_table_model.py is the reference: the same table, its checks, and
-- a bit-exact sample model.
--
--   sample_in     : Q1.23
--   cutoff_row    : 0 .. 63, the -3 dB point: 500 Hz * 16 ** (row / 63), so 0
--                   = 500 Hz (dark), 41 = 3038 Hz (gentle treble cut, the
--                   default), 63 = 8 kHz (bright)
--   g_q           : real, the corner: 0.707 smooth (Butterworth), higher
--                   gives a peak at the cutoff (Q 2 = +6 dB)
--   g_sample_rate : real, the real sample rate (the coefficients depend
--                   on it)
--   sample_out    : Q1.23, saturated
--
-- Direct Form I: the state is the last two inputs and the last two
-- outputs, as rounded, saturated Q1.23 samples. Pipeline (5 DSP slices for
-- the products):
--   stage 1: the five products, Q3.39 (42 bits); x2 <- x1, x1 <- x
--   stage 2: their sum, Q6.39 (45 bits, so it can never wrap)
--   stage 3: + 2**15 (round to nearest), bits 39..16, or full scale if it
--            doesn't fit (a full-scale step overshoots and clips)
--   then   : y2 <- y1, y1 <- y (the clock after stage 3, once y is in
--            s_y_3)
-- Rounding inside the loop can leave a steady input 1 LSB off (deadband);
-- the model does the same.
--
-- Latency: 3 clocks. sample_out_valid pulses for one clock, three clocks
-- after sample_in_valid; samples must be at least 4 clocks apart (the
-- y state is ready 4 clocks after the input; ~2048 in the real design).
-- Reset clears the state (the filter restarts from silence) and the valid
-- chain, so a sample in flight never comes out.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

entity tone_stage is
    generic (
        g_q           : real := 0.707;  -- resonance: 0.707 = smooth (Butterworth)
        g_sample_rate : real := 48000.0 -- samples per second (sample_in_valid pulses)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        cutoff_row       : in    natural range 0 to 63 := 41; -- which cutoff: 0 = 500 Hz, 63 = 8 kHz
        sample_in        : in    signed(23 downto 0);         -- Q1.23
        sample_in_valid  : in    std_logic;
        sample_out       : out   signed(23 downto 0);         -- Q1.23
        sample_out_valid : out   std_logic
    );
end entity tone_stage;

architecture rtl of tone_stage is

    -- The coefficients for 64 cutoffs, one row each. Each row's cutoff is the
    -- same ratio above the one before, as we hear pitch.
    -- model/tone_table_model.py has the same table.
    constant c_rows       : positive := 64;
    constant c_lowest_hz  : real     := 500.0;  -- cutoff of row 0
    constant c_highest_hz : real     := 8000.0; -- cutoff of the last row

    -- One row. b2 isn't stored: it always equals b0.

    type t_coeffs is record
        b0 : signed(17 downto 0); -- Q2.16, also used as b2
        b1 : signed(17 downto 0);
        a1 : signed(17 downto 0);
        a2 : signed(17 downto 0);
    end record t_coeffs;

    type t_table is array (0 to c_rows - 1) of t_coeffs;

    -- Works out every row when the design is built (the real numbers exist only
    -- then): the Audio EQ Cookbook low-pass, divided by a0, scaled to Q2.16 (18
    -- bits, 1.0 = 2**16) and rounded. to_signed stops the build if one doesn't
    -- fit.

    function make_table return t_table is

        variable v_table  : t_table;
        variable v_cutoff : real; -- this row's cutoff, Hz
        variable v_w0     : real; -- this row's cutoff as an angle per sample, radians
        variable v_alpha  : real; -- this row's bandwidth term, sets the width of the corner (Q)
        variable v_a0     : real; -- this row's a0

    begin

        for row in 0 to c_rows - 1 loop

            v_cutoff := c_lowest_hz * (c_highest_hz / c_lowest_hz) ** (real(row) / real(c_rows - 1));
            v_w0     := 2.0 * MATH_PI * v_cutoff / g_sample_rate;
            v_alpha  := sin(v_w0) / (2.0 * g_q);
            v_a0     := 1.0 + v_alpha;

            v_table(row).b0 := to_signed(integer(round(((1.0 - cos(v_w0)) / 2.0) / v_a0 * 2.0 ** 16)), 18);
            v_table(row).b1 := to_signed(integer(round((1.0 - cos(v_w0)) / v_a0 * 2.0 ** 16)), 18);
            v_table(row).a1 := to_signed(integer(round((-2.0 * cos(v_w0)) / v_a0 * 2.0 ** 16)), 18);
            v_table(row).a2 := to_signed(integer(round((1.0 - v_alpha) / v_a0 * 2.0 ** 16)), 18);

        end loop;

        return v_table;

    end function make_table;

    constant c_table : t_table := make_table;

    signal s_row    : natural range 0 to c_rows - 1 := 41;          -- the row in use now
    signal s_count  : natural range 0 to 3          := 0;           -- samples since the last step
    signal s_coeffs : t_coeffs                      := c_table(41); -- that row's numbers

    -- The state: the last two inputs and outputs, Q1.23. Start at 0, so
    -- the filter starts from silence.
    signal s_x1 : signed(23 downto 0) := (others => '0'); -- x[n-1]
    signal s_x2 : signed(23 downto 0) := (others => '0'); -- x[n-2]
    signal s_y1 : signed(23 downto 0) := (others => '0'); -- y[n-1]
    signal s_y2 : signed(23 downto 0) := (others => '0'); -- y[n-2]

    -- Stage 1: the five products, Q1.23 x Q2.16 = Q3.39 (24 + 18 = 42 bits).
    signal s_p0      : signed(41 downto 0) := (others => '0'); -- b0 * x[n]
    signal s_p1      : signed(41 downto 0) := (others => '0'); -- b1 * x[n-1]
    signal s_p2      : signed(41 downto 0) := (others => '0'); -- b2 * x[n-2]
    signal s_p3      : signed(41 downto 0) := (others => '0'); -- a1 * y[n-1]
    signal s_p4      : signed(41 downto 0) := (others => '0'); -- a2 * y[n-2]
    signal s_valid_1 : std_logic           := '0';             -- '1': the products are a real sample's

    -- Stage 2: the sum, Q6.39 (45 bits: five Q3.39 terms need 3 more
    -- integer bits so the sum can never wrap).
    signal s_sum_2   : signed(44 downto 0) := (others => '0'); -- p0 + p1 + p2 - p3 - p4
    signal s_valid_2 : std_logic           := '0';             -- '1': the sum is a real sample's

    -- Between stages 2 and 3 (combinational, as in gain_stage):
    signal s_rounded  : signed(44 downto 0); -- sum + half an output LSB (2**15)
    signal s_overflow : std_logic;           -- '1': the rounded sum doesn't fit Q1.23

    -- Stage 3: the output sample, Q1.23 (also the next y[n-1]).
    signal s_y_3     : signed(23 downto 0) := (others => '0'); -- y[n]: rounded, clipped
    signal s_valid_3 : std_logic           := '0';             -- one-clock pulse: y[n] is new

begin

    -- The pipeline. A sample in starts it; each stage loads one clock after
    -- the one before (valid moves along with it). There are ~2048 clocks per
    -- sample, so y[n-1] is back in the state long before the next sample.
    tone_proc : process (clk) is
    begin

        if rising_edge(clk) then
            -- Valid moves along every clock (one-clock pulses).
            s_valid_1 <= sample_in_valid;
            s_valid_2 <= s_valid_1;
            s_valid_3 <= s_valid_2;

            if (reset = '1') then
                s_valid_1 <= '0';
                s_valid_2 <= '0';
                s_valid_3 <= '0';

                s_x1 <= (others => '0');
                s_x2 <= (others => '0');
                s_y1 <= (others => '0');
                s_y2 <= (others => '0');
            else
                -- Stage 1: the five products, from the state BEFORE this
                -- edge; then move the inputs along (x2 <- x1, x1 <- x).
                if (sample_in_valid = '1') then
                    s_p0 <= s_coeffs.b0 * sample_in;
                    s_p1 <= s_coeffs.b1 * s_x1;
                    s_p2 <= s_coeffs.b0 * s_x2;
                    s_p3 <= s_coeffs.a1 * s_y1;
                    s_p4 <= s_coeffs.a2 * s_y2;

                    s_x2 <= s_x1;
                    s_x1 <= sample_in;
                end if;

                -- Stage 2: the sum at 45 bits (resize the first term, or
                -- numeric_std adds at 42 bits and can wrap).
                if (s_valid_1 = '1') then
                    s_sum_2 <= resize(s_p0, 45) + s_p1 + s_p2 - s_p3 - s_p4;
                end if;

                -- Stage 3: Q6.39 -> Q1.23: bits 39..16 of the rounded sum,
                -- or full scale if it overflowed (bit 44 = the true sign).
                if (s_valid_2 = '1') then
                    if (s_overflow = '0') then
                        s_y_3 <= s_rounded(39 downto 16);
                    elsif (s_rounded(44) = '0') then
                        s_y_3 <= to_signed(2 ** 23 - 1, 24);                 -- +full scale: 2**23 - 1
                    else
                        s_y_3 <= to_signed(-(2 ** 23), 24);                  -- -full scale: -2**23
                    end if;
                end if;

                -- Move the outputs along (y2 <- y1, y1 <- y). One clock
                -- after stage 3: on stage 3's own edge s_y_3 still holds the
                -- previous y. Inside the reset's else, so reset always wins.
                if (s_valid_3 = '1') then
                    s_y2 <= s_y1;
                    s_y1 <= s_y_3;
                end if;
            end if;
        end if;

    end process tone_proc;

    -- The row in use walks to the row asked for, one step every 4 samples (5 ms
    -- from end to end). A jump clicks: 12 dB below the note at worst, against
    -- 62 dB below for the walk (model/tone_table_model.py).
    row_proc : process (clk) is
    begin

        if rising_edge(clk) then
            s_coeffs <= c_table(s_row);             -- every clock: keeps the table's delay out of the multiplies

            if (reset = '1') then
                s_row   <= cutoff_row;              -- no sound yet, so no need to walk
                s_count <= 0;
            elsif (sample_in_valid = '1') then
                -- Every 4th sample: one row nearer. Already there: neither case,
                -- so s_row stays.
                if (s_count = 3) then
                    s_count <= 0;
                    if (s_row < cutoff_row) then
                        s_row <= s_row + 1;
                    elsif (s_row > cutoff_row) then
                        s_row <= s_row - 1;
                    end if;
                else
                    s_count <= s_count + 1;
                end if;
            end if;
        end if;

    end process row_proc;

    -- Round to nearest: add half of what the slice drops (16 bits).
    s_rounded <= s_sum_2 + to_signed(2 ** 15, 45);

    -- Fits Q1.23 only if bits 44..39 are all 0 or all 1 (the bits the slice
    -- drops at the top must all equal its sign bit, 39).
    s_overflow <= '0' when s_rounded(44 downto 39) = "000000"
                           or s_rounded(44 downto 39) = "111111" else
                  '1';

    sample_out       <= s_y_3;
    sample_out_valid <= s_valid_3;

end architecture rtl;

-- gain_stage: multiplies each audio sample by a gain.
--
--   sample_in  : Q1.23 (range -1.0 to +1.0 - 2^-23)
--   gain       : g_gain_width bits, 15 of them fraction. Default 18 =
--                Q3.15 (range -4.0 to +4.0 - 2^-15); the compressor uses
--                21 = Q6.15 (up to +32.0 - 2^-15, it needs +24 dB = 15.9).
--   product    : 24 + g_gain_width bits, always 38 fraction bits (23 + 15):
--                the extra gain bits are integer bits, at the top. So the
--                output slice (38 downto 15) never moves; only the overflow
--                check (the bits from 38 up) depends on the width.
--   sample_out : Q1.23, saturated to max/min on overflow (never wraps)
--
-- Latency: 1 clock. sample_out_valid pulses for one clock, one clock after
-- sample_in_valid. sample_out holds its value between samples.
-- Rounding: round to nearest, ties up (adds half an output LSB, 2^14, to
-- the product before slicing). Saturation is checked after rounding.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity gain_stage is
    generic (
        g_gain_width : natural := 18 -- gain bits (15 fraction); 18 = Q3.15, the old fixed width
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        gain             : in    signed(g_gain_width - 1 downto 0); -- 15 fraction bits
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity gain_stage;

architecture rtl of gain_stage is

    -- Product width: 42 at the default (18), 45 at 21. 38 fraction bits.
    constant c_product_width : natural := 24 + g_gain_width;

    -- Overflow check: the bits from 38 (the Q1.23 sign) to the top must all
    -- be equal. 4 bits at the default, 7 at 21.
    constant c_top_zeros : signed(c_product_width - 1 downto 38) := (others => '0');
    constant c_top_ones  : signed(c_product_width - 1 downto 38) := (others => '1');

    -- s_sample_gain: registered product, 38 fraction bits.
    -- s_gain_slice: product as Q1.23, saturated.
    signal s_sample_gain : signed(c_product_width - 1 downto 0) := (others => '0');
    signal s_gain_slice  : signed(23 downto 0)                  := (others => '0');

    -- s_rounded: product + 2^14 (rounded).
    -- s_overflow: '1' when the rounded product doesn't fit Q1.23.
    signal s_rounded  : signed(c_product_width - 1 downto 0) := (others => '0');
    signal s_overflow : std_logic                            := '0';

    constant c_sample_max : signed(23 downto 0) := (23 => '0', others => '1'); -- Q1.23 max, 0x7FFFFF = +0.99999988
    constant c_sample_min : signed(23 downto 0) := (23 => '1', others => '0'); -- Q1.23 min, 0x800000 = -1.0

    -- bit 14 is the round bit as bit 15 is the LSB of the Q1.23 output.
    -- Add 0.5 LSB to round to nearest value.
    constant c_round : signed (c_product_width - 1 downto 0) := (14 => '1', others => '0');

begin

    -- Registers the product when a new sample arrives and raises
    -- sample_out_valid for that one clock.
    gain_proc : process (clk) is
    begin

        if rising_edge(clk) then
            sample_out_valid <= '0';                  -- default: low; set high below for one clock
            if (reset = '1') then
                s_sample_gain <= (others => '0');
            elsif (sample_in_valid = '1') then
                s_sample_gain    <= sample_in * gain; -- sample x gain, c_product_width bits, registered
                sample_out_valid <= '1';
            end if;                                   -- no else: s_sample_gain holds its value
        end if;

    end process gain_proc;

    -- Round to nearest: add half an output LSB (see c_round), then the slice
    -- below truncates. Cannot overflow: the largest product magnitude is
    -- 2^(c_product_width - 2), far above 2^14 from the top.
    s_rounded <= s_sample_gain + c_round;

    -- Overflow check. Q1.23 keeps bit 38 as its sign and drops the bits
    -- above it. The value fits only if bits (top downto 38) are all 0 (small
    -- positive) or all 1 (small negative); any mix means it is outside
    -- -1.0 .. +1.0.
    s_overflow <= '0' when s_rounded(c_product_width - 1 downto 38) = c_top_ones
                           or s_rounded(c_product_width - 1 downto 38) = c_top_zeros else
                  '1';

    -- Product -> Q1.23. No overflow: bits 38..15 of the rounded product
    -- (drops the 15 LSBs; with c_round added this rounds to nearest).
    -- Overflow: clamp to max or min. The top bit (c_product_width - 1) is
    -- the true sign: the full-width product never overflows, so its MSB is
    -- always right (bit 38 or 39 can be wrong, e.g. -1.0 x 3.5).
    s_gain_slice <= s_rounded(38 downto 15) when s_overflow = '0' else
                    c_sample_max when s_rounded(c_product_width - 1) = '0' else
                    c_sample_min;

    sample_out <= s_gain_slice;

end architecture rtl;

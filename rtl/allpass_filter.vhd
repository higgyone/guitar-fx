-- allpass_filter: one of the reverb's 4 all-pass filters (effect #7), in
-- series after the summed combs. A fixed delay of g_length samples, fed back
-- at 0.5 and fed forward, so each echo from the combs is smeared into a
-- burst of smaller ones: the tail gets denser without changing its tone
-- much (Freeverb's version; it subtracts the whole input, not input x 0.5,
-- so it is only close to a true all-pass).
--
--   bufout = buffer[wr_ptr - g_length]
--   write: buffer[wr_ptr] = in + bufout / 2                (saturated)
--   out    = bufout - in                                   (saturated)
--
--   sample_in  : Q1.23 (the summed combs, or the previous all-pass)
--   sample_out : Q1.23, saturated
--
-- No multiplier: / 2 is shift_right(bufout, 1), an arithmetic shift that
-- rounds down, as the model's >> 1 (a gain_stage at 0.5 would round to
-- nearest and differ by 1 LSB on odd samples). Both sums can go over full
-- scale (in + bufout / 2 up to 1.5x, bufout - in up to 2x), so both
-- saturate at 25 bits, as delay_stage's write_add.
--
-- Golden model: allpass_fixed in model/reverb_model.py (bit-exact).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1'):
--   edge 0: s_ram_rdata already holds bufout; both sums registered:
--           sample_out and sample_out_valid, s_wr_data and s_wr_en
--   edge 1: RAM written at s_wr_ptr; s_wr_ptr + 1
--   edge 2: s_ram_rdata reads the next sample's bufout
-- Latency 1 clock; samples at least 3 clocks apart (~2048 in the design).

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity allpass_filter is
    generic (
        g_length    : positive := 605; -- the delay, in samples (< 2**g_addr_bits)
        g_addr_bits : natural  := 10   -- buffer = 2**10 = 1024 samples (fits every all-pass)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity allpass_filter;

architecture rtl of allpass_filter is

    -- The buffer, in the block RAM pattern (as comb_filter).

    type t_ram is array (0 to 2 ** g_addr_bits - 1) of signed(23 downto 0);

    signal s_ram : t_ram := (others => (others => '0'));

    signal s_wr_ptr    : unsigned(g_addr_bits - 1 downto 0) := (others => '0'); -- where the next sample is written
    signal s_rd_addr   : unsigned(g_addr_bits - 1 downto 0);                    -- s_wr_ptr - g_length
    signal s_wr_en     : std_logic;                                             -- one clock: write s_wr_data
    signal s_wr_data   : signed(23 downto 0);                                   -- in + bufout / 2
    signal s_ram_rdata : signed(23 downto 0);                                   -- bufout: the sample g_length back

begin

    -- A g_length that doesn't fit the buffer stops the build (as comb_filter).
    assert g_length < 2 ** g_addr_bits
        report "allpass_filter: g_length must be less than the buffer, 2**g_addr_bits"
        severity failure;

    -- ---- 1. Buffer --------------------------------------------------------

    -- The read address: g_length slots behind the write pointer. The
    -- subtraction wraps at 2**g_addr_bits by itself, so it is right even
    -- when s_wr_ptr < g_length.
    s_rd_addr <= s_wr_ptr - to_unsigned(g_length, g_addr_bits);

    -- The block RAM, the same pattern as comb_filter: write on s_wr_en,
    -- registered read every clock (so s_ram_rdata holds the next sample's
    -- bufout long before it arrives). No reset: the RAM starts as silence.
    ram : process (clk) is
    begin

        if rising_edge(clk) then
            if (s_wr_en = '1') then
                s_ram(to_integer(s_wr_ptr)) <= s_wr_data;  -- write
            end if;
            s_ram_rdata <= s_ram(to_integer(s_rd_addr));   -- read, every clock
        end if;

    end process ram;

    -- ---- 2. The two sums --------------------------------------------------

    -- Both sums on the sample's valid clock, from the same bufout (already
    -- in s_ram_rdata) and sample_in (needed only now, so no s_dry):
    --   sample_out = bufout - in        (the order matters: in - bufout
    --                                    would flip every output)
    --   s_wr_data  = in + bufout / 2    (the feedback, written back)
    -- Each at 25 bits, so it can't wrap, then saturated to Q1.23 (bufout -
    -- in can reach 2x full scale, in + bufout / 2 1.5x). sample_out_valid
    -- and s_wr_en are '1' for one clock; the RAM write and the pointer
    -- follow on the next edge.
    -- Reset is the outer if because this process drives s_wr_en: a write
    -- must not start during reset (comb_filter_tb test 9 found that bug in
    -- the comb). Clearing sample_out isn't needed, but does no harm.
    process_sum : process (clk) is

        variable v_sub : signed(24 downto 0); -- bufout - in, 1 bit wider: can't wrap
        variable v_sum : signed(24 downto 0); -- in + bufout / 2, 1 bit wider: can't wrap

    begin

        if rising_edge(clk) then
            sample_out_valid <= '0';                                                      -- default: no output
            s_wr_en          <= '0';                                                      -- default: no write
            if (reset = '1') then
                sample_out <= (others => '0');
            elsif (sample_in_valid = '1') then                                            -- a new sample
                v_sub := resize(s_ram_rdata, 25) - resize(sample_in, 25);
                -- / 2 as an arithmetic shift: rounds down, as the model's
                -- >> 1 (a gain_stage at 0.5 would round to nearest)
                v_sum := resize(sample_in, 25) + resize(shift_right(s_ram_rdata, 1), 25);

                if (v_sub > to_signed(2 ** 23 - 1, 24)) then                              -- above the Q1.23 max
                    sample_out <= to_signed(2 ** 23 - 1, 24);
                elsif (v_sub < to_signed(-2 ** 23, 24)) then                              -- below the Q1.23 min
                    sample_out <= to_signed(-2 ** 23, 24);
                else
                    sample_out <= resize(v_sub, 24);                                      -- fits: back to 24 bits
                end if;

                if (v_sum > to_signed(2 ** 23 - 1, 24)) then                              -- above the Q1.23 max
                    s_wr_data <= to_signed(2 ** 23 - 1, 24);
                elsif (v_sum < to_signed(-2 ** 23, 24)) then                              -- below the Q1.23 min
                    s_wr_data <= to_signed(-2 ** 23, 24);
                else
                    s_wr_data <= resize(v_sum, 24);                                       -- fits: back to 24 bits
                end if;

                s_wr_en          <= '1';
                sample_out_valid <= '1';
            end if;
        end if;

    end process process_sum;

    -- ---- 3. Pointer -------------------------------------------------------

    -- The write pointer moves on with the write, on the same edge, so the
    -- RAM process (same edge) still writes at the old address. It wraps at
    -- 2**g_addr_bits by itself; reset puts it back to 0.
    pointer : process (clk) is
    begin

        if rising_edge(clk) then
            if (reset = '1') then
                s_wr_ptr <= (others => '0');
            elsif (s_wr_en = '1') then
                s_wr_ptr <= s_wr_ptr + 1;      -- wraps at 1024 by itself
            end if;
        end if;

    end process pointer;

end architecture rtl;

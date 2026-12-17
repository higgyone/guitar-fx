-- comb_filter: one of the reverb's 8 comb filters (effect #7). A fixed delay
-- of g_length samples with feedback, and a one-pole low-pass ("damping")
-- inside the loop, so treble dies away faster than bass, like a real room.
--
--   out    = buffer[wr_ptr - g_length]                       (sample_out)
--   store  = out x (1 - damp) + store x damp                 (saturated)
--   write: buffer[wr_ptr] = in + store x feedback            (saturated)
--
--   sample_in  : Q1.23 (the reverb input, already shifted down by 6)
--   feedback   : Q.15, 0 .. just below 1.0 (room size; 0.70 .. 0.98)
--   damp       : Q.15, 0 bright .. 0.4 dark (Freeverb's range)
--   sample_out : Q1.23, the sample read g_length back (not a mix)
--
-- Like delay_stage with a fixed delay, the mix replaced by the damping
-- filter, and the feedback taken from the filter's output, not the echo.
-- The reverb top clamps feedback and damp; this block trusts them.
--
-- Golden model: comb_fixed in model/reverb_model.py (bit-exact, same order
-- of operations and the same gain_stage rounding).
--
-- Timing for one sample (edge 0 = the clock where sample_in_valid is '1'):
--   edge 0: s_ram_rdata already holds out; the two damping gain_stages
--           start (out and the OLD s_store); hold sample_in
--   edge 1: sample_out = out, sample_out_valid; damping products ready
--   edge 2: the two products registered (s_out_reg, s_store_reg)
--   edge 3: s_store = the saturated sum of the two products
--   edge 4: store x feedback ready (feedback gain_stage)
--   edge 5: write data = held input + that product (saturated); write
--   edge 6: RAM written at s_wr_ptr; s_wr_ptr + 1
-- Latency 1 clock; the whole update takes 6, against ~2048 per sample.
-- Edge 2 is there for timing only: gain_stage's saturate and store_add's
-- add + saturate in one clock were the design's worst path (+0.188 ns).

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity comb_filter is
    generic (
        g_length    : positive := 1215; -- the delay, in samples (< 2**g_addr_bits)
        g_addr_bits : natural  := 11    -- buffer = 2**11 = 2048 samples (fits every comb)
    );
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        feedback         : in    signed(17 downto 0); -- Q.15, room size
        damp             : in    signed(17 downto 0); -- Q.15, damping
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity comb_filter;

architecture rtl of comb_filter is

    -- The buffer, in the block RAM pattern (as delay_stage).

    type t_ram is array (0 to 2 ** g_addr_bits - 1) of signed(23 downto 0);

    signal s_ram : t_ram := (others => (others => '0'));

    signal s_wr_ptr    : unsigned(g_addr_bits - 1 downto 0) := (others => '0'); -- where the next sample is written
    signal s_rd_addr   : unsigned(g_addr_bits - 1 downto 0);                    -- s_wr_ptr - g_length
    signal s_wr_en     : std_logic;                                             -- one clock: write s_wr_data
    signal s_wr_data   : signed(23 downto 0);                                   -- in + store x feedback
    signal s_ram_rdata : signed(23 downto 0);                                   -- out: the sample g_length back

    signal s_dry : signed(23 downto 0); -- sample_in held until the write add

    signal s_keep_gain   : signed(17 downto 0);                    -- 1 - damp, Q.15
    signal s_out_part    : signed(23 downto 0);                    -- out x (1 - damp)
    signal s_store_part  : signed(23 downto 0);                    -- store x damp
    signal s_damp_valid  : std_logic;                              -- one clock: both parts are new
    signal s_out_reg     : signed(23 downto 0);                    -- s_out_part, registered
    signal s_store_reg   : signed(23 downto 0);                    -- s_store_part, registered
    signal s_parts_valid : std_logic;                              -- one clock: both registered parts are new
    signal s_store       : signed(23 downto 0) := (others => '0'); -- the low-pass's state (its output)
    signal s_store_valid : std_logic;                              -- one clock: s_store is new

    signal s_fb_store       : signed(23 downto 0); -- store x feedback
    signal s_fb_store_valid : std_logic;           -- one clock: s_fb_store is new

begin

    -- A g_length that doesn't fit the buffer stops the build (to_unsigned
    -- would only warn and keep the bottom bits: a different comb).
    assert g_length < 2 ** g_addr_bits
        report "comb_filter: g_length must be less than the buffer, 2**g_addr_bits"
        severity failure;

    -- ---- 1. Buffer --------------------------------------------------------

    -- The read address: g_length slots behind the write pointer. The
    -- subtraction wraps at 2**g_addr_bits by itself, so it is right even
    -- when s_wr_ptr < g_length.
    s_rd_addr <= s_wr_ptr - to_unsigned(g_length, g_addr_bits);

    -- The block RAM, the same pattern as delay_stage: write on s_wr_en,
    -- registered read every clock (so s_ram_rdata holds the next sample's
    -- out long before it arrives). No reset: the RAM starts as silence.
    ram : process (clk) is
    begin

        if rising_edge(clk) then
            if (s_wr_en = '1') then
                s_ram(to_integer(s_wr_ptr)) <= s_wr_data;  -- write
            end if;
            s_ram_rdata <= s_ram(to_integer(s_rd_addr));   -- read, every clock
        end if;

    end process ram;

    -- ---- 2. Output --------------------------------------------------------

    -- On sample_in_valid: hand out the sample from g_length ago, and hold
    -- the input in s_dry for the write add (4 clocks later).
    -- sample_out_valid is '1' for one clock (latency 1).
    -- No reset branch: these registers hold no state, they only pass the
    -- sample on. A valid that arrives during reset hands out a buffer
    -- sample, but starts nothing: the gain_stages are held in reset, so
    -- the update chain never runs (the next block is in reset too). Only
    -- state gets a reset: the store, the pointer, and anything that can
    -- start a write (comb_filter_tb test 9).
    output : process (clk) is
    begin

        if rising_edge(clk) then
            sample_out_valid <= '0';              -- every clock, unless...
            if (sample_in_valid = '1') then
                sample_out       <= s_ram_rdata;
                sample_out_valid <= '1';          -- ...this overrides it
                s_dry            <= sample_in;
            end if;
        end if;

    end process output;

    -- ---- 3. Damping: store = out x (1 - damp) + store x damp -------------
    -- A crossfade between the new sample and the old store, the same shape
    -- as delay_stage's mix (the weights add to 1.0, so the sum stays in
    -- range; saturate anyway, rounding can put it 1 LSB over).

    s_keep_gain <= 32768 - damp; -- 1.0 - damp, Q.15

    -- out x (1 - damp), 1 clock. Started by sample_in_valid: s_ram_rdata
    -- holds this sample's out by then. Its valid says both parts are ready.
    out_damp : entity work.gain_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_ram_rdata,
            sample_in_valid  => sample_in_valid,
            gain             => s_keep_gain,
            sample_out       => s_out_part,
            sample_out_valid => s_damp_valid
        );

    -- store x damp, 1 clock, on the same valid: it reads the OLD s_store
    -- (store_add only changes it 3 clocks later). Same latency as out_damp,
    -- so its own valid isn't needed.
    store_damp : entity work.gain_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_store,
            sample_in_valid  => sample_in_valid,
            gain             => damp,
            sample_out       => s_store_part,
            sample_out_valid => open
        );

    -- The two parts registered, for timing (edge 2): each gain_stage's
    -- round and saturate are combinational after its multiply, so without
    -- this register they shared a clock with store_add's add and saturate.
    -- No arithmetic here: a straight copy, so the result is unchanged.
    -- Reset: no state to clear; it only stops a valid going to store_add.
    damp_regs : process (clk) is
    begin

        if rising_edge(clk) then
            s_parts_valid <= '0';                                           -- default: no new registered parts

            if (reset = '1') then
                null;                                                       -- no sample starts during reset
            elsif (s_damp_valid = '1') then                                 -- both parts are ready
                s_out_reg     <= s_out_part;
                s_store_reg   <= s_store_part;
                s_parts_valid <= '1';
            end if;
        end if;

    end process damp_regs;

    -- The new store: the two parts added at 25 bits and saturated (as
    -- delay_stage's write_add). s_store_valid '1' for one clock starts the
    -- feedback multiply. Reset clears it: the filter's memory is state.
    store_add : process (clk) is

        variable v_sum : signed(24 downto 0); -- the sum, 1 bit wider: can't wrap

    begin

        if rising_edge(clk) then
            s_store_valid <= '0';                                           -- default: no new store

            if (reset = '1') then
                s_store <= (others => '0');
            elsif (s_parts_valid = '1') then                                -- both registered parts are ready
                v_sum := resize(s_out_reg, 25) + resize(s_store_reg, 25);

                if (v_sum > to_signed(2 ** 23 - 1, 24)) then                -- above the biggest Q1.23 value
                    s_store <= to_signed(2 ** 23 - 1, 24);
                elsif (v_sum < to_signed(-2 ** 23, 24)) then                -- below the most negative
                    s_store <= to_signed(-2 ** 23, 24);
                else
                    s_store <= resize(v_sum, 24);                           -- fits: back to 24 bits
                end if;

                s_store_valid <= '1';
            end if;
        end if;

    end process store_add;

    -- ---- 4. Feedback: store x feedback -----------------------------------

    -- store x feedback (room size), 1 clock. Started by s_store_valid, so
    -- it takes the NEW store, the one store_add has just worked out (the
    -- model does the same). Its valid is the go for the write add.
    fb_gain : entity work.gain_stage
        port map (
            clk              => clk,
            reset            => reset,
            sample_in        => s_store,
            sample_in_valid  => s_store_valid,
            gain             => feedback,
            sample_out       => s_fb_store,
            sample_out_valid => s_fb_store_valid
        );

    -- ---- 5. Write add and pointer ----------------------------------------

    -- What goes back into the buffer: the held input + store x feedback,
    -- saturated (this one really can overflow: a loud input on top of a
    -- big echo). s_wr_en '1' for one clock.
    write_add : process (clk) is

        variable v_sum : signed(24 downto 0); -- the sum, 1 bit wider: can't wrap

    begin

        if rising_edge(clk) then
            s_wr_en <= '0';                                          -- default: no write

            if (reset = '1') then
                -- stops elsif running, so s_wr_en stays '0' and the pointer doesn't move
                null;
            elsif (s_fb_store_valid = '1') then                      -- store x feedback is ready
                v_sum := resize(s_fb_store, 25) + resize(s_dry, 25);

                if (v_sum > to_signed(2 ** 23 - 1, 24)) then         -- above the biggest Q1.23 value
                    s_wr_data <= to_signed(2 ** 23 - 1, 24);
                elsif (v_sum < to_signed(-2 ** 23, 24)) then         -- below the most negative
                    s_wr_data <= to_signed(-2 ** 23, 24);
                else
                    s_wr_data <= resize(v_sum, 24);                  -- fits: back to 24 bits
                end if;

                s_wr_en <= '1';
            end if;
        end if;

    end process write_add;

    -- The write pointer moves on with the write, on the same edge, so the
    -- RAM process (same edge) still writes at the old address. It wraps at
    -- 2**g_addr_bits by itself; reset puts it back to 0.
    pointer : process (clk) is
    begin

        if rising_edge(clk) then
            if (reset = '1') then
                s_wr_ptr <= (others => '0');
            elsif (s_wr_en = '1') then
                s_wr_ptr <= s_wr_ptr + 1;      -- wraps at 2048 by itself
            end if;
        end if;

    end process pointer;

end architecture rtl;

-- mod_delay_stage: chorus / flanger (effect #6). A short delay whose length
-- keeps changing, swept by a triangle-wave LFO and mixed with the dry signal.
--
--   D   = base + depth x u               u: the LFO, 0 .. 1;  D = i + f
--   a   = buffer[wr_ptr - i]             the newer neighbour
--   b   = buffer[wr_ptr - i - 1]         the older neighbour
--   wet = a + f x (b - a)
--   write: buffer[wr_ptr] = in + feedback x wet   (saturated)
--   out:   in x (1 - mix) + wet x mix             (a crossfade, saturated)
--
--   sample_in  : Q1.23
--   rate_step  : unsigned, phase added per sample: rate_hz * 2**32 / 48 000
--   base       : UQ11.5 samples (integer = samples x 32), the shortest delay
--   depth      : UQ11.5 samples, how far the LFO moves the delay above base
--   feedback   : Q.15, 0 none .. just below 1.0 (clamped here)
--   mix        : Q.15, 0 dry only .. 1.0 (0x8000) wet only (clamped here)
--   sample_out : Q1.23, saturated
--
--   flanger 1 - 6 ms:   base 0x0600 (48),  depth 0x1E00 (240)
--   chorus 15 - 20 ms:  base 0x5A00 (720), depth 0x1E00 (240), feedback 0
--
-- The delay is clamped to 1 sample (slot 0 isn't written yet: it holds the
-- oldest sample) .. just under 2047 (so i + 1 is still in the buffer).
--
-- Timing for one sample. s_step(k) is '1' in the clock before edge k + 1:
--   edge 0: sample_in_valid. Hold sample_in and the delay; step the phase
--   edge 1: s_step(0): the RAM reads a
--   edge 2: s_step(1): the RAM reads b; keep a
--   edge 3: s_step(2): gap = b - a
--   edge 4: s_step(3): product = gap x f (DSP)
--   edge 5: s_step(4): wet = a + product
--   edge 6: s_step(5): the three gain_stages multiply
--   edge 7: the two sums are registered; sample_out_valid
--   edge 8: RAM written at wr_ptr; wr_ptr + 1
-- Latency 7 clocks; there are ~2048 clocks per sample in the real design.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity mod_delay_stage is
    port (
        clk              : in    std_logic;
        reset            : in    std_logic;
        sample_in        : in    signed(23 downto 0);
        sample_in_valid  : in    std_logic;
        rate_step        : in    unsigned(31 downto 0); -- LFO phase added per sample
        base             : in    unsigned(15 downto 0); -- shortest delay, UQ11.5 samples
        depth            : in    unsigned(15 downto 0); -- LFO sweep above base, UQ11.5 samples
        feedback         : in    signed(17 downto 0);   -- wet fed back in, Q.15
        mix              : in    signed(17 downto 0);   -- wet level, Q.15
        sample_out       : out   signed(23 downto 0);
        sample_out_valid : out   std_logic
    );
end entity mod_delay_stage;

architecture rtl of mod_delay_stage is

    -- The delay limits, UQ11.13 (1 sample = 8192).
    constant c_delay_min : unsigned(23 downto 0) := x"002000"; -- 1 sample
    constant c_delay_max : unsigned(23 downto 0) := x"FFDFFF"; -- 2046 + 8191/8192 samples

    -- The buffer: 2048 samples (42.7 ms), in the block RAM pattern.

    type t_ram is array (0 to 2047) of signed(23 downto 0); -- one Q1.23 sample per entry

    signal s_ram : t_ram := (others => (others => '0')); -- starts as silence, no reset

    -- 1. The sequencer.
    signal s_step : std_logic_vector(5 downto 0) := (others => '0'); -- a '1' that moves up one place a clock
    signal s_dry  : signed(23 downto 0);                             -- sample_in held for this sample

    -- 2. The LFO.
    signal s_phase    : unsigned(31 downto 0) := (others => '0'); -- one turn = 2**32
    signal s_position : unsigned(15 downto 0);                    -- phase bits 30..15
    signal s_u        : unsigned(15 downto 0);                    -- the triangle, UQ0.16

    -- 3. The delay.
    signal s_sweep_product : unsigned(31 downto 0);                -- depth x u, UQ11.21 (DSP)
    signal s_delay_sum     : unsigned(24 downto 0);                -- base + sweep, UQ12.13: can't wrap
    signal s_delay_next    : unsigned(23 downto 0);                -- the sum after the clamp, UQ11.13
    signal s_delay         : unsigned(23 downto 0) := c_delay_min; -- s_delay_next held for this sample
    signal s_whole         : unsigned(10 downto 0);                -- i, bits 23..13 of s_delay
    signal s_fraction      : unsigned(12 downto 0);                -- f, bits 12..0 of s_delay

    -- 4. The buffer.
    signal s_wr_ptr    : unsigned(10 downto 0) := (others => '0'); -- where the next sample is written
    signal s_rd_addr   : unsigned(10 downto 0);                    -- a's address, then b's
    signal s_wr_en     : std_logic             := '0';             -- one clock: write s_wr_data at s_wr_ptr
    signal s_wr_data   : signed(23 downto 0);                      -- input + feedback x wet
    signal s_ram_rdata : signed(23 downto 0);                      -- what was read, one clock after s_rd_addr

    -- 5. The interpolation.
    signal s_a       : signed(23 downto 0); -- the newer neighbour
    signal s_gap     : signed(24 downto 0); -- b - a, 1 bit wider
    signal s_product : signed(38 downto 0); -- gap x f: 25 bits x 14 bits, 13 fraction bits too many
    signal s_wet     : signed(23 downto 0); -- a + gap x f, Q1.23

    -- 6. The feedback and the mix.
    signal s_feedback : signed(17 downto 0); -- feedback after the clamp: use this, not the port
    signal s_mix      : signed(17 downto 0); -- mix after the clamp: use this, not the port
    signal s_dry_gain : signed(17 downto 0); -- 1 - mix, Q.15

    signal s_fb_wet       : signed(23 downto 0); -- wet x feedback
    signal s_fb_wet_valid : std_logic;           -- one clock: s_fb_wet is new
    signal s_dry_mix      : signed(23 downto 0); -- dry x (1 - mix)
    signal s_wet_mix      : signed(23 downto 0); -- wet x mix
    signal s_mix_valid    : std_logic;           -- one clock: both mix products are new

begin

    -- 1. The sequencer -------------------------------------------------------
    -- Every clock, s_step shifts up one place and sample_in_valid goes into
    -- bit 0. When sample_in_valid = '1', also hold sample_in in s_dry.
    -- Reset clears s_step.
    sequencer : process (clk) is
    begin

        if rising_edge(clk) then
            if (reset = '1') then
                s_step <= (others => '0');
            else
                s_step <= s_step(4 downto 0) & sample_in_valid;
            end if;

            if (sample_in_valid = '1') then
                s_dry <= sample_in;
            end if;
        end if;

    end process sequencer;

    -- 2. The LFO -------------------------------------------------------------
    -- The phase steps by rate_step once per sample, like tremolo_stage.
    -- Reset puts it back to 0.
    lfo : process (clk) is
    begin

        if rising_edge(clk) then
            if (reset = '1') then
                s_phase <= (others => '0');
            elsif (sample_in_valid = '1') then
                s_phase <= s_phase + rate_step;
            end if;
        end if;

    end process lfo;

    s_position <= s_phase (30 downto 15);

    s_u <= s_position when s_phase(31) = '0' else
           not(s_position);

    -- 3. The delay -----------------------------------------------------------
    -- Three registers that step every clock, like the tremolo's gain pipeline:
    --   s_sweep_product : depth x u (UQ11.5 x UQ0.16 = UQ11.21)
    --   s_delay_sum     : base and the sweep, both as UQ11.13 (base gets 8
    --                     zeros at the bottom, the sweep loses its bottom 8
    --                     bits), each resized to 25 bits before the add so
    --                     the carry is kept (up to ~4094 samples)
    --   s_delay_next    : the sum clamped to c_delay_min .. c_delay_max,
    --                     then back to 24 bits
    -- and one that only changes when sample_in_valid = '1':
    --   s_delay         : s_delay_next, so D can't change between a and b
    -- The LFO moves the sum a little every sample; the three clocks of
    -- pipeline are long over by the next sample_in_valid.
    delay_calc : process (clk) is
    begin

        if rising_edge(clk) then
            s_sweep_product <= depth * s_u;
            s_delay_sum     <= resize(base & "00000000", 25) + resize(s_sweep_product(31 downto 8), 25);
            if (sample_in_valid = '1') then
                s_delay <= s_delay_next;
            end if;
            -- The clamp: too long for the buffer, shorter than 1 sample, or in
            -- range (then the top bit is 0 and resize drops it).
            if (s_delay_sum > c_delay_max) then
                s_delay_next <= c_delay_max;
            elsif (s_delay_sum < c_delay_min) then
                s_delay_next <= c_delay_min;
            else
                s_delay_next <= resize(s_delay_sum, 24);
            end if;
        end if;

    end process delay_calc;

    -- D = i + f: the whole samples and the fraction (1/8192 steps).
    s_whole    <= s_delay(23 downto 13);
    s_fraction <= s_delay(12 downto 0);

    -- 4. The buffer ----------------------------------------------------------
    -- TODO: s_rd_addr: a's address, or b's while s_step(1) = '1'
    --       (b is the OLDER one: one further back than a)

    -- The block RAM, the same pattern as delay_stage.
    ram : process (clk) is
    begin

        if rising_edge(clk) then
        -- TODO
        end if;

    end process ram;

    -- The write pointer, as in delay_stage: moves on with the write.
    pointer : process (clk) is
    begin

        if rising_edge(clk) then
        -- TODO
        end if;

    end process pointer;

    -- 5. The interpolation ---------------------------------------------------
    -- One register per step (see the timing in the header):
    --   s_step(1) : s_a       <- the RAM output (a)
    --   s_step(2) : s_gap     <- the RAM output (now b) - s_a, at 25 bits
    --   s_step(3) : s_product <- s_gap x f. f is unsigned: put a '0' in
    --                            front before signed(), as in soft_clip_stage
    --   s_step(4) : s_wet     <- s_a + the product with 13 bits shifted off.
    --                            Always between a and b, so it fits 24 bits
    interpolate : process (clk) is
    begin

        if rising_edge(clk) then
        -- TODO
        end if;

    end process interpolate;

    -- 6. The feedback and the mix --------------------------------------------
    -- As in delay_stage, with s_wet for the echo, s_dry for the input and
    -- s_step(5) for every gain_stage's sample_in_valid.
    --
    -- TODO: s_feedback clamp (0 .. 32767), s_mix clamp (0 .. 32768)
    -- TODO: s_dry_gain
    -- TODO: feedback_gain : s_wet x s_feedback -> s_fb_wet, s_fb_wet_valid
    -- TODO: dry_mix_gain  : s_dry x s_dry_gain -> s_dry_mix, s_mix_valid
    -- TODO: wet_mix_gain  : s_wet x s_mix      -> s_wet_mix (valid open)

    -- What goes back into the buffer: s_dry + s_fb_wet, saturated. Pulses
    -- s_wr_en.
    write_add : process (clk) is
    begin

        if rising_edge(clk) then
        -- TODO
        end if;

    end process write_add;

    -- The output: s_dry_mix + s_wet_mix, saturated. Pulses sample_out_valid.
    mix_add : process (clk) is
    begin

        if rising_edge(clk) then
        -- TODO
        end if;

    end process mix_add;

end architecture rtl;

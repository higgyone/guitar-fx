-- Self-checking testbench for the order of the effects in top: does each
-- effect really get its sound from the one before it?
--
-- top_tb checks the effects one at a time, so an effect wired to the wrong
-- neighbour could pass there: with everything else off, the neighbours all
-- carry the same sound. Here they are on together, so each place in the chain
-- carries a different sound.
--
-- The chain, with the number each place has in this file:
--   0 ADC -> 1 hum notch -> 2 noise gate -> 3 compressor -> 4 distortion ->
--   5 tremolo -> 6 tone -> 7 mod delay -> 8 delay -> 9 reverb -> 10 soft start
--
-- The rule checked, on every clock: what goes into a place is what comes
-- out of the nearest place before it that is switched on (the sample and its
-- valid pulse). Nothing is said about what an effect does to the sound: that
-- is top_tb's job, and each effect's own testbench's.
--
-- Tests (the PC sets the control register over the UART for each one):
--   1. Every effect on but the compressor.
--   2. Every effect on, with the soft clip.
--   3. Every effect on, with the hard clip.
--   4. Every effect on but one, for each of the others in turn: the next one
--      must then get the sound from the one before.
--   5. Every effect off: the soft start gets the ADC's samples.
-- In each, every effect that is on must change the sound: otherwise two places
-- would look alike, and the check would prove nothing.
--
-- The noise gate only changes the sound for its first 64 samples, while it
-- opens; after that it passes it on as it is. So tests 1 to 3 come first, while
-- it is still opening: in test 1 its output feeds the distortion, in 2 and 3
-- the compressor.
--
-- The ADC input is random bits. The clock: sim/stubs/clk_wiz_audio.vhd in
-- place of the Clocking Wizard, as top_capture_tb.
--
-- Run (xsim): xvhdl -2008 every rtl/*.vhd (dependencies first),
-- sim/stubs/clk_wiz_audio.vhd, sim/top_chain_tb.vhd -> xelab
-- top_chain_tb -> xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity top_chain_tb is
end entity top_chain_tb;

architecture sim of top_chain_tb is

    constant c_clk100_period : time    := 10 ns;
    constant c_uart_clks     : natural := 16;
    constant c_uart_bit      : time    := c_uart_clks * 10.172 ns;
    constant c_frame         : time    := 20.9 us; -- one sample
    constant c_frames        : natural := 12;      -- samples checked in each test

    -- The places in the chain.
    constant c_adc        : natural := 0;
    constant c_notch      : natural := 1;
    constant c_gate       : natural := 2;
    constant c_compressor : natural := 3;
    constant c_distortion : natural := 4;
    constant c_tremolo    : natural := 5;
    constant c_tone       : natural := 6;
    constant c_mod_delay  : natural := 7;
    constant c_delay      : natural := 8;
    constant c_reverb     : natural := 9;
    constant c_soft_start : natural := 10;

    type t_samples is array (c_adc to c_soft_start) of signed(23 downto 0);

    type t_counts is array (c_adc to c_soft_start) of natural;

    -- Each place's bit in the control register (docs/uart.md). The ADC and the
    -- soft start have none: they are always on.

    type t_bits is array (c_notch to c_reverb) of natural;

    constant c_control_bit : t_bits :=
    (
        c_notch      => 10,
        c_gate       => 8,
        c_compressor => 9,
        c_distortion => 0,
        c_tremolo    => 2,
        c_tone       => 3,
        c_mod_delay  => 5,
        c_delay      => 4,
        c_reverb     => 6
    );

    constant c_soft_clip_bit  : natural := 1;
    constant c_pc_control_bit : natural := 7;

    signal clk100mhz    : std_logic := '0';
    signal ad_sdout     : std_logic := '0';
    signal ad_sclk      : std_logic;
    signal uart_txd_in  : std_logic := '1'; -- PC -> pedal
    signal uart_rxd_out : std_logic;        -- pedal -> PC
    signal led_locked   : std_logic;

    -- Copies of the signals inside top.
    signal clk         : std_logic;
    signal into        : t_samples;           -- what goes into each place
    signal into_valid  : std_logic_vector(c_adc to c_soft_start);
    signal outof       : t_samples;           -- what comes out of it
    signal outof_valid : std_logic_vector(c_adc to c_soft_start);
    signal hard_in     : signed(23 downto 0); -- the distortion has two ways in
    signal hard_valid  : std_logic;
    signal hard_out    : signed(23 downto 0); -- and two ways out
    signal hard_done   : std_logic;
    signal soft_out    : signed(23 downto 0);
    signal soft_done   : std_logic;

    -- What the stimulus tells the checker.
    signal switched_on : std_logic_vector(c_adc to c_soft_start) := (others => '1');
    signal soft_clip   : std_logic                               := '1';
    signal checking    : boolean                                 := false;

    -- What the checker found, since checking last went true.
    signal n_checked : t_counts := (others => 0); -- samples checked going into each place
    signal n_changed : t_counts := (others => 0); -- of those, how many the place then changed

begin

    clk100mhz <= not clk100mhz after c_clk100_period / 2;

    dut : entity work.top
        generic map (
            g_mute_samples      => 4,
            g_ramp_bits         => 2,
            g_uart_clks_per_bit => c_uart_clks
        )
        port map (
            clk100mhz     => clk100mhz,
            reset_btn     => '0',
            distortion_sw => '0',
            soft_clip_sw  => '0',
            tremolo_sw    => '0',
            tone_sw       => '0',
            ad_sdout      => ad_sdout,
            uart_txd_in   => uart_txd_in,
            uart_rxd_out  => uart_rxd_out,
            led_locked    => led_locked,
            da_mclk       => open,
            da_lrck       => open,
            da_sclk       => open,
            da_sdin       => open,
            ad_mclk       => open,
            ad_lrck       => open,
            ad_sclk       => ad_sclk
        );

    -- The signals inside top (VHDL-2008 external names). What goes in is
    -- taken at each effect's own port, so its port map is checked too.
    clk <= << signal .top_chain_tb.dut.s_clk : std_logic >>;

    into(c_adc)        <= (others => '0'); -- nothing comes before the ADC
    into(c_notch)      <= << signal .top_chain_tb.dut.hum_notch.sample_in : signed(23 downto 0) >>;
    into(c_gate)       <= << signal .top_chain_tb.dut.noise_gate.sample_in : signed(23 downto 0) >>;
    into(c_compressor) <= << signal .top_chain_tb.dut.compressor.sample_in : signed(23 downto 0) >>;
    into(c_distortion) <= << signal .top_chain_tb.dut.soft_clip.sample_in : signed(23 downto 0) >>;
    into(c_tremolo)    <= << signal .top_chain_tb.dut.tremolo.sample_in : signed(23 downto 0) >>;
    into(c_tone)       <= << signal .top_chain_tb.dut.tone_filter.sample_in : signed(23 downto 0) >>;
    into(c_mod_delay)  <= << signal .top_chain_tb.dut.mod_delay.sample_in : signed(23 downto 0) >>;
    into(c_delay)      <= << signal .top_chain_tb.dut.delay.sample_in : signed(23 downto 0) >>;
    into(c_reverb)     <= << signal .top_chain_tb.dut.reverb.sample_in : signed(23 downto 0) >>;
    into(c_soft_start) <= << signal .top_chain_tb.dut.soft_start_stage.sample_in : signed(23 downto 0) >>;
    hard_in            <= << signal .top_chain_tb.dut.drive_gain_stage.sample_in : signed(23 downto 0) >>;

    into_valid(c_adc)        <= '0';
    into_valid(c_notch)      <= << signal .top_chain_tb.dut.hum_notch.sample_in_valid : std_logic >>;
    into_valid(c_gate)       <= << signal .top_chain_tb.dut.noise_gate.sample_in_valid : std_logic >>;
    into_valid(c_compressor) <= << signal .top_chain_tb.dut.compressor.sample_in_valid : std_logic >>;
    into_valid(c_distortion) <= << signal .top_chain_tb.dut.soft_clip.sample_in_valid : std_logic >>;
    into_valid(c_tremolo)    <= << signal .top_chain_tb.dut.tremolo.sample_in_valid : std_logic >>;
    into_valid(c_tone)       <= << signal .top_chain_tb.dut.tone_filter.sample_in_valid : std_logic >>;
    into_valid(c_mod_delay)  <= << signal .top_chain_tb.dut.mod_delay.sample_in_valid : std_logic >>;
    into_valid(c_delay)      <= << signal .top_chain_tb.dut.delay.sample_in_valid : std_logic >>;
    into_valid(c_reverb)     <= << signal .top_chain_tb.dut.reverb.sample_in_valid : std_logic >>;
    into_valid(c_soft_start) <= << signal .top_chain_tb.dut.soft_start_stage.sample_in_valid : std_logic >>;
    hard_valid               <= << signal .top_chain_tb.dut.drive_gain_stage.sample_in_valid : std_logic >>;

    outof(c_adc)        <= << signal .top_chain_tb.dut.s_rx_sample : signed(23 downto 0) >>;
    outof(c_notch)      <= << signal .top_chain_tb.dut.s_notch_sample : signed(23 downto 0) >>;
    outof(c_gate)       <= << signal .top_chain_tb.dut.s_gate_sample : signed(23 downto 0) >>;
    outof(c_compressor) <= << signal .top_chain_tb.dut.s_comp_sample : signed(23 downto 0) >>;
    outof(c_distortion) <= soft_out when soft_clip = '1' else
                           hard_out;
    outof(c_tremolo)    <= << signal .top_chain_tb.dut.s_tremolo_sample : signed(23 downto 0) >>;
    outof(c_tone)       <= << signal .top_chain_tb.dut.s_lowpass_sample : signed(23 downto 0) >>;
    outof(c_mod_delay)  <= << signal .top_chain_tb.dut.s_mod_delay_sample : signed(23 downto 0) >>;
    outof(c_delay)      <= << signal .top_chain_tb.dut.s_delay_sample : signed(23 downto 0) >>;
    outof(c_reverb)     <= << signal .top_chain_tb.dut.s_reverb_sample : signed(23 downto 0) >>;
    outof(c_soft_start) <= << signal .top_chain_tb.dut.s_soft_sample : signed(23 downto 0) >>;
    soft_out            <= << signal .top_chain_tb.dut.s_soft_clip_sample : signed(23 downto 0) >>;
    hard_out            <= << signal .top_chain_tb.dut.s_clip_sample : signed(23 downto 0) >>;

    outof_valid(c_adc)        <= << signal .top_chain_tb.dut.s_rx_sample_valid : std_logic >>;
    outof_valid(c_notch)      <= << signal .top_chain_tb.dut.s_notch_sample_valid : std_logic >>;
    outof_valid(c_gate)       <= << signal .top_chain_tb.dut.s_gate_sample_valid : std_logic >>;
    outof_valid(c_compressor) <= << signal .top_chain_tb.dut.s_comp_sample_valid : std_logic >>;
    outof_valid(c_distortion) <= soft_done when soft_clip = '1' else
                                 hard_done;
    outof_valid(c_tremolo)    <= << signal .top_chain_tb.dut.s_tremolo_sample_valid : std_logic >>;
    outof_valid(c_tone)       <= << signal .top_chain_tb.dut.s_lowpass_sample_valid : std_logic >>;
    outof_valid(c_mod_delay)  <= << signal .top_chain_tb.dut.s_mod_delay_sample_valid : std_logic >>;
    outof_valid(c_delay)      <= << signal .top_chain_tb.dut.s_delay_sample_valid : std_logic >>;
    outof_valid(c_reverb)     <= << signal .top_chain_tb.dut.s_reverb_sample_valid : std_logic >>;
    outof_valid(c_soft_start) <= << signal .top_chain_tb.dut.s_soft_sample_valid : std_logic >>;
    soft_done                 <= << signal .top_chain_tb.dut.s_soft_clip_sample_valid : std_logic >>;
    hard_done                 <= << signal .top_chain_tb.dut.s_clip_sample_valid : std_logic >>;

    -- Random ADC bits: a 31-bit shift register (x^31 + x^28 + 1).
    adc : process is

        variable v_bits : std_logic_vector(30 downto 0) := (0 => '1', others => '0');

    begin

        wait until falling_edge(ad_sclk);
        v_bits   := v_bits(29 downto 0) & (v_bits(30) xor v_bits(27));
        ad_sdout <= v_bits(0);

    end process adc;

    -- Looks half-way between two rising edges, when everything is steady.
    checker : process is

        variable before    : natural;   -- the nearest place before this one that is on
        variable last_into : t_samples; -- the last sample into each place, to see it changed

    begin

        wait until falling_edge(clk);

        if (not checking) then
            n_checked <= (others => 0);
            n_changed <= (others => 0);
        else

            for place in c_notch to c_soft_start loop

                before := place - 1;

                while (switched_on(before) = '0') loop

                    before := before - 1;

                end loop;

                assert into_valid(place) = outof_valid(before)
                    report "place " & integer'image(place) & ": its valid is not place "
                           & integer'image(before) & "'s"
                    severity failure;

                if (into_valid(place) = '1') then
                    assert into(place) = outof(before)
                        report "place " & integer'image(place) & " got "
                               & integer'image(to_integer(into(place))) & ", but place "
                               & integer'image(before) & " sent "
                               & integer'image(to_integer(outof(before)))
                        severity failure;
                    n_checked(place) <= n_checked(place) + 1;
                    last_into(place) := into(place);
                end if;

                if (outof_valid(place) = '1' and n_checked(place) > 0) then
                    if (outof(place) /= last_into(place)) then
                        n_changed(place) <= n_changed(place) + 1;
                    end if;
                end if;

            end loop;

            -- The hard clip's way in gets the same as the soft clip's.
            assert hard_valid = into_valid(c_distortion) and hard_in = into(c_distortion)
                report "the hard clip and the soft clip get different sounds"
                severity failure;
        end if;

    end process checker;

    stimulus : process is

        procedure send_byte (
            constant b : in std_logic_vector(7 downto 0)
        ) is
        begin

            uart_txd_in <= '0';
            wait for c_uart_bit;

            for i in 0 to 7 loop

                uart_txd_in <= b(i);
                wait for c_uart_bit;

            end loop;

            uart_txd_in <= '1';
            wait for c_uart_bit;

        end procedure send_byte;

        -- Switches on the effects in places_on, then checks c_frames samples.

        procedure check_chain (
            constant name            : in string;
            constant places_on       : in std_logic_vector(c_adc to c_soft_start);
            constant use_soft        : in std_logic;
            constant gate_is_opening : in boolean
        ) is

            variable control : std_logic_vector(15 downto 0);

        begin

            control                   := (others => '0');
            control(c_pc_control_bit) := '1';
            control(c_soft_clip_bit)  := use_soft;

            for place in c_notch to c_reverb loop

                control(c_control_bit(place)) := places_on(place);

            end loop;

            checking    <= false;
            send_byte(x"00");                   -- write register 0x00, control
            send_byte(control(15 downto 8));
            send_byte(control(7 downto 0));
            switched_on <= places_on;
            soft_clip   <= use_soft;

            -- Start between two samples: wait for one to have gone all the way
            -- through (about 800 clocks at most, of 2048).
            wait for 2 * c_frame;
            wait until outof_valid(c_adc) = '1';
            wait for c_frame / 2;
            checking <= true;
            wait for c_frames * c_frame;

            for place in c_notch to c_soft_start loop

                assert n_checked(place) >= c_frames - 1
                    report name & ": only " & integer'image(n_checked(place))
                           & " samples into place " & integer'image(place)
                    severity failure;

                if (places_on(place) = '1' and place /= c_soft_start
                    and (place /= c_gate or gate_is_opening)) then
                    assert n_changed(place) >= c_frames / 2
                        report name & ": place " & integer'image(place)
                               & " hardly changes the sound (" & integer'image(n_changed(place))
                               & " samples), so this proves little"
                        severity failure;
                end if;

            end loop;

            report name & ": ok"
                severity note;

        end procedure check_chain;

        variable places_on : std_logic_vector(c_adc to c_soft_start);

    begin

        wait until led_locked = '1';
        wait for 10 * c_frame; -- past the soft start

        places_on               := (others => '1');
        places_on(c_compressor) := '0';
        check_chain("1 all on but the compressor", places_on, '1', gate_is_opening => true);
        check_chain("2 all on, soft clip", (others => '1'), '1', gate_is_opening => true);
        check_chain("3 all on, hard clip", (others => '1'), '0', gate_is_opening => true);

        for place in c_notch to c_reverb loop

            if (place /= c_compressor) then
                places_on        := (others => '1');
                places_on(place) := '0';
                check_chain("4 all on but place " & integer'image(place), places_on, '1',
                            gate_is_opening => false);
            end if;

        end loop;

        places_on               := (others => '0');
        places_on(c_adc)        := '1';
        places_on(c_soft_start) := '1';
        check_chain("5 all off", places_on, '0', gate_is_opening => false);

        report "ALL TESTS PASSED"
            severity note;
        std.env.finish;

    end process stimulus;

end architecture sim;

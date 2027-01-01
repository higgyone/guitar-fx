-- System testbench for top: the whole design, driven only through its pins.
-- It tries the effects one at a time; top_chain_tb has them on together.
--
-- Board model:
--   clk100mhz  100 MHz oscillator; the Clocking Wizard makes the 98.304 MHz
--              system clock from it (in Vivado's simulation the real IP model)
--   reset_btn  BTN0, pressed once in the middle of the run
--   distortion_sw SW0, soft_clip_sw SW1, tremolo_sw SW2 and tone_sw SW3,
--              held for the whole run, from the generic g_mode:
--              0 (default) dry: SW0 '0'. The DAC must play the ADC's
--                samples bit-exact.
--              1 hard clip: SW0 '1', SW1 '0', drive x2.0, threshold 0.125
--                (c_drive, c_threshold, passed to top). expected_out(x):
--                x x drive (rounded and saturated as gain_stage does),
--                clipped to +/- threshold.
--              2 soft clip: SW0 '1', SW1 '1', k = 3.0 (c_soft_drive).
--                expected_out(x): the tanh table worked out here with
--                math_real (as soft_clip_stage_tb does), not from the DUT.
--              3 tremolo: SW0 '0' (dry), SW2 '1', rate 150 Hz (320 frames
--                per LFO cycle; register 0x05 tops out at 187 Hz), depth
--                0.5. The LFO phase isn't modelled, so the check is the
--                envelope: |out| between (1 - depth) x |dry| and |dry|.
--                Before the button the PC has written depth 0 (check 7),
--                so the DAC must play the dry sample exactly; the button
--                resets ctrl_regs, depth goes back to 0.5, and the second
--                stretch must dip.
--              4 tone filter: SW0 '0' (dry), SW3 '1', row 30 (1872 Hz), Q 0.707. A
--                filter has memory, so expected_out(x) can't say what one
--                sample becomes. Instead tone_model watches the filter's
--                real input inside top (s_mod_sample, via VHDL-2008
--                external names), runs the bit-exact model on it (as
--                tone_stage_tb, from the maths), checks tone_filter's
--                output bit for bit in place, and records the filtered
--                value of each ADC frame's sample; the DAC must then play
--                exactly that value.
--              5 delay: all switches '0' (dry), delay 5 samples
--                (c_delay_ms = 5/48 ms, so top's ms -> samples conversion
--                is checked too), feedback 0.75, mix 0.25. The delay has
--                no switch, so the PC turns it on: after check 7's
--                commands it writes control 0x0090 (PC control + delay;
--                the other effects off, as the switches have them).
--                delay_model watches the delay's real input inside top
--                (s_eq_sample, external names), runs a bit-exact model
--                (circular buffer, gain_stage rounding, saturating adds),
--                checks every delay_stage output in place, and records
--                each ADC frame's value. The DAC must play dry before the
--                write, the model's value after it, and dry again after
--                the button (the reset clears control: delay off). The
--                frames around the write may be either.
--              6 chorus / flanger: all switches '0' (dry), the mod delay
--                swept fast so a short run sees it move: 150 Hz (as the
--                tremolo), base 2.5 samples, depth 16 samples (c_mod_*_ms,
--                so top's ms -> UQ11.5 conversion is checked too),
--                feedback 0.5, mix 0.375. Like the delay, the PC turns it
--                on: control 0x00A0 (PC control + mod delay). chorus_model
--                watches mod_delay's real input (s_eq_sample), runs a
--                bit-exact model (triangle LFO, clamped fractional delay,
--                linear interpolation, gain_stage rounding, saturating
--                adds), checks every mod_delay output in place, and
--                records each frame's value. At the DAC: dry, then the
--                model's value, then dry after the button, as in mode 5.
--              7 reverb: all switches '0' (dry), feedback 0.84, damp 0.2,
--                mix 0.25 (top's defaults, through its x 2**15
--                conversion). The PC turns it on: control 0x00C0 (PC
--                control + reverb). reverb_model watches the reverb's real
--                input (s_time_sample: the delay and chorus are off), runs
--                a bit-exact model of all 8 combs and 4 all-passes (as
--                reverb_stage_tb), checks every reverb output in place,
--                and records each frame's value. At the DAC: dry, then the
--                model's value, then dry after the button, as in mode 5.
--                Limit: the shortest comb is 1215 samples, and this run is
--                60 frames, so the tail never arrives and the wet signal
--                is 0: the DAC hears dry x (1 - mix). This checks the
--                wiring, the mux, the mix and the register defaults; the
--                tail itself is reverb_stage_tb's job.
--              8 noise gate: all switches '0' (dry), threshold -40 dBFS and
--                fade 10 ms (c_gate_*: registers 20972 and 68, through
--                top's dBFS and ms conversions). The PC turns it on:
--                control 0x0180 (PC control + gate). gate_model watches
--                the gate's real input (s_notched_sample: the notch is
--                off, so it is i2s_rx's), runs a bit-exact model (envelope, state machine,
--                gain ramp, gain_stage rounding, as noise_gate_tb), checks
--                every noise_gate output in place, and records each
--                frame's value. At the DAC: dry, then the model's value,
--                then dry after the button, as in mode 5. The gate runs
--                from reset, so it is already opening when it's switched
--                on, and 64 samples of ramp outlast the first stretch:
--                the DAC hears the ramp. Limit: hold is 2400 samples, so
--                the gate never shuts in this run (noise_gate_tb's job).
--              9 noise gate + hard clip, 10 noise gate + soft clip: as 8,
--                with SW0 '1' (and SW1 '1' for 10), and the PC's write
--                keeps that distortion on: control 0x0181 / 0x0183. The DAC
--                plays expected_out(the model's gated value): checks that
--                the drive gain and the soft clip take the gate mux's
--                output too, not i2s_rx's.
--              11 compressor: all switches '0' (dry), threshold -40 dBFS,
--                ratio 8:1, make-up +3 dB, attack shift 5 (c_comp_*:
--                registers -6803, 57344, 510 and 5, through top's dB ->
--                log2 units and ratio
--                -> slope conversions; not top's defaults, so a missed
--                conversion shows). The PC turns it on: control 0x0280
--                (PC control + compressor). comp_model watches the
--                compressor's real input (s_gated_sample: the gate is off,
--                so it is i2s_rx's), runs a bit-exact model (as
--                compressor_tb: envelope, log2, gain curve, exp2,
--                gain_stage with the 21-bit gain), checks every compressor
--                output and its gain_reduction (the meter) in place, and
--                records each frame's value. At the DAC: dry, then the
--                model's value, then dry after the button, as in mode 5.
--                The compressor runs from reset, so its envelope is already
--                up when it's switched on.
--              12 hum notch: all switches '0' (dry). The PC turns it on:
--                control 0x0480 (PC control + hum notch). notch_model
--                watches the notch's real input (s_rx_sample: it is first
--                in the chain), runs a bit-exact model (as hum_notch_tb),
--                checks every hum_notch output in place, and that the noise
--                gate's input is the notch mux's output; records each
--                frame's value. At the DAC: dry, then the model's value,
--                then dry after the button, as in mode 5. How far the hum
--                drops is hum_notch_tb's job.
--              In every mode: the reverb settings ctrl_regs sends out equal
--              top's generics x 2**15 (27525, 6554, 8192), the gate's
--              top's dBFS and ms converted (20972, 68), and the
--              compressor's top's dB and ratio converted (-6803, 57344,
--              510) and its attack shift (5).
--              SW2 and SW3 are '0' in the other modes, so those still check
--              exact output.
--   ADC model  CS5343 on ad_mclk / ad_lrck / ad_sclk / ad_sdout: drives sdout
--              20 ns after each ad_sclk falling edge (I2S, as in i2s_rx_tb)
--   DAC model  CS4344 on da_mclk / da_lrck / da_sclk / da_sdin: reads sdin on
--              da_sclk rising edges and rebuilds both words (as in i2s_tx_tb)
--
-- soft_start's generics are made tiny (mute 6 samples, ramp 4) so the audio
-- appears after a few frames instead of 3 s.
-- The output gain (g_gain) is set to 1.0 instead of the hardware's 1/32, so
-- the DAC must play the ADC's samples exactly (check 4).
--
-- Checks:
--   1. led_locked goes high (the MMCM locked).
--   2. The DA and AD pins carry the same clocks: da_mclk = ad_mclk,
--      da_sclk = ad_sclk, da_lrck = ad_lrck, all the time after lock.
--   3. Clock ratios: mclk = 256 x fs, sclk = 64 x fs (periods measured).
--   4. Audio: DAC left = DAC right in every frame. During mute and ramp the
--      output is no bigger than the expected output; after the ramp, the
--      DAC plays expected_out(the ADC's sample from the frame before),
--      exactly (output gain 1.0), every frame.
--   5. After the button: muted again, then exact again. The button also
--      resets i2s_clocks mid-frame, so the frame it lands in and the next
--      one are not checked.
--   6. Coverage. Hard clip: frames checked must include clipped samples
--      (+threshold and -threshold) and unclipped non-zero ones. Soft clip:
--      positive and negative outputs. Tremolo: exact frames at depth 0
--      (before the button) and dipped ones (after). Tone filter: outputs that differ
--      from the dry sample, and every filter output checked in place.
--      Delay: frames at the DAC that differ from dry (the echo is in),
--      every delay output checked in place, and dry frames after the
--      button. Chorus: the same, plus the sweep really moved (several
--      whole-sample delays and non-zero fractions seen). Reverb: frames
--      that differ from dry, every reverb output checked in place, dry
--      after the button. Gate: the same, plus the model's gate opened.
--      Compressor: the same, plus the model's gain reduction went above 0.
--      Hum notch: as the reverb.
--      So each path is exercised through the real chain.
--   7. UART commands (g_uart_clks_per_bit 16), through uart, cmd_decoder
--      and ctrl_regs: soon after lock the PC model sends, back-to-back:
--      read version (0xFF) -> ACK 0x00 0x0B; read live state (0x90) -> ACK
--      + SW3 in bit 8, the effects and switches in bits 0..6 (effects =
--      switches, since the PC has not taken control); read an unknown
--      register (0xC0) -> NAK; read tremolo depth (0x84) -> ACK 0x40 0x00
--      (top's 0.5 x 2**15); read tremolo rate (0x85) -> ACK 0xCC 0xCD
--      (top's 150 Hz x 2**32 / 48 kHz / 256 = 52 428.8, rounded); write
--      tremolo depth 0 (0x04) -> ACK. The depth only matters with the
--      tremolo on (mode 3). Mode 4 only: then write tone cutoff row 33
--      (0x1D) -> ACK; the filter walks there from row 30, and the button
--      puts it back. Modes 5 and up only: then write control
--      (0x00) -> ACK: 0x0090 turns the delay on (5), 0x00A0 the mod delay
--      (6), 0x00C0 the reverb (7), 0x0180 the gate (8), 0x0181 the gate
--      + hard clip (9), 0x0183 the gate + soft clip (10), 0x0280 the
--      compressor (11), 0x0480 the hum notch (12).
--      In the other modes control is
--      never written, so the switches still decide and checks 4..6 still
--      hold. Checked before the final report.
--
-- The test pattern (test_sample) mixes a 0.9 full-scale sine with +/-
-- full scale and three small values: 2**18 and -(2**18 + 12345) (x2 stays
-- under the clip) and 2**19 (x2 lands exactly on the threshold).
--
-- Run (repo root, PowerShell), Vivado: set top_tb as the simulation top,
-- Run Behavioral Simulation (Vivado compiles the Clocking Wizard's model).
-- For the other runs, set g_mode=1 (hard), 2 (soft), 3 (tremolo), 4
-- (tone), 5 (delay), 6 (chorus), 7 (reverb), 8 (noise gate), 9 (gate +
-- hard clip), 10 (gate + soft clip), 11 (compressor) or 12 (hum notch) in
-- the simulation settings (Generics/Parameters). xsim CLI: xelab top_tb
-- -L unisim -generic_top g_mode=2 (the .bat launcher splits "x=y", so put
-- the xelab arguments in a file and pass -f file).
-- GHDL can't simulate the Clocking Wizard IP (its model is Verilog).

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

entity top_tb is
    generic (
        g_mode : natural range 0 to 12 := 0 -- 0 dry, 1 hard clip, 2 soft clip, 3 tremolo, 4 tone filter, 5 delay, 6 chorus, 7 reverb, 8 noise gate, 9 gate + hard, 10 gate + soft, 11 compressor, 12 hum notch
    );
end entity top_tb;

architecture sim of top_tb is

    constant c_clk100_period : time    := 10 ns;
    constant c_adc_dly       : time    := 20 ns;
    constant c_mute          : natural := 6;                             -- g_mute_samples for the test
    constant c_ramp_bits     : natural := 2;                             -- ramp = 4 samples
    constant c_gain          : integer := 2 ** 15;                       -- output gain 1.0 (Q3.15)
    constant c_settle        : natural := c_mute + 2 ** c_ramp_bits + 4; -- frames to reach pass-through
    constant c_press_at      : natural := 30;                            -- frame where the button is pressed
    constant c_frames        : natural := 60;                            -- frames to run
    constant c_drive         : integer := 2 ** 16;                       -- drive x2.0 (Q3.15)
    constant c_threshold     : integer := 2 ** 20;                       -- clip at 0.125 (Q0.23)
    constant c_soft_drive    : real    := 3.0;                           -- soft clip k
    constant c_trem_rate     : real    := 150.0;                         -- tremolo LFO, Hz (320 frames per cycle)
    constant c_trem_depth    : real    := 0.5;                           -- tremolo depth
    constant c_tone_row      : natural := 30;                            -- tone filter cutoff at power-up: a row of its table (not top's default, so a missed connection shows)
    constant c_tone_row_pc   : natural := 33;                            -- mode 4: the row the PC then asks for
    constant c_tone_q        : real    := 0.707;                         -- tone filter Q
    constant c_no_frame      : integer := integer'low;                   -- "no filter input in this frame"
    constant c_uart_clks     : natural := 16;                            -- g_uart_clks_per_bit for the test
    constant c_uart_bit      : time    := c_uart_clks * 10.172 ns;       -- one UART bit at s_clk 98.305 MHz
    constant c_delay_ms      : real    := 5.0 / 48.0;                    -- delay time, ms: 5 samples
    constant c_delay_d       : natural := 5;                             -- the same in samples, for the model
    constant c_delay_fb      : real    := 0.75;                          -- delay feedback
    constant c_delay_mix     : real    := 0.25;                          -- delay mix (not 0.5: a swapped dry / echo gain shows)
    constant c_delay_fb_q    : integer := 24576;                         -- 0.75 in Q.15
    constant c_delay_mix_q   : integer := 8192;                          -- 0.25 in Q.15
    constant c_mod_rate      : real    := 150.0;                         -- mod delay LFO, Hz (320 frames per cycle)
    constant c_mod_base_ms   : real    := 2.5 / 48.0;                    -- mod delay base, ms: 2.5 samples
    constant c_mod_depth_ms  : real    := 16.0 / 48.0;                   -- mod delay depth, ms: 16 samples
    constant c_mod_fb        : real    := 0.5;                           -- mod delay feedback
    constant c_mod_mix       : real    := 0.375;                         -- mod delay mix (not 0.5: a swapped dry / wet gain shows)
    constant c_mod_base_q    : natural := 80;                            -- 2.5 samples in UQ11.5, for the model
    constant c_mod_depth_q   : natural := 512;                           -- 16 samples in UQ11.5
    constant c_mod_step      : natural := 52429 * 256;                   -- 150 Hz: register 52 429 (as the tremolo's) x 256
    constant c_mod_fb_q      : integer := 16384;                         -- 0.5 in Q.15
    constant c_mod_mix_q     : integer := 12288;                         -- 0.375 in Q.15
    constant c_reverb_fb     : real    := 0.84;                          -- reverb feedback (room size)
    constant c_reverb_damp   : real    := 0.2;                           -- reverb damping
    constant c_reverb_mix    : real    := 0.25;                          -- reverb mix
    constant c_reverb_fb_q   : integer := 27525;                         -- 0.84 in Q.15
    constant c_reverb_damp_q : integer := 6554;                          -- 0.2 in Q.15
    constant c_reverb_mix_q  : integer := 8192;                          -- 0.25 in Q.15
    constant c_gate_dbfs     : real    := -40.0;                         -- gate open level, dBFS (not the default -60: a missed conversion shows)
    constant c_gate_fade_ms  : real    := 10.0;                          -- gate fade, ms (not the default 48.8)
    constant c_gate_th_q     : integer := 20972;                         -- 10 ** (-40 / 20) x 2**23 / 4 = 20971.5, rounded
    constant c_gate_fade_q   : integer := 68;                            -- 32768 / (10 ms x 48) = 68.3, rounded
    constant c_gate_attack   : natural := 6;                             -- noise_gate's design values (model/noise_gate_model.py)
    constant c_gate_release  : natural := 10;
    constant c_gate_hold     : natural := 2400;
    constant c_gate_up       : natural := 512;
    constant c_comp_th_dbfs  : real    := -40.0;                         -- compressor threshold, dBFS (not the default -24.5)
    constant c_comp_ratio    : real    := 8.0;                           -- compressor ratio (not the default 4.1)
    constant c_comp_mk_db    : real    := 3.0;                           -- compressor make-up, dB (not the default 6.9)
    constant c_comp_th_q     : integer := -6803;                         -- -40 / 6.0206 x 1024 = -6803.3, rounded (threshold_reg)
    constant c_comp_slope_q  : integer := 57344;                         -- (1 - 1/8) x 65536 (slope_reg)
    constant c_comp_mk_q     : integer := 510;                           -- 3 / 6.0206 x 1024 = 510.2, rounded (makeup_reg)
    constant c_comp_attack   : natural := 5;                             -- compressor attack shift, 0.67 ms (not top's default 6, nor ctrl_regs' 8)

    -- The reverb's comb and all-pass lengths (reverb_stage's constants).

    type t_lengths is array (natural range <>) of positive;

    constant c_comb_n : t_lengths(0 to 7) := (1215, 1293, 1390, 1476, 1548, 1623, 1695, 1760);
    constant c_ap_n   : t_lengths(0 to 3) := (605, 480, 371, 245);

    -- Test sample n: a sine, 16 frames per cycle, 0.9 of full scale, with
    -- full-scale values and small values now and then.

    function test_sample (
        n : natural
    ) return integer is
    begin

        if (n mod 13 = 5) then
            return 2 ** 23 - 1;
        elsif (n mod 13 = 11) then
            return -(2 ** 23);
        elsif (n mod 13 = 2) then
            return 2 ** 18;            -- x2 = 0.0625: under the clip
        elsif (n mod 13 = 8) then
            return -(2 ** 18 + 12345); -- x2 under the clip, odd value
        elsif (n mod 13 = 3) then
            return 2 ** 19;            -- x2 = 0.125: exactly on the threshold
        else
            return integer(round(0.9 * real(2 ** 23 - 1) * sin(2.0 * math_pi * real(n) / 16.0)));
        end if;

    end function test_sample;

    -- Soft clip table entry a (0 .. 1024), from the definition:
    -- round(tanh(k * a / 1024) / tanh(k) * (2**23 - 1)).

    function soft_entry (
        a : natural
    ) return integer is
    begin

        return integer(round(tanh(c_soft_drive * real(a) / 1024.0) / tanh(c_soft_drive)
                             * real(2 ** 23 - 1)));

    end function soft_entry;

    -- Which distortion the run has on: 0 none, 1 hard clip (modes 1, 9), 2
    -- soft clip (modes 2, 10).

    function dist_of (
        m : natural
    ) return natural is
    begin

        if (m = 1 or m = 9) then
            return 1;
        elsif (m = 2 or m = 10) then
            return 2;
        else
            return 0;
        end if;

    end function dist_of;

    constant c_dist : natural := dist_of(g_mode);

    -- What the DAC should play for ADC sample x. Dry: x itself.
    -- Soft clip: |x| = not x for x < 0; a = bits 22..13 of |x|, f = bits
    -- 12..0; linear interpolation T(a) + floor((T(a+1) - T(a)) * f / 8192),
    -- inverted back (not) for x < 0.
    -- Hard clip: x x c_drive the way gain_stage does it (Q1.23 x Q3.15 =
    -- Q4.38, add 2**14 to round, keep bits 38..15, saturate to Q1.23), then
    -- clipped to +/- c_threshold as hard_clip_stage does.

    function expected_out (
        x : integer
    ) return integer is

        variable p   : signed(41 downto 0);
        variable y   : integer;
        variable mag : signed(23 downto 0);
        variable a   : natural;
        variable f   : natural;
        variable t   : integer;

    begin

        if (c_dist = 0) then                                                       -- 4 .. 8: see the models
            return x;
        elsif (c_dist = 2) then
            if (x >= 0) then
                mag := to_signed(x, 24);
            else
                mag := not to_signed(x, 24);
            end if;
            a := to_integer(unsigned(mag(22 downto 13)));
            f := to_integer(unsigned(mag(12 downto 0)));
            t := soft_entry(a) + ((soft_entry(a + 1) - soft_entry(a)) * f) / 8192; -- gap >= 0: "/" = floor
            if (x >= 0) then
                return t;
            else
                return -t - 1;
            end if;
        end if;

        p := to_signed(x, 24) * to_signed(c_drive, 18) + to_signed(2 ** 14, 42);

        if (p(41 downto 38) = "0000" or p(41 downto 38) = "1111") then
            y := to_integer(p(38 downto 15));
        elsif (p(41) = '0') then
            y := 2 ** 23 - 1;
        else
            y := -(2 ** 23);
        end if;

        if (y > c_threshold) then
            return c_threshold;
        elsif (y < -c_threshold) then
            return -c_threshold;
        else
            return y;
        end if;

    end function expected_out;

    -- Tone filter coefficient (Cookbook low-pass / a0, Q2.16), from the
    -- maths, for tone_model.

    function tone_coeff (
        name : string;
        row  : natural
    ) return signed is

        constant hz    : real := 500.0 * 16.0 ** (real(row) / 63.0); -- 500 Hz .. 8 kHz
        constant w0    : real := 2.0 * MATH_PI * hz / 48000.0;
        constant alpha : real := sin(w0) / (2.0 * c_tone_q);
        variable v     : real;

    begin

        if (name = "b0" or name = "b2") then
            v := (1.0 - cos(w0)) / 2.0;
        elsif (name = "b1") then
            v := 1.0 - cos(w0);
        elsif (name = "a1") then
            v := -2.0 * cos(w0);
        else
            v := 1.0 - alpha;
        end if;

        return to_signed(integer(round(v / (1.0 + alpha) * 65536.0)), 18);

    end function tone_coeff;

    -- Saturate to Q1.23, as the delay's adds do.

    function sat24 (
        v : integer
    ) return integer is
    begin

        if (v > 2 ** 23 - 1) then
            return 2 ** 23 - 1;
        elsif (v < -(2 ** 23)) then
            return -(2 ** 23);
        else
            return v;
        end if;

    end function sat24;

    -- gain_stage, for delay_model: Q1.23 x Q.15 (18 bits), + 2**14, keep
    -- bits 38..15, saturate to Q1.23.

    function model_gain (
        x : integer;
        g : integer
    ) return integer is

        variable p : signed(41 downto 0);

    begin

        p := to_signed(x, 24) * to_signed(g, 18) + to_signed(2 ** 14, 42);

        if (p(41 downto 38) = "0000" or p(41 downto 38) = "1111") then
            return to_integer(p(38 downto 15));
        elsif (p(41) = '0') then
            return 2 ** 23 - 1;
        else
            return -(2 ** 23);
        end if;

    end function model_gain;

    signal clk100mhz     : std_logic := '0';
    signal reset_btn     : std_logic := '0';
    signal distortion_sw : std_logic := '0'; -- SW0: set from g_mode below
    signal soft_clip_sw  : std_logic := '0'; -- SW1: set from g_mode below
    signal tremolo_sw    : std_logic := '0'; -- SW2: set from g_mode below
    signal tone_sw       : std_logic := '0'; -- SW3: set from g_mode below
    signal ad_sdout      : std_logic := '0';
    signal led_locked    : std_logic;
    signal da_mclk       : std_logic;
    signal da_lrck       : std_logic;
    signal da_sclk       : std_logic;
    signal da_sdin       : std_logic;
    signal ad_mclk       : std_logic;
    signal ad_lrck       : std_logic;
    signal ad_sclk       : std_logic;
    signal uart_txd_in   : std_logic := '1'; -- PC -> FPGA, idles high
    signal uart_rxd_out  : std_logic;        -- FPGA -> PC

    -- UART command check (7): the commands the PC sends, and whether the
    -- replies were right.

    type t_uart_bytes is array (natural range <>) of std_logic_vector(7 downto 0);

    constant c_uart_cmds : t_uart_bytes(0 to 17) :=
    (
        x"FF",
        x"00",
        x"00", -- read 0x7F version
        x"90",
        x"00",
        x"00", -- read 0x10 live state
        x"C0",
        x"00",
        x"00", -- read 0x40: unknown
        x"84",
        x"00",
        x"00", -- read 0x04 tremolo depth
        x"85",
        x"00",
        x"00", -- read 0x05 tremolo rate
        x"04",
        x"00",
        x"00"  -- write 0x04 tremolo depth = 0
    );

    -- What the PC writes to register 0x00 (control) to turn a mode's effect on.
    -- Bit 7 is PC control. The other bits: 0 distortion, 1 soft clip, 4 delay,
    -- 5 mod delay, 6 reverb, 8 noise gate, 9 compressor, 10 hum notch.

    function control_for_mode (
        mode : natural
    ) return std_logic_vector is
    begin

        case mode is

            when 5 =>

                return x"0090"; -- delay

            when 6 =>

                return x"00A0"; -- mod delay

            when 7 =>

                return x"00C0"; -- reverb

            when 8 =>

                return x"0180"; -- noise gate

            when 9 =>

                return x"0181"; -- noise gate + hard clip

            when 10 =>

                return x"0183"; -- noise gate + soft clip

            when 11 =>

                return x"0280"; -- compressor

            when 12 =>

                return x"0480"; -- hum notch

            when others =>

                return x"0000"; -- modes 0 .. 4 use the switches: nothing is written

        end case;

    end function control_for_mode;

    signal uart_replied : boolean := false;
    signal depth0_frame : integer := integer'high; -- ADC frame when the depth-0 write was ACKed
    signal fx_on_frame  : integer := integer'high; -- modes 5 and up: ADC frame when the effect-on write was ACKed

    type t_sent is array (0 to c_frames + 2) of integer;

    signal sent      : t_sent  := (others => 0);
    signal adc_frame : integer := -1;   -- frames started by the ADC model
    signal press_at  : integer := -100; -- ADC frame in which the button was pressed

    -- Mode 4: per ADC frame, the sample that entered the tone filter in it
    -- and the model's filtered value (c_no_frame: none entered).
    signal tone_in        : t_sent  := (others => c_no_frame);
    signal tone_out       : t_sent  := (others => c_no_frame);
    signal n_tone_checked : natural := 0;     -- filter outputs checked in place
    signal tone_row_moved : boolean := false; -- the filter has reached the row the PC asked for
    signal tone_row_now   : natural := 0;     -- the row in use now

    -- Mode 5: the same for the delay.
    signal delay_in        : t_sent  := (others => c_no_frame);
    signal delay_out       : t_sent  := (others => c_no_frame);
    signal n_delay_checked : natural := 0; -- delay outputs checked in place

    -- Mode 6: the same for the mod delay, and how far its sweep moved.
    signal chorus_in        : t_sent  := (others => c_no_frame);
    signal chorus_out       : t_sent  := (others => c_no_frame);
    signal n_chorus_checked : natural := 0;            -- mod delay outputs checked in place
    signal n_chorus_frac    : natural := 0;            -- samples read with a fraction f /= 0
    signal chorus_i_min     : natural := natural'high; -- smallest whole delay i seen
    signal chorus_i_max     : natural := 0;            -- largest whole delay i seen

    -- Mode 7: the same for the reverb.
    signal reverb_in        : t_sent  := (others => c_no_frame);
    signal reverb_out       : t_sent  := (others => c_no_frame);
    signal n_reverb_checked : natural := 0; -- reverb outputs checked in place

    -- Mode 8: the same for the noise gate, and whether the model opened.
    signal gate_in        : t_sent  := (others => c_no_frame);
    signal gate_out       : t_sent  := (others => c_no_frame);
    signal n_gate_checked : natural := 0;     -- noise_gate outputs checked in place
    signal gate_opened    : boolean := false; -- the model's gate left closed

    -- Mode 11: the same for the compressor, and whether it turned down.
    signal comp_in        : t_sent  := (others => c_no_frame);
    signal comp_out       : t_sent  := (others => c_no_frame);
    signal n_comp_checked : natural := 0;     -- compressor outputs checked in place
    signal comp_reduced   : boolean := false; -- the model's gain reduction went above 0

    -- Mode 12: the same for the hum notch.
    signal notch_in        : t_sent  := (others => c_no_frame);
    signal notch_out       : t_sent  := (others => c_no_frame);
    signal n_notch_checked : natural := 0; -- hum_notch outputs checked in place

begin

    clk100mhz <= not clk100mhz after c_clk100_period / 2;

    -- The switches are held for the whole run (switching is not tested here).
    distortion_sw <= '1' when c_dist /= 0 else
                     '0';
    soft_clip_sw  <= '1' when c_dist = 2 else
                     '0';
    tremolo_sw    <= '1' when g_mode = 3 else
                     '0';
    tone_sw       <= '1' when g_mode = 4 else
                     '0';

    dut : entity work.top
        generic map (
            g_mute_samples        => c_mute,
            g_ramp_bits           => c_ramp_bits,
            g_gain                => c_gain,
            g_test_tone           => false,
            g_threshold           => c_threshold,
            g_drive_gain          => c_drive,
            g_soft_drive          => c_soft_drive,
            g_tremolo_rate_hz     => c_trem_rate,
            g_tremolo_depth       => c_trem_depth,
            g_tone_cutoff_row     => c_tone_row,
            g_tone_q              => c_tone_q,
            g_delay_ms            => c_delay_ms,
            g_delay_feedback      => c_delay_fb,
            g_delay_mix           => c_delay_mix,
            g_uart_clks_per_bit   => c_uart_clks,
            g_mod_rate_hz         => c_mod_rate,
            g_mod_base_ms         => c_mod_base_ms,
            g_mod_depth_ms        => c_mod_depth_ms,
            g_mod_feedback        => c_mod_fb,
            g_mod_mix             => c_mod_mix,
            g_reverb_feedback     => c_reverb_fb,
            g_reverb_damp         => c_reverb_damp,
            g_reverb_mix          => c_reverb_mix,
            g_gate_threshold_dbfs => c_gate_dbfs,
            g_gate_fade_ms        => c_gate_fade_ms,
            g_comp_threshold_dbfs => c_comp_th_dbfs,
            g_comp_ratio          => c_comp_ratio,
            g_comp_makeup_db      => c_comp_mk_db,
            g_comp_attack_shift   => c_comp_attack
        )
        port map (
            clk100mhz     => clk100mhz,
            reset_btn     => reset_btn,
            distortion_sw => distortion_sw,
            soft_clip_sw  => soft_clip_sw,
            tremolo_sw    => tremolo_sw,
            tone_sw       => tone_sw,
            ad_sdout      => ad_sdout,
            led_locked    => led_locked,
            da_mclk       => da_mclk,
            da_lrck       => da_lrck,
            da_sclk       => da_sclk,
            da_sdin       => da_sdin,
            ad_mclk       => ad_mclk,
            ad_lrck       => ad_lrck,
            ad_sclk       => ad_sclk,
            uart_txd_in   => uart_txd_in,
            uart_rxd_out  => uart_rxd_out
        );

    -- 7. UART commands: the PC sends five reads and a write (two in modes 5 and up)
    -- back-to-back on
    -- uart_txd_in soon after lock (well before the button at frame
    -- c_press_at); the replies on uart_rxd_out are checked in uart_pc_rx.
    uart_pc_tx : process is

        variable control : std_logic_vector(15 downto 0);

        -- Send one byte as the PC would: start bit, 8 data bits, stop bit.

        procedure send_byte (
            value : std_logic_vector(7 downto 0)
        ) is
        begin

            uart_txd_in <= '0';  -- start bit
            wait for c_uart_bit;

            for i in 0 to 7 loop -- LSB first

                uart_txd_in <= value(i);
                wait for c_uart_bit;

            end loop;

            uart_txd_in <= '1';  -- stop bit
            wait for c_uart_bit;

        end procedure send_byte;

    begin

        wait until led_locked = '1';
        wait for 5 us;                                                  -- s_reset released after lock

        -- Every mode: the same commands.
        for n in c_uart_cmds'range loop

            send_byte(c_uart_cmds(n));

        end loop;

        -- Mode 4: then move the tone filter's cutoff.
        if (g_mode = 4) then
            send_byte(x"1D");                                           -- write register 0x1D
            send_byte(x"00");
            send_byte(std_logic_vector(to_unsigned(c_tone_row_pc, 8)));
        end if;

        -- Modes 5 and up: then turn the mode's effect on.
        if (g_mode >= 5) then
            control := control_for_mode(g_mode);
            send_byte(x"00");                                           -- write register 0x00
            send_byte(control(15 downto 8));
            send_byte(control(7 downto 0));
        end if;

        wait;

    end process uart_pc_tx;

    uart_pc_rx : process is

        variable b      : std_logic_vector(7 downto 0);
        variable live   : std_logic_vector(7 downto 0);
        variable expect : t_uart_bytes(0 to 14);

    begin

        wait until led_locked = '1';

        -- Live state with the switches in charge: effects = switches (bits
        -- 0..3), switches again in bits 4..6 and 8, PC control (bit 7) off.
        live   :=
        (
            0 => distortion_sw,
            1 => soft_clip_sw,
            2 => tremolo_sw,
            3 => tone_sw,
            4 => distortion_sw,
            5 => soft_clip_sw,
            6 => tremolo_sw,
            others => '0'
        );
        expect :=
        (
            x"06",
            x"00",
            x"0B",                                                                                -- version: ACK, 11
            x"06",
            "0000000" & tone_sw,
            live,                                                                                 -- live: ACK, value
            x"15",                                                                                -- unknown: NAK
            x"06",
            x"40",
            x"00",                                                                                -- depth: ACK, 0.5
            x"06",
            x"CC",
            x"CD",                                                                                -- rate: ACK, 150 Hz
            x"06",                                                                                -- write depth 0: ACK
            x"06"
        );                                                                                        -- modes 5 .. 8: write control: ACK

        for n in expect'range loop

            exit when n = 14 and g_mode < 4;

            wait until uart_rxd_out = '0';                                                        -- start bit
            wait for c_uart_bit / 2;
            assert uart_rxd_out = '0'
                report "UART: bad start bit"
                severity failure;

            for i in 0 to 7 loop

                wait for c_uart_bit;
                b(i) := uart_rxd_out;

            end loop;

            wait for c_uart_bit;
            assert uart_rxd_out = '1'
                report "UART: framing error"
                severity failure;
            assert b = expect(n)
                report "UART: reply byte " & integer'image(n) & " is 0x" & to_hstring(b)
                       & ", expected 0x" & to_hstring(expect(n))
                severity failure;

            if (n = 13) then
                depth0_frame <= adc_frame;                                                        -- depth 0 from here
            elsif (n = 14) then
                fx_on_frame <= adc_frame;                                                         -- delay / mod delay / reverb / gate on from about here
            end if;

        end loop;

        report "UART: version, live state, NAK, tremolo depth / rate and write replies all right"
            severity note;
        uart_replied <= true;
        wait;

    end process uart_pc_rx;

    -- Mode 4: the tone filter model, on top's own clock and reset, fed with
    -- the filter's real input (VHDL-2008 external names into the DUT).
    -- Direct Form I: five products summed at 45 bits, + 2**15, >> 16,
    -- clipped to Q1.23; the state holds the clipped outputs. Checks every
    -- tone_filter output in place, and records each frame's in / out for
    -- the DAC check.
    tone_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias f_in      is << signal .top_tb.dut.s_mod_sample : signed(23 downto 0) >>;
        alias f_in_vld  is << signal .top_tb.dut.s_mod_sample_valid : std_logic >>;
        alias f_out     is << signal .top_tb.dut.s_lowpass_sample : signed(23 downto 0) >>;
        alias f_out_vld is << signal .top_tb.dut.s_lowpass_sample_valid : std_logic >>;
        alias row_asked is << signal .top_tb.dut.s_tone_cutoff_row : natural range 0 to 63 >>;

        variable row   : natural := c_tone_row;            -- the row in use
        variable count : natural := 0;                     -- samples since the last step

        variable x1        : signed(23 downto 0) := (others => '0');
        variable x2        : signed(23 downto 0) := (others => '0');
        variable y1        : signed(23 downto 0) := (others => '0');
        variable y2        : signed(23 downto 0) := (others => '0');
        variable acc       : signed(44 downto 0);
        variable r         : signed(44 downto 0);
        variable y         : signed(23 downto 0);
        variable pending   : boolean             := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural             := 0;

    begin

        if (g_mode /= 4) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- The filter's output, against the model.
            if (f_out_vld = '1') then
                assert pending
                    report "tone_filter: output with no input to match"
                    severity failure;
                assert to_integer(f_out) = pending_y
                    report "tone_filter output " & integer'image(to_integer(f_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending        := false;
                n              := n + 1;
                n_tone_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                x1      := (others => '0');
                x2      := (others => '0');
                y1      := (others => '0');
                y2      := (others => '0');
                pending := false;
                row     := row_asked;
                count   := 0;
            elsif (f_in_vld = '1') then
                acc := resize(tone_coeff("b0", row) * f_in, 45) + resize(tone_coeff("b1", row) * x1, 45)
                       + resize(tone_coeff("b2", row) * x2, 45) - resize(tone_coeff("a1", row) * y1, 45)
                       - resize(tone_coeff("a2", row) * y2, 45);
                r   := shift_right(acc + 2 ** 15, 16);
                if (r > 2 ** 23 - 1) then
                    y := to_signed(2 ** 23 - 1, 24);
                elsif (r < -(2 ** 23)) then
                    y := to_signed(-(2 ** 23), 24);
                else
                    y := resize(r, 24);
                end if;
                x2        := x1;
                x1        := f_in;
                y2        := y1;
                y1        := y;
                pending   := true;
                pending_y := to_integer(y);
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    tone_in(adc_frame)  <= to_integer(f_in);
                    tone_out(adc_frame) <= to_integer(y);
                end if;

                -- Every 4th sample: one row nearer the one asked for.
                count := count + 1;
                if (count = 4) then
                    count := 0;
                    if (row < row_asked) then
                        row := row + 1;
                    elsif (row > row_asked) then
                        row := row - 1;
                    end if;
                end if;
                if (row = c_tone_row_pc) then
                    tone_row_moved <= true;
                end if;
                tone_row_now <= row;
            end if;

        end loop;

    end process tone_model;

    -- Mode 5: the delay model, on top's own clock and reset, fed with the
    -- delay's real input (the chorus mux's output: the mod delay is off). Per sample: echo = buffer[ptr - D]; write
    -- buffer[ptr] = sat(in + echo x feedback); out = sat(in x (1 - mix) +
    -- echo x mix); ptr + 1 (wraps at 2**15). Reset sets ptr to 0 and keeps
    -- the buffer, as delay_stage does. Checks every delay output in place,
    -- and records each frame's in / out for the DAC check.
    delay_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias d_in      is << signal .top_tb.dut.s_chorus_sample : signed(23 downto 0) >>;
        alias d_in_vld  is << signal .top_tb.dut.s_chorus_sample_valid : std_logic >>;
        alias d_out     is << signal .top_tb.dut.s_delay_sample : signed(23 downto 0) >>;
        alias d_out_vld is << signal .top_tb.dut.s_delay_sample_valid : std_logic >>;

        type t_buf is array (0 to 2 ** 15 - 1) of integer;

        variable buf       : t_buf   := (others => 0);
        variable ptr       : natural := 0;
        variable x         : integer;
        variable echo      : integer;
        variable y         : integer;
        variable pending   : boolean := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural := 0;

    begin

        if (g_mode /= 5) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- The delay's output, against the model.
            if (d_out_vld = '1') then
                assert pending
                    report "delay: output with no input to match"
                    severity failure;
                assert to_integer(d_out) = pending_y
                    report "delay output " & integer'image(to_integer(d_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending         := false;
                n               := n + 1;
                n_delay_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                ptr     := 0;
                pending := false;
            elsif (d_in_vld = '1') then
                x         := to_integer(d_in);
                echo      := buf((ptr - c_delay_d) mod 2 ** 15);
                y         := sat24(model_gain(x, 32768 - c_delay_mix_q) + model_gain(echo, c_delay_mix_q));
                buf(ptr)  := sat24(x + model_gain(echo, c_delay_fb_q));
                ptr       := (ptr + 1) mod 2 ** 15;
                pending   := true;
                pending_y := y;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    delay_in(adc_frame)  <= x;
                    delay_out(adc_frame) <= y;
                end if;
            end if;

        end loop;

    end process delay_model;

    -- Mode 6: the mod delay model, on top's own clock and reset, fed with
    -- mod_delay's real input. Per sample, as mod_delay_stage does it:
    --   u    = phase bits 30..15, inverted while bit 31 is '1' (the triangle)
    --   D    = base x 256 + (depth x u) / 256, UQ11.13, clamped to 1 sample
    --          .. 2047 - 1/8192; i = D / 8192, f = D mod 8192
    --   a    = buf[ptr - i], b = buf[ptr - i - 1] (wrapping at 2048)
    --   wet  = a + floor((b - a) x f / 8192)
    --   write buf[ptr] = sat(in + wet x feedback)
    --   out  = sat(in x (1 - mix) + wet x mix)
    --   then ptr + 1 and phase + step.
    -- The products go through model_gain (gain_stage's rounding). Reset sets
    -- ptr and the phase to 0 and keeps the buffer, as mod_delay_stage does.
    -- Checks every mod_delay output in place, and records each frame's
    -- in / out for the DAC check.
    chorus_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias m_in      is << signal .top_tb.dut.s_eq_sample : signed(23 downto 0) >>;
        alias m_in_vld  is << signal .top_tb.dut.s_eq_sample_valid : std_logic >>;
        alias m_out     is << signal .top_tb.dut.s_mod_delay_sample : signed(23 downto 0) >>;
        alias m_out_vld is << signal .top_tb.dut.s_mod_delay_sample_valid : std_logic >>;

        type t_mbuf is array (0 to 2047) of integer;

        variable buf       : t_mbuf                := (others => 0);
        variable ptr       : natural               := 0;
        variable phase     : unsigned(31 downto 0) := (others => '0');
        variable u         : unsigned(15 downto 0);
        variable d         : unsigned(24 downto 0);
        variable i         : natural;
        variable f         : natural;
        variable x         : integer;
        variable a         : integer;
        variable b         : integer;
        variable prod      : signed(38 downto 0);
        variable wet       : integer;
        variable y         : integer;
        variable pending   : boolean               := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural               := 0;
        variable n_frac    : natural               := 0;

    begin

        if (g_mode /= 6) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- mod_delay's output, against the model.
            if (m_out_vld = '1') then
                assert pending
                    report "mod_delay: output with no input to match"
                    severity failure;
                assert to_integer(m_out) = pending_y
                    report "mod_delay output " & integer'image(to_integer(m_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending          := false;
                n                := n + 1;
                n_chorus_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                ptr     := 0;
                phase   := (others => '0');
                pending := false;
            elsif (m_in_vld = '1') then
                x := to_integer(m_in);
                -- the delay, from the phase before this sample's step
                if (phase(31) = '0') then
                    u := phase(30 downto 15);
                else
                    u := not phase(30 downto 15);
                end if;
                d := resize(to_unsigned(c_mod_base_q, 16) & x"00", 25)
                     + resize(shift_right(to_unsigned(c_mod_depth_q, 16) * u, 8), 25);
                if (d > 16#FFDFFF#) then
                    d := to_unsigned(16#FFDFFF#, 25);
                elsif (d < 8192) then
                    d := to_unsigned(8192, 25);
                end if;
                i := to_integer(d(23 downto 13));
                f := to_integer(d(12 downto 0));
                -- the two neighbours, and the interpolation
                a    := buf((ptr - i) mod 2048);
                b    := buf((ptr - i - 1) mod 2048);
                prod := to_signed(b - a, 25) * to_signed(f, 14);
                wet  := a + to_integer(resize(shift_right(prod, 13), 26));
                -- the output, the write, the next sample
                y        := sat24(model_gain(x, 32768 - c_mod_mix_q) + model_gain(wet, c_mod_mix_q));
                buf(ptr) := sat24(x + model_gain(wet, c_mod_fb_q));
                ptr      := (ptr + 1) mod 2048;
                phase    := phase + to_unsigned(c_mod_step, 32);
                -- coverage: how far the sweep moved
                if (f /= 0) then
                    n_frac        := n_frac + 1;
                    n_chorus_frac <= n_frac;
                end if;
                if (i < chorus_i_min) then
                    chorus_i_min <= i;
                end if;
                if (i > chorus_i_max) then
                    chorus_i_max <= i;
                end if;
                pending   := true;
                pending_y := y;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    chorus_in(adc_frame)  <= x;
                    chorus_out(adc_frame) <= y;
                end if;
            end if;

        end loop;

    end process chorus_model;

    -- Every mode: the reverb settings ctrl_regs sends out are top's
    -- generics x 2**15 (checks top's conversion and ctrl_regs' defaults).
    -- Mode 7: the reverb model, on top's own clock and reset, fed with the
    -- reverb's real input (the delay mux's output: the delay and chorus are
    -- off). Per sample, as reverb_fixed / reverb_stage_tb do it:
    --   in    = x >> 6 (floor)
    --   comb c: o = buf[ptr - N]; store = sat(o x (1 - damp) + store x damp);
    --           buf[ptr] = sat(in + store x feedback); ptr + 1 (wraps 2048)
    --   w     = sat(sum of the 8 o's)
    --   all-pass a: b = buf[ptr - N]; buf[ptr] = sat(w + b >> 1);
    --               ptr + 1 (wraps 1024); w = sat(b - w)
    --   out   = sat(x x (1 - mix) + w x mix)
    -- The products go through model_gain (gain_stage's rounding). Reset sets
    -- the pointers and stores to 0 and keeps the buffers, as the blocks do.
    -- A sample caught by the button's reset may come out or not, so a
    -- pending output isn't cleared there: if it comes out, it must still
    -- match. Checks every reverb output in place, and records each frame's
    -- in / out for the DAC check.
    reverb_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias r_in      is << signal .top_tb.dut.s_time_sample : signed(23 downto 0) >>;
        alias r_in_vld  is << signal .top_tb.dut.s_time_sample_valid : std_logic >>;
        alias r_out     is << signal .top_tb.dut.s_reverb_sample : signed(23 downto 0) >>;
        alias r_out_vld is << signal .top_tb.dut.s_reverb_sample_valid : std_logic >>;
        alias r_fb      is << signal .top_tb.dut.s_reverb_feedback : signed(17 downto 0) >>;
        alias r_damp    is << signal .top_tb.dut.s_reverb_damp : signed(17 downto 0) >>;
        alias r_mix     is << signal .top_tb.dut.s_reverb_mix : signed(17 downto 0) >>;

        type t_cbuf is array (0 to 2047) of integer;

        type t_cbufs is array (0 to 7) of t_cbuf;

        type t_abuf is array (0 to 1023) of integer;

        type t_abufs is array (0 to 3) of t_abuf;

        type t_ints is array (natural range <>) of integer;

        variable cbuf      : t_cbufs        := (others => (others => 0));
        variable abuf      : t_abufs        := (others => (others => 0));
        variable cptr      : t_ints(0 to 7) := (others => 0);
        variable store     : t_ints(0 to 7) := (others => 0);
        variable aptr      : t_ints(0 to 3) := (others => 0);
        variable x         : integer;
        variable inp       : integer;
        variable o         : integer;
        variable sum       : integer;
        variable w         : integer;
        variable b         : integer;
        variable y         : integer;
        variable pending   : boolean        := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural        := 0;

    begin

        -- Every mode: the settings, once top is out of reset.
        wait until led_locked = '1';
        wait until rising_edge(s_clk) and s_reset = '0';
        assert to_integer(r_fb) = c_reverb_fb_q and to_integer(r_damp) = c_reverb_damp_q
               and to_integer(r_mix) = c_reverb_mix_q
            report "reverb settings from ctrl_regs: feedback " & integer'image(to_integer(r_fb))
                   & ", damp " & integer'image(to_integer(r_damp)) & ", mix "
                   & integer'image(to_integer(r_mix)) & "; expected "
                   & integer'image(c_reverb_fb_q) & ", " & integer'image(c_reverb_damp_q) & ", "
                   & integer'image(c_reverb_mix_q)
            severity failure;

        if (g_mode /= 7) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- The reverb's output, against the model.
            if (r_out_vld = '1') then
                assert pending
                    report "reverb: output with no input to match"
                    severity failure;
                assert to_integer(r_out) = pending_y
                    report "reverb output " & integer'image(to_integer(r_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending          := false;
                n                := n + 1;
                n_reverb_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                cptr  := (others => 0);
                store := (others => 0);
                aptr  := (others => 0);
            elsif (r_in_vld = '1') then
                x   := to_integer(r_in);
                inp := (x - x mod 64) / 64;                                                                -- x >> 6, floor (mod is never negative here)
                sum := 0;

                for c in 0 to 7 loop

                    o                := cbuf(c)((cptr(c) - c_comb_n(c)) mod 2048);
                    sum              := sum + o;
                    store(c)         := sat24(model_gain(o, 32768 - c_reverb_damp_q)
                                              + model_gain(store(c), c_reverb_damp_q));
                    cbuf(c)(cptr(c)) := sat24(inp + model_gain(store(c), c_reverb_fb_q));
                    cptr(c)          := (cptr(c) + 1) mod 2048;

                end loop;

                w := sat24(sum);

                for a in 0 to 3 loop

                    b                := abuf(a)((aptr(a) - c_ap_n(a)) mod 1024);
                    abuf(a)(aptr(a)) := sat24(w + (b - b mod 2) / 2);                                      -- b >> 1, floor
                    aptr(a)          := (aptr(a) + 1) mod 1024;
                    w                := sat24(b - w);

                end loop;

                y         := sat24(model_gain(x, 32768 - c_reverb_mix_q) + model_gain(w, c_reverb_mix_q));
                pending   := true;
                pending_y := y;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    reverb_in(adc_frame)  <= x;
                    reverb_out(adc_frame) <= y;
                end if;
            end if;

        end loop;

    end process reverb_model;

    -- Every mode: the gate settings ctrl_regs sends out are top's dBFS and
    -- ms generics converted (checks top's maths and the wiring).
    -- Mode 8: the gate model, on top's own clock and reset, fed with the
    -- gate's real input (the notch mux's output). Per sample, as gate_fixed in
    -- model/noise_gate_model.py and noise_gate_tb:
    --   a = |x|; env += (a - env) >> 6 if a > env, else >> 10 (floor)
    --   closed -> open: env > open (= threshold x 4)
    --   open -> hold: env < close (= open / 2), count = 0
    --   hold -> open: env > open (first); hold -> closed: count = 2399,
    --     else count + 1
    --   g = min(g + 512, 32768) unless closed, else max(g - fade, 0)
    --   out = gain_stage(x, g) (model_gain)
    -- Reset: everything back to 0 (shut). Checks every noise_gate output in
    -- place (as reverb_model: a sample caught by the button's reset may
    -- come out or not), and records each frame's in / out for the DAC.
    gate_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias g_in      is << signal .top_tb.dut.s_notched_sample : signed(23 downto 0) >>;
        alias g_in_vld  is << signal .top_tb.dut.s_notched_sample_valid : std_logic >>;
        alias g_out     is << signal .top_tb.dut.s_gate_sample : signed(23 downto 0) >>;
        alias g_out_vld is << signal .top_tb.dut.s_gate_sample_valid : std_logic >>;
        alias g_th      is << signal .top_tb.dut.s_gate_threshold : unsigned(15 downto 0) >>;
        alias g_fade    is << signal .top_tb.dut.s_gate_fade : unsigned(15 downto 0) >>;

        type t_gate is (m_closed, m_open, m_hold);

        variable state     : t_gate  := m_closed;
        variable env       : integer := 0;
        variable count     : integer := 0;
        variable g         : integer := 0;
        variable x         : integer;
        variable a         : integer;
        variable y         : integer;
        variable pending   : boolean := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural := 0;

        -- x / 2**n rounded down, as Python's >> (mod is never negative).

        function floor_div (
            v : integer;
            k : natural
        ) return integer is
        begin

            return (v - v mod 2 ** k) / 2 ** k;

        end function floor_div;

    begin

        -- Every mode: the settings, once top is out of reset.
        wait until led_locked = '1';
        wait until rising_edge(s_clk) and s_reset = '0';
        assert to_integer(g_th) = c_gate_th_q and to_integer(g_fade) = c_gate_fade_q
            report "gate settings from ctrl_regs: threshold " & integer'image(to_integer(g_th))
                   & ", fade " & integer'image(to_integer(g_fade)) & "; expected "
                   & integer'image(c_gate_th_q) & ", " & integer'image(c_gate_fade_q)
            severity failure;

        if (g_mode < 8 or g_mode > 10) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- The gate's output, against the model.
            if (g_out_vld = '1') then
                assert pending
                    report "gate: output with no input to match"
                    severity failure;
                assert to_integer(g_out) = pending_y
                    report "gate output " & integer'image(to_integer(g_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending        := false;
                n              := n + 1;
                n_gate_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                state := m_closed;
                env   := 0;
                count := 0;
                g     := 0;
            elsif (g_in_vld = '1') then
                x := to_integer(g_in);
                a := abs x;

                if (a > env) then
                    env := env + floor_div(a - env, c_gate_attack);
                else
                    env := env + floor_div(a - env, c_gate_release);
                end if;

                case state is

                    when m_closed =>

                        if (env > c_gate_th_q * 4) then
                            state       := m_open;
                            gate_opened <= true;
                        end if;

                    when m_open =>

                        if (env < c_gate_th_q * 2) then
                            state := m_hold;
                            count := 0;
                        end if;

                    when m_hold =>

                        if (env > c_gate_th_q * 4) then
                            state := m_open;
                        elsif (count = c_gate_hold - 1) then
                            state := m_closed;
                        else
                            count := count + 1;
                        end if;

                end case;

                if (state = m_closed) then
                    g := maximum(g - c_gate_fade_q, 0);
                else
                    g := minimum(g + c_gate_up, 32768);
                end if;

                y         := model_gain(x, g);
                pending   := true;
                pending_y := y;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    gate_in(adc_frame)  <= x;
                    gate_out(adc_frame) <= y;
                end if;
            end if;

        end loop;

    end process gate_model;

    -- Every mode: the compressor settings ctrl_regs sends out are top's dB
    -- and ratio generics converted (checks top's maths and the wiring).
    -- Mode 11: the compressor model, on top's own clock and reset, fed with
    -- the compressor's real input (the gate mux's output). Per sample, as
    -- comp_fixed in model/compressor_model.py and compressor_tb:
    --   a = |x| << 8; env += (a - env) >> c_comp_attack if a > env, else
    --     >> 13 (floor)
    --   level = log2 of env >> 8: (p - 23) x 1024 + LOG2_TABLE(i), p the
    --     leading 1, i the 6 bits below it; -23 x 1024 if 0
    --   over = max(level - threshold, 0); red = (over x slope) >> 16
    --   g = exp2(makeup - red): w = floor(v / 1024), m = EXP2_TABLE(bits
    --     9 .. 4), m << w or m >> -w
    --   out = gain_stage(x, g) with the 21-bit gain
    -- Reset: env back to 0. Checks every compressor output and its
    -- gain_reduction in place (as gate_model: a sample caught by the
    -- button's reset may come out or not), and records each frame's in /
    -- out for the DAC.
    comp_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias c_in      is << signal .top_tb.dut.s_gated_sample : signed(23 downto 0) >>;
        alias c_in_vld  is << signal .top_tb.dut.s_gated_sample_valid : std_logic >>;
        alias c_out     is << signal .top_tb.dut.s_comp_sample : signed(23 downto 0) >>;
        alias c_out_vld is << signal .top_tb.dut.s_comp_sample_valid : std_logic >>;
        alias c_red     is << signal .top_tb.dut.s_comp_gain_reduction : unsigned(15 downto 0) >>;
        alias c_th      is << signal .top_tb.dut.s_comp_threshold : signed(15 downto 0) >>;
        alias c_slope   is << signal .top_tb.dut.s_comp_slope : unsigned(15 downto 0) >>;
        alias c_mk      is << signal .top_tb.dut.s_comp_makeup : unsigned(11 downto 0) >>;
        alias c_att     is << signal .top_tb.dut.s_comp_attack : unsigned(3 downto 0) >>;

        type t_table is array (0 to 63) of integer;

        variable log2_tab  : t_table;
        variable exp2_tab  : t_table;
        variable env       : signed(33 downto 0) := (others => '0'); -- Q1.23 + 8 fraction bits
        variable a         : signed(33 downto 0);
        variable d         : signed(33 downto 0);
        variable x         : integer;
        variable e         : natural;
        variable p         : natural;
        variable level     : integer;
        variable over      : integer;
        variable red       : integer;
        variable v         : integer;
        variable w         : integer;
        variable gain      : integer;
        variable prod      : signed(44 downto 0);
        variable y         : integer;
        variable pending   : boolean             := false;           -- an output is due
        variable pending_y : integer;
        variable pending_r : integer;
        variable n         : natural             := 0;

        -- d >> k rounded down, as Python's >> ("/" on signed rounds towards 0).

        function floor_shift (
            dd : signed(33 downto 0);
            k  : natural
        ) return signed is

            constant c_div : signed(33 downto 0) := to_signed(2 ** k, 34);
            variable q     : signed(33 downto 0);

        begin

            q := dd / c_div;

            if (dd < 0 and (dd rem c_div) /= 0) then
                q := q - 1;
            end if;

            return q;

        end function floor_shift;

    begin

        -- The tables, from their definitions (as compressor_tb).
        for i in 0 to 63 loop

            log2_tab(i) := integer(round(log2(1.0 + (real(i) + 0.5) / 64.0) * 1024.0));
            exp2_tab(i) := integer(round(2.0 ** ((real(i) + 0.5) / 64.0) * 32768.0));

        end loop;

        -- Every mode: the settings, once top is out of reset.
        wait until led_locked = '1';
        wait until rising_edge(s_clk) and s_reset = '0';
        assert to_integer(c_th) = c_comp_th_q and to_integer(c_slope) = c_comp_slope_q
               and to_integer(c_mk) = c_comp_mk_q and to_integer(c_att) = c_comp_attack
            report "compressor settings from ctrl_regs: threshold " & integer'image(to_integer(c_th))
                   & ", slope " & integer'image(to_integer(c_slope)) & ", make-up "
                   & integer'image(to_integer(c_mk)) & ", attack " & integer'image(to_integer(c_att))
                   & "; expected " & integer'image(c_comp_th_q) & ", " & integer'image(c_comp_slope_q)
                   & ", " & integer'image(c_comp_mk_q) & ", " & integer'image(c_comp_attack)
            severity failure;

        if (g_mode /= 11) then
            wait;
        end if;

        loop

            wait until rising_edge(s_clk);

            -- The compressor's output and meter, against the model.
            if (c_out_vld = '1') then
                assert pending
                    report "compressor: output with no input to match"
                    severity failure;
                assert to_integer(c_out) = pending_y
                    report "compressor output " & integer'image(to_integer(c_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                assert to_integer(c_red) = pending_r
                    report "compressor gain_reduction " & integer'image(to_integer(c_red))
                           & ", model " & integer'image(pending_r)
                    severity failure;
                pending        := false;
                n              := n + 1;
                n_comp_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                env := (others => '0');
            elsif (c_in_vld = '1') then
                x := to_integer(c_in);

                -- 1-2. the envelope
                a := shift_left(to_signed(abs x, 34), 8);
                d := a - env;

                if (a > env) then
                    env := env + floor_shift(d, c_comp_attack);
                else
                    env := env + floor_shift(d, 13);
                end if;

                -- 3. the level (env >= 0, so "/" is the floor)
                e := to_integer(env / to_signed(256, 34));

                if (e = 0) then
                    level := -23 * 1024;
                else
                    p := 0;

                    for b in 23 downto 0 loop

                        if (e >= 2 ** b) then
                            p := b;
                            exit;
                        end if;

                    end loop;

                    level := (p - 23) * 1024 + log2_tab(((e * 64) / 2 ** p) mod 64);
                end if;

                -- 4. the curve
                over := maximum(level - c_comp_th_q, 0);
                red  := to_integer((to_unsigned(over, 17) * to_unsigned(c_comp_slope_q, 16))
                                   / to_unsigned(65536, 33));
                if (red > 0) then
                    comp_reduced <= true;
                end if;

                -- 5. exp2 and the gain (21 bits), as gain_stage
                v := c_comp_mk_q - red;
                w := (v - v mod 1024) / 1024;

                if (w >= 0) then
                    gain := exp2_tab((v mod 1024) / 16) * 2 ** w;
                elsif (-w > 20) then
                    gain := 0;
                else
                    gain := exp2_tab((v mod 1024) / 16) / 2 ** (-w);
                end if;

                prod := to_signed(x, 24) * to_signed(gain, 21) + to_signed(2 ** 14, 45);
                prod := shift_right(prod, 15);

                if (prod > 2 ** 23 - 1) then
                    y := 2 ** 23 - 1;
                elsif (prod < -(2 ** 23)) then
                    y := -(2 ** 23);
                else
                    y := to_integer(prod);
                end if;

                pending   := true;
                pending_y := y;
                pending_r := red;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    comp_in(adc_frame)  <= x;
                    comp_out(adc_frame) <= y;
                end if;
            end if;

        end loop;

    end process comp_model;

    -- Mode 12: the hum notch model, on top's own clock and reset, fed with
    -- the notch's real input (as hum_notch_tb, from the maths: five products
    -- per notch, Q2.23 coefficients, Q3.35 history). Checks every hum_notch
    -- output in place, that the noise gate takes the notch mux's output, and
    -- records each frame's in / out for the DAC check.
    notch_model : process is

        alias s_clk     is << signal .top_tb.dut.s_clk : std_logic >>;
        alias s_reset   is << signal .top_tb.dut.s_reset : std_logic >>;
        alias h_in      is << signal .top_tb.dut.s_rx_sample : signed(23 downto 0) >>;
        alias h_in_vld  is << signal .top_tb.dut.s_rx_sample_valid : std_logic >>;
        alias h_out     is << signal .top_tb.dut.s_notch_sample : signed(23 downto 0) >>;
        alias h_out_vld is << signal .top_tb.dut.s_notch_sample_valid : std_logic >>;
        alias h_mux     is << signal .top_tb.dut.s_notched_sample : signed(23 downto 0) >>;
        alias g_in      is << signal .top_tb.dut.noise_gate.sample_in : signed(23 downto 0) >>;

        type t_history is array (0 to 2) of signed(37 downto 0);

        type t_coeffs is array (0 to 2) of signed(24 downto 0);

        variable b0        : t_coeffs;           -- = b2
        variable a1        : t_coeffs;           -- = b1
        variable a2        : t_coeffs;
        variable w0        : real;
        variable alpha     : real;
        variable x1        : t_history := (others => (others => '0'));
        variable x2        : t_history := (others => (others => '0'));
        variable y1        : t_history := (others => (others => '0'));
        variable y2        : t_history := (others => (others => '0'));
        variable x         : signed(37 downto 0);
        variable y         : signed(37 downto 0);
        variable acc       : signed(66 downto 0);
        variable pending   : boolean   := false; -- an output is due
        variable pending_y : integer;
        variable n         : natural   := 0;

    begin

        if (g_mode /= 12) then
            wait;
        end if;

        -- Cookbook notch / a0: 50, 100, 150 Hz, 5 Hz wide.
        for i in 0 to 2 loop

            w0    := 2.0 * MATH_PI * 50.0 * real(i + 1) / 48000.0;
            alpha := sin(w0) * 5.0 / (100.0 * real(i + 1));
            b0(i) := to_signed(integer(round(2.0 ** 23 / (1.0 + alpha))), 25);
            a1(i) := to_signed(integer(round(-2.0 * cos(w0) / (1.0 + alpha) * 2.0 ** 23)), 25);
            a2(i) := to_signed(2 * to_integer(b0(i)) - 2 ** 23, 25);

        end loop;

        wait until led_locked = '1';

        loop

            wait until rising_edge(s_clk);

            assert g_in = h_mux
                report "noise_gate's input is not the notch mux's output"
                severity failure;

            -- The notch's output, against the model.
            if (h_out_vld = '1') then
                assert pending
                    report "hum_notch: output with no input to match"
                    severity failure;
                assert to_integer(h_out) = pending_y
                    report "hum_notch output " & integer'image(to_integer(h_out)) & ", model "
                           & integer'image(pending_y)
                    severity failure;
                pending         := false;
                n               := n + 1;
                n_notch_checked <= n;
            end if;

            -- The model steps on this edge, like the DUT.
            if (s_reset = '1') then
                x1      := (others => (others => '0'));
                x2      := (others => (others => '0'));
                y1      := (others => (others => '0'));
                y2      := (others => (others => '0'));
                pending := false;
            elsif (h_in_vld = '1') then
                x := shift_left(resize(h_in, 38), 12);

                for i in 0 to 2 loop

                    acc   := resize(b0(i) * x, 67) + a1(i) * x1(i) + b0(i) * x2(i)
                             - a1(i) * y1(i) - a2(i) * y2(i);
                    y     := resize(shift_right(acc + 2 ** 22, 23), 38);
                    x2(i) := x1(i);
                    x1(i) := x;
                    y2(i) := y1(i);
                    y1(i) := y;
                    -- Into the next notch.
                    x := y;

                end loop;

                x := shift_right(x + 2 ** 11, 12);

                if (x > 2 ** 23 - 1) then
                    pending_y := 2 ** 23 - 1;
                elsif (x < -(2 ** 23)) then
                    pending_y := -(2 ** 23);
                else
                    pending_y := to_integer(x);
                end if;

                pending := true;
                if (adc_frame >= 0 and adc_frame <= c_frames + 2) then
                    notch_in(adc_frame)  <= to_integer(h_in);
                    notch_out(adc_frame) <= pending_y;
                end if;
            end if;

        end loop;

    end process notch_model;

    -- 1. The MMCM must lock; the button is pressed at frame c_press_at.
    board : process is
    begin

        wait until led_locked = '1' for 1 ms;
        assert led_locked = '1'
            report "led_locked never went high (Clocking Wizard did not lock)"
            severity failure;
        report "MMCM locked at " & time'image(now)
            severity note;

        wait until adc_frame = c_press_at;
        wait for 3 us;
        report "pressing reset_btn"
            severity note;
        press_at  <= adc_frame;
        reset_btn <= '1';
        wait for 1 us;
        reset_btn <= '0';
        wait;

    end process board;

    -- 2. Both Pmod rows get the same clocks.
    pins : process is
    begin

        wait until led_locked = '1';

        loop

            wait on da_mclk, ad_mclk, da_sclk, ad_sclk, da_lrck, ad_lrck;
            assert da_mclk = ad_mclk and da_sclk = ad_sclk and da_lrck = ad_lrck
                report "DA and AD pins differ: mclk " & std_logic'image(da_mclk) & "/"
                       & std_logic'image(ad_mclk) & ", sclk " & std_logic'image(da_sclk)
                       & "/" & std_logic'image(ad_sclk) & ", lrck "
                       & std_logic'image(da_lrck) & "/" & std_logic'image(ad_lrck)
                severity failure;

        end loop;

    end process pins;

    -- 3. Clock ratios, measured after lock. Exact in clocks, so compare
    -- periods with a 1 ps tolerance per mclk period for rounding.
    ratios : process is

        variable t0     : time;
        variable t_mclk : time;
        variable t_sclk : time;
        variable t_lrck : time;

    begin

        wait until adc_frame = 2;
        wait until rising_edge(da_mclk);
        t0     := now;
        wait until rising_edge(da_mclk);
        t_mclk := now - t0;
        wait until rising_edge(da_sclk);
        t0     := now;
        wait until rising_edge(da_sclk);
        t_sclk := now - t0;
        wait until rising_edge(da_lrck);
        t0     := now;
        wait until rising_edge(da_lrck);
        t_lrck := now - t0;
        assert abs (t_sclk - 4 * t_mclk) <= 4 ps and abs (t_lrck - 256 * t_mclk) <= 256 ps
            report "clock ratios wrong: mclk " & time'image(t_mclk) & ", sclk "
                   & time'image(t_sclk) & ", lrck " & time'image(t_lrck)
            severity failure;
        report "fs = " & real'image(1.0e12 / real(t_lrck / 1 ps)) & " Hz, mclk = 256 x fs, sclk = 64 x fs"
            severity note;
        wait;

    end process ratios;

    -- CS5343 model on the AD row.
    adc : process is

        variable p_lrck : std_logic           := '0';
        variable j      : integer             := -1;
        variable left   : signed(23 downto 0) := (others => '0');
        variable word   : signed(23 downto 0);
        variable bit_v  : std_logic;
        variable n      : natural             := 0;

    begin

        wait until falling_edge(ad_sclk);

        if (ad_lrck /= p_lrck) then
            j := 0;
            if (ad_lrck = '0') then
                left := to_signed(test_sample(n), 24);
                if (n <= c_frames + 2) then
                    sent(n) <= test_sample(n);
                end if;
                n         := n + 1;
                adc_frame <= adc_frame + 1;
            end if;
        elsif (j >= 0) then
            j := j + 1;
        end if;

        p_lrck := ad_lrck;

        if (ad_lrck = '0') then
            word := left;
        else
            word := not left;
        end if;

        if (j < 0) then
            bit_v := '0';
        elsif (j = 0) then
            bit_v := not word(23);
        elsif (j <= 24) then
            bit_v := word(24 - j);
        elsif (j mod 2 = 1) then
            bit_v := '1';
        else
            bit_v := '0';
        end if;

        ad_sdout <= bit_v after c_adc_dly;

    end process adc;

    -- CS4344 model on the DA row, and the audio checks (4, 5).
    dac : process is

        variable p_lrck   : std_logic := '0';
        variable k        : integer   := -1;
        variable word     : signed(23 downto 0);
        variable left     : signed(23 downto 0);
        variable got_l    : boolean   := false;
        variable exp, got : integer;
        variable phase    : natural   := 0; -- 0 settling, 1 pass-through
        variable start    : integer   := 0; -- frame the current settling began
        variable n_pass   : natural   := 0;
        variable runs     : natural   := 0; -- pass-through stretches reached
        variable n_clip_p : natural   := 0; -- distortion: frames checked at +threshold
        variable n_clip_n : natural   := 0; -- distortion: frames checked at -threshold
        variable n_lin    : natural   := 0; -- distortion: unclipped non-zero frames checked
        variable n_dip    : natural   := 0; -- tremolo: frames turned down (< 0.9 x dry)
        variable n_full   : natural   := 0; -- tremolo: frames near full level (> 0.95 x dry)
        variable n_exact  : natural   := 0; -- tremolo: frames exact at depth 0 (before the button)
        variable found    : boolean;        -- tone: the model has this frame's value
        variable n_filt   : natural   := 0; -- tone: frames where the filter changed the sample
        variable src      : integer;        -- delay / chorus: the ADC frame this DAC frame plays
        variable fx_in    : integer;        -- delay / chorus: the model's input for that frame
        variable fx_out   : integer;        -- delay / chorus: the model's output for that frame
        variable n_echo   : natural   := 0; -- delay: frames played with the echo in (/= dry)
        variable n_after  : natural   := 0; -- delay: dry frames after the button (delay off)

    begin

        wait until rising_edge(da_sclk);

        if (da_lrck /= p_lrck) then
            k := 0;
            if (da_lrck = '0') then
                got_l := false;
            end if;
        elsif (k >= 0) then
            k := k + 1;
        end if;

        p_lrck := da_lrck;

        if (k >= 1 and k <= 24) then
            word(24 - k) := da_sdin;
        end if;

        if (k = 24 and da_lrck = '0') then
            left  := word;
            got_l := true;
        end if;

        -- End of the right slot's data: check this frame.
        if (k = 24 and da_lrck = '1' and got_l and adc_frame >= 1) then
            got := to_integer(left);
            exp := expected_out(sent(adc_frame - 1));

            -- Tone: the model's filtered value for that frame's sample. The
            -- recorded input must be the sample itself (confirms the frame
            -- mapping); a frame cut short by the button may have none.
            found := true;
            if (g_mode = 4) then
                found := tone_in(adc_frame - 1) = sent(adc_frame - 1);
                if (found) then
                    exp := tone_out(adc_frame - 1);
                end if;
            end if;

            -- Delay / chorus / reverb / gate: the model's value once the PC's write
            -- has turned it on, until the button turns it off; dry
            -- otherwise. Around the write either is right. (src - 1 >
            -- fx_on_frame, not src > fx_on_frame + 1: fx_on_frame starts at
            -- integer'high.)
            if (g_mode >= 5) then
                src := adc_frame - 1;
                if (g_mode = 5) then
                    fx_in  := delay_in(src);
                    fx_out := delay_out(src);
                elsif (g_mode = 6) then
                    fx_in  := chorus_in(src);
                    fx_out := chorus_out(src);
                elsif (g_mode = 7) then
                    fx_in  := reverb_in(src);
                    fx_out := reverb_out(src);
                elsif (g_mode = 11) then
                    fx_in  := comp_in(src);
                    fx_out := comp_out(src);
                elsif (g_mode = 12) then
                    fx_in  := notch_in(src);
                    fx_out := notch_out(src);
                else
                    fx_in  := gate_in(src);
                    fx_out := gate_out(src);
                end if;
                if (src - 1 > fx_on_frame and (press_at < 0 or src < press_at)) then
                    found := fx_in = sent(src);
                    if (found) then
                        exp := expected_out(fx_out);                                                                                               -- 9, 10: the gated value, distorted
                    end if;
                elsif (src >= fx_on_frame - 1 and src - 1 <= fx_on_frame
                       and fx_in = sent(src) and got = expected_out(fx_out)) then
                    exp := got;                                                                                                                    -- switch-over: delay already on
                end if;
            end if;

            -- The button resets i2s_clocks too, so the frame it lands in and
            -- the next are cut short: skip them, and restart the settling
            -- (mute, ramp) from there.
            if (adc_frame >= press_at and adc_frame <= press_at + 1) then
                phase := 0;
                start := adc_frame;
            else
                assert to_integer(word) = got
                    report "frame " & integer'image(adc_frame) & ": left " & integer'image(got)
                           & " /= right " & integer'image(to_integer(word))
                    severity failure;

                if (phase = 0) then
                    -- Mute / ramp: never bigger than the expected output.
                    assert abs (got) <= abs (exp) or not found
                        report "frame " & integer'image(adc_frame) & " (mute/ramp): output "
                               & integer'image(got) & " bigger than expected " & integer'image(exp)
                        severity failure;
                    -- Tremolo: the LFO keeps got /= exp, so pass-through is
                    -- reached by time (mute + ramp over).
                    if ((g_mode /= 3 and found and got = exp and exp /= 0 and adc_frame - start >= c_mute)
                        or (g_mode = 3 and adc_frame - start >= c_settle)) then
                        phase := 1;
                        runs  := runs + 1;
                        report "pass-through from frame " & integer'image(adc_frame)
                            severity note;
                    else
                        assert adc_frame - start <= c_settle
                            report "no pass-through " & integer'image(c_settle)
                                   & " frames after reset (mute + ramp should be over)"
                            severity failure;
                    end if;
                elsif (g_mode = 3) then
                    -- Tremolo: |out| between (1 - depth) x |dry| and |dry|.
                    assert abs (got) <= abs (exp)
                           and real(abs (got)) >= (1.0 - c_trem_depth) * real(abs (exp)) - 2.0
                        report "frame " & integer'image(adc_frame) & ": tremolo output "
                               & integer'image(got) & " outside " & real'image(1.0 - c_trem_depth)
                               & " .. 1.0 x dry " & integer'image(exp)
                        severity failure;
                    assert (got >= 0) = (exp >= 0) or got = 0
                        report "frame " & integer'image(adc_frame) & ": tremolo changed the sign"
                        severity failure;
                    -- Depth 0 (written over the UART), from two frames after
                    -- the ACK until the button resets it: exactly dry.
                    if (press_at < 0 and adc_frame >= depth0_frame + 2) then
                        assert got = exp
                            report "frame " & integer'image(adc_frame) & ": depth 0 output "
                                   & integer'image(got) & " /= dry " & integer'image(exp)
                            severity failure;
                        n_exact := n_exact + 1;
                    end if;
                    n_pass := n_pass + 1;
                    if (abs (exp) > 2 ** 20) then
                        if (real(abs (got)) < 0.9 * real(abs (exp))) then
                            n_dip := n_dip + 1;
                        elsif (real(abs (got)) > 0.95 * real(abs (exp))) then
                            n_full := n_full + 1;
                        end if;
                    end if;
                else
                    -- After the ramp: exactly expected_out(last frame's ADC
                    -- sample); tone: exactly the model's filtered value.
                    assert found
                        report "frame " & integer'image(adc_frame) & ": no tone filter / delay / mod delay / reverb input recorded for ADC frame "
                               & integer'image(adc_frame - 1) & " (sample " & integer'image(sent(adc_frame - 1)) & ")"
                        severity failure;
                    assert got = exp
                        report "frame " & integer'image(adc_frame) & ": DAC " & integer'image(got)
                               & ", expected " & integer'image(exp) & " (ADC sample "
                               & integer'image(sent(adc_frame - 1)) & " from frame "
                               & integer'image(adc_frame - 1) & ")"
                        severity failure;
                    n_pass := n_pass + 1;
                    if (g_mode >= 5) then
                        if (exp /= expected_out(sent(adc_frame - 1))) then
                            n_echo := n_echo + 1;                                                                                                  -- delay / chorus / reverb: the effect is in
                        end if;
                        if (press_at >= 0) then
                            n_after := n_after + 1;                                                                                                -- delay / chorus / reverb: off after the button
                        end if;
                    elsif (g_mode = 4) then
                        if (exp /= sent(adc_frame - 1)) then
                            n_filt := n_filt + 1;                                                                                                  -- tone: the filter changed it
                        end if;
                    elsif (g_mode = 2) then
                        if (exp > 0) then
                            n_clip_p := n_clip_p + 1;                                                                                              -- soft: positive outputs
                        elsif (exp < 0) then
                            n_clip_n := n_clip_n + 1;                                                                                              -- soft: negative outputs
                        end if;
                    elsif (exp = c_threshold) then
                        n_clip_p := n_clip_p + 1;
                    elsif (exp = -c_threshold) then
                        n_clip_n := n_clip_n + 1;
                    elsif (exp /= 0) then
                        n_lin := n_lin + 1;
                    end if;
                end if;
            end if;
        end if;

        if (adc_frame = c_frames and k = 25 and da_lrck = '1') then
            assert runs = 2 and n_pass >= c_frames - 2 * c_settle - 4
                report "coverage: " & integer'image(runs) & " pass-through stretch(es), "
                       & integer'image(n_pass) & " frames checked"
                severity failure;
            if (g_mode = 12) then
                -- 6. Hum notch: the filtered signal reached the DAC, every
                -- hum_notch output matched the model in place, and dry
                -- again after the button.
                assert n_echo > 10 and n_notch_checked > c_frames - 10 and n_after > 5
                    report "hum notch coverage: " & integer'image(n_echo) & " frames changed, "
                           & integer'image(n_notch_checked) & " notch outputs checked, "
                           & integer'image(n_after) & " dry after the button"
                    severity failure;
                report "HUM NOTCH run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " changed, " & integer'image(n_after) & " dry after the button; "
                       & integer'image(n_notch_checked) & " notch outputs checked in place"
                    severity note;
            elsif (g_mode = 11) then
                -- 6. Compressor: the compressed signal reached the DAC,
                -- every compressor output (and the meter) matched the model
                -- in place, the model really turned down, and dry again
                -- after the button.
                assert n_echo > 10 and n_comp_checked > c_frames - 10 and n_after > 5 and comp_reduced
                    report "compressor coverage: " & integer'image(n_echo) & " frames changed, "
                           & integer'image(n_comp_checked) & " compressor outputs checked, "
                           & integer'image(n_after) & " dry after the button, reduced "
                           & boolean'image(comp_reduced)
                    severity failure;
                report "COMPRESSOR run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " changed, " & integer'image(n_after) & " dry after the button; "
                       & integer'image(n_comp_checked) & " compressor outputs checked in place"
                    severity note;
            elsif (g_mode >= 8) then
                -- 6. Gate (+ hard / soft clip in 9 / 10): the gated signal (still ramping up) reached the
                -- DAC, every noise_gate output matched the model in place,
                -- the model's gate opened, and dry again after the button.
                -- Mode 9: x x g x 2 reaches the 0.125 clip within a few samples
                -- of the ramp, and then gated and ungated clip the same, so only
                -- a few frames differ from plain hard clip there.
                assert (n_echo > 10 or (g_mode = 9 and n_echo > 2)) and n_gate_checked > c_frames - 10
                       and n_after > 5 and gate_opened
                    report "gate coverage: " & integer'image(n_echo) & " frames changed, "
                           & integer'image(n_gate_checked) & " gate outputs checked, "
                           & integer'image(n_after) & " dry after the button, opened "
                           & boolean'image(gate_opened)
                    severity failure;
                report "GATE (mode " & integer'image(g_mode) & ") run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " changed (the gain ramp), " & integer'image(n_after)
                       & " dry after the button; " & integer'image(n_gate_checked)
                       & " gate outputs checked in place (hold 2400: never shuts in this run)"
                    severity note;
            elsif (g_mode = 7) then
                -- 6. Reverb: the mixed signal reached the DAC, every reverb
                -- output matched the model in place, and dry again after
                -- the button.
                assert n_echo > 10 and n_reverb_checked > c_frames - 10 and n_after > 5
                    report "reverb coverage: " & integer'image(n_echo) & " frames changed, "
                           & integer'image(n_reverb_checked) & " reverb outputs checked, "
                           & integer'image(n_after) & " dry after the button"
                    severity failure;
                report "REVERB run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " changed, " & integer'image(n_after) & " dry after the button; "
                       & integer'image(n_reverb_checked) & " reverb outputs checked in place "
                       & "(the tail starts at 1215 samples: not reached in this run)"
                    severity note;
            elsif (g_mode = 6) then
                -- 6. Chorus: the swept signal reached the DAC, every
                -- mod_delay output matched the model in place, the sweep
                -- crossed whole samples with fractions in between, and dry
                -- again after the button.
                assert n_echo > 10 and n_chorus_checked > c_frames - 10 and n_after > 5
                       and n_chorus_frac > 10 and chorus_i_max >= chorus_i_min + 2
                    report "chorus coverage: " & integer'image(n_echo) & " frames changed, "
                           & integer'image(n_chorus_checked) & " mod_delay outputs checked, "
                           & integer'image(n_after) & " dry after the button, "
                           & integer'image(n_chorus_frac) & " with a fraction, whole delay "
                           & integer'image(chorus_i_min) & " .. " & integer'image(chorus_i_max)
                    severity failure;
                report "CHORUS run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " changed, " & integer'image(n_after) & " dry after the button; "
                       & integer'image(n_chorus_checked) & " mod_delay outputs checked in place; "
                       & "whole delay " & integer'image(chorus_i_min) & " .. "
                       & integer'image(chorus_i_max) & ", " & integer'image(n_chorus_frac)
                       & " samples with a fraction"
                    severity note;
            elsif (g_mode = 5) then
                -- 6. Delay: the echo reached the DAC, every delay output
                -- matched the model in place, and dry again after the button.
                assert n_echo > 10 and n_delay_checked > c_frames - 10 and n_after > 5
                    report "delay coverage: " & integer'image(n_echo) & " frames with the echo, "
                           & integer'image(n_delay_checked) & " delay outputs checked, "
                           & integer'image(n_after) & " dry after the button"
                    severity failure;
                report "DELAY run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_echo)
                       & " with the echo, " & integer'image(n_after) & " dry after the button; "
                       & integer'image(n_delay_checked) & " delay outputs checked in place"
                    severity note;
            elsif (g_mode = 4) then
                -- 6. Tone: the filter really changes the sound, and every
                -- output of it matched the model in place.
                assert n_filt > c_frames / 2 and n_tone_checked > c_frames - 10
                    report "tone coverage: " & integer'image(n_filt) & " frames changed by the filter, "
                           & integer'image(n_tone_checked) & " filter outputs checked"
                    severity failure;
                -- The PC's write moved the cutoff, and the button put it back.
                assert tone_row_moved
                    report "tone cutoff: never reached row " & integer'image(c_tone_row_pc) & ", which the PC asked for"
                    severity failure;
                assert tone_row_now = c_tone_row
                    report "tone cutoff: at row " & integer'image(tone_row_now) & " after the button, expected "
                           & integer'image(c_tone_row)
                    severity failure;
                report "TONE run: " & integer'image(n_pass) & " frames exact at the DAC, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_filt)
                       & " changed by the filter; " & integer'image(n_tone_checked)
                       & " filter outputs checked in place"
                    severity note;
            elsif (g_mode = 3) then
                -- 6. Tremolo: exact at depth 0 (PC write), dipped after the
                -- button put the default depth back.
                assert n_dip > 0 and n_full > 0 and n_exact >= 5
                    report "tremolo coverage: " & integer'image(n_dip) & " dipped, "
                           & integer'image(n_full) & " near full level, "
                           & integer'image(n_exact) & " exact at depth 0"
                    severity failure;
                report "TREMOLO run: " & integer'image(n_pass) & " frames in the envelope, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_exact)
                       & " exact at depth 0, " & integer'image(n_dip) & " dipped, "
                       & integer'image(n_full) & " near full level"
                    severity note;
            elsif (g_mode = 2) then
                -- 6. Soft clip: both signs exercised.
                assert n_clip_p > 0 and n_clip_n > 0
                    report "soft clip coverage: " & integer'image(n_clip_p) & " positive, "
                           & integer'image(n_clip_n) & " negative"
                    severity failure;
                report "SOFT CLIP run: " & integer'image(n_pass) & " frames exact, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_clip_p)
                       & " positive, " & integer'image(n_clip_n) & " negative"
                    severity note;
            elsif (g_mode = 1) then
                -- 6. Hard clip: both sides of the clip exercised.
                assert n_clip_p > 0 and n_clip_n > 0 and n_lin > 0
                    report "distortion coverage: " & integer'image(n_clip_p) & " at +threshold, "
                           & integer'image(n_clip_n) & " at -threshold, "
                           & integer'image(n_lin) & " unclipped"
                    severity failure;
                report "HARD CLIP run: " & integer'image(n_pass) & " frames exact, in "
                       & integer'image(runs) & " stretches; " & integer'image(n_clip_p)
                       & " at +threshold, " & integer'image(n_clip_n) & " at -threshold, "
                       & integer'image(n_lin) & " unclipped non-zero"
                    severity note;
            else
                report "DRY run: " & integer'image(n_pass) & " frames of exact pass-through checked, in "
                       & integer'image(runs) & " stretches (before and after the button)"
                    severity note;
            end if;
            assert uart_replied
                report "UART: not all command replies came back"
                severity failure;
            report "ALL TESTS PASSED"
                severity note;
            std.env.finish;
        end if;

    end process dac;

end architecture sim;

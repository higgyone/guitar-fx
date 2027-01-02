-- top: guitar-fx top level for the Arty A7-35T with a Pmod I2S2 on JA.
--
-- Audio path (one sample per frame, 48 kHz, 24-bit, mono = left channel in,
-- the same sample to both channels out):
--
--   ad_sdout -> i2s_rx -+-> hum_notch -+-> notch mux (PC) -+
--                       +--- bypass ---+                   |
--                                                          |
--                       +----------------------------------+
--                       |
--                       +-> noise_gate -+-> gate mux (PC) -+-> compressor -+-> comp mux (PC) -+
--                       +--- bypass ----+                  +--- bypass ----+                  |
--                                                                                             |
--                       +---------------------------------------------------------------------+
--                       |
--                       +-> drive_gain_stage -> clip_stage -+-> distortion
--                       +-> soft_clip ----------------------+   mux (SW0, SW1)
--                       +---------------- bypass -----------+    |
--                                                                 v
--                                         +---------- tremolo <---+
--                            tremolo mux <+                       |
--                             (SW2)   |   +------- bypass --------+
--                                     v
--                     +-- tone_filter -+
--          tone mux <-+                +-- (from the tremolo mux)
--           (SW3)  |  +---- bypass ----+
--                  |
--                  +-------------------+
--                  |                   |
--              mod_delay            bypass
--                  |                   |
--                  +-> chorus mux (PC)<+
--                            |
--                  +---------+---------+
--                  |                   |
--                delay              bypass
--                  |                   |
--                  +-> delay mux (PC) <+
--                            |
--                  +---------+---------+
--                  |                   |
--               reverb              bypass
--                  |                   |
--                  +-> reverb mux (PC)<+
--                            |
--                            v
--      da_sdin <- i2s_tx <- output_gain_stage <- soft_start
--
-- Hum notch: hum_notch cuts mains hum with three narrow notches, at 50, 100
-- and 150 Hz (5 Hz wide). First in the chain, so the gate and the compressor
-- react to the playing and not the hum, and before the distortion, which
-- would turn the hum into harmonics the notches can't remove. Notes close to
-- a notch lose a little (98 Hz, low G: 4 dB). Model: model/notch_model.py.
--   hum notch (PC only: no switch left) on -> filtered, off -> passed
--   straight through. Off at power-up and while the switches are in charge.
--   Runs all the time; adds 26 clocks when on.
--
-- Noise gate (effect #8): noise_gate shuts the signal off between notes,
-- so the hiss (made much louder by the distortion) goes quiet when you stop
-- playing. A peak follower tracks the level (attack 1.33 ms, release 21.3
-- ms); above the open threshold the gain rises to 1 in 1.33 ms; below half
-- of it the gate holds open 50 ms, then fades to 0 by the fade step. Before
-- the other effects, so it gates the guitar's own level: after the distortion
-- the hiss would be squashed up to the notes' level and nothing could tell
-- them apart. Design and model: model/noise_gate_model.py.
--   gate (PC only: no switch left) on -> gated, off -> passed straight
--   through. Off at power-up and while the switches are in charge. The gate
--   runs all the time, so its envelope is ready when it's switched on. It
--   adds 4 clocks to every path, which the blocks after don't notice (they
--   act on valid).
--
-- Compressor (effect #8 too): evens out the level. Loud notes are turned down
-- above a threshold by a ratio (e.g. 4:1: 4 dB more in, 1 dB more out), then
-- everything is turned back up by the make-up gain, so quiet picking comes
-- up and a dying note seems to ring longer (sustain). Its own peak follower
-- (attack 0.33 .. 5.3 ms, register 0x1A; release 171 ms, fixed); the gain
-- curve in log2 units (a
-- leading-one search and two 64-entry tables). After the gate (the gate's
-- shut notes stay shut: make-up would turn the hiss up) and before the
-- distortion (an even level into the clip). Design and model:
-- model/compressor_model.py.
--   compressor (PC only: no switch left) on -> compressed, off -> passed
--   straight through. Off at power-up and while the switches are in
--   charge. Runs all the time; adds 11 clocks when on. Its gain-reduction
--   meter goes to ctrl_regs (register 0x19) for the web app.
--
-- Distortion (effect #2), two kinds:
--   hard: drive_gain_stage (a gain_stage, g_drive_gain) pushes the signal
--         into clip_stage (hard_clip_stage, g_threshold).
--   soft: soft_clip (soft_clip_stage, a tanh lookup table, drive
--         g_soft_drive). Fed straight from the comp mux: a gain_stage in front
--         would itself hard-clip at full scale.
-- The mux picks one, from two on/off bits that ctrl_regs gives (from the
-- switches, or from the PC once it takes control; see UART below):
--   distortion (SW0) off                -> dry (soft/hard ignored)
--   distortion on, soft (SW1) on        -> soft clip
--   distortion on, soft (SW1) off       -> hard clip
--
-- Tremolo (effect #3): tremolo (tremolo_stage) turns the volume up and down
-- g_tremolo_rate_hz times a second (power-up default; the PC can change it),
-- dipping to 1 - g_tremolo_depth. It
-- comes after the distortion: a clipper squashes level changes, so a
-- tremolo in front of it would be mostly flattened out.
--   tremolo (SW2, or the PC) on -> tremolo, off -> passed straight through
--
-- Tone (effect #4): tone_filter (tone_stage, a biquad low-pass) cuts the
-- treble above its cutoff, 12 dB per octave. After the distortion,
-- so it tames the fizz of whichever distortion is on, like a guitar's tone
-- knob after a pedal.
--   tone (SW3, or the PC) on -> filtered, off -> passed straight through
--
-- Chorus / flanger (effect #6): mod_delay (mod_delay_stage, a short delay in
-- block RAM) swept up and down by a triangle LFO, g_mod_rate_hz times a
-- second, between g_mod_base_ms and g_mod_base_ms + g_mod_depth_ms. The
-- delay is fractional (linear interpolation between two samples), so the
-- sweep is smooth. Mixed with the dry signal at g_mod_mix: a few ms with
-- feedback (g_mod_feedback) is a flanger, 15 .. 25 ms with little feedback
-- is a chorus. Before the delay, so the echoes repeat the swept sound.
--   mod delay (PC only: no switch left) on -> swept, off -> passed straight
--   through. Off at power-up and while the switches are in charge.
--
-- Delay (effect #5): delay (delay_stage, a circular buffer in block RAM)
-- adds an echo g_delay_ms later, repeating and fading by g_delay_feedback
-- each time, mixed in at g_delay_mix. After the other effects, so the
-- echoes repeat the finished sound (distortion, tremolo, tone and chorus
-- included), as a delay pedal near the end of a chain does.
--   delay (PC only: no switch left) on -> echo, off -> passed straight
--   through. Off at power-up and while the switches are in charge.
--
-- Reverb (effect #7): reverb (reverb_stage, Freeverb: 8 damped comb filters
-- in parallel, then 4 all-passes in series, all in block RAM) adds the
-- sound of a room. g_reverb_feedback is the room size (0.70 small .. 0.98
-- huge: how long the tail lasts), g_reverb_damp how fast the treble dies
-- in it (0.0 bright .. 0.4 dark), g_reverb_mix the reverb level (0.0 dry
-- only .. 1.0 reverb only). Last of the effects, after the delay, so each
-- echo gets the room too (the other way round, the delay would repeat the
-- whole tail).
--   reverb (PC only: no switch left) on -> room, off -> passed straight
--   through. Off at power-up and while the switches are in charge.
--
-- Effects go before soft_start, so its mute and fade-in apply to the
-- effected signal.
--
-- output_gain_stage sets the output level for whatever the DAC feeds. It
-- is last in the chain, so effects see the guitar's real level whatever the
-- output is plugged into.
--
-- Sample capture: sample_capture stores 4096 samples of what goes into the
-- output gain when the PC asks, and the PC reads them over the UART and draws
-- their spectrum (docs/webapp.md section 12).
--
-- Signal names: each sample / valid pair is named after the block that
-- drives it (s_rx_sample is i2s_rx's output, s_gain_sample is
-- output_gain_stage's, and so on).
--
-- Clocks: the Clocking Wizard IP (clk_wiz_audio, made by
-- scripts/create_project.tcl) turns the 100 MHz board clock into the
-- 98.304 MHz system clock s_clk (actual 98.305). Everything runs on s_clk;
-- i2s_clocks divides it into MCLK / SCLK / LRCK, sent to both Pmod rows (the
-- ADC and the DAC share one set of clocks), and the strobes the blocks use.
-- The MMCM's own reset is tied to '0'; led_locked shows its locked output.
--
-- Reset: s_reset is '1' while BTN0 (reset_btn) is pressed or the MMCM is not
-- locked yet. Two flip-flops on s_clk synchronise it (the button is not on
-- s_clk), so every block leaves reset on the same clock edge. It starts at
-- '1', so the design powers up in reset.
--
-- Generics: g_mute_samples and g_ramp_bits pass straight through to
-- soft_start (defaults are the hardware values: 3 s mute, 42.7 ms ramp;
-- top_tb makes them tiny). g_gain, g_drive_gain and g_threshold are now the
-- power-up defaults of ctrl_regs' registers 0x01..0x03, which the PC can
-- change (passed in as g_gain / 2**2 etc.: the registers are Q3.13 and
-- Q0.16, so their bottom 2 / 7 bits are dropped). g_gain is the output gain in Q3.15
-- (1.0 = 32768): default 1024 = 1/32 = -30.1 dB, line level for the PC's
-- USB mic input; top_tb uses 1.0 so it can check exact pass-through.
-- g_drive_gain (Q3.15) and g_threshold (Q0.23) set the distortion. Defaults
-- x2.0 and 0.125, for this guitar through the preamp at G = 3 (a hard strum
-- reaches the drive at ~0.33 of full scale): a strum is driven ~5x (+14 dB)
-- over the clip, and notes clean up as they decay below ~0.06. The output is
-- then about the threshold, so SW0 up is quieter than SW0 down. x1.0 with
-- the maximum threshold (2**23 - 1) makes the hard clip do nothing.
-- g_soft_drive (real, k in tanh(k x) / tanh(k)) sets the soft clip:
-- ~1 barely bends, 3 (default) overdrive, 10 near a hard clip. Quiet notes
-- come out about k / tanh(k) louder, so the soft clip is louder than dry.
-- g_tremolo_rate_hz (real, Hz) and g_tremolo_depth (real, 0.0 none .. 1.0
-- dips to silence) are the power-up tremolo settings, registers 0x05 and
-- 0x04 (defaults 5 Hz and 0.5, -6 dB dips). The real maths runs here, at
-- build time: depth x 2**15 (Q1.15), and rate x 2**32 / 48 kHz / 256 (the
-- phase step / 256).
-- g_tone_cutoff_row (natural, 0 .. 63) is the power-up tone cutoff, register
-- 0x1D, passed on as it is: a row of tone_stage's table, 500 Hz * 16 **
-- (row / 63), so 0 = 500 Hz, 41 = 3038 Hz (the default), 63 = 8 kHz.
-- g_tone_q (real, 0.707 = smooth, higher = a peak at the cutoff) is fixed
-- when the design is built: default 0.707.
-- g_delay_ms (real, ms, 1 .. 682), g_delay_feedback (real, 0.0 one echo ..
-- below 1.0) and g_delay_mix (real, 0.0 dry only .. 1.0 echo only) are the
-- power-up delay settings, registers 0x06 .. 0x08 (defaults 250 ms, 0.5,
-- 0.5). Built here like the tremolo's: time x 48 samples per ms, feedback
-- and mix x 2**15 (Q1.15), each rounded.
-- g_mod_rate_hz, g_mod_base_ms, g_mod_depth_ms (real; base + depth below
-- 42.6 ms, the 2048-sample buffer), g_mod_feedback and g_mod_mix are the
-- power-up chorus / flanger settings, registers 0x09 .. 0x0D (defaults
-- 0.25 Hz, 1 ms, 5 ms, 0.5, 0.5: a flanger sweeping 1 .. 6 ms). Rate as the
-- tremolo's; base and depth x 48 samples per ms x 32 (UQ11.5: 5 fraction
-- bits); feedback and mix x 2**15.
-- g_reverb_feedback, g_reverb_damp and g_reverb_mix (real) are the
-- power-up reverb settings, registers 0x11 .. 0x13 (defaults 0.84, 0.2,
-- 0.25: Freeverb's middle room and damping, a quarter reverb), each x 2**15
-- (Q1.15). reverb_stage clamps them (0.98, 0.4, 1.0).
-- g_gate_threshold_dbfs (real, dBFS, -126 .. -30) and g_gate_fade_ms (real,
-- ms, 0.01 .. 682) are the power-up gate settings, registers 0x14 and 0x15
-- (defaults -60 dBFS and 48.8 ms). Built like the others: 10 ** (dB / 20)
-- x 2**23 / 4 (the register is the open level / 4), and 32768 / (the fade
-- in samples) (g falls from 1.0 = 32768 by this step each sample), each
-- rounded: 2097 and 14. Close is half the open level, inside noise_gate.
-- g_comp_threshold_dbfs (real, dBFS, -192 .. 0), g_comp_ratio (real, 1.0
-- and up; 1.0 = no compression, 1000.0 = a limiter) and g_comp_makeup_db
-- (real, 0 .. +24) are the power-up compressor settings, registers 0x16 ..
-- 0x18 (defaults -24.5 dBFS, 4.1:1, +6.9 dB). In log2 units x 1024 (1 unit =
-- 20 log10(2) = 6.0206 dB): threshold and make-up = round(dB / 6.0206 x
-- 1024), -4167 and 1174; the ratio as the slope 1 - 1/ratio in Q0.16 =
-- round((1 - 1/ratio) x 65536), at most 65535: 49552. The same sums as
-- threshold_reg, slope_reg and makeup_reg in the model (and fx.py).
-- g_comp_attack_shift (natural, 4 .. 8) is the power-up compressor attack,
-- register 0x1A, passed on as it is: the envelope closes 1/2**n of the gap
-- per sample (4 = 0.33 ms, 8 = 5.3 ms). Default 6 = 1.33 ms, set by ear: softens the
-- pick click, which the delay would repeat.
--
-- Test tone: g_test_tone = true sends tone_gen's 1 kHz, -20 dBFS sine
-- straight to i2s_tx instead of the audio path, to check the DAC and line
-- out with nothing plugged into the line in. Leave it false for normal use.
--
-- PC control over the UART: the Arty's USB-UART, uart_txd_in (A9, PC ->
-- FPGA) and uart_rxd_out (D10, FPGA -> PC), 921 600 baud 8N1.
--   uart (uart_rx + transmit FIFO + uart_tx) -> cmd_decoder (3-byte
--   commands, replies ACK / NAK / CAN, reads reply ACK + 2 bytes,
--   or ACK + 512 bytes for the captured samples) ->
--   ctrl_regs (registers: 0x00 control, 0x01 output gain, 0x02 drive,
--   0x03 threshold, 0x04 tremolo depth, 0x05 tremolo rate, 0x06 delay
--   time, 0x07 delay feedback, 0x08 delay mix, 0x09 .. 0x0D mod delay
--   rate, base, depth, feedback and mix, 0x10 live state, 0x11 .. 0x13
--   reverb feedback, damp and mix, 0x14 gate threshold, 0x15 gate fade,
--   0x16 .. 0x18 compressor threshold, slope and make-up, 0x19 gain
--   reduction, 0x1A compressor attack shift, 0x1B sample capture start and
--   ready, 0x1C the captured samples, 0x1D tone cutoff, 0x7F version).
-- ctrl_regs gives the effects their on/off bits (the switches while
-- register 0x00 bit 7 is '0', which is how it starts; the PC's bits once
-- it sets bit 7; the mod delay, the delay, the reverb, the gate, the
-- compressor and the hum notch have no switch, so only the PC turns them on) and their
-- settings (gains, threshold, tremolo, mod delay, delay, reverb, gate,
-- compressor). With no PC commands the pedal
-- behaves exactly as with the switches and generics alone.
-- PC side: model/fx.py (write / read / status). Protocol and register map:
-- docs/uart.md section 5. g_uart_clks_per_bit = s_clk / baud rate: 107 for
-- 921 600 at 98.305 MHz (-0.3 %; 853 was 115 200, up to version 11);
-- top_tb makes it small.
--
-- Pins: constraints/Arty-A7-35-Master.xdc. Testbenches: sim/top_tb.vhd, and
-- sim/top_capture_tb.vhd for the sample capture.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;
    use ieee.math_real.all;

entity top is
    generic (
        g_mute_samples        : natural                               := 144000;  -- 3 s at 48 kHz
        g_ramp_bits           : natural                               := 11;      -- 2,048-sample ramp
        g_gain                : integer range -2 ** 17 to 2 ** 17 - 1 := 1024;    -- 1/32 = -30.1 dB in Q3.15
        g_test_tone           : boolean                               := false;   -- true: 1 kHz test tone to the DAC
        g_threshold           : integer range 0 to 2 ** 23 - 1        := 2 ** 20; -- clip level, Q0.23; 2**20 = 0.125 (max 2**23 - 1 = no clipping)
        g_drive_gain          : integer range -2 ** 17 to 2 ** 17 - 1 := 2 ** 16; -- drive before the clip, Q3.15; 2**16 = x2.0 (2**15 = x1.0)
        g_soft_drive          : real                                  := 3.0;     -- soft clip drive k (tanh), 3.0 = overdrive
        g_tremolo_rate_hz     : real                                  := 5.0;     -- tremolo speed, Hz
        g_tremolo_depth       : real                                  := 0.5;     -- how far the tremolo dips: 0.0 none .. 1.0 to silence
        g_tone_cutoff_row     : natural range 0 to 63                 := 41;      -- power-up tone cutoff: 0 = 500 Hz, 41 = 3038 Hz, 63 = 8 kHz
        g_tone_q              : real                                  := 0.707;   -- tone filter Q: 0.707 = smooth (Butterworth)
        g_delay_ms            : real                                  := 250.0;   -- echo time, ms (1 .. 682)
        g_delay_feedback      : real                                  := 0.5;     -- echo repeats: 0.0 one echo .. below 1.0
        g_delay_mix           : real                                  := 0.5;     -- echo level: 0.0 dry only .. 1.0 echo only
        g_uart_clks_per_bit   : natural                               := 107;     -- clocks per UART bit (921 600 baud)
        g_mod_rate_hz         : real                                  := 0.25;    -- chorus / flanger sweep speed, Hz
        g_mod_base_ms         : real                                  := 1.0;     -- shortest delay, ms (base + depth below 42.6 ms)
        g_mod_depth_ms        : real                                  := 5.0;     -- sweep size above the base, ms
        g_mod_feedback        : real                                  := 0.5;     -- swept repeats: 0.0 none .. below 1.0
        g_mod_mix             : real                                  := 0.5;     -- swept level: 0.0 dry only .. 1.0 wet only
        g_reverb_feedback     : real                                  := 0.84;    -- room size: 0.70 small .. 0.98 huge
        g_reverb_damp         : real                                  := 0.2;     -- 0.0 bright .. 0.4 dark
        g_reverb_mix          : real                                  := 0.25;    -- 0.0 dry only .. 1.0 reverb only
        g_gate_threshold_dbfs : real                                  := -60.0;   -- gate open level, dBFS (-126 .. -30)
        g_gate_fade_ms        : real                                  := 48.8;    -- gate fade from 1 to 0 once shut, ms
        g_comp_threshold_dbfs : real                                  := -24.5;   -- compress above this, dBFS (-192 .. 0)
        g_comp_ratio          : real                                  := 4.1;     -- 4.1:1; 1.0 = none, 1000.0 = limiter
        g_comp_makeup_db      : real                                  := 6.9;     -- turn back up after, dB (0 .. +24)
        g_comp_attack_shift   : natural range 4 to 8                  := 6        -- compressor attack: 4 = 0.33 ms, 8 = 5.3 ms
    );
    port (
        clk100mhz     : in    std_logic; -- 100 MHz board clock (E3)
        reset_btn     : in    std_logic; -- BTN0, '1' while pressed
        distortion_sw : in    std_logic; -- SW0, '1' = distortion on
        soft_clip_sw  : in    std_logic; -- SW1, '1' = soft clip, '0' = hard clip (when SW0 = '1')
        tremolo_sw    : in    std_logic; -- SW2, '1' = tremolo on
        tone_sw       : in    std_logic; -- SW3, '1' = tone filter on
        ad_sdout      : in    std_logic; -- Pmod AD SDOUT (ADC data in)
        uart_txd_in   : in    std_logic; -- USB-UART: PC -> FPGA (A9)
        uart_rxd_out  : out   std_logic; -- USB-UART: FPGA -> PC (D10)
        led_locked    : out   std_logic; -- LD4: MMCM locked
        da_mclk       : out   std_logic; -- Pmod DA row: DAC clocks and data
        da_lrck       : out   std_logic;
        da_sclk       : out   std_logic;
        da_sdin       : out   std_logic;
        ad_mclk       : out   std_logic; -- Pmod AD row: ADC clocks
        ad_lrck       : out   std_logic;
        ad_sclk       : out   std_logic
    );
end entity top;

architecture rtl of top is

    -- Clocking Wizard IP: a component, because the IP is not a VHDL entity in
    -- work (it is built out of context, and its simulation model is Verilog).
    component clk_wiz_audio is
        port (
            clk_out1 : out   std_logic;
            reset    : in    std_logic;
            locked   : out   std_logic;
            clk_in1  : in    std_logic
        );
    end component clk_wiz_audio;

    signal s_clk    : std_logic; -- 98.304 MHz system clock
    signal s_locked : std_logic;

    signal s_reset_raw  : std_logic;        -- button or not locked (not on s_clk)
    signal s_reset_meta : std_logic := '1'; -- FF1: may go metastable
    signal s_reset      : std_logic := '1'; -- FF2: clean reset, to every block

    -- From i2s_clocks.
    signal s_mclk        : std_logic;
    signal s_sclk        : std_logic;
    signal s_lrck        : std_logic;
    signal s_sclk_rise   : std_logic;
    signal s_sclk_fall   : std_logic;
    signal s_frame_start : std_logic;

    -- i2s_rx -> hum_notch and the notch mux.
    signal s_rx_sample       : signed(23 downto 0);
    signal s_rx_sample_valid : std_logic;
    -- drive_gain_stage -> clip_stage.
    signal s_drive_sample       : signed(23 downto 0);
    signal s_drive_sample_valid : std_logic;
    -- clip_stage -> the distortion mux.
    signal s_clip_sample       : signed(23 downto 0);
    signal s_clip_sample_valid : std_logic;
    -- soft_clip -> the distortion mux.
    signal s_soft_clip_sample       : signed(23 downto 0);
    signal s_soft_clip_sample_valid : std_logic;
    -- The distortion mux -> tremolo and the tremolo mux.
    signal s_fx_sample       : signed(23 downto 0);
    signal s_fx_sample_valid : std_logic;
    -- tremolo -> the tremolo mux.
    signal s_tremolo_sample       : signed(23 downto 0);
    signal s_tremolo_sample_valid : std_logic;
    -- The tremolo mux -> tone_filter and the tone mux ("mod": the
    -- modulation effects).
    signal s_mod_sample       : signed(23 downto 0);
    signal s_mod_sample_valid : std_logic;
    -- tone_filter -> the tone mux.
    signal s_lowpass_sample       : signed(23 downto 0);
    signal s_lowpass_sample_valid : std_logic;
    -- The tone mux -> mod_delay and the chorus mux ("eq": the tone-shaping stage).
    signal s_eq_sample       : signed(23 downto 0);
    signal s_eq_sample_valid : std_logic;
    -- delay -> the delay mux.
    signal s_delay_sample       : signed(23 downto 0);
    signal s_delay_sample_valid : std_logic;
    -- The delay mux -> reverb and the reverb mux ("time": the time-based effects).
    signal s_time_sample       : signed(23 downto 0);
    signal s_time_sample_valid : std_logic;
    -- soft_start -> output_gain_stage.
    signal s_soft_sample       : signed(23 downto 0);
    signal s_soft_sample_valid : std_logic;
    -- output_gain_stage -> the test-tone switch.
    signal s_gain_sample       : signed(23 downto 0);
    signal s_gain_sample_valid : std_logic;
    -- tone_gen -> the test-tone switch.
    signal s_test_tone_sample       : signed(23 downto 0);
    signal s_test_tone_sample_valid : std_logic;
    -- The test-tone switch -> i2s_tx.
    signal s_tx_sample       : signed(23 downto 0);
    signal s_tx_sample_valid : std_logic;

    -- Switch synchronisers (SW0 .. SW3). All start at '0' (dry; hard clip
    -- selected; no tremolo; no tone filter), the plain state, until the real
    -- switch positions arrive two clocks later.
    signal s_distortion_raw  : std_logic;        -- distortion_sw as read (not on s_clk)
    signal s_distortion_meta : std_logic := '0'; -- FF1: may go metastable
    signal s_distortion      : std_logic := '0'; -- FF2: clean SW0, '1' = distortion on

    signal s_soft_select_raw  : std_logic;        -- soft_clip_sw as read (not on s_clk)
    signal s_soft_select_meta : std_logic := '0'; -- FF1: may go metastable
    signal s_soft_select      : std_logic := '0'; -- FF2: clean SW1, '1' = soft clip, '0' = hard

    signal s_tremolo_raw  : std_logic;        -- tremolo_sw as read (not on s_clk)
    signal s_tremolo_meta : std_logic := '0'; -- FF1: may go metastable
    signal s_tremolo      : std_logic := '0'; -- FF2: clean SW2, '1' = tremolo on

    signal s_tone_raw  : std_logic;        -- tone_sw as read (not on s_clk)
    signal s_tone_meta : std_logic := '0'; -- FF1: may go metastable
    signal s_tone      : std_logic := '0'; -- FF2: clean SW3, '1' = tone filter on

    -- uart -> cmd_decoder: bytes from the PC.
    signal s_uart_rx_data        : std_logic_vector(7 downto 0); -- byte from the PC
    signal s_uart_rx_valid       : std_logic;                    -- one-clock pulse: a good byte
    signal s_uart_rx_frame_error : std_logic;                    -- one-clock pulse: a bad byte

    -- cmd_decoder -> uart: reply bytes to the PC (ACK / NAK / CAN, read values).
    signal s_cmd_tx_data  : std_logic_vector(7 downto 0); -- byte to the PC
    signal s_cmd_tx_valid : std_logic;                    -- one-clock pulse: queue it

    -- cmd_decoder -> ctrl_regs: the register addressed, and a write.
    signal s_cmd_reg_addr  : std_logic_vector(7 downto 0);  -- bit 7 read flag, 6..0 register
    signal s_cmd_reg_data  : std_logic_vector(15 downto 0); -- value to write
    signal s_cmd_reg_write : std_logic;                     -- one-clock pulse: write it

    -- ctrl_regs -> cmd_decoder: answers about s_cmd_reg_addr (no clock).
    signal s_ctrl_addr_valid    : std_logic;                     -- the register exists
    signal s_ctrl_addr_writable : std_logic;                     -- it can be written
    signal s_ctrl_rdata         : std_logic_vector(15 downto 0); -- its value, for a read

    -- ctrl_regs -> the effects: on/off (switches or PC) and the settings.
    signal s_fx_distortion  : std_logic;             -- '1' = distortion on
    signal s_fx_soft        : std_logic;             -- '1' = soft clip, '0' = hard
    signal s_fx_tremolo     : std_logic;             -- '1' = tremolo on
    signal s_fx_tone        : std_logic;             -- '1' = tone filter on
    signal s_out_gain       : signed(17 downto 0);   -- output gain, Q3.15
    signal s_drive_gain     : signed(17 downto 0);   -- drive before the clip, Q3.15
    signal s_threshold      : unsigned(22 downto 0); -- clip level, Q0.23
    signal s_tremolo_depth  : signed(17 downto 0);   -- tremolo depth, Q.15
    signal s_tremolo_step   : unsigned(31 downto 0); -- tremolo step, Q0.32
    signal s_fx_delay       : std_logic;             -- '1' = delay on
    signal s_delay_samples  : unsigned(14 downto 0); -- delay time, samples
    signal s_delay_feedback : signed(17 downto 0);   -- delay feedback, Q.15
    signal s_delay_mix      : signed(17 downto 0);   -- delay mix, Q.15
    signal s_fx_mod         : std_logic;             -- '1' = mod delay (chorus / flanger) on
    signal s_mod_step       : unsigned(31 downto 0); -- mod delay LFO step, Q0.32
    signal s_mod_base       : unsigned(15 downto 0); -- mod delay base, UQ11.5 samples
    signal s_mod_depth      : unsigned(15 downto 0); -- mod delay sweep depth, UQ11.5 samples
    signal s_mod_feedback   : signed(17 downto 0);   -- mod delay feedback, Q.15
    signal s_mod_mix        : signed(17 downto 0);   -- mod delay mix, Q.15
    -- mod_delay -> the chorus mux.
    signal s_mod_delay_sample       : signed(23 downto 0);
    signal s_mod_delay_sample_valid : std_logic;
    -- The chorus mux -> delay and the delay mux.
    signal s_chorus_sample       : signed(23 downto 0);
    signal s_chorus_sample_valid : std_logic;
    -- ctrl_regs -> the reverb.
    signal s_fx_reverb       : std_logic;           -- '1' = reverb on
    signal s_reverb_feedback : signed(17 downto 0); -- reverb feedback (room size), Q.15
    signal s_reverb_damp     : signed(17 downto 0); -- reverb damping, Q.15
    signal s_reverb_mix      : signed(17 downto 0); -- reverb mix, Q.15
    -- reverb -> the reverb mux.
    signal s_reverb_sample       : signed(23 downto 0);
    signal s_reverb_sample_valid : std_logic;
    -- The reverb mux -> soft_start ("space": the room).
    signal s_space_sample       : signed(23 downto 0);
    signal s_space_sample_valid : std_logic;
    -- ctrl_regs -> the notch mux.
    signal s_fx_notch : std_logic; -- '1' = hum notch on
    -- hum_notch -> the notch mux.
    signal s_notch_sample       : signed(23 downto 0);
    signal s_notch_sample_valid : std_logic;
    -- The notch mux -> noise_gate and the gate mux.
    signal s_notched_sample       : signed(23 downto 0);
    signal s_notched_sample_valid : std_logic;
    -- ctrl_regs -> the noise gate.
    signal s_fx_gate        : std_logic;             -- '1' = gate on
    signal s_gate_threshold : unsigned(15 downto 0); -- open level / 4, 2**23 = full scale
    signal s_gate_fade      : unsigned(15 downto 0); -- g fall per sample once shut, Q.15
    -- noise_gate -> the gate mux.
    signal s_gate_sample       : signed(23 downto 0);
    signal s_gate_sample_valid : std_logic;
    -- The gate mux -> the compressor and the comp mux.
    signal s_gated_sample       : signed(23 downto 0);
    signal s_gated_sample_valid : std_logic;
    -- ctrl_regs <-> the compressor.
    signal s_fx_comp             : std_logic;             -- '1' = compressor on
    signal s_comp_threshold      : signed(15 downto 0);   -- log2 units x 1024, 0 or below
    signal s_comp_slope          : unsigned(15 downto 0); -- 1 - 1/ratio, Q0.16
    signal s_comp_makeup         : unsigned(11 downto 0); -- log2 units x 1024, 0 .. +24 dB
    signal s_comp_attack         : unsigned(3 downto 0);  -- attack shift, 4 .. 8
    signal s_comp_gain_reduction : unsigned(15 downto 0); -- the meter, to ctrl_regs (0x19)
    -- ctrl_regs -> the tone filter.
    signal s_tone_cutoff_row : natural range 0 to 63; -- which cutoff: 0 = 500 Hz, 63 = 8 kHz
    -- compressor -> the comp mux.
    signal s_comp_sample       : signed(23 downto 0);
    signal s_comp_sample_valid : std_logic;
    -- The comp mux -> the distortion's three inputs ("in": what the effects
    -- get in).
    signal s_in_sample       : signed(23 downto 0);
    signal s_in_sample_valid : std_logic;

    -- The sample capture, for the spectrum: ctrl_regs starts it and reads
    -- "ready"; cmd_decoder reads the samples.
    signal s_capture_start : std_logic;                     -- one-clock pulse: capture the next 4096 samples
    signal s_capture_ready : std_logic;                     -- '1' once all 4096 are stored, until the next start
    signal s_capture_addr  : unsigned(11 downto 0);         -- which sample to read (0 .. 4095)
    signal s_capture_data  : std_logic_vector(15 downto 0); -- that sample, one clock later
    -- uart -> cmd_decoder.
    signal s_uart_tx_full : std_logic; -- '1' while the transmit queue has no room

begin

    clock_audio : component clk_wiz_audio
        port map (
            clk_out1 => s_clk,
            reset    => '0',
            locked   => s_locked,
            clk_in1  => clk100mhz
        );

    i2s_clocks_stage : entity work.i2s_clocks
        port map (
            clk         => s_clk,
            reset       => s_reset,
            mclk        => s_mclk,
            sclk        => s_sclk,
            lrck        => s_lrck,
            sclk_rise   => s_sclk_rise,
            sclk_fall   => s_sclk_fall,
            frame_start => s_frame_start
        );

    i2s_tx_stage : entity work.i2s_tx
        port map (
            clk             => s_clk,
            reset           => s_reset,
            sample_in       => s_tx_sample,
            sample_in_valid => s_tx_sample_valid,
            sclk_fall       => s_sclk_fall,
            frame_start     => s_frame_start,
            sdin            => da_sdin
        );

    i2s_rx_stage : entity work.i2s_rx
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sdout            => ad_sdout,
            sclk_rise        => s_sclk_rise,
            frame_start      => s_frame_start,
            sample_out       => s_rx_sample,
            sample_out_valid => s_rx_sample_valid
        );

    -- Hum notch: cuts 50, 100 and 150 Hz mains hum. First in the chain, so
    -- the gate and the compressor react to the playing, not the hum.
    hum_notch : entity work.hum_notch
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_rx_sample,
            sample_in_valid  => s_rx_sample_valid,
            sample_out       => s_notch_sample,
            sample_out_valid => s_notch_sample_valid
        );

    -- Noise gate: shuts the hiss off between notes, threshold and fade from
    -- ctrl_regs. Its timings (attack, release, hold, ramp up) are fixed:
    -- noise_gate's generics, at their defaults.
    noise_gate : entity work.noise_gate
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_notched_sample,
            sample_in_valid  => s_notched_sample_valid,
            threshold        => s_gate_threshold,
            fade_step        => s_gate_fade,
            sample_out       => s_gate_sample,
            sample_out_valid => s_gate_sample_valid
        );

    -- Compressor: evens out the level after the gate. Threshold, slope,
    -- make-up and attack from ctrl_regs; the gain-reduction meter back to it.
    -- The release is fixed: compressor's generic, at its default.
    compressor : entity work.compressor
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_gated_sample,
            sample_in_valid  => s_gated_sample_valid,
            threshold        => s_comp_threshold,
            slope            => s_comp_slope,
            makeup           => s_comp_makeup,
            attack_shift     => s_comp_attack,
            gain_reduction   => s_comp_gain_reduction,
            sample_out       => s_comp_sample,
            sample_out_valid => s_comp_sample_valid
        );

    -- Distortion, part 1, drive: a gain (s_drive_gain from ctrl_regs) that
    -- pushes the signal up into the clip. Default x2.0 (g_drive_gain).
    drive_gain_stage : entity work.gain_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_in_sample,
            sample_in_valid  => s_in_sample_valid,
            gain             => s_drive_gain,
            sample_out       => s_drive_sample,
            sample_out_valid => s_drive_sample_valid
        );

    -- Distortion, part 2, clip: flattens every sample beyond +/- s_threshold
    -- (from ctrl_regs). Default 0.125 (g_threshold).
    clip_stage : entity work.hard_clip_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_drive_sample,
            sample_in_valid  => s_drive_sample_valid,
            threshold        => s_threshold,
            sample_out       => s_clip_sample,
            sample_out_valid => s_clip_sample_valid
        );

    -- Soft clip: tanh lookup table, drive g_soft_drive. Fed straight from
    -- the comp mux (no gain_stage in front, which would hard-clip at full
    -- scale).
    soft_clip : entity work.soft_clip_stage
        generic map (
            g_drive => g_soft_drive
        )
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_in_sample,
            sample_in_valid  => s_in_sample_valid,
            sample_out       => s_soft_clip_sample,
            sample_out_valid => s_soft_clip_sample_valid
        );

    -- Tremolo: an LFO-driven gain on whatever the distortion mux sends.
    -- Rate and depth come from ctrl_regs. The step is worked out for 48 kHz
    -- (the real rate is 48 000.5 Hz: 0.001 % fast, inaudible).
    tremolo : entity work.tremolo_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_fx_sample,
            sample_in_valid  => s_fx_sample_valid,
            rate_step        => s_tremolo_step,
            depth            => s_tremolo_depth,
            sample_out       => s_tremolo_sample,
            sample_out_valid => s_tremolo_sample_valid
        );

    -- Tone: a biquad low-pass on whatever the tremolo mux sends. Its
    -- g_sample_rate is left at 48 kHz, as for the tremolo (0.001 % off).
    tone_filter : entity work.tone_stage
        generic map (
            g_q => g_tone_q
        )
        port map (
            clk              => s_clk,
            reset            => s_reset,
            cutoff_row       => s_tone_cutoff_row,
            sample_in        => s_mod_sample,
            sample_in_valid  => s_mod_sample_valid,
            sample_out       => s_lowpass_sample,
            sample_out_valid => s_lowpass_sample_valid
        );

    -- Mod delay (chorus / flanger): a short delay swept by a triangle LFO,
    -- on whatever the tone mux sends. Rate, base, depth, feedback and mix
    -- come from ctrl_regs.
    mod_delay : entity work.mod_delay_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_eq_sample,
            sample_in_valid  => s_eq_sample_valid,
            rate_step        => s_mod_step,
            base             => s_mod_base,
            depth            => s_mod_depth,
            feedback         => s_mod_feedback,
            mix              => s_mod_mix,
            sample_out       => s_mod_delay_sample,
            sample_out_valid => s_mod_delay_sample_valid
        );

    -- Delay: a circular-buffer echo (block RAM) on whatever the chorus mux
    -- sends. Time, feedback and mix come from ctrl_regs.
    delay : entity work.delay_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_chorus_sample,
            sample_in_valid  => s_chorus_sample_valid,
            delay_samples    => s_delay_samples,
            feedback         => s_delay_feedback,
            mix              => s_delay_mix,
            sample_out       => s_delay_sample,
            sample_out_valid => s_delay_sample_valid
        );

    -- Reverb: Freeverb (8 combs, 4 all-passes, block RAM) on whatever the
    -- delay mux sends, last of the effects, so each echo gets the room.
    -- Feedback (room size), damping and mix come from ctrl_regs.
    reverb : entity work.reverb_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_time_sample,
            sample_in_valid  => s_time_sample_valid,
            feedback         => s_reverb_feedback,
            damp             => s_reverb_damp,
            mix              => s_reverb_mix,
            sample_out       => s_reverb_sample,
            sample_out_valid => s_reverb_sample_valid
        );

    -- Soft start: mutes, then fades in, whatever the reverb mux sends.
    soft_start_stage : entity work.soft_start
        generic map (
            g_mute_samples => g_mute_samples,
            g_ramp_bits    => g_ramp_bits
        )
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_space_sample,
            sample_in_valid  => s_space_sample_valid,
            sample_out       => s_soft_sample,
            sample_out_valid => s_soft_sample_valid
        );

    -- Output level: a gain (s_out_gain from ctrl_regs), last before the DAC.
    -- Default 1/32 (g_gain).
    output_gain_stage : entity work.gain_stage
        port map (
            clk              => s_clk,
            reset            => s_reset,
            sample_in        => s_soft_sample,
            sample_in_valid  => s_soft_sample_valid,
            gain             => s_out_gain,
            sample_out       => s_gain_sample,
            sample_out_valid => s_gain_sample_valid
        );

    -- Sample capture: records what goes into the output gain, so the volume
    -- does not change the PC's spectrum. It only listens.
    sample_capture : entity work.sample_capture
        port map (
            clk             => s_clk,
            reset           => s_reset,
            start           => s_capture_start,
            sample_in       => s_soft_sample,
            sample_in_valid => s_soft_sample_valid,
            rd_addr         => s_capture_addr,
            rd_data         => s_capture_data,
            ready           => s_capture_ready
        );

    -- Test tone: a 1 kHz sine, one sample per frame.
    test_tone : entity work.tone_gen
        port map (
            clk              => s_clk,
            reset            => s_reset,
            frame_start      => s_frame_start,
            sample_out       => s_test_tone_sample,
            sample_out_valid => s_test_tone_sample_valid
        );

    -- USB-UART: rx <- uart_txd_in (from the PC), tx -> uart_rxd_out (to the
    -- PC). Received bytes go to cmd_decoder; its replies come back in on
    -- tx_data / tx_valid and are queued in the transmit FIFO.
    uart_stage : entity work.uart
        generic map (
            g_clks_per_bit => g_uart_clks_per_bit
        )
        port map (
            clk            => s_clk,
            reset          => s_reset,
            rx             => uart_txd_in,
            tx_data        => s_cmd_tx_data,
            tx_valid       => s_cmd_tx_valid,
            tx             => uart_rxd_out,
            rx_data        => s_uart_rx_data,
            rx_valid       => s_uart_rx_valid,
            rx_frame_error => s_uart_rx_frame_error,
            tx_full        => s_uart_tx_full,
            tx_overflow    => open
        );

    -- The test-tone switch: g_test_tone picks what i2s_tx sends. It is a
    -- generic, so synthesis keeps only the chosen side.
    s_tx_sample       <= s_test_tone_sample when g_test_tone else
                         s_gain_sample;
    s_tx_sample_valid <= s_test_tone_sample_valid when g_test_tone else
                         s_gain_sample_valid;

    -- Command decoder: decodes the PC's commands, and answers them. It
    -- sends the register writes to ctrl_regs, and the register reads back to
    -- the PC. It also sends the register numbers to ctrl_regs, so it can
    -- answer whether the register exists and is writable.
    cmd_stage : entity work.cmd_decoder
        port map (
            clk               => s_clk,
            reset             => s_reset,
            rx_data           => s_uart_rx_data,
            rx_valid          => s_uart_rx_valid,
            rx_frame_error    => s_uart_rx_frame_error,
            tx_data           => s_cmd_tx_data,
            tx_valid          => s_cmd_tx_valid,
            tx_full           => s_uart_tx_full,
            reg_addr          => s_cmd_reg_addr,
            reg_data          => s_cmd_reg_data,
            reg_write         => s_cmd_reg_write,
            reg_addr_valid    => s_ctrl_addr_valid,
            reg_addr_writable => s_ctrl_addr_writable,
            reg_rdata         => s_ctrl_rdata,
            sample_data       => s_capture_data,
            sample_addr       => s_capture_addr
        );

    -- Control registers: the power-up defaults are top's generics, converted
    -- to the 16-bit register formats (dropping n fraction bits = / 2**n; the
    -- reals scaled and rounded: gains 0..1 x 32768 = Q1.15, rates = step /
    -- 256, ms x 48 = samples, samples x 32 = UQ11.5; the gate's dBFS -> the
    -- open level / 4, its ms -> 32768 / samples; the compressor's dB ->
    -- log2 units x 1024 (/ 6.0206 dB, no 10 ** here: the compressor works in
    -- logs), its ratio -> the slope 1 - 1/ratio x 65536, at most 65535;
    -- its attack shift needs no conversion).
    ctrl_stage : entity work.ctrl_regs
        generic map (
            g_default_out_gain        => g_gain / 2 ** 2,
            g_default_drive           => g_drive_gain / 2 ** 2,
            g_default_threshold       => g_threshold / 2 ** 7,
            g_default_depth           => integer(round(g_tremolo_depth * 32768.0)),
            g_default_rate            => integer(round(g_tremolo_rate_hz * 2.0 ** 32 / 48000.0 / 256.0)),
            g_default_delay           => integer(round(g_delay_ms / 1000.0 * 48000.0)),
            g_default_feedback        => integer(round(g_delay_feedback * 32768.0)),
            g_default_mix             => integer(round(g_delay_mix * 32768.0)),
            g_default_mod_rate        => integer(round(g_mod_rate_hz * 2.0 ** 32 / 48000.0 / 256.0)),
            g_default_mod_base        => integer(round(g_mod_base_ms / 1000.0 * 48000.0 * 32.0)),
            g_default_mod_depth       => integer(round(g_mod_depth_ms / 1000.0 * 48000.0 * 32.0)),
            g_default_mod_feedback    => integer(round(g_mod_feedback * 32768.0)),
            g_default_mod_mix         => integer(round(g_mod_mix * 32768.0)),
            g_default_reverb_feedback => integer(round(g_reverb_feedback * 32768.0)),
            g_default_reverb_damp     => integer(round(g_reverb_damp * 32768.0)),
            g_default_reverb_mix      => integer(round(g_reverb_mix * 32768.0)),
            g_default_gate_threshold  => integer(round(10.0 ** (g_gate_threshold_dbfs / 20.0) * 2.0 ** 23 / 4.0)),
            g_default_gate_fade       => integer(round(32768.0 / (g_gate_fade_ms / 1000.0 * 48000.0))),
            g_default_comp_threshold  => integer(round(g_comp_threshold_dbfs / (20.0 * log10(2.0)) * 1024.0)),
            g_default_comp_slope      => minimum(65535, integer(round((1.0 - 1.0 / g_comp_ratio) * 65536.0))),
            g_default_comp_makeup     => integer(round(g_comp_makeup_db / (20.0 * log10(2.0)) * 1024.0)),
            g_default_comp_attack     => g_comp_attack_shift,
            g_default_tone_cutoff     => g_tone_cutoff_row
        )
        port map (
            clk                 => s_clk,
            reset               => s_reset,
            reg_addr            => s_cmd_reg_addr,
            reg_data            => s_cmd_reg_data,
            reg_write           => s_cmd_reg_write,
            sw_distortion       => s_distortion,
            sw_soft             => s_soft_select,
            sw_tremolo          => s_tremolo,
            sw_tone             => s_tone,
            reg_addr_valid      => s_ctrl_addr_valid,
            reg_addr_writable   => s_ctrl_addr_writable,
            reg_rdata           => s_ctrl_rdata,
            fx_distortion       => s_fx_distortion,
            fx_soft             => s_fx_soft,
            fx_tremolo          => s_fx_tremolo,
            fx_tone             => s_fx_tone,
            out_gain            => s_out_gain,
            drive_gain          => s_drive_gain,
            threshold           => s_threshold,
            tremolo_depth       => s_tremolo_depth,
            tremolo_step        => s_tremolo_step,
            fx_delay            => s_fx_delay,
            delay_samples       => s_delay_samples,
            delay_feedback      => s_delay_feedback,
            delay_mix           => s_delay_mix,
            fx_mod              => s_fx_mod,
            mod_step            => s_mod_step,
            mod_base            => s_mod_base,
            mod_depth           => s_mod_depth,
            mod_feedback        => s_mod_feedback,
            mod_mix             => s_mod_mix,
            fx_reverb           => s_fx_reverb,
            reverb_feedback     => s_reverb_feedback,
            reverb_damp         => s_reverb_damp,
            reverb_mix          => s_reverb_mix,
            fx_gate             => s_fx_gate,
            gate_threshold      => s_gate_threshold,
            gate_fade           => s_gate_fade,
            fx_comp             => s_fx_comp,
            fx_notch            => s_fx_notch,
            comp_threshold      => s_comp_threshold,
            comp_slope          => s_comp_slope,
            comp_makeup         => s_comp_makeup,
            comp_attack         => s_comp_attack,
            comp_gain_reduction => s_comp_gain_reduction,
            capture_ready       => s_capture_ready,
            capture_start       => s_capture_start,
            tone_cutoff_row     => s_tone_cutoff_row
        );

    -- Reset synchroniser: two flip-flops on s_clk.
    reset_sync : process (s_clk) is
    begin

        if rising_edge(s_clk) then
            s_reset_meta <= s_reset_raw;  -- FF1 takes the raw input
            s_reset      <= s_reset_meta; -- FF2 (clean)
        end if;

    end process reset_sync;

    -- Switch synchronisers (SW0 .. SW3): two flip-flops each on s_clk, as
    -- reset_sync. The slide switches are not on s_clk, so they can change at
    -- any moment.
    switch_sync : process (s_clk) is
    begin

        if rising_edge(s_clk) then
            s_distortion_meta <= s_distortion_raw;    -- FF1 takes the raw input
            s_distortion      <= s_distortion_meta;   -- FF2 (clean)

            s_soft_select_meta <= s_soft_select_raw;  -- FF1 takes the raw input
            s_soft_select      <= s_soft_select_meta; -- FF2 (clean)

            s_tremolo_meta <= s_tremolo_raw;          -- FF1 takes the raw input
            s_tremolo      <= s_tremolo_meta;         -- FF2 (clean)

            s_tone_meta <= s_tone_raw;                -- FF1 takes the raw input
            s_tone      <= s_tone_meta;               -- FF2 (clean)
        end if;

    end process switch_sync;

    s_distortion_raw  <= distortion_sw;
    s_soft_select_raw <= soft_clip_sw;
    s_tremolo_raw     <= tremolo_sw;
    s_tone_raw        <= tone_sw;
    s_reset_raw       <= reset_btn or not s_locked;
    led_locked        <= s_locked;

    -- Notch mux: on -> the hum notch's output; off -> i2s_rx's, straight
    -- through. Sample and valid switch together.
    s_notched_sample       <= s_notch_sample when s_fx_notch = '1' else
                              s_rx_sample;
    s_notched_sample_valid <= s_notch_sample_valid when s_fx_notch = '1' else
                              s_rx_sample_valid;

    -- Gate mux, from ctrl_regs' bit (PC only): on -> the gate's output; off
    -- -> the notch mux's, straight through. Sample and valid switch together. Its
    -- output feeds the compressor and the comp mux.
    s_gated_sample       <= s_gate_sample when s_fx_gate = '1' else
                            s_notched_sample;
    s_gated_sample_valid <= s_gate_sample_valid when s_fx_gate = '1' else
                            s_notched_sample_valid;

    -- Comp mux, from ctrl_regs' bit (PC only): on -> the compressor's output;
    -- off -> the gate mux's, straight through. Its output feeds all three
    -- distortion paths, dry included.
    s_in_sample       <= s_comp_sample when s_fx_comp = '1' else
                         s_gated_sample;
    s_in_sample_valid <= s_comp_sample_valid when s_fx_comp = '1' else
                         s_gated_sample_valid;

    -- Distortion mux, from ctrl_regs' bits (switch or PC): distortion off ->
    -- dry, straight from the comp mux (soft ignored); distortion on -> soft picks
    -- soft clip ('1') or hard clip ('0'). Sample and valid switch together.
    -- The paths have different delays (hard 2 clocks, soft 4, dry 0); that's
    -- fine, the blocks after only act on valid.
    -- The last branch has no condition, so every setting has an answer (no
    -- latch).
    s_fx_sample <= s_in_sample when s_fx_distortion = '0' else  -- distortion off: dry
                   s_soft_clip_sample when s_fx_soft = '1' else -- soft on: soft clip
                   s_clip_sample;                               -- soft off: hard clip

    s_fx_sample_valid <= s_in_sample_valid when s_fx_distortion = '0' else
                         s_soft_clip_sample_valid when s_fx_soft = '1' else
                         s_clip_sample_valid;

    -- Tremolo mux, from ctrl_regs' bit (switch or PC): off -> the distortion
    -- mux's output, straight through; on -> the tremolo's. The tremolo runs
    -- all the time, so switching is instant (its LFO keeps its place either
    -- way).
    s_mod_sample <= s_fx_sample when s_fx_tremolo = '0' else -- tremolo off
                    s_tremolo_sample;                        -- tremolo on

    s_mod_sample_valid <= s_fx_sample_valid when s_fx_tremolo = '0' else
                          s_tremolo_sample_valid;

    -- Tone mux, from SW3 or the PC (ctrl_regs): off -> the tremolo mux's output,
    -- straight through; on -> the filtered one. The filter runs all the
    -- time, so its state is always up to date and switching is instant.
    s_eq_sample <= s_mod_sample when s_fx_tone = '0' else -- tone filter off
                   s_lowpass_sample;                      -- tone filter on

    s_eq_sample_valid <= s_mod_sample_valid when s_fx_tone = '0' else
                         s_lowpass_sample_valid;

    -- Chorus mux, from the PC (ctrl_regs; no switch left): off -> the tone
    -- mux's output, straight through; on -> the swept one. The mod delay
    -- runs all the time, so its buffer is always full and switching is
    -- instant.
    s_chorus_sample       <= s_mod_delay_sample when s_fx_mod = '1' else
                             s_eq_sample;
    s_chorus_sample_valid <= s_mod_delay_sample_valid when s_fx_mod = '1' else
                             s_eq_sample_valid;

    -- Delay mux, from the PC (ctrl_regs; no switch left): off -> the chorus
    -- mux's output, straight through; on -> the delay's. The delay runs all
    -- the time, so its buffer is always full and switching is instant.
    s_time_sample       <= s_chorus_sample when s_fx_delay = '0' else -- delay off
                           s_delay_sample;                            -- delay on
    s_time_sample_valid <= s_chorus_sample_valid when s_fx_delay = '0' else
                           s_delay_sample_valid;

    -- Reverb mux, from the PC (ctrl_regs; no switch left): off -> the delay
    -- mux's output, straight through; on -> the reverb's. The reverb runs
    -- all the time, like the delay, so switching is instant (and turning it
    -- on can bring in a tail that was already building).
    s_space_sample       <= s_reverb_sample when s_fx_reverb = '1' else -- reverb on
                            s_time_sample;                              -- reverb off
    s_space_sample_valid <= s_reverb_sample_valid when s_fx_reverb = '1' else
                            s_time_sample_valid;

    -- One set of I2S clocks for both Pmod rows.
    da_mclk <= s_mclk;
    ad_mclk <= s_mclk;
    da_lrck <= s_lrck;
    da_sclk <= s_sclk;
    ad_lrck <= s_lrck;
    ad_sclk <= s_sclk;

end architecture rtl;

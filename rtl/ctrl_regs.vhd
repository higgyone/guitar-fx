-- ctrl_regs: the settings the PC can write and read over the UART, and the
-- switch-or-PC choice for the effects. Written by cmd_decoder (one write per
-- 3-byte command); read back the same way.
--
-- Register map (16-bit values, as the PC sends them):
--   0x00 R/W control: bit 0 distortion on, bit 1 soft clip (else hard),
--                     bit 2 tremolo on, bit 3 tone filter on,
--                     bit 4 delay on (PC only), bit 5 mod delay on
--                     (PC only), bit 6 reverb on (PC only), bit 7 PC
--                     control, bit 8 noise gate on (PC only), bit 9
--                     compressor on (PC only), bit 10 hum notch on
--                     (PC only)
--   0x01 R/W output gain, Q3.13   -> out_gain   = value & "00"      (Q3.15)
--   0x02 R/W drive gain,  Q3.13   -> drive_gain = value & "00"      (Q3.15)
--   0x03 R/W clip threshold, Q0.16 -> threshold = value & 7 zeros   (Q0.23)
--   0x04 R/W tremolo depth, Q1.15 unsigned, 0 .. 1.0 (0x8000)
--            -> tremolo_depth = "00" & value (18-bit signed Q.15)
--   0x05 R/W tremolo rate, phase step / 256 (step 0.00286 Hz, max 187 Hz)
--            -> tremolo_step = 8 zeros & value & 8 zeros (32 bits)
--   0x06 R/W delay time, in samples (48 kHz), 1 .. 0x7FFF (683 ms)
--            -> delay_samples = bits 14..0; 0x8000 and above clamp to
--               0x7FFF (the register keeps what was written)
--   0x07 R/W delay feedback, Q1.15 unsigned, 0 .. below 1.0
--            -> delay_feedback = "00" & value (delay_stage clamps >= 1.0)
--   0x08 R/W delay mix, Q1.15 unsigned, 0 dry .. 1.0 (0x8000) echo only
--            -> delay_mix = "00" & value
--   0x09 R/W mod rate, phase step / 256, same format as 0x05
--            -> mod_step = 8 zeros & value & 8 zeros (32 bits)
--   0x0A R/W mod base delay, UQ11.5 samples (integer = samples x 32)
--            -> mod_base = value, unchanged
--   0x0B R/W mod depth (sweep size), UQ11.5 samples
--            -> mod_depth = value, unchanged
--   0x0C R/W mod feedback, Q1.15 unsigned, like 0x07
--            -> mod_feedback = "00" & value
--   0x0D R/W mod mix, Q1.15 unsigned, like 0x08
--            -> mod_mix = "00" & value
--            (no clamps here: mod_delay_stage clamps the delay, feedback
--            and mix itself)
--   0x0E, 0x0F: not used (the reverb's three are kept together at 0x11)
--   0x10 R   live state: bits 0..3 the effects actually on, bits 4..6 the
--            switches SW0..SW2, bit 7 PC control, bit 8 the switch SW3,
--            bit 9 the delay actually on, bit 10 the mod delay actually on,
--            bit 11 the reverb actually on, bit 12 the noise gate actually
--            on, bit 13 the compressor actually on, bit 14 the hum notch
--            actually on
--   0x11 R/W reverb feedback (room size), Q1.15 unsigned
--            -> reverb_feedback = "00" & value
--   0x12 R/W reverb damping, Q1.15 unsigned
--            -> reverb_damp = "00" & value
--   0x13 R/W reverb mix, Q1.15 unsigned, 0 dry .. 1.0 (0x8000) reverb only
--            -> reverb_mix = "00" & value
--            (no clamps here: reverb_stage clamps feedback to 0.98, damp to
--            0.4 and mix to 1.0 itself)
--   0x14 R/W noise gate open threshold, Q1.23 units / 4 (open = value << 2;
--            2097 = -60 dBFS; close is half of open, 6 dB lower)
--            -> gate_threshold = value, unchanged
--   0x15 R/W noise gate fade step, Q.15 per sample (16: 1.0 to 0 in 2048
--            samples, 42.7 ms)
--            -> gate_fade = value, unchanged
--   0x16 R/W compressor threshold, log2 units x 1024, signed (two's
--            complement), 0 or below: round(dBFS / 6.0206 x 1024);
--            -24 dBFS = -4082 (0xF00E)
--            -> comp_threshold = signed(value), unchanged
--   0x17 R/W compressor ratio as the slope 1 - 1/ratio, Q0.16: 1:1 = 0,
--            4:1 = 49152, inf:1 = 65535
--            -> comp_slope = value, unchanged
--   0x18 R/W compressor make-up gain, log2 units x 1024, 0 .. 4095
--            (0 .. +24.07 dB; +6 dB = 1020)
--            -> comp_makeup = bits 11..0; 0x1000 and above clamp to 0xFFF
--               (the register keeps what was written), as the delay time
--   0x19 R   compressor gain reduction (the meter), log2 units x 1024
--            (1024 = 6.02 dB), straight from the compressor
--   0x1A R/W compressor attack shift n, 4 .. 8: the envelope closes 1/2**n
--            of the gap per sample, about 2**n samples (4 = 0.33 ms,
--            6 = 1.3 ms, 8 = 5.3 ms)
--            -> comp_attack = value, clamped to 4 .. 8 (the register keeps
--               what was written)
--   0x1B R/W sample capture for the spectrum: writing bit 0 = 1 starts one
--            (capture_start, one clock; nothing is stored here); reading
--            gives capture_ready in bit 0
--   0x1C R   the captured samples: cmd_decoder sends them itself; here it is
--            only marked as a register that can be read
--   0x1D R/W tone cutoff, a row of tone_stage's table, 0 .. 63: 500 Hz * 16
--            ** (row / 63), so 0 = 500 Hz, 41 = 3038 Hz, 63 = 8 kHz
--            -> tone_cutoff_row = value, 64 and above give 63 (the register
--               keeps what was written)
--   0x7F R   version (g_version)
-- Padding with zeros at the bottom adds fraction bits: same value, the sign
-- bit stays on top. Any other register: not valid (cmd_decoder replies NAK);
-- writing 0x10, 0x19, 0x1C or 0x7F: not writable (NAK too).
--
-- reg_addr bit 7 is cmd_decoder's read flag; the register number is bits
-- 6..0. reg_addr_valid, reg_addr_writable and reg_rdata answer straight
-- away (no clock), so they are ready long before the command's third byte.
--
-- Switches or PC: while bit 7 of 0x00 is '0' (the default), fx_* follow the
-- board switches (sw_*); once the PC sets it, fx_* follow bits 0..6, 8..10.
-- The delay, the mod delay, the reverb, the noise gate, the compressor and
-- the hum notch have no switch (all four switches are taken): each is off
-- unless the PC turns it on.
--
-- Reset (and power-up) sets every register to its default generic, given in
-- the register formats above; the defaults match the pedal's fixed settings
-- before the UART, so with no PC it behaves exactly as before.
--
-- Testbench: sim/ctrl_regs_tb.vhd. Design notes: docs/uart.md, section 5.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity ctrl_regs is
    generic (
        g_default_ctrl            : natural := 0;     -- bit 7 = 0: switches decide
        g_default_out_gain        : natural := 256;   -- Q3.13: 1/32
        g_default_drive           : natural := 16384; -- Q3.13: x2.0
        g_default_threshold       : natural := 8192;  -- Q0.16: 0.125
        g_default_depth           : natural := 16384; -- Q1.15: 0.5
        g_default_rate            : natural := 1748;  -- step / 256: 5 Hz at 48 kHz
        g_default_delay           : natural := 12000; -- samples: 250 ms at 48 kHz
        g_default_feedback        : natural := 16384; -- Q1.15: 0.5
        g_default_mix             : natural := 16384; -- Q1.15: 0.5
        g_default_mod_rate        : natural := 87;    -- step / 256: 0.25 Hz at 48 kHz
        g_default_mod_base        : natural := 1536;  -- UQ11.5: 48 samples = 1 ms at 48 kHz
        g_default_mod_depth       : natural := 7680;  -- UQ11.5: 240 samples = 5 ms (sweep 1 .. 6 ms)
        g_default_mod_feedback    : natural := 16384; -- Q1.15: 0.5
        g_default_mod_mix         : natural := 16384; -- Q1.15: 0.5
        g_default_reverb_feedback : natural := 27525; -- Q1.15: 0.84 (Freeverb's room 0.5)
        g_default_reverb_damp     : natural := 6554;  -- Q1.15: 0.2 (Freeverb's damp 0.5 x 0.4)
        g_default_reverb_mix      : natural := 8192;  -- Q1.15: 0.25
        g_default_gate_threshold  : natural := 2097;  -- -60 dBFS: open = reg << 2 = 8388 of 2**23
        g_default_gate_fade       : natural := 16;    -- Q.15 per sample: 42.7 ms
        -- integer, not natural: the threshold default is negative
        g_default_comp_threshold : integer := -4082; -- log2 units x 1024: -24 dBFS
        g_default_comp_slope     : natural := 49152; -- Q0.16: 4:1
        g_default_comp_makeup    : natural := 1020;  -- log2 units x 1024: +6 dB
        g_default_comp_attack    : natural := 8;     -- attack shift, 4 .. 8: 5.3 ms
        g_default_tone_cutoff    : natural := 41;    -- table row, 0 .. 63: 3038 Hz
        g_version                : natural := 12     -- read back at 0x7F (12: UART at 921 600 baud)
    );
    port (
        clk   : in    std_logic; -- s_clk, 98.305 MHz
        reset : in    std_logic; -- synchronous, active high
        -- from cmd_decoder: a write, and the register being addressed
        reg_addr  : in    std_logic_vector(7 downto 0);  -- bit 7 = read flag, 6..0 = register
        reg_data  : in    std_logic_vector(15 downto 0); -- value to write
        reg_write : in    std_logic;                     -- one-clock pulse: store reg_data
        -- the board switches, already synchronised in top
        sw_distortion : in    std_logic; -- SW0
        sw_soft       : in    std_logic; -- SW1
        sw_tremolo    : in    std_logic; -- SW2
        sw_tone       : in    std_logic; -- SW3
        -- to cmd_decoder: answers about reg_addr, no clock
        reg_addr_valid    : out   std_logic;                     -- '1': the register exists
        reg_addr_writable : out   std_logic;                     -- '1': it can be written
        reg_rdata         : out   std_logic_vector(15 downto 0); -- its value, for a read
        -- to the effects
        fx_distortion  : out   std_logic;             -- effective: switch or PC
        fx_soft        : out   std_logic;
        fx_tremolo     : out   std_logic;
        fx_tone        : out   std_logic;
        fx_mod         : out   std_logic;             -- effective: PC only, no switch
        out_gain       : out   signed(17 downto 0);   -- Q3.15, to output_gain_stage
        drive_gain     : out   signed(17 downto 0);   -- Q3.15, to drive_gain_stage
        threshold      : out   unsigned(22 downto 0); -- Q0.23, to clip_stage
        tremolo_depth  : out   signed(17 downto 0);   -- Q.15, to tremolo_stage
        tremolo_step   : out   unsigned(31 downto 0); -- phase step, to tremolo_stage
        fx_delay       : out   std_logic;             -- effective: PC only, no switch
        delay_samples  : out   unsigned(14 downto 0); -- samples back, to delay_stage
        delay_feedback : out   signed(17 downto 0);   -- Q.15, to delay_stage
        delay_mix      : out   signed(17 downto 0);   -- Q.15, to delay_stage

        mod_step     : out   unsigned(31 downto 0); -- phase step, to mod_delay_stage
        mod_base     : out   unsigned(15 downto 0); -- UQ11.5, to mod_delay_stage
        mod_depth    : out   unsigned(15 downto 0); -- UQ11.5, to mod_delay_stage
        mod_feedback : out   signed(17 downto 0);   -- Q.15, to mod_delay_stage
        mod_mix      : out   signed(17 downto 0);   -- Q.15, to mod_delay_stage

        fx_reverb       : out   std_logic;             -- effective: PC only, no switch
        reverb_feedback : out   signed(17 downto 0);   -- Q.15, to reverb_stage
        reverb_damp     : out   signed(17 downto 0);   -- Q.15, to reverb_stage
        reverb_mix      : out   signed(17 downto 0);   -- Q.15, to reverb_stage
        fx_gate         : out   std_logic;             -- effective: PC only, no switch
        gate_threshold  : out   unsigned(15 downto 0); -- open = value << 2, to noise_gate
        gate_fade       : out   unsigned(15 downto 0); -- Q.15 per sample, to noise_gate

        fx_notch            : out   std_logic;             -- effective: PC only, no switch
        fx_comp             : out   std_logic;             -- effective: PC only, no switch
        comp_threshold      : out   signed(15 downto 0);   -- log2 units x 1024, to compressor
        comp_slope          : out   unsigned(15 downto 0); -- Q0.16, to compressor
        comp_makeup         : out   unsigned(11 downto 0); -- log2 units x 1024, to compressor
        comp_attack         : out   unsigned(3 downto 0);  -- attack shift, 4 .. 8, to compressor
        comp_gain_reduction : in    unsigned(15 downto 0); -- from compressor: read at 0x19

        capture_ready : in    std_logic; -- from sample_capture: '1' when the whole block is stored
        capture_start : out   std_logic; -- to sample_capture: one-clock pulse, capture a block now

        tone_cutoff_row : out   natural range 0 to 63 -- to tone_stage: which cutoff, 0 = 500 Hz, 63 = 8 kHz
    );
end entity ctrl_regs;

architecture rtl of ctrl_regs is

    -- Register numbers, in hex as in the register map above.
    -- A stored register's number and value have matching names: c_reg_delay is
    -- the number, s_reg_delay the value.
    constant c_reg_ctrl            : natural := 16#00#;
    constant c_reg_out_gain        : natural := 16#01#;
    constant c_reg_drive           : natural := 16#02#;
    constant c_reg_threshold       : natural := 16#03#;
    constant c_reg_tremolo_depth   : natural := 16#04#;
    constant c_reg_tremolo_rate    : natural := 16#05#;
    constant c_reg_delay           : natural := 16#06#;
    constant c_reg_delay_feedback  : natural := 16#07#;
    constant c_reg_delay_mix       : natural := 16#08#;
    constant c_reg_mod_rate        : natural := 16#09#;
    constant c_reg_mod_base        : natural := 16#0A#;
    constant c_reg_mod_depth       : natural := 16#0B#;
    constant c_reg_mod_feedback    : natural := 16#0C#;
    constant c_reg_mod_mix         : natural := 16#0D#;
    constant c_reg_live            : natural := 16#10#; -- read only: what is really on
    constant c_reg_reverb_feedback : natural := 16#11#;
    constant c_reg_reverb_damp     : natural := 16#12#;
    constant c_reg_reverb_mix      : natural := 16#13#;
    constant c_reg_gate_threshold  : natural := 16#14#;
    constant c_reg_gate_fade       : natural := 16#15#;
    constant c_reg_comp_threshold  : natural := 16#16#;
    constant c_reg_comp_slope      : natural := 16#17#;
    constant c_reg_comp_makeup     : natural := 16#18#;
    constant c_reg_comp_reduction  : natural := 16#19#; -- read only: the compressor's meter
    constant c_reg_comp_attack     : natural := 16#1A#;
    constant c_reg_capture         : natural := 16#1B#; -- write: start a capture; read: is it ready
    constant c_reg_samples         : natural := 16#1C#; -- read only: sent by cmd_decoder
    constant c_reg_tone_cutoff     : natural := 16#1D#;
    constant c_reg_version         : natural := 16#7F#; -- read only

    -- The last row of tone_stage's table of cutoffs (its c_rows - 1).
    constant c_last_tone_row : natural := 63;

    -- Stored registers 0x00 .. 0x0D, 0x11 .. 0x18, 0x1A and 0x1D (16 bits each,
    -- as the PC sends them), starting at the defaults (power-up; reset sets them
    -- again).
    signal s_reg_ctrl            : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_ctrl, 16));
    signal s_reg_out_gain        : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_out_gain, 16));
    signal s_reg_drive           : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_drive, 16));
    signal s_reg_threshold       : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_threshold, 16));
    signal s_reg_tremolo_depth   : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_depth, 16));
    signal s_reg_tremolo_rate    : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_rate, 16));
    signal s_reg_delay           : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_delay, 16));
    signal s_reg_delay_feedback  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_feedback, 16));
    signal s_reg_delay_mix       : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mix, 16));
    signal s_reg_mod_rate        : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mod_rate, 16));
    signal s_reg_mod_base        : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mod_base, 16));
    signal s_reg_mod_depth       : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mod_depth, 16));
    signal s_reg_mod_feedback    : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mod_feedback, 16));
    signal s_reg_mod_mix         : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_mod_mix, 16));
    signal s_reg_reverb_feedback : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_reverb_feedback, 16));
    signal s_reg_reverb_damp     : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_reverb_damp, 16));
    signal s_reg_reverb_mix      : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_reverb_mix, 16));
    signal s_reg_gate_threshold  : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_gate_threshold, 16));
    signal s_reg_gate_fade       : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_gate_fade, 16));
    -- The threshold default is negative: to_signed, not to_unsigned.
    signal s_reg_comp_threshold : std_logic_vector(15 downto 0) := std_logic_vector(to_signed(g_default_comp_threshold, 16));
    signal s_reg_comp_slope     : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_comp_slope, 16));
    signal s_reg_comp_makeup    : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_comp_makeup, 16));
    signal s_reg_comp_attack    : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_comp_attack, 16));
    signal s_reg_tone_cutoff    : std_logic_vector(15 downto 0) := std_logic_vector(to_unsigned(g_default_tone_cutoff, 16));

    signal s_addr       : natural range 0 to 127;        -- register number: reg_addr bits 6..0
    signal s_pc_control : std_logic;                     -- register 0x00 bit 7
    signal s_live       : std_logic_vector(15 downto 0); -- register 0x10: the live state

    signal s_capture_start : std_logic := '0'; -- one-clock pulse: capture a block now

begin

    s_addr <= to_integer(unsigned(reg_addr(6 downto 0)));

    -- Writes (clocked): reset loads the defaults; a reg_write pulse stores
    -- reg_data in the register s_addr names. Read-only and unknown numbers
    -- store nothing (cmd_decoder only writes valid, writable ones anyway).
    write_proc : process (clk) is
    begin

        if rising_edge(clk) then
            -- Default: no start, so a start lasts one clock.
            s_capture_start <= '0';

            if (reset = '1') then
                s_reg_ctrl            <= std_logic_vector(to_unsigned(g_default_ctrl, 16));
                s_reg_out_gain        <= std_logic_vector(to_unsigned(g_default_out_gain, 16));
                s_reg_drive           <= std_logic_vector(to_unsigned(g_default_drive, 16));
                s_reg_threshold       <= std_logic_vector(to_unsigned(g_default_threshold, 16));
                s_reg_tremolo_depth   <= std_logic_vector(to_unsigned(g_default_depth, 16));
                s_reg_tremolo_rate    <= std_logic_vector(to_unsigned(g_default_rate, 16));
                s_reg_delay           <= std_logic_vector(to_unsigned(g_default_delay, 16));
                s_reg_delay_feedback  <= std_logic_vector(to_unsigned(g_default_feedback, 16));
                s_reg_delay_mix       <= std_logic_vector(to_unsigned(g_default_mix, 16));
                s_reg_mod_rate        <= std_logic_vector(to_unsigned(g_default_mod_rate, 16));
                s_reg_mod_base        <= std_logic_vector(to_unsigned(g_default_mod_base, 16));
                s_reg_mod_depth       <= std_logic_vector(to_unsigned(g_default_mod_depth, 16));
                s_reg_mod_feedback    <= std_logic_vector(to_unsigned(g_default_mod_feedback, 16));
                s_reg_mod_mix         <= std_logic_vector(to_unsigned(g_default_mod_mix, 16));
                s_reg_reverb_feedback <= std_logic_vector(to_unsigned(g_default_reverb_feedback, 16));
                s_reg_reverb_damp     <= std_logic_vector(to_unsigned(g_default_reverb_damp, 16));
                s_reg_reverb_mix      <= std_logic_vector(to_unsigned(g_default_reverb_mix, 16));
                s_reg_gate_threshold  <= std_logic_vector(to_unsigned(g_default_gate_threshold, 16));
                s_reg_gate_fade       <= std_logic_vector(to_unsigned(g_default_gate_fade, 16));
                s_reg_comp_threshold  <= std_logic_vector(to_signed(g_default_comp_threshold, 16));
                s_reg_comp_slope      <= std_logic_vector(to_unsigned(g_default_comp_slope, 16));
                s_reg_comp_makeup     <= std_logic_vector(to_unsigned(g_default_comp_makeup, 16));
                s_reg_comp_attack     <= std_logic_vector(to_unsigned(g_default_comp_attack, 16));
                s_reg_tone_cutoff     <= std_logic_vector(to_unsigned(g_default_tone_cutoff, 16));
            elsif (reg_write = '1') then

                case s_addr is

                    when c_reg_ctrl =>

                        s_reg_ctrl <= reg_data;

                    when c_reg_out_gain =>

                        s_reg_out_gain <= reg_data;

                    when c_reg_drive =>

                        s_reg_drive <= reg_data;

                    when c_reg_threshold =>

                        s_reg_threshold <= reg_data;

                    when c_reg_tremolo_depth =>

                        s_reg_tremolo_depth <= reg_data;

                    when c_reg_tremolo_rate =>

                        s_reg_tremolo_rate <= reg_data;

                    when c_reg_delay =>

                        s_reg_delay <= reg_data;

                    when c_reg_delay_feedback =>

                        s_reg_delay_feedback <= reg_data;

                    when c_reg_delay_mix =>

                        s_reg_delay_mix <= reg_data;

                    when c_reg_mod_rate =>

                        s_reg_mod_rate <= reg_data;

                    when c_reg_mod_base =>

                        s_reg_mod_base <= reg_data;

                    when c_reg_mod_depth =>

                        s_reg_mod_depth <= reg_data;

                    when c_reg_mod_feedback =>

                        s_reg_mod_feedback <= reg_data;

                    when c_reg_mod_mix =>

                        s_reg_mod_mix <= reg_data;

                    when c_reg_reverb_feedback =>

                        s_reg_reverb_feedback <= reg_data;

                    when c_reg_reverb_damp =>

                        s_reg_reverb_damp <= reg_data;

                    when c_reg_reverb_mix =>

                        s_reg_reverb_mix <= reg_data;

                    when c_reg_gate_threshold =>

                        s_reg_gate_threshold <= reg_data;

                    when c_reg_gate_fade =>

                        s_reg_gate_fade <= reg_data;

                    when c_reg_comp_threshold =>

                        s_reg_comp_threshold <= reg_data;

                    when c_reg_comp_slope =>

                        s_reg_comp_slope <= reg_data;

                    when c_reg_comp_makeup =>

                        s_reg_comp_makeup <= reg_data;

                    when c_reg_comp_attack =>

                        s_reg_comp_attack <= reg_data;

                    when c_reg_capture =>

                        s_capture_start <= reg_data(0);

                    when c_reg_tone_cutoff =>

                        s_reg_tone_cutoff <= reg_data;

                    when others =>

                        null;             -- read-only or unknown

                end case;

            end if;
        end if;

    end process write_proc;

    -- Reads (no clock): answers about reg_addr straight away. Every output
    -- is given a default first, so each one is assigned on every path;
    -- without that, synthesis would build a latch to hold the old value.
    read_proc : process (all) is
    begin

        reg_rdata         <= (others => '0');
        reg_addr_valid    <= '0';
        reg_addr_writable <= '0';

        case s_addr is

            when c_reg_ctrl =>

                reg_rdata         <= s_reg_ctrl;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_out_gain =>

                reg_rdata         <= s_reg_out_gain;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_drive =>

                reg_rdata         <= s_reg_drive;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_threshold =>

                reg_rdata         <= s_reg_threshold;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_tremolo_depth =>

                reg_rdata         <= s_reg_tremolo_depth;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_tremolo_rate =>

                reg_rdata         <= s_reg_tremolo_rate;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_delay =>

                reg_rdata         <= s_reg_delay;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_delay_feedback =>

                reg_rdata         <= s_reg_delay_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_delay_mix =>

                reg_rdata         <= s_reg_delay_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_mod_rate =>

                reg_rdata         <= s_reg_mod_rate;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_mod_base =>

                reg_rdata         <= s_reg_mod_base;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_mod_depth =>

                reg_rdata         <= s_reg_mod_depth;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_mod_feedback =>

                reg_rdata         <= s_reg_mod_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_mod_mix =>

                reg_rdata         <= s_reg_mod_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_live =>                                                                -- live state: read only

                reg_rdata      <= s_live;
                reg_addr_valid <= '1';

            when c_reg_reverb_feedback =>

                reg_rdata         <= s_reg_reverb_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_reverb_damp =>

                reg_rdata         <= s_reg_reverb_damp;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_reverb_mix =>

                reg_rdata         <= s_reg_reverb_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_gate_threshold =>

                reg_rdata         <= s_reg_gate_threshold;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_gate_fade =>

                reg_rdata         <= s_reg_gate_fade;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_comp_threshold =>

                reg_rdata         <= s_reg_comp_threshold;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_comp_slope =>

                reg_rdata         <= s_reg_comp_slope;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_comp_makeup =>

                reg_rdata         <= s_reg_comp_makeup;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_comp_reduction =>                                                      -- gain reduction: read only

                reg_rdata      <= std_logic_vector(comp_gain_reduction);
                reg_addr_valid <= '1';

            when c_reg_comp_attack =>

                reg_rdata         <= s_reg_comp_attack;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_capture =>

                reg_rdata(0)      <= capture_ready;                                           -- '1': the whole block is stored
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_samples =>                                                             -- the samples: read only, sent by cmd_decoder

                reg_addr_valid <= '1';

            when c_reg_tone_cutoff =>

                reg_rdata         <= s_reg_tone_cutoff;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when c_reg_version =>                                                             -- version: read only

                reg_rdata      <= std_logic_vector(to_unsigned(g_version, 16));
                reg_addr_valid <= '1';

            when others =>

                null;                                                                         -- unknown: stays not valid

        end case;

    end process read_proc;

    -- Switches or PC: control bit 7 picks where each effect's on/off comes
    -- from (a 2-input mux per effect).
    s_pc_control  <= s_reg_ctrl(7);
    fx_distortion <= s_reg_ctrl(0) when s_pc_control = '1' else
                     sw_distortion;
    fx_soft       <= s_reg_ctrl(1) when s_pc_control = '1' else
                     sw_soft;
    fx_tremolo    <= s_reg_ctrl(2) when s_pc_control = '1' else
                     sw_tremolo;
    fx_tone       <= s_reg_ctrl(3) when s_pc_control = '1' else
                     sw_tone;
    fx_delay      <= s_reg_ctrl(4) when s_pc_control = '1' else
                     '0';
    fx_mod        <= s_reg_ctrl(5) when s_pc_control = '1' else
                     '0';
    fx_reverb     <= s_reg_ctrl(6) when s_pc_control = '1' else
                     '0';
    fx_gate       <= s_reg_ctrl(8) when s_pc_control = '1' else
                     '0';
    fx_comp       <= s_reg_ctrl(9) when s_pc_control = '1' else
                     '0';
    fx_notch      <= s_reg_ctrl(10) when s_pc_control = '1' else
                     '0';

    -- Settings to the effects: zeros at the bottom add fraction bits; zeros
    -- on top widen an unsigned value (the depth is unsigned until "00" makes
    -- it a positive signed number). The step is in turns per sample:
    -- register Q0.24, step Q0.32 (2**32 = one turn).
    out_gain        <= signed(s_reg_out_gain) & "00";                          -- Q3.13 -> Q3.15
    drive_gain      <= signed(s_reg_drive) & "00";                             -- Q3.13 -> Q3.15
    threshold       <= unsigned(s_reg_threshold) & "0000000";                  -- Q0.16 -> Q0.23
    tremolo_depth   <= signed("00" & s_reg_tremolo_depth);                     -- Q1.15 -> Q.15
    tremolo_step    <= unsigned("00000000" & s_reg_tremolo_rate & "00000000"); -- Q0.24 -> Q0.32
    delay_feedback  <= signed("00" & s_reg_delay_feedback);                    -- Q1.15 -> Q.15
    delay_mix       <= signed("00" & s_reg_delay_mix);                         -- Q1.15 -> Q.15
    mod_step        <= unsigned("00000000" & s_reg_mod_rate & "00000000");     -- Q0.24 -> Q0.32
    mod_base        <= unsigned(s_reg_mod_base);                               -- UQ11.5, unchanged
    mod_depth       <= unsigned(s_reg_mod_depth);                              -- UQ11.5, unchanged
    mod_feedback    <= signed("00" & s_reg_mod_feedback);                      -- Q1.15 -> Q.15
    mod_mix         <= signed("00" & s_reg_mod_mix);                           -- Q1.15 -> Q.15
    reverb_feedback <= signed("00" & s_reg_reverb_feedback);                   -- Q1.15 -> Q.15
    reverb_damp     <= signed("00" & s_reg_reverb_damp);                       -- Q1.15 -> Q.15
    reverb_mix      <= signed("00" & s_reg_reverb_mix);                        -- Q1.15 -> Q.15
    gate_threshold  <= unsigned(s_reg_gate_threshold);                         -- unchanged, unsigned
    gate_fade       <= unsigned(s_reg_gate_fade);                              -- unchanged, unsigned
    comp_threshold  <= signed(s_reg_comp_threshold);
    comp_slope      <= unsigned(s_reg_comp_slope);

    -- Make-up clamp: the register is 16 bits, comp_makeup 12. Any of bits
    -- 15..12 set means 4096 or more: give the maximum (0xFFF, +24 dB) rather
    -- than drop the bits and wrap to a small gain (as the delay time below).
    comp_makeup <= unsigned(s_reg_comp_makeup(11 downto 0)) when s_reg_comp_makeup(15 downto 12) = "0000" else
                   (others => '1');

    -- Attack clamp: the compressor takes shifts 4 .. 8 only. Compares all 16
    -- bits: 20 (low 4 bits = 4) must give 8, not 4.
    comp_attack <= to_unsigned(4, 4) when unsigned(s_reg_comp_attack) < 4 else
                   to_unsigned(8, 4) when unsigned(s_reg_comp_attack) > 8 else
                   unsigned(s_reg_comp_attack(3 downto 0));

    -- Delay time clamp: the register is 16 bits, delay_samples 15. Bit 15
    -- set means 32768 or more, so give the maximum (0x7FFF, 683 ms) rather
    -- than drop the bit and wrap to a short delay.
    delay_samples <= (others => '1') when s_reg_delay(15) = '1' else
                     unsigned(s_reg_delay(14 downto 0));

    -- Row limit: the register is 16 bits, but the table stops at
    -- c_last_tone_row. Compares all 16 bits: 64 (low 6 bits = 0) must give the
    -- last row, not row 0.
    tone_cutoff_row <= to_integer(unsigned(s_reg_tone_cutoff(5 downto 0))) when unsigned(s_reg_tone_cutoff) <= c_last_tone_row else
                       c_last_tone_row;

    capture_start <= s_capture_start;

    -- Register 0x10: what the effects are really doing, and the switches.
    s_live <=
    (
        0      => fx_distortion,
        1      => fx_soft,
        2      => fx_tremolo,
        3      => fx_tone,
        4      => sw_distortion,
        5      => sw_soft,
        6      => sw_tremolo,
        7      => s_pc_control,
        8      => sw_tone,
        9      => fx_delay,
        10     => fx_mod,
        11     => fx_reverb,
        12     => fx_gate,
        13     => fx_comp,
        14     => fx_notch,
        others => '0'
    );

end architecture rtl;

-- ctrl_regs: the settings the PC can write and read over the UART, and the
-- switch-or-PC choice for the effects. Written by cmd_decoder (one write per
-- 3-byte command); read back the same way.
--
-- Register map (16-bit values, as the PC sends them):
--   0x00 R/W control: bit 0 distortion on, bit 1 soft clip (else hard),
--                     bit 2 tremolo on, bit 3 tone filter on,
--                     bit 4 delay on (PC only), bit 5 mod delay on
--                     (PC only), bit 6 reverb on (PC only), bit 7 PC
--                     control, bit 8 noise gate on (PC only)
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
--            on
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
--   0x7F R   version (g_version)
-- Padding with zeros at the bottom adds fraction bits: same value, the sign
-- bit stays on top. Any other register: not valid (cmd_decoder replies NAK);
-- writing 0x10 or 0x7F: not writable (NAK too).
--
-- reg_addr bit 7 is cmd_decoder's read flag; the register number is bits
-- 6..0. reg_addr_valid, reg_addr_writable and reg_rdata answer straight
-- away (no clock), so they are ready long before the command's third byte.
--
-- Switches or PC: while bit 7 of 0x00 is '0' (the default), fx_* follow the
-- board switches (sw_*); once the PC sets it, fx_* follow bits 0..6 and 8.
-- The delay, the mod delay, the reverb and the noise gate have no switch
-- (all four are taken): each is off unless the PC turns it on.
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
        g_version                 : natural := 6      -- read back at 0x7F (6: the noise gate registers)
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
        gate_fade       : out   unsigned(15 downto 0)  -- Q.15 per sample, to noise_gate
    );
end entity ctrl_regs;

architecture rtl of ctrl_regs is

    -- Stored registers 0x00 .. 0x0D and 0x11 .. 0x15 (16 bits each, as the
    -- PC sends them), starting at the defaults (power-up; reset sets them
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

    signal s_addr       : natural range 0 to 127;        -- register number: reg_addr bits 6..0
    signal s_pc_control : std_logic;                     -- register 0x00 bit 7
    signal s_live       : std_logic_vector(15 downto 0); -- register 0x10: the live state

begin

    s_addr <= to_integer(unsigned(reg_addr(6 downto 0)));

    -- Writes (clocked): reset loads the defaults; a reg_write pulse stores
    -- reg_data in the register s_addr names. Read-only and unknown numbers
    -- store nothing (cmd_decoder only writes valid, writable ones anyway).
    write_proc : process (clk) is
    begin

        if rising_edge(clk) then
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
            elsif (reg_write = '1') then

                case s_addr is

                    when 0 =>

                        s_reg_ctrl <= reg_data;

                    when 1 =>

                        s_reg_out_gain <= reg_data;

                    when 2 =>

                        s_reg_drive <= reg_data;

                    when 3 =>

                        s_reg_threshold <= reg_data;

                    when 4 =>

                        s_reg_tremolo_depth <= reg_data;

                    when 5 =>

                        s_reg_tremolo_rate <= reg_data;

                    when 6 =>

                        s_reg_delay <= reg_data;

                    when 7 =>

                        s_reg_delay_feedback <= reg_data;

                    when 8 =>

                        s_reg_delay_mix <= reg_data;

                    when 9 =>

                        s_reg_mod_rate <= reg_data;

                    when 10 =>

                        s_reg_mod_base <= reg_data;

                    when 11 =>

                        s_reg_mod_depth <= reg_data;

                    when 12 =>

                        s_reg_mod_feedback <= reg_data;

                    when 13 =>

                        s_reg_mod_mix <= reg_data;

                    when 16#11# =>

                        s_reg_reverb_feedback <= reg_data;

                    when 16#12# =>

                        s_reg_reverb_damp <= reg_data;

                    when 16#13# =>

                        s_reg_reverb_mix <= reg_data;

                    when 16#14# =>

                        s_reg_gate_threshold <= reg_data;

                    when 16#15# =>

                        s_reg_gate_fade <= reg_data;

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

            when 0 =>

                reg_rdata         <= s_reg_ctrl;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 1 =>

                reg_rdata         <= s_reg_out_gain;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 2 =>

                reg_rdata         <= s_reg_drive;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 3 =>

                reg_rdata         <= s_reg_threshold;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 4 =>

                reg_rdata         <= s_reg_tremolo_depth;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 5 =>

                reg_rdata         <= s_reg_tremolo_rate;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 6 =>

                reg_rdata         <= s_reg_delay;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 7 =>

                reg_rdata         <= s_reg_delay_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 8 =>

                reg_rdata         <= s_reg_delay_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 9 =>

                reg_rdata         <= s_reg_mod_rate;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 10 =>

                reg_rdata         <= s_reg_mod_base;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 11 =>

                reg_rdata         <= s_reg_mod_depth;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 12 =>

                reg_rdata         <= s_reg_mod_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 13 =>

                reg_rdata         <= s_reg_mod_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#10# =>                                                      -- live state: read only

                reg_rdata      <= s_live;
                reg_addr_valid <= '1';

            when 16#11# =>

                reg_rdata         <= s_reg_reverb_feedback;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#12# =>

                reg_rdata         <= s_reg_reverb_damp;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#13# =>

                reg_rdata         <= s_reg_reverb_mix;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#14# =>

                reg_rdata         <= s_reg_gate_threshold;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#15# =>

                reg_rdata         <= s_reg_gate_fade;
                reg_addr_valid    <= '1';
                reg_addr_writable <= '1';

            when 16#7F# =>                                                      -- version: read only

                reg_rdata      <= std_logic_vector(to_unsigned(g_version, 16));
                reg_addr_valid <= '1';

            when others =>

                null;                                                           -- unknown: stays not valid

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

    -- Delay time clamp: the register is 16 bits, delay_samples 15. Bit 15
    -- set means 32768 or more, so give the maximum (0x7FFF, 683 ms) rather
    -- than drop the bit and wrap to a short delay.
    delay_samples <= (others => '1') when s_reg_delay(15) = '1' else
                     unsigned(s_reg_delay(14 downto 0));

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
        others => '0'
    );

end architecture rtl;

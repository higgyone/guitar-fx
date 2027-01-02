-- Self-checking testbench for ctrl_regs.
--
-- Drives the cmd_decoder side (reg_addr, reg_data, reg_write) and the
-- switches directly, and checks every output.
--
-- Checks:
--   1. After reset: the defaults read back (0x00..0x0D), and the outputs
--      are the defaults converted: out_gain 256 & "00" = 1024 (1/32 in
--      Q3.15), drive 16384 & "00" = 65536 (x2.0), threshold 8192 & 7 zeros
--      = 2**20 (0.125 in Q0.23), tremolo depth 16384 (0.5 in Q.15), tremolo
--      step 1748 * 256 = 447 488 (5 Hz), delay 12000 samples (250 ms),
--      feedback and mix 16384 (0.5); mod step 87 * 256 = 22 272 (0.25 Hz),
--      mod base 1536 (1 ms), mod depth 7680 (5 ms), mod feedback and mix
--      16384 (0.5); reverb feedback 27525 (0.84), damp 6554 (0.2), mix
--      8192 (0.25); gate threshold 2097 (-60 dBFS), fade step 16 (42.7
--      ms); compressor threshold -4082 (-24 dBFS, reads back 0xF00E),
--      slope 49152 (4:1), make-up 1020 (+6 dB), attack shift 8 (5.3 ms);
--      tone cutoff row 41.
--      PC control off: fx_* follow the switches.
--   2. Address decode: 0x00..0x0D, 0x11..0x18, 0x1A, 0x1B and 0x1D valid + writable; 0x10,
--      0x19, 0x1C and 0x7F valid, read only; every other number not valid (0x0E
--      and 0x0F included). The read flag (bit 7) is ignored: 0x81 answers like
--      0x01.
--   3. Writes: each register stores reg_data, reads it back, and its output
--      changes to the converted value. Depth 0x8000 (1.0) and 0xFFFF must
--      come out positive (read as signed first, 0x8000 would be -1.0);
--      rate 0xFFFF gives step 0x00FFFF00 (8 zeros on top, 8 at the bottom).
--      Delay feedback and mix 0x8000 / 0xFFFF stay positive the same way.
--      Delay time clamp: 0x8000 and 0xFFFF read back as written but give
--      delay_samples 0x7FFF; 0x7FFF, 1 and 0 pass straight through.
--      Mod registers: rate 0xFFFF gives step 0x00FFFF00 like the tremolo;
--      base and depth pass straight through, 0xFFFF included (no clamp
--      here); mod feedback and mix 0x8000 / 0xFFFF stay positive.
--      Reverb registers: feedback, damp and mix 0x8000 / 0xFFFF stay
--      positive (no clamp here: reverb_stage clamps).
--      Gate registers: threshold and fade step pass straight through,
--      0, 0x8000 and 0xFFFF included (16 bits in, 16 bits out).
--      Compressor: the threshold is signed (0xE815 = -6123, 0x8000 =
--      -32768, 0x7FFF = +32767), the slope unsigned (0, 0xFFFF); make-up
--      clamp: 0x0FFF, 1 and 0 pass, 0x1000, 0x8000 and 0xFFFF give 0xFFF
--      and read back as written. 0x19 reads comp_gain_reduction (0, 1234,
--      0xFFFF), whatever is written to it. Attack clamp: 4 .. 8 pass, 0
--      and 3 give 4; 9, 20 (low 4 bits 4), 0x8000 and 0xFFFF give 8; all
--      read back as written. Tone cutoff: rows 0 .. 63 pass, 64 and above
--      give 63 (104, 256 and 0x8000 too, whose low 6 bits are small); all
--      read back as written.
--   4. A write pulse to a read-only or unknown address changes nothing
--      (0x19 included).
--   5. Switches vs PC: control bit 7 = 0 -> fx_* = switches (all 16
--      combinations), fx_delay, fx_mod, fx_reverb and fx_gate '0' even
--      with control bits 4..6 and 8..10 set (no switch); fx_comp and
--      fx_notch too; bit 7 = 1 -> fx_* = control bits 0..6 and 8..10,
--      whatever the switches do. The live-state register 0x10 matches every time (bits 0..3
--      fx_*, 4..6 SW0..SW2, 7 PC control, 8 SW3, 9 fx_delay, 10 fx_mod, 11
--      fx_reverb, 12 fx_gate, 13 fx_comp, 14 fx_notch).
--   6. Version at 0x7F = g_version (the default, 12).
--   7. Every writable register gets its own value, then all 24 are read
--      back: a write that lands in the wrong register (a case number off
--      by one in write_proc) shows up here. The make-up's own value
--      (0x2998) is over 0xFFF, so it also clamps there; the attack's
--      (0x2BBA) is over 8, so it does too.
--   8. Reset after writes brings the defaults back.
--   9. Capture, 0x1B: a write with bit 0 set gives capture_start for exactly
--      one clock, the clock after reg_write; other bits do nothing, nor does
--      a write during reset. Writes to other registers never start one (all
--      of tests 1 to 8). A read gives capture_ready in bit 0, the rest zero.
--
-- v7 (compressor) checked against nine mutations of ctrl_regs, each fails
-- (2026-12-17): the threshold default's sign flipped, no make-up clamp, a
-- clamp on bit 12 only, fx_comp without bit 7, fx_comp from bit 8, live
-- bit 13 missing, 0x19 writable, 0x18 written into the slope, version 6.
--
-- Run (repo root, PowerShell):
--   ghdl -a --std=08 -Wall --workdir=$env:TEMP rtl/ctrl_regs.vhd sim/ctrl_regs_tb.vhd
--   ghdl -r --std=08 --workdir=$env:TEMP ctrl_regs_tb

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity ctrl_regs_tb is
end entity ctrl_regs_tb;

architecture sim of ctrl_regs_tb is

    constant clk_period : time := 10.172 ns;

    signal clk               : std_logic                     := '0';
    signal reset             : std_logic                     := '1';
    signal reg_addr          : std_logic_vector(7 downto 0)  := (others => '0');
    signal reg_data          : std_logic_vector(15 downto 0) := (others => '0');
    signal reg_write         : std_logic                     := '0';
    signal sw_distortion     : std_logic                     := '0';
    signal sw_soft           : std_logic                     := '0';
    signal sw_tremolo        : std_logic                     := '0';
    signal sw_tone           : std_logic                     := '0';
    signal reg_addr_valid    : std_logic;
    signal reg_addr_writable : std_logic;
    signal reg_rdata         : std_logic_vector(15 downto 0);
    signal fx_distortion     : std_logic;
    signal fx_soft           : std_logic;
    signal fx_tremolo        : std_logic;
    signal fx_tone           : std_logic;
    signal out_gain          : signed(17 downto 0);
    signal drive_gain        : signed(17 downto 0);
    signal threshold         : unsigned(22 downto 0);
    signal tremolo_depth     : signed(17 downto 0);
    signal tremolo_step      : unsigned(31 downto 0);
    signal fx_delay          : std_logic;
    signal delay_samples     : unsigned(14 downto 0);
    signal delay_feedback    : signed(17 downto 0);
    signal delay_mix         : signed(17 downto 0);
    signal fx_mod            : std_logic;
    signal mod_step          : unsigned(31 downto 0);
    signal mod_base          : unsigned(15 downto 0);
    signal mod_depth         : unsigned(15 downto 0);
    signal mod_feedback      : signed(17 downto 0);
    signal mod_mix           : signed(17 downto 0);
    signal fx_reverb         : std_logic;
    signal reverb_feedback   : signed(17 downto 0);
    signal reverb_damp       : signed(17 downto 0);
    signal reverb_mix        : signed(17 downto 0);
    signal fx_gate           : std_logic;
    signal gate_threshold    : unsigned(15 downto 0);
    signal gate_fade         : unsigned(15 downto 0);
    signal fx_notch          : std_logic;
    signal fx_comp           : std_logic;
    signal comp_threshold    : signed(15 downto 0);
    signal comp_slope        : unsigned(15 downto 0);
    signal comp_makeup       : unsigned(11 downto 0);
    signal comp_attack       : unsigned(3 downto 0);
    signal comp_gain_reduct  : unsigned(15 downto 0)         := (others => '0'); -- driven here: the meter
    signal tone_cutoff_row   : natural range 0 to 63;
    signal capture_ready     : std_logic                     := '0';
    signal capture_start     : std_logic;
    signal start_clocks      : natural                       := 0;               -- clocks with capture_start '1', so far

begin

    clk <= not clk after clk_period / 2;

    dut : entity work.ctrl_regs
        port map (
            clk                 => clk,
            reset               => reset,
            reg_addr            => reg_addr,
            reg_data            => reg_data,
            reg_write           => reg_write,
            sw_distortion       => sw_distortion,
            sw_soft             => sw_soft,
            sw_tremolo          => sw_tremolo,
            sw_tone             => sw_tone,
            reg_addr_valid      => reg_addr_valid,
            reg_addr_writable   => reg_addr_writable,
            reg_rdata           => reg_rdata,
            fx_distortion       => fx_distortion,
            fx_soft             => fx_soft,
            fx_tremolo          => fx_tremolo,
            fx_tone             => fx_tone,
            fx_mod              => fx_mod,
            out_gain            => out_gain,
            drive_gain          => drive_gain,
            threshold           => threshold,
            tremolo_depth       => tremolo_depth,
            tremolo_step        => tremolo_step,
            fx_delay            => fx_delay,
            delay_samples       => delay_samples,
            delay_feedback      => delay_feedback,
            delay_mix           => delay_mix,
            mod_step            => mod_step,
            mod_base            => mod_base,
            mod_depth           => mod_depth,
            mod_feedback        => mod_feedback,
            mod_mix             => mod_mix,
            fx_reverb           => fx_reverb,
            reverb_feedback     => reverb_feedback,
            reverb_damp         => reverb_damp,
            reverb_mix          => reverb_mix,
            fx_gate             => fx_gate,
            gate_threshold      => gate_threshold,
            gate_fade           => gate_fade,
            fx_notch            => fx_notch,
            fx_comp             => fx_comp,
            comp_threshold      => comp_threshold,
            comp_slope          => comp_slope,
            comp_makeup         => comp_makeup,
            comp_attack         => comp_attack,
            comp_gain_reduction => comp_gain_reduct,
            capture_ready       => capture_ready,
            capture_start       => capture_start,
            tone_cutoff_row     => tone_cutoff_row
        );

    count_start : process (clk) is
    begin

        if rising_edge(clk) then
            if (capture_start /= '0') then
                start_clocks <= start_clocks + 1;
            end if;
        end if;

    end process count_start;

    stimulus : process is

        -- Points reg_addr at a register and checks the combinational answers.

        procedure check_addr (
            constant addr     : in natural;
            constant valid    : in std_logic;
            constant writable : in std_logic
        ) is
        begin

            reg_addr <= std_logic_vector(to_unsigned(addr, 8));
            wait for 1 ns;
            assert reg_addr_valid = valid and reg_addr_writable = writable
                report "address 0x" & to_hstring(to_unsigned(addr, 8)) & ": valid "
                       & std_logic'image(reg_addr_valid) & ", writable "
                       & std_logic'image(reg_addr_writable) & "; expected "
                       & std_logic'image(valid) & ", " & std_logic'image(writable)
                severity failure;

        end procedure check_addr;

        -- Reads a register (read flag set, as the decoder would) and checks it.

        procedure check_read (
            constant addr  : in natural;
            constant value : in natural
        ) is
        begin

            reg_addr <= std_logic_vector(to_unsigned(16#80# + addr, 8));
            wait for 1 ns;
            assert reg_addr_valid = '1'
                report "read 0x" & to_hstring(to_unsigned(addr, 8)) & ": not valid"
                severity failure;
            assert unsigned(reg_rdata) = value
                report "read 0x" & to_hstring(to_unsigned(addr, 8)) & ": got 0x"
                       & to_hstring(reg_rdata) & ", expected 0x"
                       & to_hstring(to_unsigned(value, 16))
                severity failure;

        end procedure check_read;

        -- capture_start has been '1' for this many clocks in all.

        procedure check_starts (
            constant name  : in string;
            constant count : in natural
        ) is
        begin

            for i in 1 to 5 loop

                wait until rising_edge(clk);

            end loop;

            wait for 1 ns;
            assert start_clocks = count and capture_start = '0'
                report name & ": capture_start high for " & integer'image(start_clocks)
                       & " clocks in all, expected " & integer'image(count)
                severity failure;

        end procedure check_starts;

        -- One write pulse, as the decoder gives it.

        procedure write_reg (
            constant addr  : in natural;
            constant value : in natural
        ) is
        begin

            wait until rising_edge(clk);
            reg_addr  <= std_logic_vector(to_unsigned(addr, 8));
            reg_data  <= std_logic_vector(to_unsigned(value, 16));
            reg_write <= '1';
            wait until rising_edge(clk);
            reg_write <= '0';
            wait until rising_edge(clk);

        end procedure write_reg;

        -- Checks the five converted outputs.

        procedure check_outputs (
            constant name  : in string;
            constant og    : in integer;
            constant dg    : in integer;
            constant th    : in natural;
            constant depth : in integer;
            constant step  : in natural
        ) is
        begin

            wait for 1 ns;
            assert out_gain = og
                report name & ": out_gain " & integer'image(to_integer(out_gain))
                       & ", expected " & integer'image(og)
                severity failure;
            assert drive_gain = dg
                report name & ": drive_gain " & integer'image(to_integer(drive_gain))
                       & ", expected " & integer'image(dg)
                severity failure;
            assert threshold = th
                report name & ": threshold " & integer'image(to_integer(threshold))
                       & ", expected " & integer'image(th)
                severity failure;
            assert tremolo_depth = depth
                report name & ": tremolo_depth " & integer'image(to_integer(tremolo_depth))
                       & ", expected " & integer'image(depth)
                severity failure;
            assert tremolo_step = to_unsigned(step, 32)
                report name & ": tremolo_step 0x" & to_hstring(tremolo_step)
                       & ", expected 0x" & to_hstring(to_unsigned(step, 32))
                severity failure;

        end procedure check_outputs;

        -- Checks the three delay outputs.

        procedure check_delay (
            constant name    : in string;
            constant samples : in natural;
            constant fb      : in integer;
            constant mx      : in integer
        ) is
        begin

            wait for 1 ns;
            assert delay_samples = samples
                report name & ": delay_samples " & integer'image(to_integer(delay_samples))
                       & ", expected " & integer'image(samples)
                severity failure;
            assert delay_feedback = fb
                report name & ": delay_feedback " & integer'image(to_integer(delay_feedback))
                       & ", expected " & integer'image(fb)
                severity failure;
            assert delay_mix = mx
                report name & ": delay_mix " & integer'image(to_integer(delay_mix))
                       & ", expected " & integer'image(mx)
                severity failure;

        end procedure check_delay;

        -- Checks the five mod delay outputs.

        procedure check_mod (
            constant name  : in string;
            constant step  : in natural;
            constant base  : in natural;
            constant depth : in natural;
            constant fb    : in integer;
            constant mx    : in integer
        ) is
        begin

            wait for 1 ns;
            assert mod_step = to_unsigned(step, 32)
                report name & ": mod_step 0x" & to_hstring(mod_step)
                       & ", expected 0x" & to_hstring(to_unsigned(step, 32))
                severity failure;
            assert mod_base = base
                report name & ": mod_base " & integer'image(to_integer(mod_base))
                       & ", expected " & integer'image(base)
                severity failure;
            assert mod_depth = depth
                report name & ": mod_depth " & integer'image(to_integer(mod_depth))
                       & ", expected " & integer'image(depth)
                severity failure;
            assert mod_feedback = fb
                report name & ": mod_feedback " & integer'image(to_integer(mod_feedback))
                       & ", expected " & integer'image(fb)
                severity failure;
            assert mod_mix = mx
                report name & ": mod_mix " & integer'image(to_integer(mod_mix))
                       & ", expected " & integer'image(mx)
                severity failure;

        end procedure check_mod;

        -- Checks the three reverb outputs.

        procedure check_reverb (
            constant name : in string;
            constant fb   : in integer;
            constant dmp  : in integer;
            constant mx   : in integer
        ) is
        begin

            wait for 1 ns;
            assert reverb_feedback = fb
                report name & ": reverb_feedback " & integer'image(to_integer(reverb_feedback))
                       & ", expected " & integer'image(fb)
                severity failure;
            assert reverb_damp = dmp
                report name & ": reverb_damp " & integer'image(to_integer(reverb_damp))
                       & ", expected " & integer'image(dmp)
                severity failure;
            assert reverb_mix = mx
                report name & ": reverb_mix " & integer'image(to_integer(reverb_mix))
                       & ", expected " & integer'image(mx)
                severity failure;

        end procedure check_reverb;

        -- Checks the two noise gate outputs.

        procedure check_gate (
            constant name : in string;
            constant th   : in natural;
            constant fade : in natural
        ) is
        begin

            wait for 1 ns;
            assert gate_threshold = th
                report name & ": gate_threshold " & integer'image(to_integer(gate_threshold))
                       & ", expected " & integer'image(th)
                severity failure;
            assert gate_fade = fade
                report name & ": gate_fade " & integer'image(to_integer(gate_fade))
                       & ", expected " & integer'image(fade)
                severity failure;

        end procedure check_gate;

        -- Checks the four compressor outputs.

        procedure check_comp (
            constant name   : in string;
            constant th     : in integer;
            constant slp    : in natural;
            constant makeup : in natural;
            constant attack : in natural := 8          -- the default unless given
        ) is
        begin

            wait for 1 ns;
            assert comp_threshold = th
                report name & ": comp_threshold " & integer'image(to_integer(comp_threshold))
                       & ", expected " & integer'image(th)
                severity failure;
            assert comp_slope = slp
                report name & ": comp_slope " & integer'image(to_integer(comp_slope))
                       & ", expected " & integer'image(slp)
                severity failure;
            assert comp_makeup = makeup
                report name & ": comp_makeup " & integer'image(to_integer(comp_makeup))
                       & ", expected " & integer'image(makeup)
                severity failure;
            assert comp_attack = attack
                report name & ": comp_attack " & integer'image(to_integer(comp_attack))
                       & ", expected " & integer'image(attack)
                severity failure;

        end procedure check_comp;

        procedure check_tone (
            constant name : in string;
            constant row  : in natural
        ) is
        begin

            wait for 1 ns;
            assert tone_cutoff_row = row
                report name & ": tone_cutoff_row " & integer'image(tone_cutoff_row)
                       & ", expected " & integer'image(row)
                severity failure;

        end procedure check_tone;

        -- Checks fx_* and the live-state register for given expected bits.

        procedure check_fx (
            constant name       : in string;
            constant d, s, t, f : in std_logic;
            constant dl         : in std_logic;
            constant md         : in std_logic;
            constant pc         : in std_logic;
            constant rv         : in std_logic := '0'; -- fx_reverb (off unless given)
            constant gt         : in std_logic := '0'; -- fx_gate (off unless given)
            constant cp         : in std_logic := '0'; -- fx_comp (off unless given)
            constant hn         : in std_logic := '0'  -- fx_notch (off unless given)
        ) is

            variable live : std_logic_vector(15 downto 0);

        begin

            wait for 1 ns;
            assert fx_distortion = d and fx_soft = s and fx_tremolo = t and fx_tone = f
                report name & ": fx = " & std_logic'image(fx_distortion)
                       & std_logic'image(fx_soft) & std_logic'image(fx_tremolo)
                       & std_logic'image(fx_tone) & ", expected " & std_logic'image(d)
                       & std_logic'image(s) & std_logic'image(t) & std_logic'image(f)
                severity failure;
            assert fx_delay = dl
                report name & ": fx_delay " & std_logic'image(fx_delay)
                       & ", expected " & std_logic'image(dl)
                severity failure;
            assert fx_mod = md
                report name & ": fx_mod " & std_logic'image(fx_mod)
                       & ", expected " & std_logic'image(md)
                severity failure;
            assert fx_reverb = rv
                report name & ": fx_reverb " & std_logic'image(fx_reverb)
                       & ", expected " & std_logic'image(rv)
                severity failure;
            assert fx_gate = gt
                report name & ": fx_gate " & std_logic'image(fx_gate)
                       & ", expected " & std_logic'image(gt)
                severity failure;
            assert fx_comp = cp
                report name & ": fx_comp " & std_logic'image(fx_comp)
                       & ", expected " & std_logic'image(cp)
                severity failure;
            assert fx_notch = hn
                report name & ": fx_notch " & std_logic'image(fx_notch)
                       & ", expected " & std_logic'image(hn)
                severity failure;
            live :=
            (
                0 => d,
                1 => s,
                2 => t,
                3 => f,
                4 => sw_distortion,
                5 => sw_soft,
                6 => sw_tremolo,
                7 => pc,
                8 => sw_tone,
                9 => dl,
                10 => md,
                11 => rv,
                12 => gt,
                13 => cp,
                14 => hn,
                others => '0'
            );
            check_read(16#10#, to_integer(unsigned(live)));

        end procedure check_fx;

        variable sw : unsigned(3 downto 0);

        -- Attack register values and the shift each must give.

        type t_nats is array (natural range <>) of natural;

        constant c_attack_in  : t_nats := (0, 3, 4, 5, 6, 7, 8, 9, 20, 16#8000#, 16#FFFF#);
        constant c_attack_out : t_nats := (4, 4, 4, 5, 6, 7, 8, 8, 8, 8, 8);

        -- Tone cutoff register values and the row each must give.
        constant c_tone_in  : t_nats := (0, 1, 40, 62, 63, 64, 65, 104, 127, 256, 16#8000#, 16#FFFF#);
        constant c_tone_out : t_nats := (0, 1, 40, 62, 63, 63, 63, 63, 63, 63, 63, 63);

    begin

        for i in 1 to 3 loop

            wait until rising_edge(clk);

        end loop;

        reset <= '0';
        wait until rising_edge(clk);

        -- 1. Defaults.
        check_read(0, 0);
        check_read(1, 256);
        check_read(2, 16384);
        check_read(3, 8192);
        check_read(4, 16384);
        check_read(5, 1748);
        check_read(6, 12000);
        check_read(7, 16384);
        check_read(8, 16384);
        check_read(9, 87);
        check_read(10, 1536);
        check_read(11, 7680);
        check_read(12, 16384);
        check_read(13, 16384);
        check_read(16#11#, 27525);
        check_read(16#12#, 6554);
        check_read(16#13#, 8192);
        check_read(16#14#, 2097);
        check_read(16#15#, 16);
        check_read(16#16#, 16#F00E#);                                                                                  -- -4082, two's complement
        check_read(16#17#, 49152);
        check_read(16#18#, 1020);
        check_read(16#1A#, 8);
        check_read(16#19#, 0);                                                                                         -- the meter, as driven
        check_outputs("defaults", 1024, 65536, 2 ** 20,
                      16384, 1748 * 256);
        check_delay("defaults", 12000, 16384, 16384);
        check_mod("defaults", 87 * 256, 1536, 7680, 16384, 16384);
        check_reverb("defaults", 27525, 6554, 8192);
        check_gate("defaults", 2097, 16);
        check_comp("defaults", -4082, 49152, 1020);
        check_read(16#1D#, 41);
        check_tone("defaults", 41);
        report "1 defaults: ok"
            severity note;

        -- 2. Address decode.
        for a in 0 to 13 loop

            check_addr(a, '1', '1');
            check_addr(16#80# + a, '1', '1');                                                                          -- read flag ignored

        end loop;

        for a in 16#11# to 16#18# loop

            check_addr(a, '1', '1');
            check_addr(16#80# + a, '1', '1');                                                                          -- read flag ignored

        end loop;

        check_addr(16#1A#, '1', '1');
        check_addr(16#9A#, '1', '1');
        check_addr(16#1B#, '1', '1');
        check_addr(16#9B#, '1', '1');
        check_addr(16#1C#, '1', '0');
        check_addr(16#9C#, '1', '0');
        check_addr(16#1D#, '1', '1');
        check_addr(16#9D#, '1', '1');
        check_addr(16#10#, '1', '0');
        check_addr(16#19#, '1', '0');
        check_addr(16#99#, '1', '0');                                                                                  -- read of 0x19
        check_addr(16#7F#, '1', '0');
        check_addr(16#FF#, '1', '0');                                                                                  -- read of 0x7F

        for a in 0 to 127 loop

            if (a > 13 and (a < 16#10# or a > 16#1D#) and a /= 16#7F#) then
                check_addr(a, '0', '0');
            end if;

        end loop;

        report "2 address decode: ok"
            severity note;

        -- 3. Writes, read back, converted outputs.
        write_reg(1, 16#1000#);                                                                                        -- out gain 0.5
        write_reg(2, 16#6000#);                                                                                        -- drive x3.0
        write_reg(3, 16#7FFF#);                                                                                        -- threshold just under 0.5
        check_read(1, 16#1000#);
        check_read(2, 16#6000#);
        write_reg(4, 16#8000#);                                                                                        -- depth 1.0
        write_reg(5, 16#06D4#);                                                                                        -- rate 5 Hz
        check_read(3, 16#7FFF#);
        check_read(4, 16#8000#);
        check_read(5, 16#06D4#);
        check_outputs("after writes", 16#1000# * 4, 16#6000# * 4, 16#7FFF# * 128,
                      32768, 1748 * 256);
        -- -1 LSB: a negative gain must stay negative after the "00" padding
        write_reg(1, 16#FFFF#);
        check_outputs("negative gain", -4, 16#6000# * 4, 16#7FFF# * 128,
                      32768, 1748 * 256);
        -- depth and rate at the top of their range: both stay positive
        write_reg(4, 16#FFFF#);
        write_reg(5, 16#FFFF#);
        check_outputs("max depth, rate", -4, 16#6000# * 4,
                      16#7FFF# * 128, 65535, 16#00FFFF00#);
        -- depth 0, slowest rate
        write_reg(4, 0);
        write_reg(5, 1);
        check_outputs("depth 0, rate 1", -4, 16#6000# * 4,
                      16#7FFF# * 128, 0, 256);
        -- delay: 500 ms, feedback just under 1.0, mix 1.0 (positive, not -1.0)
        write_reg(6, 24000);
        write_reg(7, 16#7FFF#);
        write_reg(8, 16#8000#);
        check_read(6, 24000);
        check_read(7, 16#7FFF#);
        check_read(8, 16#8000#);
        check_delay("delay writes", 24000, 32767, 32768);
        -- feedback and mix at 0xFFFF: still positive (delay_stage clamps)
        write_reg(7, 16#FFFF#);
        write_reg(8, 16#FFFF#);
        check_delay("max feedback, mix", 24000, 65535, 65535);
        -- delay time clamp: bit 15 set -> 0x7FFF; the register keeps the value
        write_reg(6, 16#8000#);
        check_read(6, 16#8000#);
        check_delay("delay 0x8000", 16#7FFF#, 65535, 65535);
        write_reg(6, 16#FFFF#);
        check_read(6, 16#FFFF#);
        check_delay("delay 0xFFFF", 16#7FFF#, 65535, 65535);
        write_reg(6, 16#7FFF#);
        check_delay("delay 0x7FFF", 16#7FFF#, 65535, 65535);
        write_reg(6, 1);
        check_delay("delay 1", 1, 65535, 65535);
        write_reg(6, 0);
        check_delay("delay 0", 0, 65535, 65535);
        -- leave known values for section 4
        write_reg(6, 9000);
        write_reg(7, 0);
        write_reg(8, 16#4000#);
        check_delay("delay 9000, feedback 0, mix 0.5", 9000, 0, 16#4000#);
        -- mod delay: chorus settings (15 ms base, 5 ms depth), 1 Hz
        write_reg(9, 349);
        write_reg(10, 16#5A00#);
        write_reg(11, 16#1E00#);
        write_reg(12, 16#2000#);
        write_reg(13, 16#6000#);
        check_read(9, 349);
        check_read(10, 16#5A00#);
        check_read(11, 16#1E00#);
        check_read(12, 16#2000#);
        check_read(13, 16#6000#);
        check_mod("chorus", 349 * 256, 16#5A00#, 16#1E00#, 16#2000#, 16#6000#);
        -- top of every range: rate like the tremolo's, base and depth
        -- unchanged (no clamp here), feedback and mix still positive
        write_reg(9, 16#FFFF#);
        write_reg(10, 16#FFFF#);
        write_reg(11, 16#FFFF#);
        write_reg(12, 16#FFFF#);
        write_reg(13, 16#FFFF#);
        check_mod("mod max", 16#00FFFF00#, 65535, 65535, 65535, 65535);
        -- 1.0 exactly: 0x8000 must not turn into -1.0
        write_reg(12, 16#8000#);
        write_reg(13, 16#8000#);
        check_mod("mod 1.0", 16#00FFFF00#, 65535, 65535, 32768, 32768);
        -- zeros, and leave known values for section 4
        write_reg(9, 1);
        write_reg(10, 0);
        write_reg(11, 0);
        write_reg(12, 0);
        write_reg(13, 0);
        check_mod("mod zeros", 256, 0, 0, 0, 0);
        write_reg(10, 16#0600#);
        write_reg(11, 16#1E00#);
        write_reg(13, 16#4000#);
        check_mod("flanger", 256, 16#0600#, 16#1E00#, 0, 16#4000#);
        -- reverb: a big room, dark, half wet
        write_reg(16#11#, 31130);
        write_reg(16#12#, 13107);
        write_reg(16#13#, 16#4000#);
        check_read(16#11#, 31130);
        check_read(16#12#, 13107);
        check_read(16#13#, 16#4000#);
        check_reverb("reverb", 31130, 13107, 16#4000#);
        -- 1.0 and 0xFFFF stay positive (reverb_stage clamps them)
        write_reg(16#11#, 16#8000#);
        write_reg(16#12#, 16#FFFF#);
        write_reg(16#13#, 16#8000#);
        check_reverb("reverb 1.0 / max", 32768, 65535, 32768);
        -- zeros, then known values for section 4
        write_reg(16#11#, 0);
        write_reg(16#12#, 0);
        write_reg(16#13#, 0);
        check_reverb("reverb zeros", 0, 0, 0);
        write_reg(16#11#, 27000);
        write_reg(16#13#, 16#2000#);
        check_reverb("reverb 27000, 0, 0.25", 27000, 0, 16#2000#);
        -- noise gate: 6631 (about -50 dBFS), a fast fade (300: 109 samples)
        write_reg(16#14#, 6631);
        write_reg(16#15#, 300);
        check_read(16#14#, 6631);
        check_read(16#15#, 300);
        check_gate("gate", 6631, 300);
        -- the top of the range, and 0x8000: straight through, no sign games
        write_reg(16#14#, 16#FFFF#);
        write_reg(16#15#, 16#8000#);
        check_gate("gate max / 0x8000", 65535, 32768);
        write_reg(16#15#, 16#FFFF#);
        check_gate("gate fade max", 65535, 65535);
        -- zeros, then known values for section 4
        write_reg(16#14#, 0);
        write_reg(16#15#, 0);
        check_gate("gate zeros", 0, 0);
        write_reg(16#14#, 4000);
        write_reg(16#15#, 64);
        check_gate("gate 4000, 64", 4000, 64);
        -- compressor: -36 dBFS (-6123 = 0xE815), 2:1, +12 dB (2041)
        write_reg(16#16#, 16#E815#);
        write_reg(16#17#, 32768);
        write_reg(16#18#, 2041);
        check_read(16#16#, 16#E815#);
        check_read(16#17#, 32768);
        check_read(16#18#, 2041);
        check_comp("comp", -6123, 32768, 2041);
        -- threshold: the whole signed range (0x7FFF stays positive)
        write_reg(16#16#, 16#8000#);
        check_comp("comp threshold 0x8000", -32768, 32768, 2041);
        write_reg(16#16#, 16#7FFF#);
        check_comp("comp threshold 0x7FFF", 32767, 32768, 2041);
        write_reg(16#16#, 0);
        check_comp("comp threshold 0", 0, 32768, 2041);
        -- slope: 1:1 and inf:1
        write_reg(16#17#, 0);
        check_comp("comp slope 0", 0, 0, 2041);
        write_reg(16#17#, 16#FFFF#);
        check_comp("comp slope 0xFFFF", 0, 65535, 2041);
        -- make-up clamp: 12 bits out; 0x1000 and above give 0xFFF, the
        -- register keeps what was written
        write_reg(16#18#, 16#0FFF#);
        check_comp("make-up 0x0FFF", 0, 65535, 16#FFF#);
        write_reg(16#18#, 16#1000#);
        check_read(16#18#, 16#1000#);
        check_comp("make-up 0x1000", 0, 65535, 16#FFF#);
        write_reg(16#18#, 16#8000#);
        check_read(16#18#, 16#8000#);
        check_comp("make-up 0x8000", 0, 65535, 16#FFF#);
        write_reg(16#18#, 16#FFFF#);
        check_read(16#18#, 16#FFFF#);
        check_comp("make-up 0xFFFF", 0, 65535, 16#FFF#);
        write_reg(16#18#, 1);
        check_comp("make-up 1", 0, 65535, 1);
        write_reg(16#18#, 0);
        check_comp("make-up 0", 0, 65535, 0);
        -- attack clamp: 4 .. 8 out, the register keeps what was written
        for i in c_attack_in'range loop

            write_reg(16#1A#, c_attack_in(i));
            check_read(16#1A#, c_attack_in(i));
            check_comp("attack " & integer'image(c_attack_in(i)), 0, 65535, 0, c_attack_out(i));

        end loop;

        -- the meter: 0x19 reads whatever the compressor drives
        comp_gain_reduct <= to_unsigned(1234, 16);
        check_read(16#19#, 1234);
        comp_gain_reduct <= (others => '1');
        check_read(16#19#, 16#FFFF#);
        comp_gain_reduct <= to_unsigned(16#0A5A#, 16);
        check_read(16#19#, 16#0A5A#);
        -- known values for section 4: -3000 (0xF448), 2:1, 2000, attack 5
        write_reg(16#16#, 16#F448#);
        write_reg(16#17#, 32768);
        write_reg(16#18#, 2000);
        write_reg(16#1A#, 5);
        check_comp("comp -3000, 32768, 2000, 5", -3000, 32768, 2000, 5);
        -- tone cutoff: never above row 63, the register keeps what was written
        for i in c_tone_in'range loop

            write_reg(16#1D#, c_tone_in(i));
            check_read(16#1D#, c_tone_in(i));
            check_tone("tone cutoff " & integer'image(c_tone_in(i)), c_tone_out(i));

        end loop;

        write_reg(16#1D#, 20);                                                                                         -- known value for section 4
        report "3 writes: ok"
            severity note;

        -- 4. Writes to read-only / unknown addresses change nothing.
        write_reg(16#10#, 16#ABCD#);
        write_reg(16#7F#, 16#ABCD#);
        write_reg(16#0E#, 16#ABCD#);
        write_reg(16#0F#, 16#ABCD#);
        write_reg(16#19#, 16#ABCD#);
        write_reg(16#1C#, 16#ABCD#);
        write_reg(16#55#, 16#ABCD#);
        check_read(0, 0);
        check_read(1, 16#FFFF#);
        check_read(2, 16#6000#);
        check_read(3, 16#7FFF#);
        check_read(4, 0);
        check_read(5, 1);
        check_read(6, 9000);
        check_read(7, 0);
        check_read(8, 16#4000#);
        check_read(9, 1);
        check_read(10, 16#0600#);
        check_read(11, 16#1E00#);
        check_read(12, 0);
        check_read(13, 16#4000#);
        check_mod("after ignored writes", 256, 16#0600#, 16#1E00#, 0, 16#4000#);
        check_read(16#11#, 27000);
        check_read(16#12#, 0);
        check_read(16#13#, 16#2000#);
        check_reverb("after ignored writes", 27000, 0, 16#2000#);
        check_read(16#14#, 4000);
        check_read(16#15#, 64);
        check_gate("after ignored writes", 4000, 64);
        check_read(16#16#, 16#F448#);
        check_read(16#17#, 32768);
        check_read(16#18#, 2000);
        check_read(16#19#, 16#0A5A#);                                                                                  -- still the driven value
        check_read(16#1A#, 5);
        check_comp("after ignored writes", -3000, 32768, 2000, 5);
        check_read(16#1D#, 20);
        check_tone("after ignored writes", 20);
        check_read(16#7F#, 12);
        report "4 read-only and unknown writes ignored: ok"
            severity note;

        -- 5. Switches vs PC.
        for i in 0 to 15 loop                                                                                          -- PC control off: switches

            sw            := to_unsigned(i, 4);
            sw_distortion <= sw(0);
            sw_soft       <= sw(1);
            sw_tremolo    <= sw(2);
            sw_tone       <= sw(3);
            wait for 1 ns;
            check_fx("switches " & integer'image(i), sw(0), sw(1), sw(2), sw(3), '0', '0', '0');

        end loop;

        -- control bit 4 without PC control: no switch for the delay, so off
        write_reg(0, 16#0010#);
        check_fx("bit 4, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone, '0', '0', '0');

        -- control bit 5 without PC control: no switch for the mod delay either
        write_reg(0, 16#0030#);
        check_fx("bits 4, 5, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone, '0', '0', '0');

        -- control bit 6 without PC control: no switch for the reverb either
        write_reg(0, 16#0070#);
        check_fx("bits 4..6, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone, '0', '0', '0', '0');

        -- control bit 8 without PC control: no switch for the gate either
        write_reg(0, 16#0170#);
        check_fx("bits 4..6, 8, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone, '0', '0', '0', '0', '0');

        -- control bit 9 without PC control: no switch for the compressor either
        write_reg(0, 16#0370#);
        check_fx("bits 4..6, 8, 9, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone,
                 '0', '0', '0', '0', '0', '0');

        -- control bit 10 without PC control: no switch for the hum notch either
        write_reg(0, 16#0770#);
        check_fx("bits 4..6, 8..10, no PC control", sw_distortion, sw_soft, sw_tremolo, sw_tone,
                 '0', '0', '0', '0', '0', '0', '0');

        -- PC control on, distortion + tremolo + tone on, soft off
        write_reg(0, 16#008D#);

        for i in 0 to 15 loop                                                                                          -- switches ignored

            sw            := to_unsigned(i, 4);
            sw_distortion <= sw(0);
            sw_soft       <= sw(1);
            sw_tremolo    <= sw(2);
            sw_tone       <= sw(3);
            wait for 1 ns;
            check_fx("PC control, switches " & integer'image(i), '1', '0', '1', '1', '0', '0', '1');

        end loop;

        -- PC control on, soft clip only: tone off although SW3 is up
        write_reg(0, 16#0082#);
        check_fx("PC control, soft only", '0', '1', '0', '0', '0', '0', '1');

        -- PC control on, delay only, then delay + distortion
        write_reg(0, 16#0090#);
        check_fx("PC control, delay only", '0', '0', '0', '0', '1', '0', '1');
        write_reg(0, 16#0091#);
        check_fx("PC control, delay + distortion", '1', '0', '0', '0', '1', '0', '1');

        -- PC control on, mod delay only, then mod + delay, then all six
        write_reg(0, 16#00A0#);
        check_fx("PC control, mod only", '0', '0', '0', '0', '0', '1', '1');
        write_reg(0, 16#00B0#);
        check_fx("PC control, mod + delay", '0', '0', '0', '0', '1', '1', '1');
        -- PC control on, reverb only, then reverb + mod, then all seven
        write_reg(0, 16#00C0#);
        check_fx("PC control, reverb only", '0', '0', '0', '0', '0', '0', '1', '1');
        write_reg(0, 16#00E0#);
        check_fx("PC control, reverb + mod", '0', '0', '0', '0', '0', '1', '1', '1');
        write_reg(0, 16#00FF#);
        check_fx("PC control, all on but the gate", '1', '1', '1', '1', '1', '1', '1', '1', '0');
        -- PC control on, the gate only, then the gate + distortion, then all eight
        write_reg(0, 16#0180#);
        check_fx("PC control, gate only", '0', '0', '0', '0', '0', '0', '1', '0', '1');
        write_reg(0, 16#0181#);
        check_fx("PC control, gate + distortion", '1', '0', '0', '0', '0', '0', '1', '0', '1');
        write_reg(0, 16#01FF#);
        check_fx("PC control, all on but the compressor", '1', '1', '1', '1', '1', '1', '1', '1', '1', '0');
        -- PC control on, the compressor only, then + gate, then all nine
        write_reg(0, 16#0280#);
        check_fx("PC control, compressor only", '0', '0', '0', '0', '0', '0', '1', '0', '0', '1');
        write_reg(0, 16#0380#);
        check_fx("PC control, compressor + gate", '0', '0', '0', '0', '0', '0', '1', '0', '1', '1');
        write_reg(0, 16#03FF#);
        check_fx("PC control, all on but the hum notch", '1', '1', '1', '1', '1', '1', '1', '1', '1', '1', '0');
        -- PC control on, the hum notch only, then + compressor, then all ten
        write_reg(0, 16#0480#);
        check_fx("PC control, hum notch only", '0', '0', '0', '0', '0', '0', '1', '0', '0', '0', '1');
        write_reg(0, 16#0680#);
        check_fx("PC control, hum notch + compressor", '0', '0', '0', '0', '0', '0', '1', '0', '0', '1', '1');
        write_reg(0, 16#07FF#);
        check_fx("PC control, all on", '1', '1', '1', '1', '1', '1', '1', '1', '1', '1', '1');

        write_reg(0, 16#076A#);                                                                                        -- bit 7 = 0: switches (bits 6, 8..10 set, still off)
        check_fx("back to switches", sw_distortion, sw_soft, sw_tremolo, sw_tone, '0', '0', '0', '0', '0', '0', '0');
        report "5 switches vs PC: ok"
            severity note;

        -- 6. Version.
        check_read(16#7F#, 12);
        report "6 version: ok"
            severity note;

        -- 7. Every writable register its own value, then all read back.
        for a in 0 to 16#1D# loop

            if (a <= 13 or (a >= 16#11# and a <= 16#1A# and a /= 16#19#) or a = 16#1D#) then
                write_reg(a, 16#1000# + 16#0111# * a);
            end if;

        end loop;

        for a in 0 to 16#1D# loop

            if (a <= 13 or (a >= 16#11# and a <= 16#1A# and a /= 16#19#) or a = 16#1D#) then
                check_read(a, 16#1000# + 16#0111# * a);
            end if;

        end loop;

        check_reverb("own values", 16#1000# + 16#0111# * 16#11#, 16#1000# + 16#0111# * 16#12#,
                     16#1000# + 16#0111# * 16#13#);
        check_gate("own values", 16#1000# + 16#0111# * 16#14#, 16#1000# + 16#0111# * 16#15#);
        check_comp("own values", 16#1000# + 16#0111# * 16#16#, 16#1000# + 16#0111# * 16#17#,
                   16#FFF#);                                                                                           -- 0x2998: clamped
        report "7 every register its own value: ok"
            severity note;

        -- 8. Reset brings the defaults back.
        wait until rising_edge(clk);
        reset <= '1';
        wait until rising_edge(clk);
        reset <= '0';
        wait until rising_edge(clk);
        check_read(0, 0);
        check_read(1, 256);
        check_read(2, 16384);
        check_read(3, 8192);
        check_read(4, 16384);
        check_read(5, 1748);
        check_read(6, 12000);
        check_read(7, 16384);
        check_read(8, 16384);
        check_read(9, 87);
        check_read(10, 1536);
        check_read(11, 7680);
        check_read(12, 16384);
        check_read(13, 16384);
        check_read(16#11#, 27525);
        check_read(16#12#, 6554);
        check_read(16#13#, 8192);
        check_read(16#14#, 2097);
        check_read(16#15#, 16);
        check_read(16#16#, 16#F00E#);
        check_read(16#17#, 49152);
        check_read(16#18#, 1020);
        check_read(16#1A#, 8);
        check_outputs("after reset", 1024, 65536, 2 ** 20,
                      16384, 1748 * 256);
        check_delay("after reset", 12000, 16384, 16384);
        check_mod("after reset", 87 * 256, 1536, 7680, 16384, 16384);
        check_reverb("after reset", 27525, 6554, 8192);
        check_gate("after reset", 2097, 16);
        check_comp("after reset", -4082, 49152, 1020);
        check_read(16#1D#, 41);
        check_tone("after reset", 41);
        report "8 reset: ok"
            severity note;

        -- 9. Capture start and ready.
        check_starts("tests 1 to 8", 0);
        write_reg(16#1B#, 1);
        check_starts("write 1", 1);
        write_reg(16#1B#, 0);
        write_reg(16#1B#, 16#FFFE#);
        check_starts("bit 0 clear", 1);
        write_reg(16#1B#, 16#FFFF#);
        check_starts("all bits set", 2);

        -- The pulse is the clock right after reg_write.
        wait until rising_edge(clk);
        reg_data  <= x"0001";
        reg_write <= '1';
        wait for 1 ns;
        assert capture_start = '0'
            report "capture_start too early"
            severity failure;
        wait until rising_edge(clk);
        reg_write <= '0';
        wait for 1 ns;
        assert capture_start = '1'
            report "capture_start late or missing"
            severity failure;
        check_starts("pulse timing", 3);

        -- Reset wins over a write.
        wait until rising_edge(clk);
        reset     <= '1';
        reg_write <= '1';
        wait until rising_edge(clk);
        reset     <= '0';
        reg_write <= '0';
        check_starts("write during reset", 3);

        capture_ready <= '1';
        check_read(16#1B#, 1);
        capture_ready <= '0';
        check_read(16#1B#, 0);
        check_starts("reads", 3);
        report "9 capture start and ready: ok"
            severity note;

        report "ALL TESTS PASSED"
            severity note;
        std.env.finish;

    end process stimulus;

end architecture sim;

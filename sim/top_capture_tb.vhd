-- Self-checking testbench for the sample capture through the whole pedal
-- (top): a full block of 4096 samples, asked for and read back over the UART
-- exactly as the PC does it (model/fx.py, docs/uart.md section 5, v10).
--
-- The ADC input is random bits, so every sample is different. A recorder
-- notes the samples going into the output gain after each start, and every
-- sample the PC reads must be the top 16 bits of the recorded one. The output
-- gain is 0.5, so a capture taken after the gain by mistake fails.
--
-- Checks:
--   1. Version 10; before any start, "ready" (0x1B) reads 0.
--   2. Start: ACK. Ready still reads 0 straight after, and is 1 only once
--      4096 samples have gone by.
--   3. All 16 pieces: ACK + 256 samples each, 513 bytes, none lost, while the
--      sound carries on (so the block stays put). A setting is written
--      between two pieces, as a slider would, and works.
--   4. A second start: ready drops to 0.
--
-- UART: 16 clocks per bit, to be quick. The clock: sim/stubs/clk_wiz_audio.vhd
-- in place of the Clocking Wizard (it also works with the real one, but takes
-- many minutes).
--
-- Run (xsim): xvhdl -2008 every rtl/*.vhd (dependencies first),
-- sim/stubs/clk_wiz_audio.vhd, sim/top_capture_tb.vhd -> xelab
-- top_capture_tb -> xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity top_capture_tb is
end entity top_capture_tb;

architecture sim of top_capture_tb is

    constant c_clk100_period : time    := 10 ns;
    constant c_uart_clks     : natural := 16;
    constant c_uart_bit      : time    := c_uart_clks * 10.172 ns;
    constant c_block         : natural := 4096;    -- samples in a capture
    constant c_piece         : natural := 256;     -- samples in one reply
    constant c_frame         : time    := 20.8 us; -- one sample

    constant c_ack : std_logic_vector(7 downto 0) := x"06";

    type t_bytes is array (natural range <>) of std_logic_vector(7 downto 0);

    type t_samples is array (natural range <>) of std_logic_vector(15 downto 0);

    signal clk100mhz    : std_logic := '0';
    signal ad_sdout     : std_logic := '0';
    signal ad_sclk      : std_logic;
    signal uart_txd_in  : std_logic := '1'; -- PC -> pedal
    signal uart_rxd_out : std_logic;        -- pedal -> PC
    signal led_locked   : std_logic;

    -- Every byte the PC has received.
    signal rx_log   : t_bytes(0 to 16383) := (others => (others => '0'));
    signal rx_count : natural             := 0;

    -- What went into the output gain since the last start.
    signal recorded   : t_samples(0 to c_block - 1) := (others => (others => '0'));
    signal n_recorded : natural                     := 0;
    signal n_starts   : natural                     := 0;

begin

    clk100mhz <= not clk100mhz after c_clk100_period / 2;

    dut : entity work.top
        generic map (
            g_mute_samples      => 4,
            g_ramp_bits         => 2,
            g_gain              => 2 ** 14,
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

    -- Random ADC bits: a 31-bit shift register (x^31 + x^28 + 1).
    adc : process is

        variable v_bits : std_logic_vector(30 downto 0) := (0 => '1', others => '0');

    begin

        wait until falling_edge(ad_sclk);
        v_bits   := v_bits(29 downto 0) & (v_bits(30) xor v_bits(27));
        ad_sdout <= v_bits(0);

    end process adc;

    -- Watches the signals inside top (VHDL-2008 external names).
    recorder : process is

        alias s_clk  is << signal .top_capture_tb.dut.s_clk : std_logic >>;
        alias start  is << signal .top_capture_tb.dut.s_capture_start : std_logic >>;
        alias sample is << signal .top_capture_tb.dut.s_soft_sample : signed(23 downto 0) >>;
        alias valid  is << signal .top_capture_tb.dut.s_soft_sample_valid : std_logic >>;

    begin

        wait until rising_edge(s_clk);

        if (start = '1') then
            n_recorded <= 0;
            n_starts   <= n_starts + 1;
        elsif (valid = '1' and n_starts > 0) then
            if (n_recorded < c_block) then
                recorded(n_recorded) <= std_logic_vector(sample(23 downto 8));
            end if;
            n_recorded <= n_recorded + 1;
        end if;

    end process recorder;

    -- The PC's receiver: logs every byte.
    pc_receive : process is

        variable v_byte : std_logic_vector(7 downto 0);

    begin

        wait until uart_rxd_out = '0';
        wait for c_uart_bit / 2;

        for i in 0 to 7 loop

            wait for c_uart_bit;
            v_byte(i) := uart_rxd_out;

        end loop;

        wait for c_uart_bit;
        assert uart_rxd_out = '1'
            report "UART: bad stop bit"
            severity failure;
        rx_log(rx_count) <= v_byte;
        rx_count         <= rx_count + 1;

    end process pc_receive;

    stimulus : process is

        variable first       : natural; -- rx_count when the command was sent
        variable value       : std_logic_vector(15 downto 0);
        variable n_different : natural := 0;
        variable n_polls     : natural := 0;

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

        -- Sends one command and waits for its whole reply: an ACK first, and
        -- then nothing more than the bytes expected.

        procedure command (
            constant name    : in string;
            constant b       : in t_bytes(0 to 2);
            constant n_reply : in natural
        ) is
        begin

            first := rx_count;
            send_byte(b(0));
            send_byte(b(1));
            send_byte(b(2));

            if (rx_count - first < n_reply) then
                wait until rx_count - first = n_reply for (n_reply + 10) * 12 * c_uart_bit;
            end if;

            wait for 30 * c_uart_bit;
            assert rx_count - first = n_reply
                report name & ": " & integer'image(rx_count - first) & " reply bytes, expected "
                       & integer'image(n_reply)
                severity failure;
            assert rx_log(first) = c_ack
                report name & ": no ACK, got 0x" & to_hstring(rx_log(first))
                severity failure;

        end procedure command;

        procedure read_reg (
            constant reg : in std_logic_vector(7 downto 0)
        ) is
        begin

            command("read 0x" & to_hstring(reg), (reg or x"80", x"00", x"00"), 3);
            value := rx_log(first + 1) & rx_log(first + 2);

        end procedure read_reg;

        procedure check_value (
            constant name : in string;
            constant want : in std_logic_vector(15 downto 0)
        ) is
        begin

            assert value = want
                report name & ": 0x" & to_hstring(value) & ", expected 0x" & to_hstring(want)
                severity failure;

        end procedure check_value;

    begin

        wait until led_locked = '1';
        wait for 20 * c_frame; -- past the soft start

        -- 1. Before any start.
        read_reg(x"7F");
        check_value("version", x"000A");
        read_reg(x"1B");
        check_value("ready before a start", x"0000");
        report "1 version 10, not ready: ok"
            severity note;

        -- 2. Start, then ask until it is ready.
        command("start", (x"1B", x"00", x"01"), 1);
        read_reg(x"1B");
        check_value("ready straight after the start", x"0000");

        wait for (c_block - 100) * c_frame;
        read_reg(x"1B");
        check_value("ready about 100 samples early", x"0000");

        while (value(0) = '0') loop

            wait for 10 * c_frame;
            read_reg(x"1B");
            n_polls := n_polls + 1;
            assert n_polls < 30
                report "never ready"
                severity failure;

        end loop;

        check_value("ready", x"0001");
        assert n_starts = 1 and n_recorded >= c_block
            report "ready after only " & integer'image(n_recorded) & " samples"
            severity failure;
        report "2 ready after the whole block: ok"
            severity note;

        -- 3. Read it all back.
        for p in 0 to 15 loop

            command("piece " & integer'image(p),
                    (x"9C", x"00", std_logic_vector(to_unsigned(p, 8))), 1 + 2 * c_piece);

            for n in 0 to c_piece - 1 loop

                value := rx_log(first + 1 + 2 * n) & rx_log(first + 2 + 2 * n);
                check_value("piece " & integer'image(p) & ", sample " & integer'image(n),
                            recorded(p * c_piece + n));

                if (n > 0 and value /= recorded(p * c_piece + n - 1)) then
                    n_different := n_different + 1;
                end if;

            end loop;

            -- A slider moves part-way through.
            if (p = 7) then
                command("write a setting", (x"04", x"12", x"34"), 1);
                read_reg(x"04");
                check_value("the setting", x"1234");
            end if;

        end loop;

        assert n_different > 4000
            report "coverage: the samples hardly change (" & integer'image(n_different) & ")"
            severity failure;
        read_reg(x"1B");
        check_value("still ready", x"0001");
        report "3 all 4096 samples right, a setting written in between: ok"
            severity note;

        -- 4. Start again.
        command("second start", (x"1B", x"00", x"01"), 1);
        read_reg(x"1B");
        check_value("ready after the second start", x"0000");
        assert n_starts = 2
            report "starts seen: " & integer'image(n_starts)
            severity failure;
        report "4 second start: ok"
            severity note;

        report "ALL TESTS PASSED"
            severity note;
        std.env.finish;

    end process stimulus;

end architecture sim;

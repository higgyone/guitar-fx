-- Self-checking testbench for sample_capture (the recorder for the spectrum).
--
-- Between valid pulses sample_in carries rubbish, so storing without the
-- valid check fails. The low 8 bits of every sample are not zero, so taking
-- the wrong 16 bits fails.
--
-- Checked at every sample: ready is low until the last sample of a block is
-- stored, and high on the clock after it.
--
-- Tests:
--   1. No start yet: samples are not stored, ready stays low.
--   2. A whole block, negative samples too: read back in order, then
--      backwards. rd_data is right exactly one clock after rd_addr.
--   3. More samples after ready: nothing changes, ready stays high.
--   4. A second start: ready drops at once; half a block, then start again:
--      the block begins again from address 0 and is a full one.
--   5. start on the same clock as a valid sample: start wins, that sample is
--      not stored; the next one goes to address 0.
--   6. Reset part-way: not ready, samples are ignored until a new start.
--
-- g_addr_bits: 4 (16 samples) by default, for speed; also run it with 12, the
-- real size.
--
-- Run (xsim): xvhdl -2008 rtl/sample_capture.vhd sim/sample_capture_tb.vhd ->
-- xelab sample_capture_tb (-generic_top g_addr_bits=12) -> xsim -R.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity sample_capture_tb is
    generic (
        g_addr_bits : natural := 4
    );
end entity sample_capture_tb;

architecture sim of sample_capture_tb is

    constant clk_period : time                := 10 ns;
    constant c_samples  : natural             := 2 ** g_addr_bits;
    constant c_rubbish  : signed(23 downto 0) := x"5A5A5A";

    signal clk             : std_logic                          := '0';
    signal reset           : std_logic                          := '1';
    signal start           : std_logic                          := '0';
    signal sample_in       : signed(23 downto 0)                := c_rubbish;
    signal sample_in_valid : std_logic                          := '0';
    signal rd_addr         : unsigned(g_addr_bits - 1 downto 0) := (others => '0');
    signal rd_data         : std_logic_vector(15 downto 0);
    signal ready           : std_logic;
    signal sim_done        : boolean                            := false;

    subtype t_sample is signed(23 downto 0);

    -- Sample n of a block: different for every n and every block, about half
    -- of them negative, the low 8 bits never zero.

    function sample (
        block_no : natural;
        n : natural
    ) return t_sample is

        variable v_top : signed(15 downto 0);

    begin

        v_top := to_signed(((n * 7919 + block_no * 1237 + 99) mod 65536) - 32768, 16);
        return v_top & x"C3";

    end function sample;

begin

    clk <= not clk after clk_period / 2 when not sim_done else
           '0';

    dut : entity work.sample_capture
        generic map (
            g_addr_bits => g_addr_bits
        )
        port map (
            clk             => clk,
            reset           => reset,
            start           => start,
            sample_in       => sample_in,
            sample_in_valid => sample_in_valid,
            rd_addr         => rd_addr,
            rd_data         => rd_data,
            ready           => ready
        );

    stimulus : process is

        -- Inputs change just after a rising edge.

        procedure tick (
            n : positive := 1
        ) is
        begin

            for i in 1 to n loop

                wait until rising_edge(clk);

            end loop;

            wait for 1 ns;

        end procedure tick;

        procedure check_ready (
            want : std_logic;
            what : string
        ) is
        begin

            assert ready = want
                report what & ": ready is " & std_logic'image(ready)
                severity failure;

        end procedure check_ready;

        procedure send (
            value : signed(23 downto 0)
        ) is
        begin

            sample_in       <= value;
            sample_in_valid <= '1';
            tick;
            sample_in       <= c_rubbish;
            sample_in_valid <= '0';

        end procedure send;

        procedure pulse_start is
        begin

            start <= '1';
            tick;
            start <= '0';

        end procedure pulse_start;

        -- A whole block, checking ready before and after the last sample.

        procedure send_block (
            block_no : natural
        ) is
        begin

            for n in 0 to c_samples - 1 loop

                tick(3);
                check_ready('0', "before sample " & integer'image(n));
                send(sample(block_no, n));

            end loop;

            check_ready('1', "after the last sample");

        end procedure send_block;

        -- One address after another, a new one every clock: rd_data must
        -- follow exactly one clock behind.

        procedure check_block (
            block_no  : natural;
            backwards : boolean := false
        ) is

            variable v_n : natural;

        begin

            for i in 0 to c_samples - 1 loop

                v_n := i;

                if (backwards) then
                    v_n := c_samples - 1 - i;
                end if;

                rd_addr <= to_unsigned(v_n, g_addr_bits);
                tick;
                assert rd_data = std_logic_vector(sample(block_no, v_n)(23 downto 8))
                    report "address " & integer'image(v_n) & ": got "
                           & integer'image(to_integer(signed(rd_data))) & ", expected "
                           & integer'image(to_integer(sample(block_no, v_n)(23 downto 8)))
                    severity failure;

            end loop;

        end procedure check_block;

    begin

        tick(3);
        reset <= '0';
        tick;

        -- 1. No start yet.
        for n in 0 to 4 loop

            send(sample(9, n));
            tick(2);
            check_ready('0', "1, no start");

        end loop;

        for n in 0 to 4 loop

            rd_addr <= to_unsigned(n, g_addr_bits);
            tick;
            assert unsigned(rd_data) = 0
                report "1: a sample was stored without a start"
                severity failure;

        end loop;

        report "1 no start: nothing stored"
            severity note;

        -- 2. A whole block.
        pulse_start;
        send_block(1);
        check_block(1);
        check_block(1, true);
        report "2 whole block: stored in order"
            severity note;

        -- 3. More samples change nothing.
        for n in 0 to 4 loop

            tick(2);
            send(sample(9, n));
            check_ready('1', "3, after the block");

        end loop;

        check_block(1);
        report "3 after ready: the block stays put"
            severity note;

        -- 4. Start again, and again half-way.
        pulse_start;
        check_ready('0', "4, second start");

        for n in 0 to c_samples / 2 - 1 loop

            tick(2);
            send(sample(9, n));

        end loop;

        pulse_start;
        send_block(2);
        check_block(2);
        report "4 start part-way: begins again from 0"
            severity note;

        -- 5. Start and a sample together, part-way through a block.
        pulse_start;

        for n in 0 to 2 loop

            tick(2);
            send(sample(9, n));

        end loop;

        start <= '1';
        send(sample(9, 3));
        start <= '0';
        send_block(3);
        check_block(3);
        report "5 start with a sample: start wins"
            severity note;

        -- 6. Reset part-way.
        pulse_start;

        for n in 0 to 2 loop

            tick(2);
            send(sample(4, n));

        end loop;

        reset <= '1';
        tick;
        reset <= '0';

        for n in 0 to c_samples loop

            tick(2);
            send(sample(9, n));
            check_ready('0', "6, after reset");

        end loop;

        for n in 0 to 2 loop

            rd_addr <= to_unsigned(n, g_addr_bits);
            tick;
            assert rd_data = std_logic_vector(sample(4, n)(23 downto 8))
                report "6: a sample was stored after the reset"
                severity failure;

        end loop;

        pulse_start;
        send_block(5);
        check_block(5);
        report "6 reset part-way: waits for a new start"
            severity note;

        report "Block of " & integer'image(c_samples) & ". ALL TESTS PASSED"
            severity note;
        sim_done <= true;
        wait;

    end process stimulus;

end architecture sim;

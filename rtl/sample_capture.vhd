-- sample_capture: a recorder for the spectrum. On start it stores the next
-- 4096 valid samples in Block RAM, then raises ready; the PC reads them back
-- over the UART (docs/uart.md section 5, v10). It only listens: nothing in
-- the audio path waits for it.
--
--   sample_in(23 downto 8) --> [ Block RAM, 4096 x 16 bits ] --> rd_data
--                  s_wr_addr ------^            ^------ rd_addr
--
-- start            : s_wr_addr back to 0, filling, not ready (also part-way
--                    through a capture: it begins again)
-- a valid sample   : while filling, stored at s_wr_addr, which then moves on
-- the last one     : (address 4095) stop filling, ready
-- after that       : nothing is written, so the samples stay put while the
--                    PC reads them, until the next start
--
-- Reading: rd_data is the sample at rd_addr, one clock later.
--
-- Testbench: sim/sample_capture_tb.vhd.

library ieee;
    use ieee.std_logic_1164.all;
    use ieee.numeric_std.all;

entity sample_capture is
    generic (
        g_addr_bits : natural := 12 -- 2**g_addr_bits samples: 12 = 4096 (the testbench uses fewer)
    );
    port (
        clk             : in    std_logic;                          -- s_clk, 98.305 MHz
        reset           : in    std_logic;                          -- synchronous, active high
        start           : in    std_logic;                          -- one-clock pulse: capture a block now
        sample_in       : in    signed(23 downto 0);                -- Q1.23, the top 16 bits are stored
        sample_in_valid : in    std_logic;                          -- one-clock pulse per sample
        rd_addr         : in    unsigned(g_addr_bits - 1 downto 0); -- which sample to read
        rd_data         : out   std_logic_vector(15 downto 0);      -- that sample, one clock later
        ready           : out   std_logic                           -- '1': the whole block is stored
    );
end entity sample_capture;

architecture rtl of sample_capture is

    constant c_last_addr : unsigned(g_addr_bits - 1 downto 0) := (others => '1'); -- all ones: 4095 for 12 bits

    type t_ram is array (0 to 2 ** g_addr_bits - 1) of std_logic_vector(15 downto 0);

    signal s_ram : t_ram := (others => (others => '0'));

    signal s_wr_addr : unsigned(g_addr_bits - 1 downto 0) := (others => '0'); -- where the next sample goes
    signal s_wr_en   : std_logic;                                             -- '1': store sample_in this clock
    signal s_rd_data : std_logic_vector(15 downto 0)      := (others => '0'); -- the RAM's registered output
    signal s_filling : std_logic                          := '0';             -- '1': a capture is running
    signal s_ready   : std_logic                          := '0';             -- '1': a whole block is stored

begin

    -- Store a sample only when one arrives and a capture is running.
    s_wr_en <= '1' when (sample_in_valid = '1' and s_filling = '1') else
               '0';

    -- The Block RAM: one write port, one read port. No reset: a RAM has none.
    ram : process (clk) is
    begin

        if rising_edge(clk) then
            if (s_wr_en = '1') then
                s_ram(to_integer(s_wr_addr)) <= std_logic_vector(sample_in(23 downto 8));
            end if;

            s_rd_data <= s_ram(to_integer(rd_addr));
        end if;

    end process ram;

    -- When to fill, and where.
    control : process (clk) is
    begin

        if rising_edge(clk) then
            if (reset = '1') then
                s_wr_addr <= (others => '0');
                s_filling <= '0';
                s_ready   <= '0';
            elsif (start = '1') then
                -- Begin a capture from address 0, even part-way through one.
                s_wr_addr <= (others => '0');
                s_filling <= '1';
                s_ready   <= '0';
            elsif (s_wr_en = '1') then
                -- This sample is being stored: move on, and stop after the
                -- last. s_wr_addr is still this sample's address here.
                s_wr_addr <= s_wr_addr + 1;
                if (s_wr_addr = c_last_addr) then
                    s_filling <= '0';
                    s_ready   <= '1';
                end if;
            end if;
        end if;

    end process control;

    rd_data <= s_rd_data;
    ready   <= s_ready;

end architecture rtl;

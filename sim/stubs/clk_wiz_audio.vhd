-- Simulation stand-in for the Clocking Wizard IP (clk_wiz_audio): a plain
-- 98.305 MHz clock, locked after 1 us. Xilinx's own model is Verilog and slow,
-- so this one lets a long simulation of top finish in about a minute, and
-- lets top run in GHDL.
--
-- In a folder of its own so create_project.tcl does not pick it up: in the
-- Vivado project the real IP has the same name.

library ieee;
    use ieee.std_logic_1164.all;

entity clk_wiz_audio is
    port (
        clk_out1 : out   std_logic;
        reset    : in    std_logic;
        locked   : out   std_logic;
        clk_in1  : in    std_logic
    );
end entity clk_wiz_audio;

architecture sim of clk_wiz_audio is

    constant c_half_period : time := 5.086 ns; -- 98.305 MHz

    signal s_clk : std_logic := '0';

begin

    s_clk    <= not s_clk after c_half_period;
    clk_out1 <= s_clk;
    locked   <= '0', '1' after 1 us;

end architecture sim;

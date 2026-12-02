-- Self-checking testbench of the packetizer (upack) with the control registers that it has after a reset, and no
-- write from the host: the transmitter is on, with the period trigger, and the list of the bins of the packets is
-- empty (no entry ends a packet).
--
-- A packetizer with the exponent mode in the build (EXPONENT_BITS = EB) must then give no end of frame, as the
-- packetizer with EXPONENT_BITS = 0: the 100G link sends a frame only when it has its end. (A first version of the
-- exponent mode stopped the readout that was not complete at each period, with an end of frame: the link then sent
-- frames of zeros.)
--
-- The test ends with the message "UPACK DEFAULT TEST PASSED" or a failure.
--
library ieee;
use ieee.std_logic_1164.ALL;
use ieee.numeric_std.ALL;

library work;
use work.chFPGA_Package.ALL;

entity upack_default_testbench is
	generic (
		EB: integer range 1 to 3 := 2
	);
end upack_default_testbench;

architecture behavior of upack_default_testbench is
	signal clk, bsb_clk: std_logic := '0';
	signal rst, bsb_rst: std_logic := '1';
	signal done: boolean := FALSE;
	signal d_tvalid, d_tlast, r_tvalid, r_tlast: std_logic;
begin
	clk <= not clk after 1.25 ns when not done;
	bsb_clk <= not bsb_clk after 4 ns when not done;

	dut: entity work.upack
		generic map (SIM => TRUE, EXPONENT_BITS => EB)
		port map (m_axis_out_tvalid => d_tvalid, m_axis_out_tlast => d_tlast, clk => clk, rst => rst, debug_out => open,
		          m_axis_bsb_tready => '1', bsb_clk => bsb_clk, bsb_rst => bsb_rst);

	ref: entity work.upack
		generic map (SIM => TRUE, EXPONENT_BITS => 0)
		port map (m_axis_out_tvalid => r_tvalid, m_axis_out_tlast => r_tlast, clk => clk, rst => rst, debug_out => open,
		          m_axis_bsb_tready => '1', bsb_clk => bsb_clk, bsb_rst => bsb_rst);

	process
		variable dut_words, dut_ends, ref_words, ref_ends: integer := 0;
	begin
		for i in 1 to 20 loop
			wait until rising_edge(bsb_clk);
		end loop;
		bsb_rst <= '0';
		for i in 1 to 200 loop
			wait until rising_edge(clk);
		end loop;
		rst <= '0';
		for i in 1 to 4 * 65537 + 200 loop -- four periods of the trigger (tx_period = 65536 after a reset)
			wait until rising_edge(clk);
			if d_tvalid = '1' then
				dut_words := dut_words + 1;
				if d_tlast = '1' then
					dut_ends := dut_ends + 1;
				end if;
			end if;
			if r_tvalid = '1' then
				ref_words := ref_words + 1;
				if r_tlast = '1' then
					ref_ends := ref_ends + 1;
				end if;
			end if;
		end loop;
		assert ref_words > 100000 report "The packetizer with EXPONENT_BITS = 0 sent " & integer'image(ref_words) & " words: the test needs a readout that runs" severity FAILURE;
		assert ref_ends = 0 report "The packetizer with EXPONENT_BITS = 0 gave " & integer'image(ref_ends) & " ends of frame" severity FAILURE;
		assert dut_ends = 0 report "The packetizer with the exponent mode gave " & integer'image(dut_ends) & " ends of frame with the registers of a reset" severity FAILURE;
		report "UPACK DEFAULT TEST PASSED: no end of frame in " & integer'image(dut_words) & " words (" & integer'image(ref_words) & " with EXPONENT_BITS = 0)";
		done <= TRUE;
		wait;
	end process;
end architecture behavior;

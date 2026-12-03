--------------------------------------------------------------------------------
-- ucmac44_product_table_testbench
--
-- Exhaustive single-product check of the UCMAC44_ARRAY complex multiplier.
--
-- Every (A, B) pair of 4+4-bit complex inputs (16^4 = 65536 combinations) is
-- assigned to one RAM slot: slot (word w >= 1, CMAC c) holds combination
-- k = OFFSET + (w - 1) * NCMAC + c; a run covers combinations OFFSET to
-- OFFSET + COUNT - 1 (needs (NPROD - 1) * NCMAC >= COUNT), so 16 runs of 4096
-- cover the full table. With no_accum = '1' every slot
-- holds the product of the last frame, so the readout of integration 0 returns
-- each product exactly once, with no accumulation or saturation involved.
--
-- Each product is compared with both conjugation conventions:
--   conv 0: A * conj(B)   (documented in UCMAC44_ARRAY)
--   conv 1: conj(A) * B
-- with SWAP applied to every CMAC (swap = '1' should select the other convention).
--
-- Output: ucmac44_products_swap<SWAP>.txt: one line per combination that matches
-- neither convention, then a SUMMARY line with match counts.
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.finish;

library work;
use work.chfpga_package.all;

entity ucmac44_product_table_testbench is
	generic (
		SWAP   : integer := 0;
		NPROD  : integer := 128;  -- words per frame; (NPROD - 1) * NCMAC slots per run
		OFFSET : integer := 0;    -- first combination tested by this run
		COUNT  : integer := 4096; -- number of combinations tested by this run
		NO_ACCUM : integer := 1   -- 1: one product per slot; 0: accumulate N_INTEG frames (expected N_INTEG * product, no saturation possible)
	);
end entity ucmac44_product_table_testbench;

architecture sim of ucmac44_product_table_testbench is

	constant CLK_PERIOD : time    := 5 ns;
	constant NCMAC      : integer := 34;
	constant N_INTEG    : integer := 3 * NPROD; -- longer than the readout (one bin per frame or every 2 frames)
	constant PKT_BYTES  : integer := 10 + 5 * NCMAC;
	constant NCOMB      : integer := 65536;

	-- 4-bit signed field j (0 = A_re, 1 = A_im, 2 = B_re, 3 = B_im) of combination k
	function fld (k : integer; j : integer) return integer is
	begin
		return ((k / 16 ** (3 - j)) mod 16) - 8;
	end function;

	function comb (w : integer; c : integer) return integer is
	begin
		if w = 0 then
			return -1;
		end if;
		return OFFSET + (w - 1) * NCMAC + c;
	end function;

	function in_run (k : integer) return boolean is
	begin
		return k >= OFFSET and k < OFFSET + COUNT and k < NCOMB;
	end function;

	signal clk      : std_logic := '0';
	signal rst      : std_logic := '1';
	signal xy       : slv_array(0 to NCMAC - 1)(15 downto 0) := (others => (others => '0'));
	signal tvalid   : std_logic := '0';
	signal tlast    : std_logic := '0';
	signal z_tdata  : std_logic_vector(7 downto 0);
	signal z_tvalid : std_logic;
	signal done     : boolean := false;

begin

	clk <= not clk after CLK_PERIOD / 2;

	dut : entity work.UCMAC44_ARRAY
		generic map (
			NCMAC           => NCMAC,
			NPROD           => NPROD,
			AUTOCORR_STRIDE => 1,
			CORR_NUMBER     => 0,
			NCORR           => 1,
			URAM_MAX        => 0,
			READOUT_BIN     => 0
		)
		port map (
			s_axis_xy_tdata  => xy,
			s_axis_xy_tlast  => tlast,
			s_axis_xy_tvalid => tvalid,
			s_axis_xy_swap   => (others => to_std_logic(SWAP = 1)),
			bin_set          => "0000",
			integ_period     => std_logic_vector(to_unsigned(N_INTEG - 1, 16)),
			autocorr_only    => '0',
			no_accum         => to_std_logic(NO_ACCUM = 1),
			corr_id          => "0000",
			overrun          => open,
			overrun_reset    => '0',
			m_axis_z_tdata   => z_tdata,
			m_axis_z_tlast   => open,
			m_axis_z_tvalid  => z_tvalid,
			m_axis_z_send    => '1',
			clk              => clk,
			rst              => rst
		);

	stim_proc : process is
		variable k : integer;
	begin
		rst <= '1';
		for i in 1 to 20 loop
			wait until rising_edge(clk);
		end loop;
		rst <= '0';
		for i in 1 to 20 loop
			wait until rising_edge(clk);
		end loop;
		for g in 0 to N_INTEG + 3 * NPROD loop
			for w in 0 to NPROD - 1 loop
				for c in 0 to NCMAC - 1 loop
					k := comb(w, c);
					if in_run(k) then
						xy(c) <= std_logic_vector(to_unsigned(k, 16)) xor x"8888"; -- fld(k, j) as 4-bit two's complement
					else
						xy(c) <= (others => '0');
					end if;
				end loop;
				tvalid <= '1';
				tlast  <= to_std_logic(w = NPROD - 1);
				wait until rising_edge(clk);
			end loop;
		end loop;
		tvalid <= '0';
		tlast  <= '0';
		for i in 1 to 100 loop
			wait until rising_edge(clk);
		end loop;
		done <= true;
		wait;
	end process stim_proc;

	check_proc : process (clk) is
		file f_out            : text open write_mode is "ucmac44_products_na" & to_string(NO_ACCUM) & "_swap" & to_string(SWAP) & "_" & to_string(OFFSET) & ".txt";
		variable l            : line;
		variable bytes        : slv8_array(0 to PKT_BYTES - 1);
		variable nb           : integer := 0;
		variable sid, ts, bin : integer;
		variable w            : std_logic_vector(39 downto 0);
		variable re, im, k    : integer;
		variable ar, ai, br, bi : integer;
		variable e0re, e0im, e1re, e1im : integer;
		variable n, m0, m1, mre, none : integer := 0;
		variable scale : integer;
		variable started      : boolean := false;
	begin
		if rising_edge(clk) then
			if z_tvalid = '1' then
				bytes(nb) := z_tdata;
				nb        := nb + 1;
				if nb = PKT_BYTES then
					nb  := 0;
					sid := to_integer(unsigned(bytes(1)) & unsigned(bytes(2)));
					ts  := to_integer(unsigned(bytes(4)) & unsigned(bytes(5)) & unsigned(bytes(6)) &
					                  unsigned(bytes(7)) & unsigned(bytes(8)) & unsigned(bytes(9)));
					bin := sid mod 2048;
					if ts = 0 and bin /= 0 then
						for ci in 0 to NCMAC - 1 loop
							k := comb(bin, ci);
							if in_run(k) then
								for b in 0 to 4 loop
									w(8 * b + 7 downto 8 * b) := bytes(10 + 5 * ci + b);
								end loop;
								re   := to_integer(signed(w(35 downto 18)));
								im   := to_integer(signed(w(17 downto 0)));
								ar   := fld(k, 0);
								ai   := fld(k, 1);
								br   := fld(k, 2);
								bi   := fld(k, 3);
								scale := N_INTEG;
								if NO_ACCUM = 1 then
									scale := 1;
								end if;
								e0re := scale * (ar * br + ai * bi); -- A * conj(B)
								e0im := scale * (ai * br - ar * bi);
								e1re := e0re;              -- conj(A) * B
								e1im := -e0im;
								n    := n + 1;
								if re = e0re then
									mre := mre + 1;
								end if;
								if re = e0re and im = e0im then
									m0 := m0 + 1;
								end if;
								if re = e1re and im = e1im then
									m1 := m1 + 1;
								end if;
								if not ((re = e0re and im = e0im) or (re = e1re and im = e1im)) then
									none := none + 1;
									write(l, "A=" & to_string(ar) & "," & to_string(ai) & " B=" & to_string(br) & "," &
									         to_string(bi) & " got " & to_string(re) & "," & to_string(im) &
									         "  A*conj(B)=" & to_string(e0re) & "," & to_string(e0im));
									writeline(f_out, l);
								end if;
							end if;
						end loop;
					end if;
				end if;
			end if;
			if done and not started then
				started := true;
				write(l, "SUMMARY swap=" & to_string(SWAP) & " products=" & to_string(n) & " real_correct=" &
				         to_string(mre) & " match_A*conj(B)=" & to_string(m0) & " match_conj(A)*B=" & to_string(m1) &
				         " match_neither=" & to_string(none));
				writeline(f_out, l);
				file_close(f_out);
				report "SUMMARY swap=" & to_string(SWAP) & " products=" & to_string(n) & " real_correct=" &
				       to_string(mre) & " match_A*conj(B)=" & to_string(m0) & " match_conj(A)*B=" & to_string(m1) &
				       " match_neither=" & to_string(none);
				finish;
			end if;
		end if;
	end process check_proc;

end architecture sim;

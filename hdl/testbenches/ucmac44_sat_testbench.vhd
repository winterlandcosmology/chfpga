--------------------------------------------------------------------------------
-- ucmac44_sat_testbench
--
-- Accumulator arithmetic and saturation test for UCMAC44_ARRAY.
--
-- Drives UCMAC44_ARRAY directly (NCMAC CMACs, NPROD words per frame, BRAM) with a
-- chosen (A, B) pair per (word, CMAC), including frame-dependent pairs, and checks
-- every readout word against a reference model of the intended accumulator:
--   product  = A * conj(B)        (swap = '0')
--            = conj(A) * B        (swap = '1', odd CMACs)
--   frame 0 of an integration overwrites the accumulator with the product;
--   later frames add the product, clamping real and imaginary parts independently
--   to [-2^17, 2^17-1]; a part that holds a clamp value stays there (sticky) until
--   the next integration.
-- It also checks the product-word saturation flags expected by pychfpga's
-- UCorrPacketProcessor: bit 37 = real saturated, bit 36 = imaginary saturated
-- (byte 4 masks 0x20 / 0x10), i.e. set when that part holds a clamp value.
--
-- Cases (case = (word * NCMAC + cmac) mod 12; word 0 is READOUT_BIN and skipped):
--   0  (-8-8j)(-8-8j)*  = +128        real positive overflow at frame 1024
--   1  (7+7j)(7-7j)*    = +98j        imag positive overflow
--   2  (7-7j)(7+7j)*    = -98j        imag negative overflow
--   3  (-8)(7)*         = -56         real negative overflow
--   4  (-8-8j)(-8+7j)*  = 8+120j      imag positive overflow (B_im = +8 is not representable)
--   5  (-8)(-8j)*       = -64j        imag reaches exactly -2^17 at frame 2048 (no overflow)
--   6  case 0 for frames < 1100, then case 3: real must stay clamped (sticky)
--   7  case 4 for frames < 1100, then case 2: imag must stay clamped (sticky)
--   8  (3-2j)(-5+4j)*                 small constant, no saturation
--   9  pseudo-random A, B every frame
--   10 pseudo-random constant A, B
--   11 alternate case 0 / case 3 frame by frame (no saturation)
-- Odd CMACs use swap='1', which conjugates A instead of B.
--
-- Output: ucmac44_sat_<tag>.txt (one line per mismatch, then a summary) and a
-- "RESULT:" line in the simulator log. VALUES counts 36-bit value mismatches,
-- FLAGS counts bit 37/36 mismatches.
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use std.textio.all;
use std.env.finish;

library work;
use work.chfpga_package.all;

entity ucmac44_sat_testbench is
	generic (
		NCMAC        : integer := 8;
		NPROD        : integer := 16;
		N_INTEG      : integer := 2048;
		N_INTEGS     : integer := 3; -- integrations simulated; all but the last are read out and checked
		EXPECT_FLAGS : integer := 1; -- 1: bits 37/36 must flag saturation; 0: only report flag mismatches
		CONJ_A       : integer := 0; -- 0: product = A*conj(B) as documented in UCMAC44_ARRAY; 1: conj(A)*B
		MAX_ABS      : integer := 8; -- 8: inputs use the full 4-bit range; 7: -8 is replaced by -7
		FORCE_CASE   : integer := -1; -- >= 0: every slot uses this case (debug)
		SWAP_MODE    : integer := 1   -- 0: swap = '0' everywhere; 1: odd CMACs swapped; 2: all swapped
	);
end entity ucmac44_sat_testbench;

architecture sim of ucmac44_sat_testbench is

	constant CLK_PERIOD : time    := 5 ns;
	constant SAT_POS    : integer := 2 ** 17 - 1;
	constant SAT_NEG    : integer := -(2 ** 17);
	constant NCASES     : integer := 12;
	constant PKT_BYTES  : integer := 10 + 5 * NCMAC;

	type int_array is array (natural range <>) of integer;

	type cplx is record
		re : integer;
		im : integer;
	end record;

	type ab_t is record
		ar : integer;
		ai : integer;
		br : integer;
		bi : integer;
	end record;

	-- deterministic hash in [-8, 7]
	function rnd4 (x : integer) return integer is
		variable h : unsigned(31 downto 0);
	begin
		h := to_unsigned(x mod 2 ** 30, 32);
		h := resize(h * to_unsigned(1103515245, 32) + to_unsigned(12345, 32), 32);
		h := h xor shift_right(h, 13);
		h := resize(h * to_unsigned(1640531527, 32), 32);
		return to_integer(h(19 downto 16)) - 8;
	end function;

	function stim (f : integer; w : integer; c : integer) return ab_t is
		variable k : integer;
		variable s : integer;
	begin
		k := (w * NCMAC + c) mod NCASES;
		if FORCE_CASE >= 0 then
			k := FORCE_CASE;
		end if;
		s := w * 97 + c * 13;
		case k is
			when 0 =>
				return (-8, -8, -8, -8);
			when 1 =>
				return (7, 7, 7, -7);
			when 2 =>
				return (7, -7, 7, 7);
			when 3 =>
				return (-8, 0, 7, 0);
			when 4 =>
				return (-8, -8, -8, 7);
			when 5 =>
				return (-8, 0, 0, -8);
			when 6 =>
				if f < 1100 then
					return (-8, -8, -8, -8);
				end if;
				return (-8, 0, 7, 0);
			when 7 =>
				if f < 1100 then
					return (-8, -8, -8, 7);
				end if;
				return (7, -7, 7, 7);
			when 8 =>
				return (3, -2, -5, 4);
			when 9 =>
				return (rnd4(s + 4 * f), rnd4(s + 4 * f + 1), rnd4(s + 4 * f + 2), rnd4(s + 4 * f + 3));
			when 10 =>
				return (rnd4(s), rnd4(s + 1), rnd4(s + 2), rnd4(s + 3));
			when others =>
				if f mod 2 = 0 then
					return (-8, -8, -8, -8);
				end if;
				return (-8, 0, 7, 0);
		end case;
	end function;

	function lim (v : integer) return integer is
	begin
		if v < -MAX_ABS then
			return -MAX_ABS;
		end if;
		return v;
	end function;

	function stim_l (f : integer; w : integer; c : integer) return ab_t is
		variable v : ab_t;
	begin
		v := stim(f, w, c);
		return (lim(v.ar), lim(v.ai), lim(v.br), lim(v.bi));
	end function;

	function swap_of (c : integer) return boolean is
	begin
		case SWAP_MODE is
			when 0 =>
				return false;
			when 2 =>
				return true;
			when others =>
				return c mod 2 = 1;
		end case;
	end function;

	-- A*conj(B), or conj(A)*B when swapped
	function prod (v : ab_t; swp : boolean) return cplx is
	begin
		if swp xor (CONJ_A = 1) then
			return (v.ar * v.br + v.ai * v.bi, v.ar * v.bi - v.ai * v.br);
		end if;
		return (v.ar * v.br + v.ai * v.bi, v.ai * v.br - v.ar * v.bi);
	end function;

	function acc_step (acc : integer; p : integer) return integer is
		variable s : integer;
	begin
		if acc = SAT_POS or acc = SAT_NEG then
			return acc;
		end if;
		s := acc + p;
		if s > SAT_POS then
			return SAT_POS;
		elsif s < SAT_NEG then
			return SAT_NEG;
		end if;
		return s;
	end function;

	-- reference accumulator of slot (w, c) at the end of an integration
	function model (w : integer; c : integer) return cplx is
		variable a : cplx;
		variable p : cplx;
	begin
		for f in 0 to N_INTEG - 1 loop
			p := prod(stim_l(f, w, c), swap_of(c));
			if f = 0 then
				a := p;
			else
				a.re := acc_step(a.re, p.re);
				a.im := acc_step(a.im, p.im);
			end if;
		end loop;
		return a;
	end function;

	function is_sat (v : integer) return boolean is
	begin
		return v = SAT_POS or v = SAT_NEG;
	end function;

	function s4 (v : integer) return std_logic_vector is
	begin
		return std_logic_vector(to_signed(v, 4));
	end function;

	function swap_vec return std_logic_vector is
		variable v : std_logic_vector(0 to NCMAC - 1);
	begin
		for c in 0 to NCMAC - 1 loop
			v(c) := to_std_logic(swap_of(c));
		end loop;
		return v;
	end function;

	signal clk     : std_logic := '0';
	signal rst     : std_logic := '1';
	signal xy      : slv_array(0 to NCMAC - 1)(15 downto 0) := (others => (others => '0'));
	signal tvalid  : std_logic := '0';
	signal tlast   : std_logic := '0';
	signal z_tdata : std_logic_vector(7 downto 0);
	signal z_tvalid: std_logic;
	signal z_tlast : std_logic;
	signal done    : boolean := false;
	signal swap    : std_logic_vector(0 to NCMAC - 1);

begin

	clk <= not clk after CLK_PERIOD / 2;

	-- Drive the swap port from a signal: xsim 2022.2 leaves a port whose actual is a
	-- function call undriven ('U'), which silently selects the wrong conjugation.
	swap <= swap_vec;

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
			s_axis_xy_swap   => swap,
			bin_set          => "0000",
			integ_period     => std_logic_vector(to_unsigned(N_INTEG - 1, 16)),
			autocorr_only    => '0',
			no_accum         => '0',
			corr_id          => "0000",
			overrun          => open,
			overrun_reset    => '0',
			m_axis_z_tdata   => z_tdata,
			m_axis_z_tlast   => z_tlast,
			m_axis_z_tvalid  => z_tvalid,
			m_axis_z_send    => '1',
			clk              => clk,
			rst              => rst
		);

	stim_proc : process is
		variable v : ab_t;
	begin
		rst <= '1';
		for i in 1 to 20 loop
			wait until rising_edge(clk);
		end loop;
		rst <= '0';
		for i in 1 to 20 loop
			wait until rising_edge(clk);
		end loop;
		for g in 0 to N_INTEG * N_INTEGS - 1 loop
			for w in 0 to NPROD - 1 loop
				for c in 0 to NCMAC - 1 loop
					v := stim_l(g mod N_INTEG, w, c);
					xy(c) <= s4(v.ar) & s4(v.ai) & s4(v.br) & s4(v.bi);
				end loop;
				tvalid <= '1';
				tlast  <= to_std_logic(w = NPROD - 1);
				wait until rising_edge(clk);
			end loop;
		end loop;
		tvalid <= '0';
		tlast  <= '0';
		for i in 1 to 2000 loop
			wait until rising_edge(clk);
		end loop;
		done <= true;
		wait;
	end process stim_proc;

	-- Packets are delimited by byte count, not TLAST, so builds that aggregate several
	-- bins per AXIS frame decode the same way.
	check_proc : process (clk) is
		file f_out             : text open write_mode is "ucmac44_sat_n" & to_string(N_INTEG) & ".txt";
		variable l             : line;
		variable bytes         : slv8_array(0 to PKT_BYTES - 1);
		variable nb            : integer := 0;
		variable sid, ts, bin  : integer;
		variable w             : std_logic_vector(39 downto 0);
		variable re, im        : integer;
		variable e             : cplx;
		variable npkt, nwords  : integer := 0;
		variable bad_val       : integer := 0;
		variable bad_flag      : integer := 0;
		variable nsat_re       : integer := 0;
		variable nsat_im       : integer := 0;
		variable flag_re       : boolean;
		variable flag_im       : boolean;
		variable started       : boolean := false;
		variable ok            : boolean;
		variable expected      : int_array(0 to 2 * NPROD * NCMAC - 1);
		variable model_ready   : boolean := false;
	begin
		if rising_edge(clk) then
			if not model_ready then
				for wi in 0 to NPROD - 1 loop
					for ci in 0 to NCMAC - 1 loop
						e := model(wi, ci);
						expected(2 * (wi * NCMAC + ci))     := e.re;
						expected(2 * (wi * NCMAC + ci) + 1) := e.im;
					end loop;
				end loop;
				model_ready := true;
			end if;

			if z_tvalid = '1' then
				bytes(nb) := z_tdata;
				nb        := nb + 1;
				if nb = PKT_BYTES then
					nb  := 0;
					sid := to_integer(unsigned(bytes(1)) & unsigned(bytes(2)));
					ts  := to_integer(unsigned(bytes(4)) & unsigned(bytes(5)) & unsigned(bytes(6)) &
					                  unsigned(bytes(7)) & unsigned(bytes(8)) & unsigned(bytes(9)));
					bin := sid mod 2048;
					assert bytes(0) = x"CF"
						report "bad cookie"
						severity error;
					npkt := npkt + 1;
					if bin /= 0 and ts / N_INTEG < N_INTEGS - 1 then
						for ci in 0 to NCMAC - 1 loop
							for k in 0 to 4 loop
								w(8 * k + 7 downto 8 * k) := bytes(10 + 5 * ci + k);
							end loop;
							re      := to_integer(signed(w(35 downto 18)));
							im      := to_integer(signed(w(17 downto 0)));
							flag_re := w(37) = '1';
							flag_im := w(36) = '1';
							e.re    := expected(2 * (bin * NCMAC + ci));
							e.im    := expected(2 * (bin * NCMAC + ci) + 1);
							nwords  := nwords + 1;
							if is_sat(e.re) then
								nsat_re := nsat_re + 1;
							end if;
							if is_sat(e.im) then
								nsat_im := nsat_im + 1;
							end if;
							ok := re = e.re and im = e.im;
							if not ok then
								bad_val := bad_val + 1;
							end if;
							if flag_re /= is_sat(e.re) or flag_im /= is_sat(e.im) or w(39 downto 38) /= "00" then
								bad_flag := bad_flag + 1;
							end if;
							if not ok or flag_re /= is_sat(e.re) or flag_im /= is_sat(e.im) then
								write(l, "integ " & to_string(ts / N_INTEG) & " word " & to_string(bin) & " cmac " &
								         to_string(ci) & " case " & to_string((bin * NCMAC + ci) mod NCASES) &
								         " swap " & to_string(swap_of(ci)) & ": got " & to_string(re) & "," &
								         to_string(im) & " flags re/im " & to_string(flag_re) & "/" &
								         to_string(flag_im) & "  expected " & to_string(e.re) & "," & to_string(e.im) &
								         " flags " & to_string(is_sat(e.re)) & "/" & to_string(is_sat(e.im)));
								writeline(f_out, l);
							end if;
						end loop;
					end if;
				end if;
			end if;

			if done and not started then
				started := true;
				write(l, "SUMMARY packets=" & to_string(npkt) & " checked_words=" & to_string(nwords) &
				         " expected_sat_re=" & to_string(nsat_re) & " expected_sat_im=" & to_string(nsat_im) &
				         " VALUE_MISMATCHES=" & to_string(bad_val) & " FLAG_MISMATCHES=" & to_string(bad_flag));
				writeline(f_out, l);
				file_close(f_out);
				if nwords > 0 and bad_val = 0 and (bad_flag = 0 or EXPECT_FLAGS = 0) then
					report "RESULT: PASS  values=" & to_string(nwords) & " value_mismatches=0 flag_mismatches=" &
					       to_string(bad_flag);
				else
					report "RESULT: FAIL  values=" & to_string(nwords) & " value_mismatches=" & to_string(bad_val) &
					       " flag_mismatches=" & to_string(bad_flag);
				end if;
				finish;
			end if;
		end if;
	end process check_proc;

end architecture sim;

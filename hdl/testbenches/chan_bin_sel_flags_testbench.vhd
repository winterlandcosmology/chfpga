--------------------------------------------------------------------------------
-- chan_bin_sel_flags_testbench
--
-- Data-flags and frame-flags test for chan_bin_sel (the BCT channelizer-crossbar
-- bin selector), fed through the channelizer output TUSER repack of chan.vhd.
--
-- The stimulus is 16 channelizer streams of 512-word frames (two bins per word:
-- even bin 2w in tdata(31:16), odd bin 2w+1 in tdata(15:0)) with the 5-bit
-- scaler TUSER built exactly as scaler.vhd builds it:
--   bit 0 ADC overflow, bit 1 FFT overflow, bit 2 gain bank (TLAST word only),
--   bit 3 scaler overflow of the tdata(15:0) bin, bit 4 of the tdata(31:16) bin.
-- That TUSER goes through chan_out_tuser_shim (the chan.vhd out_dat_tuser
-- assignment; the run script supplies the fixed or the pre-fix version) and
-- the chan_crossbar pipeline (bin counter strobes two clocks ahead of the data)
-- into chan_bin_sel, configured over BSB as pychfpga configures CROSSBAR1.
--
-- Every output packet is checked word by word against expectations computed
-- from the stimulus pattern, not from the package constants:
--   header (cookie), data (byte j of FIFO i word = channel 4i+j, high nibbles),
--   data flags (bit c = channel c; COMBINE=1 puts the even-index selected bin in
--   bits 15:0 and the odd-index one in 31:16, like pychfpga pack_data_flags_words),
--   frame flags ({FFT[31:16], ADC[15:0]}) and the all-zero trailer.
-- The first QUIET_PACKETS packets carry no scaler overflow but still carry the
-- gain bank, ADC and FFT flags on TLAST, so any leak of those into the data
-- flags is caught when the last bin pair (bins 1022/1023) is selected.
--
-- Scaler overflow pattern: ovf(frame f, channel c, bin b) = (7c + 3b + 2f) mod 5 = 0.
-- Ends with "RESULT: PASS" or "RESULT: FAIL" in the simulator log.
--------------------------------------------------------------------------------

library ieee;
use ieee.std_logic_1164.ALL;
use ieee.numeric_std.ALL;

library work;
use work.chfpga_package.ALL;
use work.tb_package.ALL;

entity chan_bin_sel_flags_testbench is
	generic (
		NBINS         : integer := 64; -- selected bins per frame
		SPACING       : integer := 16; -- bin spacing (>= 8 with 4 FIFOs)
		OFFSET        : integer := 8;  -- bin offset of the even-index selected bins
		ALT_OFFSET    : integer := 15; -- bin offset of the odd-index selected bins (-1: same as OFFSET)
		COMBINE       : integer := 0;  -- COMBINE_DATA_FLAGS: 0 = shuffle256 CB1, 1 = shuffle16 CB1
		FPP           : integer := 2;  -- frames per packet
		NPACKETS      : integer := 4;  -- packets to check
		QUIET_PACKETS : integer := 1;  -- leading packets without scaler overflow
		VALID_PERIOD  : integer := 5   -- one idle input cycle every VALID_PERIOD cycles (0: none)
	);
end entity chan_bin_sel_flags_testbench;

architecture sim of chan_bin_sel_flags_testbench is

	constant NIN: integer := 16;
	constant WORDS_PER_FRAME: integer := 512;
	constant NFIFO: integer := 4;
	constant FLAG_WORDS: integer := NBINS / (1 + COMBINE); -- data-flags words per frame
	constant PKT_LEN: integer := 4 + FPP * (NBINS * NFIFO + FLAG_WORDS + 1) + 1;
	constant NFRAMES: integer := (NPACKETS + 1) * FPP;
	constant CLK_PERIOD: time    := 4 ns;

	function bin_of(k: integer) return integer is
	begin

		if ALT_OFFSET >= 0 and k mod 2 = 1 then
			return k * SPACING + ALT_OFFSET;
		end if;
		return k * SPACING + OFFSET;

	end function bin_of;

	function ovf(f, c, b: integer) return std_logic is
	begin

		if f < QUIET_PACKETS * FPP then
			return '0';
		end if;
		if (7 * c + 3 * b + 2 * f) mod 5 = 0 then
			return '1';
		end if;
		return '0';

	end function ovf;

	function adc_mask(f: integer) return std_logic_vector is

		variable v: std_logic_vector(15 downto 0);

	begin

		v := std_logic_vector(rotate_left(to_unsigned(16#1234#, 16), f mod 16));
		return v;

	end function adc_mask;

	function fft_mask(f: integer) return std_logic_vector is

		variable v: std_logic_vector(15 downto 0);

	begin

		v := std_logic_vector(to_unsigned(16#A5C3#, 16) xor to_unsigned((f * 257) mod 65536, 16));
		return v;

	end function fft_mask;

	function re_nib(c: integer) return unsigned is
	begin

		return to_unsigned(c mod 16, 4);

	end function re_nib;

	function im_nib(b: integer) return unsigned is
	begin

		return to_unsigned((b + b / 16 + b / 256) mod 16, 4);

	end function im_nib;

	-- 16-bit (8+8) input sample of channel c, bin b; the low nibbles are junk that chan_bin_sel drops

	function bin_half(c, b: integer) return std_logic_vector is
	begin

		return std_logic_vector(re_nib(c)) & "1010" & std_logic_vector(im_nib(b)) & "0101";

	end function bin_half;

	-- 16 data flags of bin b in frame f, bit c = channel c

	function flags16(f, b: integer) return std_logic_vector is

		variable v: std_logic_vector(15 downto 0);

	begin

		for c in 0 to NIN - 1 loop
			v(c) := ovf(f, c, b);
		end loop;

		return v;

	end function flags16;

	signal clk: std_logic := '0';
	signal rst: std_logic := '1';
	signal bsb_rst: std_logic := '1';

	signal bsb_tdata: std_logic_vector(7 downto 0) := (others => '0');
	signal bsb_tvalid: std_logic := '0';
	signal bsb_tlast: std_logic := '0';
	signal bsb_tready: std_logic;

	signal cfg_done: std_logic := '0';

	-- Channelizer output before the crossbar pipeline
	signal src_tdata: slv32_array(0 to NIN - 1) := (others => (others => '0'));
	signal src_tuser5: slv_array(0 to NIN - 1)(4 downto 0) := (others => (others => '0'));
	signal src_tuser4: slv4_array(0 to NIN - 1);
	signal src_tvalid: std_logic := '0';
	signal src_tlast: std_logic := '0';

	-- chan_crossbar pipeline (two registers)
	signal r1_tdata, r2_tdata: slv32_array(0 to NIN - 1) := (others => (others => '0'));
	signal r1_tuser, r2_tuser: slv4_array(0 to NIN - 1) := (others => (others => '0'));
	signal r1_tvalid, r2_tvalid: std_logic := '0';
	signal r1_tlast, r2_tlast: std_logic := '0';

	signal m_tdata: slv32;
	signal m_tvalid: std_logic;
	signal m_tlast: std_logic;

	signal packets_checked: integer := 0;
	signal total_errors: integer := 0;
	signal nonzero_flags: integer := 0; -- nonzero data-flags words seen in pattern packets

begin

	clk <= not clk after CLK_PERIOD / 2;

	-- chan.vhd out_dat_tuser assignment under test
	shim_gen: for c in 0 to NIN - 1 generate

		shim: entity work.chan_out_tuser_shim
			port map (
				scaler_tuser => src_tuser5(c),
				chan_tuser   => src_tuser4(c)
			);
	end generate shim_gen;

	-- chan_crossbar: data, TUSER and global strobes two clocks behind the bin counter strobes
	pipe: process(clk) begin
		if rising_edge(clk) then
			r1_tdata <= src_tdata;
			r1_tuser <= src_tuser4;
			r1_tvalid <= src_tvalid;
			r1_tlast <= src_tlast;
			r2_tdata <= r1_tdata;
			r2_tuser <= r1_tuser;
			r2_tvalid <= r1_tvalid;
			r2_tlast <= r1_tlast;
		end if;
	end process;

	dut: entity work.chan_bin_sel
		generic map (
			PLATFORM_TYPE    => MGK7MB,
			LANE_NUMBER      => 0,
			NUMBER_OF_INPUTS => NIN
		)
		port map (
			s_axis_tdata         => r2_tdata,
			s_axis_tuser         => r2_tuser,
			s_axis_tvalid        => (others => r2_tvalid),
			s_axis_tlast         => (others => r2_tlast),
			s_axis_global_tvalid => r2_tvalid,
			s_axis_global_tlast  => r2_tlast,
			bin_ctr_en           => src_tvalid,
			bin_ctr_clr          => src_tlast,
			m_axis_tdata         => m_tdata,
			m_axis_tvalid        => m_tvalid,
			m_axis_tlast         => m_tlast,
			clk                  => clk,
			rst                  => rst,
			s_axis_bsb_tdata     => bsb_tdata,
			s_axis_bsb_tvalid    => bsb_tvalid,
			s_axis_bsb_tlast     => bsb_tlast,
			s_axis_bsb_tready    => bsb_tready,
			m_axis_bsb_tdata     => open,
			m_axis_bsb_tvalid    => open,
			m_axis_bsb_tlast     => open,
			m_axis_bsb_tready    => '1',
			bsb_clk              => clk,
			bsb_rst              => bsb_rst
		);

	-- Configure the bin selector as pychfpga configures CROSSBAR1 (bct_engine.py)
	cfg: process

		variable mask: slv8_array(0 to 127) := (others => (others => '0'));
		variable b: integer;

	begin
		sleep(clk, 20);
		rst <= '0';
		bsb_rst <= '0';
		sleep(clk, 20);
		-- byte 0: user_reset, four_bits, send_flags, frames_per_packet
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 0, 16#80# + 16#40# + 16#10# + FPP);
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 1, 16#12#); -- STREAM_ID(11:4)
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 2, 16#30# + NBINS / 256); -- STREAM_ID(3:0), nbins(10:8)
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 3, NBINS mod 256);
		-- byte 4: no bypass, combine_data_flags, FIFOs 0 to 3
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 4, 16 * COMBINE + 3);
		for k in 0 to NBINS - 1 loop
			b := bin_of(k);
			mask(b / 8)(b mod 8) := '1'; -- ChanBinSel.select_bins(): byte b//8, bit b%8
		end loop;

		fpga_write_ram(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 0, mask);
		fpga_write_control(clk, bsb_tdata, bsb_tvalid, bsb_tlast, bsb_tready, 0, 16#40# + 16#10# + FPP); -- release user_reset
		sleep(clk, 50);
		cfg_done <= '1';
		wait;
	end process;

	stim: process

		variable cyc: integer := 0;
		variable t: std_logic_vector(4 downto 0);

	begin
		wait until cfg_done = '1';
		wait until rising_edge(clk);
		for f in 0 to NFRAMES - 1 loop
			for w in 0 to WORDS_PER_FRAME - 1 loop
				if VALID_PERIOD > 0 and cyc mod VALID_PERIOD = VALID_PERIOD - 1 then
					src_tvalid <= '0';
					src_tlast <= '0';
					cyc := cyc + 1;
					wait until rising_edge(clk);
				end if;
				for c in 0 to NIN - 1 loop
					src_tdata(c) <= bin_half(c, 2 * w) & bin_half(c, 2 * w + 1);
					t := (others => '0');
					t(3) := ovf(f, c, 2 * w + 1); -- bin in tdata(15:0)
					t(4) := ovf(f, c, 2 * w);     -- bin in tdata(31:16)
					if w = WORDS_PER_FRAME - 1 then
						t(0) := adc_mask(f)(c);
						t(1) := fft_mask(f)(c);
						t(2) := '1'; -- gain bank 1
					end if;
					src_tuser5(c) <= t;
				end loop;

				src_tvalid <= '1';
				src_tlast <= '1' when w = WORDS_PER_FRAME - 1 else '0';
				cyc := cyc + 1;
				wait until rising_edge(clk);
			end loop;

		end loop;

		src_tvalid <= '0';
		src_tlast <= '0';
		wait;
	end process;

	mon: process

		variable pkt: slv32_array(0 to 8191);
		variable n: integer := 0;
		variable p: integer := 0;
		variable errs: integer := 0;
		variable nz: integer := 0;
		variable reported: integer := 0;
		variable idx: integer;
		variable f: integer;
		variable b: integer;
		variable expv: slv32;

		procedure chk (
			i    : integer;
			e    : slv32;
			what : string
		) is
		begin

			if i >= n then
				errs := errs + 1;
				if reported < 40 then
					report "packet " & integer'IMAGE(p) & " word " & integer'IMAGE(i) & " (" & what & "): missing"
						severity error;
					reported := reported + 1;
				end if;
			elsif pkt(i) /= e then
				errs := errs + 1;
				if reported < 40 then
					report "packet " & integer'IMAGE(p) & " word " & integer'IMAGE(i) & " (" & what & "): got 0x" &
					       to_hstring(pkt(i)) & " expected 0x" & to_hstring(e)
						severity error;
					reported := reported + 1;
				end if;
			end if;
		end procedure chk;

	begin
		wait until rising_edge(clk);
		if m_tvalid = '1' then
			if n <= pkt'HIGH then
				pkt(n) := m_tdata;
			end if;
			n := n + 1;
			if m_tlast = '1' then
				if p < NPACKETS then
					if n /= PKT_LEN then
						errs := errs + 1;
						report "packet " & integer'IMAGE(p) & ": length " & integer'IMAGE(n) &
						       " expected " & integer'IMAGE(PKT_LEN)
							severity error;
					end if;
					if pkt(0)(7 downto 0) /= X"CF" then
						errs := errs + 1;
						report "packet " & integer'IMAGE(p) & ": bad header cookie"
							severity error;
					end if;
					idx := 4;
					-- data: frame, selected bin, FIFO 0..3 (byte j = channel 4i+j)
					for fi in 0 to FPP - 1 loop
						f := p * FPP + fi;
						for k in 0 to NBINS - 1 loop
							b := bin_of(k);
							for i in 0 to NFIFO - 1 loop
								for j in 0 to 3 loop
									expv(8 * j + 7 downto 8 * j) := std_logic_vector(re_nib(4 * i + j)) & std_logic_vector(im_nib(b));
								end loop;

								chk(idx, expv, "data f" & integer'image(f) & " bin " & integer'image(b));
								idx := idx + 1;
							end loop;

						end loop;

					end loop;

					-- data flags
					for fi in 0 to FPP - 1 loop
						f := p * FPP + fi;
						for m in 0 to FLAG_WORDS - 1 loop
							if COMBINE = 0 then
								expv := X"0000" & flags16(f, bin_of(m));
							else
								expv := flags16(f, bin_of(2 * m + 1)) & flags16(f, bin_of(2 * m));
							end if;
							if p >= QUIET_PACKETS and expv /= X"00000000" then
								nz := nz + 1;
							end if;
							chk(idx, expv, "data flags f" & integer'image(f) & " word " & integer'image(m));
							idx := idx + 1;
						end loop;

					end loop;

					-- frame flags
					for fi in 0 to FPP - 1 loop
						f := p * FPP + fi;
						chk(idx, fft_mask(f) & adc_mask(f), "frame flags f" & integer'image(f));
						idx := idx + 1;
					end loop;

					chk(idx, x"00000000", "trailer");
					p := p + 1;
					packets_checked <= p;
					total_errors <= errs;
					nonzero_flags <= nz;
				end if;
				n := 0;
			end if;
		end if;
	end process;

	verdict: process
	begin
		wait until packets_checked = NPACKETS for (NFRAMES + 4) * WORDS_PER_FRAME * 2 * CLK_PERIOD + 10 us;
		wait for 1 ns;
		report "SUMMARY: NBINS=" & integer'IMAGE(NBINS) & " SPACING=" & integer'IMAGE(SPACING) &
		       " OFFSET=" & integer'IMAGE(OFFSET) & " ALT_OFFSET=" & integer'IMAGE(ALT_OFFSET) &
		       " COMBINE=" & integer'IMAGE(COMBINE) & " FPP=" & integer'IMAGE(FPP) &
		       " packets=" & integer'IMAGE(packets_checked) & "/" & integer'IMAGE(NPACKETS) &
		       " errors=" & integer'IMAGE(total_errors) &
		       " nonzero_data_flag_words=" & integer'IMAGE(nonzero_flags);
		if packets_checked = NPACKETS and total_errors = 0 and nonzero_flags > 0 then
			report "RESULT: PASS";
		else
			report "RESULT: FAIL";
		end if;
		std.env.finish;
	end process;

end architecture sim;

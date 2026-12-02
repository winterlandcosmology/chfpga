----------------------------------------------------------------------------------
-- Company: McGill University
-- Engineer: JF Cliche
--
-- Create Date:    2012-06-12
-- Design Name: 	  chFPGA
-- Module Name:    UCORR44_ARRAY - Behavioral
-- Project Name: 	CHIME
-- Target Devices: Ultrascale+
-- Tool versions: Vivado 2022.2
-- Description: Implement an array of UCORR44
-- Dependencies:
--
----------------------------------------------------------------------------------
library IEEE;
use IEEE.STD_LOGIC_1164.ALL;
use IEEE.NUMERIC_STD.ALL;
use work.chFPGA_Package.all; -- Get all component definitions

library UNISIM;
use UNISIM.VComponents.all;

library xpm;
use xpm.vcomponents.all;


-- 4+4-bit correlator array
--
-- Input data is provided as a INPUT_WIDTH-wide vector to be divided into NCORR streams, one to each correlator core.
-- Correlator 0 stream is stored in the MSBs.
--
-- Each of the stream contains the input data from NCHAN Channels. Channel 0 is stored towards the MSBs.
-- Each complex data point from a channelizer is made of 4-bit Real part aligned toward sthe MSB, followed by the 4-bit Imaginary part.
-- Both real and imaginary parts are two's complement signed values.
--
entity UCORR44_ARRAY is
	GENERIC (
		PLATFORM_TYPE: platform_type_enum;
		NCORR: integer := 1; -- number of correlators
		NCHAN: integer :=8; -- number of channels to correlate per correlator
		NBINS_PER_CORR: integer :=2048; -- Number of bins to be processed by each correlator
		BIN_DECIMATION_FACTOR: integer := 1; -- Only 1 out of every BIN_DECIMATION_FACTOR bin is processed in order to provide extra comoputing cycles and use less resources
		N_BITS_PER_BIN: integer := 4+4; -- 4+4, or 8+8: exact products of 8-bit components with wide sums (UCMAC88_ARRAY; only with one clock for each bin)
		CROSS_BITS: integer := 24; -- N_BITS_PER_BIN = 16: bits of each part of the sum of a cross-product
		AUTO_BITS: integer := 30; -- N_BITS_PER_BIN = 16: bits of the sum of an autocorrelation
		URAM_TOTAL: integer := 64; -- UltraRAMs for all the correlators (the other RAMs of the accumulators are block RAMs)
		SOFT_NINTEG: integer := 8192; -- default integration period (number of frames)
		SOFT_AUTOCORR_ONLY: boolean := FALSE;
		GAIN_SWITCH_SUPPORT: boolean := FALSE; -- TRUE if integ_last_frame is connected to the scalers (reported in the status bytes only)
		PARALLEL_READOUT: boolean := FALSE; -- TRUE: the correlators are read at the same time and their records are sent in turn (only with N_BITS_PER_BIN = 16). FALSE: one correlator after the other.
		READOUT_BINS: integer_array(0 to NCORR-1) := (others => 0); -- array of integers indicating which bin is sacrificed to the readout cycle for each correlator
        INPUT_WIDTH: integer := 256 -- Number of bits of the input bus. Is divided in NCORR sections (CORR 0 in MSB),
	);

	PORT (

		-- Input data AXI-S bus , non-blocking
		-- Data ordering from MSB to LSB => (Corr0,Chan0), (Corr0,Chan1), ... (Corr0,ChanN-1), ... (CorrM-1, ChanN-1)
		-- Re in MSB of byte
		
		s_axis_data_tdata : in  slv(INPUT_WIDTH-1 downto 0); -- input data stream containing the channelized data from every channelizer. Each frame must contain up to 512 words each containing four (4+4) bit signed complex values.
		s_axis_data_tvalid : in  std_logic; --
		s_axis_data_tlast : in  std_logic; --

		-- '1' while the frame in the correlators is the last frame of an integration, if gain_switch_enable is set.
		-- The scalers switch their gain bank at the end of their frame if they see this signal. This is correct
		-- if the delay from the scaler input to here and back is less than one frame.
		integ_last_frame : out std_logic;


		clk : in std_logic; -- Input clock channelized data.
		rst: in std_logic; -- Reset synchronous to the input clock


		-- Integrated product output
		-- AXI4-Streaming, blocking, 8-bit wide

		m_axis_data_tdata: out std_logic_vector(7 downto 0);
		m_axis_data_tvalid: out std_logic;
		m_axis_data_tlast: out std_logic;
		m_axis_data_tready: in std_logic;
		out_clk: in std_logic; -- ouput clock

		-- Control and reply streams
		
		s_axis_bsb_tdata: in std_logic_vector(7 downto 0) := X"00";
		s_axis_bsb_tvalid: in std_logic := '0';
		s_axis_bsb_tlast: in std_logic := '0';
		s_axis_bsb_tready: out std_logic := '1';
		m_axis_bsb_tdata: out std_logic_vector(7 downto 0) := X"00";
		m_axis_bsb_tvalid: out std_logic := '0';
		m_axis_bsb_tlast: out std_logic := '0';
		m_axis_bsb_tready: in std_logic := '1';
		bsb_clk: in std_logic; -- control clock
		bsb_rst: in std_logic
		);

end UCORR44_ARRAY;

architecture Behavioral of UCORR44_ARRAY is

    -- Attributes used in this design
    attribute equivalent_register_removal: string;
    attribute shreg_extract: string;
    attribute DONT_TOUCH: string;
    --attribute RLOC_ORIGIN : string;

    constant N: integer := NCHAN;
    constant NCHAN_PER_CLK: integer  := INPUT_WIDTH/NCORR/N_BITS_PER_BIN; -- Number of channels
    constant NCLK_PER_BIN: integer := NCHAN / NCHAN_PER_CLK; -- Number of clock needed to send all channels for one bin
    constant URAM_MAX: integer := sel(PLATFORM_INFO(PLATFORM_TYPE).FPGA_SERIES=ULTRASCALEPLUS, URAM_TOTAL / NCORR, 0);
    signal rst_reg: std_logic_vector(0 to NCORR-1);
    attribute DONT_TOUCH of rst_reg: signal is "true";
    -- Control signals
    signal control_bytes: slv8_array(0 to 3);
    signal status_bytes: slv8_array(0 to 22);
    signal gain_switch_enable, gain_switch_enable_resync, gain_switch_enable_frame: std_logic;
    signal last_frame: std_logic_vector(0 to NCORR-1);
    signal integ_start: slv_array(0 to NCORR-1)(47 downto 0);
    signal user_reset: std_logic;
    signal user_reset_resync: std_logic;
    signal overrun_reset, overrun_reset_resync: std_logic;
    signal autocorr_only: std_logic;
    signal auto_bin_set: std_logic;
    signal offset_encoding: std_logic;
    signal manual_bin_set: unsigned(3 downto 0);
    signal no_accum: std_logic; -- when '1', there is no accumulation: only th elast product of the accumulation period is kept.
    signal integ_period: std_logic_vector(15 downto 0);
    signal corr_id: std_logic_vector(3 downto 0);

    signal bin_set: std_logic_vector(3 downto 0);
--    signal frame_ctr: unsigned(15 downto 0);

    type slv_2darray is array (natural range <>) of slv_array(0 to NCHAN_PER_CLK-1)(N_BITS_PER_BIN-1 downto 0);
    signal corr_in_tdata: slv_2darray(0 to NCORR-1);
    signal corr_in_tlast: std_logic_vector(0 to NCORR-1);
    signal corr_in_tvalid: std_logic_vector(0 to NCORR-1);
	attribute shreg_extract of corr_in_tdata, corr_in_tlast, corr_in_tvalid: signal is "no";

    -- Readout stream of each correlator: zo is its output, zi is the input of its chain port
    signal zo_tdata, zi_tdata: slv_array(0 to NCORR-1)(7 downto 0);
    signal zo_tvalid, zo_tlast, zo_send, zi_tvalid, zi_tlast, zi_send: std_logic_vector(0 to NCORR-1) := (others => '0');
    signal f_tdata: std_logic_vector(7 downto 0); -- input of the output FIFO
    signal f_tvalid, f_tlast: std_logic;
    signal almost_full: std_logic;

    signal overrun:std_logic_vector(0 to NCORR-1);
    signal in_frame_ctr: unsigned(7 downto 0);
    signal out_frame_ctr: unsigned(7 downto 0);
begin

    assert FALSE report "N="  & to_string(N) & " NCHAN_PER_CLK=" & to_string(NCHAN_PER_CLK);

    --------------------------------------------
    -- Memory mapped registers
    --------------------------------------------
    -- Memory Map
    -- ------------------------------------------------------------------------------
    -- |  Page   | Addr|Bit(s)|     Name             | Description                   |
    -- |---------|-----|------|----------------------|-------------------------------|
    -- | CONTROL |  0  |  7   | user_reset            | Reset the correlator |
    -- |         |     |  6   | overrun_reset          | Reset overrun counters |
    -- |         |     | 5:2  | corr_id                | Correlator ID |
    -- |         |     |  1   | no_accum               | No accumulation mode |
    -- |         |     |  0   | autocorr_only          | Autocorrelation only mode |
    -- |         | 1-2 | 15:0 | integ_period           | Integration period (number of frames) |
    -- |         |  3  |  7   | offset_encoding        | Offset binary encoding |
    -- |         |     |  6   | auto_bin_set            | Auto bin set |
    -- |         |     |  5   | gain_switch_enable      | '1': the scalers that wait for it switch their gain bank at the end of the integration |
    -- |         |     |  4   | (not used)              | It was split_mode in the builds that had the split-sample mode. |
    -- |         |     | 3:0  | bin_set                 | Manual bin set |
    -- | STATUS  |  0  |  0   | or(overrun)            | OR of all overrun flags |
    -- |         |     |  1   | rst                     | Reset status |
    -- |         |     |  2   | s_axis_data_tvalid      | Input data valid |
    -- |         |     |  3   | s_axis_data_tlast       | Input data last |
    -- |         |     |  4   | PARALLEL_READOUT        | '1': the correlators send their records in turn |
    -- |         |  1  | 7:0  | NCHAN                   | Number of channels |
    -- |         |  2  | 7:4  | NCORR                    | Number of correlators |
    -- |         |     | 3:0  | BIN_DECIMATION_FACTOR   | Bin decimation factor |
    -- |         |  3  | 7:0  | in_frame_ctr            | Input frame counter |
    -- |         |  4  | 7:0  | out_frame_ctr           | Output frame counter |
    -- |         |  5  | 3:0  | NCLK_PER_BIN            | Number of clocks per bin |
    -- |         |     |  4   | GAIN_SWITCH_SUPPORT     | '1': the scalers can switch their gain bank at the end of an integration |
    -- |         |     |  5   | (not used)              | '0'. It was SPLIT_SAMPLE_SUPPORT in the builds that had the split-sample mode. |
    -- |         |     | 7:6  | (not used)              | "00" |
    -- |         |12-19| 7:0  | (not used)              | 0. They were the counters of the split-sample mode. |
    -- |         | 6-11| 47:0 | integ_start             | Timestamp of the first frame of the integration in progress (the timestamp of its result packets) |
    -- |         | 20  | 7:0  | CROSS_BITS              | N_BITS_PER_BIN = 16: bits of each part of the sum of a cross-product. 0: (4+4)-bit inputs |
    -- |         | 21  | 7:0  | AUTO_BITS               | N_BITS_PER_BIN = 16: bits of the sum of an autocorrelation. 0: (4+4)-bit inputs |
    -- |         | 22  | 7:0  | record format           | 1 with N_BITS_PER_BIN = 16 (see UCMAC88_ARRAY), 0 with (4+4)-bit inputs |
    -- ------------------------------------------------------------------------------

	bsb_regs0: entity work.bsb_regs
		GENERIC MAP (
			DEFAULT_CONTROL_BYTES=> "0000000" & to_std_logic(SOFT_AUTOCORR_ONLY) &
			                        to_slv(SOFT_NINTEG-1,16) &
			                        X"60", -- Control byte 3: auto_bin_set=1, gain_switch_enable=1, offset_encoding=0, manual_bin_set=0
			NUMBER_OF_CONTROL_BYTES => control_bytes'LENGTH(1), -- Number of bits in the control word
			NUMBER_OF_STATUS_BYTES => status_bytes'LENGTH(1) -- Number of bits in the status word.
		)
		PORT MAP(

			control_bytes => control_bytes,
			status_bytes => status_bytes,

			s_axis_bsb_tdata => s_axis_bsb_tdata,
			s_axis_bsb_tvalid => s_axis_bsb_tvalid,
			s_axis_bsb_tlast => s_axis_bsb_tlast,
			s_axis_bsb_tready => s_axis_bsb_tready,
			m_axis_bsb_tdata => m_axis_bsb_tdata,
			m_axis_bsb_tvalid => m_axis_bsb_tvalid,
			m_axis_bsb_tlast => m_axis_bsb_tlast,
			m_axis_bsb_tready => m_axis_bsb_tready,
			bsb_clk => bsb_clk,
			bsb_rst => bsb_rst
		);

	-- CONTROL byte 0
	user_reset            <= control_bytes(0)(7); --
	overrun_reset         <= control_bytes(0)(6); --
	corr_id               <= control_bytes(0)(5 downto 2);
    no_accum              <= control_bytes(0)(1);
    autocorr_only         <= control_bytes(0)(0);

    -- control byte 1-2
    integ_period <= to_slv(control_bytes(1 to 2));

    offset_encoding <= control_bytes(3)(7);
    auto_bin_set <= control_bytes(3)(6);
    gain_switch_enable <= control_bytes(3)(5);
    bin_set      <= control_bytes(3)(3 downto 0);


    -- Status Byte 0
    status_bytes(0)(0) <= or(overrun);
    status_bytes(0)(1) <= rst;
    status_bytes(0)(2) <= s_axis_data_tvalid;
    status_bytes(0)(3) <= s_axis_data_tlast;
    status_bytes(0)(4) <= to_std_logic(PARALLEL_READOUT);

    -- Status Byte 1
    status_bytes(1) <= to_slv(NCHAN, 8);

    -- Status Byte 2
    status_bytes(2)(7 downto 4) <= to_slv(NCORR, 4);
    status_bytes(2)(3 downto 0) <= to_slv(BIN_DECIMATION_FACTOR, 4);

    -- Status Byte 3
    status_bytes(3) <= std_logic_vector(in_frame_ctr);

    -- Status Byte 4
    status_bytes(4) <= std_logic_vector(out_frame_ctr);

    -- Status Byte 5
    status_bytes(5)(3 downto 0) <= to_slv(NCLK_PER_BIN, 4);
    status_bytes(5)(4) <= to_std_logic(GAIN_SWITCH_SUPPORT);
    status_bytes(5)(5) <= '0'; -- was SPLIT_SAMPLE_SUPPORT
    status_bytes(5)(7 downto 6) <= "00";

    -- Bytes 20 and 21: widths of the sums of the (8+8)-bit correlator. Zero: the correlator has (4+4)-bit inputs.
    status_bytes(20) <= to_slv(sel(N_BITS_PER_BIN = 16, CROSS_BITS, 0), 8);
    status_bytes(21) <= to_slv(sel(N_BITS_PER_BIN = 16, AUTO_BITS, 0), 8);
    -- Byte 22: format of the result records of the (8+8)-bit correlator. 1: the two parts of a product are plain signed
    -- numbers of CROSS_BITS bits, with two saturation flags above them. 0 (first build): RE and IM_HIGH & IM_LOW in 24 + 24 bits.
    status_bytes(22) <= to_slv(sel(N_BITS_PER_BIN = 16, 1, 0), 8);
    status_bytes(12 to 19) <= (others => (others => '0')); -- not used (they were the counters of the split-sample mode)

    -- Status bytes 6-11. The value changes one time for each integration: read it two times.
    status_bytes(6 to 11) <= to_slv8_array(unsigned(integ_start(0)));

	gain_cdc0: xpm_cdc_single
		generic map (SRC_INPUT_REG => 0)
		port map (src_clk => '0', src_in => gain_switch_enable, dest_clk => clk, dest_out => gain_switch_enable_resync);


	-- Synchronize the software-controlled user reset to the correlator clock to ensure proper release from reset
	rst_cdc0: xpm_cdc_single
		generic map (SRC_INPUT_REG => 0)
		port map (src_clk => '0', src_in => user_reset, dest_clk => clk, dest_out => user_reset_resync);

	-- Synchronize the software-controlled user reset to the correlator clock to ensure proper release from reset
	orrst_cdc0: xpm_cdc_single
		generic map (SRC_INPUT_REG => 0)
		port map (src_clk => '0', src_in => overrun_reset, dest_clk => clk, dest_out => overrun_reset_resync);

	---------------------------------------------------------------------
	-- Correlator input pipelining process
	---------------------------------------------------------------------
	-- Pipeline the reset and data buses inputs to facilitate routing and timing closure.
	process(all)
	   variable rcorr, rchan: integer; --inverted corr and chan numbers
	   variable lsb: integer;
	begin
		if rising_edge(clk) then
			rst_reg <= (others=> (rst or user_reset_resync));

			-- split the input word into NCORR correlator inputs and N channels
			for corr in 0 to NCORR-1 loop
                rcorr := NCORR-1-corr;
				for chan in 0 to NCHAN_PER_CLK-1 loop
				    rchan := NCHAN_PER_CLK-1-chan;
				    lsb := N_BITS_PER_BIN*(rcorr*NCHAN_PER_CLK + rchan);
					corr_in_tdata(corr)(chan) <= s_axis_data_tdata(lsb + N_BITS_PER_BIN -1 downto lsb);
				end loop;
				corr_in_tvalid(corr) <= '0' when rst_reg(corr) else s_axis_data_tvalid;
				corr_in_tlast(corr) <= s_axis_data_tlast;
			end loop;

			-- Count the input and output frames for debugging
			in_frame_ctr <= in_frame_ctr + 1 when s_axis_data_tvalid and s_axis_data_tlast;

			-- All the correlators have the same integration timing: the first one gives it
			-- The enable acts from the end of a frame, so that the signal to the scalers goes high only there, far from
			-- the time at which the scalers look at it. The disable acts at once: the host disables, then arms the scalers.
			if s_axis_data_tvalid = '1' and s_axis_data_tlast = '1' then
				gain_switch_enable_frame <= gain_switch_enable_resync;
			end if;
			integ_last_frame <= last_frame(0) and gain_switch_enable_frame and gain_switch_enable_resync and not rst_reg(0);
			out_frame_ctr <= out_frame_ctr + 1 when m_axis_data_tvalid and m_axis_data_tlast;

		end if; -- clk
	end process;

	fifo_gen: block
		signal fifo_dout: std_logic_vector(8 downto 0);
		signal fifo_valid: std_logic;
	begin
		m_axis_data_tdata  <= fifo_dout(7 downto 0);
		m_axis_data_tlast  <= fifo_dout(8);
		m_axis_data_tvalid <= fifo_valid;

		data_fifo0: entity work.generic_fifo
			generic map (
				FPGA_SERIES      => PLATFORM_INFO(PLATFORM_TYPE).FPGA_SERIES,
				MEMORY_TYPE      => "embedded",
				IS_ASYNC         => TRUE,
				DATA_WIDTH       => 9,       -- 8 data + 1 tlast
				IS_FWFT          => TRUE,
				-- Chain: the data stops a few clocks after almost_full. Parallel readout: a record that has its grant is sent to its end.
				PROG_FULL_THRESH_OFFSET => sel(PARALLEL_READOUT, 400, 32)
			)
			port map (
				wr_clk      => clk,
				wr_en       => f_tvalid,
				din         => f_tlast & f_tdata,
				prog_full   => almost_full,

				rd_clk      => out_clk,
				rd_en       => m_axis_data_tready,
				dout        => fifo_dout,
				valid       => fifo_valid,

				rst         => rst
			);

		end block fifo_gen;

	-- Readout chain: correlator 0 sends its records, then it passes the data of correlator 1, and so on.
	-- A readout takes NCORR * NBINS_PER_CORR frames or more.
	chain_gen: if not PARALLEL_READOUT generate
		f_tdata <= zo_tdata(0);
		f_tvalid <= zo_tvalid(0);
		f_tlast <= zo_tlast(0);
		zo_send(0) <= not almost_full;
		link_gen: for i in 0 to NCORR - 1 generate
			last_gen: if i = NCORR - 1 generate
				zi_tvalid(i) <= '0'; -- no data comes into the last correlator
				zi_tdata(i) <= (others => '0');
				zi_tlast(i) <= '0';
			else generate
				zi_tvalid(i) <= zo_tvalid(i + 1);
				zi_tdata(i) <= zo_tdata(i + 1);
				zi_tlast(i) <= zo_tlast(i + 1);
				zo_send(i + 1) <= zi_send(i);
			end generate;
		end generate;
	end generate;

	-- Parallel readout: all the correlators read one bin for each frame, and this block takes one record from each
	-- correlator in turn. A readout then takes NBINS_PER_CORR frames, or the time that the output needs.
	-- The correlators are far from each other, so the grant and the data have pipeline registers. A grant is a pulse
	-- for one record. Near each correlator, a latch makes the "send" level from it and clears it on the last byte of
	-- the record (each record has TLAST: BINS_PER_FRAME_LOG2 = 0). This block makes the frames of 8 records.
	-- shortcut: the frames are closed by a record count, so the correlators must have a number of records for each
	-- integration that makes a multiple of 8 in total (true with 2048 bins). Upgrade if other bin counts are used.
	parallel_gen: if PARALLEL_READOUT generate
		constant STAGES: integer := 2; -- pipeline registers in each direction
		signal grant: std_logic_vector(0 to NCORR - 1) := (others => '0');
		type slv9_pipe is array (0 to STAGES - 1) of std_logic_vector(9 downto 0); -- tvalid, tlast, tdata
		type slv9_pipes is array (0 to NCORR - 1) of slv9_pipe;
		signal data_pipe: slv9_pipes := (others => (others => (others => '0')));
		type grant_pipes is array (0 to NCORR - 1) of std_logic_vector(0 to STAGES - 1);
		signal grant_pipe: grant_pipes := (others => (others => '0'));
		signal cur: integer range 0 to NCORR - 1 := 0; -- correlator that sends
		signal busy: std_logic := '0'; -- a record of correlator cur has its grant and is not complete
		signal rec_ctr: unsigned(2 downto 0) := (others => '0'); -- records in the output frame
		attribute shreg_extract of data_pipe: signal is "no";
		attribute shreg_extract of grant_pipe: signal is "no";
	begin
		assert N_BITS_PER_BIN = 16 report "PARALLEL_READOUT needs N_BITS_PER_BIN = 16" severity FAILURE;
		assert (NCORR * NBINS_PER_CORR) mod 8 = 0 report "PARALLEL_READOUT needs a multiple of 8 records for each integration" severity FAILURE;

		local_gen: for i in 0 to NCORR - 1 generate
			zi_tvalid(i) <= '0';
			zi_tdata(i) <= (others => '0');
			zi_tlast(i) <= '0';
			process(clk)
			begin
				if rising_edge(clk) then
					grant_pipe(i) <= grant(i) & grant_pipe(i)(0 to STAGES - 2);
					data_pipe(i)(0) <= zo_tvalid(i) & zo_tlast(i) & zo_tdata(i);
					for k in 1 to STAGES - 1 loop
						data_pipe(i)(k) <= data_pipe(i)(k - 1);
					end loop;
					if zo_tvalid(i) = '1' and zo_tlast(i) = '1' then -- last byte of the record
						zo_send(i) <= '0';
					elsif grant_pipe(i)(STAGES - 1) = '1' then
						zo_send(i) <= '1';
					end if;
					if rst_reg(i) = '1' then
						zo_send(i) <= '0';
					end if;
				end if;
			end process;
		end generate;

		process(clk)
			variable d: std_logic_vector(9 downto 0);
		begin
			if rising_edge(clk) then
				grant <= (others => '0');
				f_tvalid <= '0';
				f_tlast <= '0';
				if busy = '0' then
					if almost_full = '0' then -- there is space for one record
						grant(cur) <= '1';
						busy <= '1';
					end if;
				else
					d := data_pipe(cur)(STAGES - 1);
					f_tvalid <= d(9);
					f_tdata <= d(7 downto 0);
					if d(9) = '1' and d(8) = '1' then
						f_tlast <= and(rec_ctr);
						rec_ctr <= rec_ctr + 1;
						cur <= (cur + 1) mod NCORR;
						busy <= '0';
					end if;
				end if;
				if rst = '1' then
					cur <= 0;
					busy <= '0';
					rec_ctr <= (others => '0');
				end if;
			end if;
		end process;
	end generate;

	corr_gen: for i in 0 to NCORR-1 generate
		-- set the position of the core44 core
		-- attribute RLOC_ORIGIN of corr0: label is rpm_to_string(corr44_rpm(i).loc);
		corr0: entity work.ucorr44
			generic map (
				PLATFORM_TYPE           => PLATFORM_TYPE,
				CORR_NUMBER           => i, -- will be used in the packet header and to determine the RPM location of the CORR44 cores
				NCORR                 => NCORR, -- used only to format STREAM ID
				NBINS                 => NBINS_PER_CORR, -- number of bins per correlator
				NCHAN                 => NCHAN,
				NCHAN_PER_CLK         => NCHAN_PER_CLK,
				NDECIM => BIN_DECIMATION_FACTOR,
				URAM_MAX              => URAM_MAX,
				BINS_PER_FRAME_LOG2   => sel(PARALLEL_READOUT, 0, 3),
				SAMPLE_BITS           => N_BITS_PER_BIN,
				CROSS_BITS            => CROSS_BITS,
				AUTO_BITS             => AUTO_BITS,
				READOUT_BIN           => READOUT_BINS(i)
				)
			port map(
				s_axis_tvalid => corr_in_tvalid(i),
				s_axis_tlast  => corr_in_tlast(i),
				s_axis_tdata  => corr_in_tdata(i),

				integ_period    => integ_period,
				auto_bin_set => auto_bin_set,
				bin_set         => bin_set,
				offset_encoding => offset_encoding,
				autocorr_only   => autocorr_only,
				no_accum        => no_accum,
				overrun         => overrun(i),
				overrun_reset   => overrun_reset,
				last_frame      => last_frame(i),
				integ_start     => integ_start(i),
				corr_id         => corr_id,

				z_out_tdata  => zo_tdata(i),
				z_out_tvalid => zo_tvalid(i),
				z_out_tlast  => zo_tlast(i),
				z_out_send   => zo_send(i),

				z_in_tdata  => zi_tdata(i),
				z_in_tvalid => zi_tvalid(i),
				z_in_tlast  => zi_tlast(i),
				z_in_send   => zi_send(i),

				clk => clk,
				rst => rst_reg(i)
				);

	end generate; -- NCORR

end Behavioral;


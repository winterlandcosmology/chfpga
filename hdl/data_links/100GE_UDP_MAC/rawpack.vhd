----------------------------------------------------------------------------------
-- Company:  McGill University
--
-- Create Date: 2026-11-18
-- Design Name: chfpga
-- Module Name: rawpack
-- Target Devices: Zynq Ultrascale+ RfSoC
-- Tool Versions: Vivado 2022.2
-- Description: Raw ADC sample packetizer for the 100G Ethernet link (cge)
--
----------------------------------------------------------------------------------

library IEEE;
use IEEE.std_logic_1164.ALL;
use IEEE.numeric_std.ALL;

library work;
use work.chFPGA_Package.ALL;

-- Streams raw ADC samples of up to four channels as UDP packets for one or two 100G MACs (``cge``).
-- Each sample is sent as 12 bits (the 14-bit ADC sample rounded to its 12 most significant bits), or
-- as 14 bits (the ADC sample as it is). The control register ``sample_bits`` selects the number of
-- bits at run time.
--
-- Each packet holds the samples of ONE channel. Each channel is a packet stream: streams A, B, C
-- and D. A link carries ``STREAMS_PER_LINK`` streams (two, with 12-bit and with 14-bit samples): streams A and B go
-- to link 0, streams C and D go to link 1. On a link the streams take turns: a packet of the first
-- stream, then the packet of the next stream that covers the same time. A receiver gets contiguous
-- samples of a channel from each packet, and it can separate the streams with the UDP destination
-- port or with the stream number of the header.
--
-- The module taps the capture bus that feeds UCAP (8 samples per clock per channel, each sample
-- MSB-aligned in 16 bits). The channel of each stream is selected at run time. The data source of
-- each channel (0 = FUNCGEN output, i.e. ADC or test pattern, 1 = SCALER output) is the one
-- currently selected by UCAP (UCAP control byte 9); ``rawpack`` only reports it in the packet
-- header. All channels should use the same source. The frame timing is taken from the source of
-- the channel of stream A.
--
-- Data rate with 12-bit samples: 8 samples x 12 bits = 96 bits per clock for each channel (38.4 Gb/s
-- at 400 MHz, 76.8 Gb/s for the two channels of a link). For each channel, two consecutive input
-- words make a 192-bit word, and a 3:4 gearbox packs four of these (a "block": 8 input words, 64
-- samples) into 3 words of 256 bits.
-- Data rate with 14-bit samples: 112 bits per clock for each channel (44.8 Gb/s, 89.6 Gb/s for the two
-- channels of a link; 90.7 Gb/s on the link with the headers, the preamble and the gap of the default
-- packets). Two consecutive input words make a 224-bit word, and a 7:8 gearbox packs eight of these
-- (16 input words, 128 samples) into 7 words of 256 bits.
-- A packet carries ``blocks_per_packet`` blocks of 64 samples preceded by two 32-byte header words.
-- With 14-bit samples ``blocks_per_packet`` is a multiple of 4 (76 at most), so that a packet has an
-- even number of 256-bit words: the path to the 100G MAC takes two words at a time. With 12-bit
-- samples use an even ``blocks_per_packet`` for the same reason (an odd value gives an odd number
-- of words; the module does not change it). Each
-- stream has a block RAM FIFO that holds its packets until they are sent: a packet is sent when it
-- is complete in its FIFO, so the streams never mix inside a packet.
--
-- ``stream_enable`` selects the streams that are sent. All the enabled streams start on the same
-- frame and stop together (``enable``). A link is in use when at least one of its streams is
-- enabled.
--
-- Output buses: one 256-bit non-blocking AXI4-Stream bus for each link, in the format expected by
-- ``cge``: the first byte on the wire is the most significant byte of the word.
--
-- Link 0 has a pass-through input: when no stream of link 0 is in use, the ``s_axis_in`` bus
-- (normally from ``upack``) is passed to the output of link 0 with one clock of latency. Thus
-- ``upack`` can use link 0 while streams C and D use link 1. The raw streams of link 0 and the
-- pass-through bus are mutually exclusive: stop the upstream transmitter before enabling streams A
-- or B. The link changes hands only between two frames of the pass-through bus, so no frame of
-- that bus is cut: the raw streams wait for the end of the frame in progress before their first
-- packet, and the pass-through bus gets the link back at the start of a frame. Thus the upstream
-- transmitter can run all the time; its frames are not sent while streams A or B have the link.
-- If the upstream transmitter stopped in the middle of a frame, the module closes that frame with
-- one last word after GAP_TIMEOUT clocks. When ``enable`` is cleared, the packets in progress are
-- completed and sent before the output is handed back.
--
-- Packet format (all multi-byte header fields are big-endian)::
--
--   Bytes 0-13   Ethernet header (dest MAC, source MAC, ethertype 0x0800). Each link has its own addresses.
--   Bytes 14-33  IPv4 header (no options, DF set, TTL 64, protocol UDP, valid header checksum)
--   Bytes 34-41  UDP header (checksum = 0, i.e. not used). The destination port is ``port_dest`` of the
--                link for its first stream and ``port_dest`` + 1 for its second stream.
--   Bytes 42-63  Raw stream header:
--       42-43  magic 0x5241 ("RA")
--       44     format version (4 = one channel in each packet, up to 4 streams, sample width in byte 63)
--       45     flags: bit 0 = data source of the channel of this packet,
--                     bit 1 = the samples are rounded (0: truncated),
--                     bits 5:2 = streams that are sent (bit 2 = stream A ... bit 5 = stream D),
--                     bit 7 = internal FIFO overflow (sticky)
--       46     bits 2:0 = channel number (0-7) of the samples of this packet,
--              bits 6:4 = stream number: 0 = A, 1 = B (link 0), 2 = C, 3 = D (link 1)
--       47     blocks_per_packet, as the module has taken it (a block is 64 samples)
--       48-53  packet counter of this stream (48 bits). Each stream has its own counter. All the counters
--              are zero on the first packets of a run that starts from the stopped state
--              (raw_active = 0), and after a reset.
--       54-59  frame number (48 bits) of the first sample of the packet. Counts frames since the
--              channelizer reset, like the UCAP timestamp (a user reset of UCAP resets that timestamp and
--              not this counter).
--       60-61  word number (0-2047) of the first sample of the packet within its frame. The first
--              sample is sample number 8 * word of that frame.
--       62     run number: incremented every time the streams start (when they are enabled, and when
--              they restart after a packetizer reset). The packet counters restart at zero at the same
--              time, so a change of run number tells a receiver that the counters have restarted.
--              (If ``enable`` is set again before the last packets of the previous run are out, the
--              counters continue: the settings cannot change in that case, so the streams stay in step.)
--       63     bits in each sample (12 or 14)
--   Bytes 64...  96 * blocks_per_packet bytes of samples (12 bits), or 112 * blocks_per_packet bytes (14 bits).
--
-- Sample packing: the payload is a little-endian bit stream, i.e. stream bit n is bit (n mod 8) of
-- payload byte (n / 8). With B bits in each sample (byte 63 of the header), sample number i of the
-- packet occupies stream bits B*i to B*i+B-1 (LSB first), and the samples are in time order: x(t),
-- x(t+1), x(t+2), ... 12 bits: every 2 samples fill exactly 3 bytes, and a sample value is the 14-bit
-- ADC sample divided by 4 and rounded to the nearest integer (signed, -2048 to 2047; a half goes up,
-- and 2047.5 and more give 2047). 14 bits: every 4 samples fill exactly 7 bytes, and a sample value
-- is the 14-bit ADC sample (signed, -8192 to 8191): the 14 most significant bits of the 16-bit field
-- of the capture bus, for any data source (the 2 bits below are dropped, not rounded; the ADC source
-- has no information there). The first
-- packets after ``enable`` start on the first word of a frame. With the default 64 blocks per
-- packet, a packet holds 4096 samples and a frame of 16384 samples is exactly 4 packets of each
-- stream. The packets of all streams with the same packet counter cover the same time.
--
entity rawpack is
	generic (
		NUMBER_OF_CHANNELS: integer := 8;
		NUMBER_OF_SOURCES: integer  := 2;
		NUMBER_OF_LINKS: integer range 1 to 2 := 1; -- 100G links (output buses)
		PASS_THROUGH: boolean := TRUE; -- TRUE: link 0 carries the s_axis_in bus while no raw stream uses it. FALSE: there is no upstream bus.

		DEFAULT_ENABLE: std_logic                         := '0';
		DEFAULT_STREAM_ENABLE: std_logic_vector(3 downto 0) := "0011"; -- streams A and B
		DEFAULT_CHAN_A: integer range 0 to 7              := 0;
		DEFAULT_CHAN_B: integer range 0 to 7              := 1;
		DEFAULT_CHAN_C: integer range 0 to 7              := 2;
		DEFAULT_CHAN_D: integer range 0 to 7              := 3;
		DEFAULT_BLOCKS_PER_PACKET: integer range 4 to 90  := 64; -- 64 blocks = 6144 bytes = 4096 samples, 4 packets of each stream per frame
		DEFAULT_MAC_SRC_ADDR: slv48  := X"005d03000000";
		DEFAULT_MAC_DEST_ADDR: slv48 := X"FFFFFFFFFFFF"; -- Ethernet broadcast
		DEFAULT_IP_SRC_ADDR: slv32   := X"0AC00002";
		DEFAULT_IP_DEST_ADDR: slv32  := X"FFFFFFFF";
		DEFAULT_IP_SRC_PORT: slv16   := X"A027";
		DEFAULT_IP_DEST_PORT: slv16  := X"A410"; -- 42000: stream A. Not 41000 to 41002, which UPACK and TCPipe use.
		-- Link 1
		DEFAULT_MAC_SRC_ADDR_1: slv48  := X"005d03000001";
		DEFAULT_MAC_DEST_ADDR_1: slv48 := X"FFFFFFFFFFFF";
		DEFAULT_IP_SRC_ADDR_1: slv32   := X"0AC10002";
		DEFAULT_IP_DEST_ADDR_1: slv32  := X"FFFFFFFF";
		DEFAULT_IP_SRC_PORT_1: slv16   := X"A027";
		DEFAULT_IP_DEST_PORT_1: slv16  := X"A412" -- 42002: stream C
	);
	port (
		-- Capture bus (same bus as UCAP), synchronous to clk
		s_axis_raw_tdata  : in slv_array(0 to NUMBER_OF_CHANNELS - 1)(127 downto 0); -- 8 samples x 16 bits per channel; as on the UCAP bus, the first sample in time is in the most significant 16 bits
		s_axis_raw_tvalid : in std_logic_vector(0 to NUMBER_OF_SOURCES - 1); -- one per data source, common to all channels
		s_axis_raw_tlast  : in std_logic_vector(0 to NUMBER_OF_SOURCES - 1); -- last word of a frame, one per data source
		source_sel_in     : in std_logic_vector(0 to NUMBER_OF_CHANNELS - 1) := (others => '0'); -- data source currently on tdata for each channel
		raw_rst           : in std_logic := '0'; -- resets the frame counters. Use the same reset as UCAP to get the same frame numbers.

		-- Pass-through input of link 0 (used when no raw stream uses link 0)
		s_axis_in_tdata  : in std_logic_vector(255 downto 0) := (others => '0');
		s_axis_in_tvalid : in std_logic                      := '0';
		s_axis_in_tlast  : in std_logic                      := '0';

		-- Outputs to cge, one bus for each link
		m_axis_out_tdata  : out slv_array(0 to NUMBER_OF_LINKS - 1)(255 downto 0);
		m_axis_out_tvalid : out std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0');
		m_axis_out_tlast  : out std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0');

		clk : in std_logic;
		rst : in std_logic; -- synchronous reset of the packetizer

		-- Control and reply streams
		s_axis_bsb_tdata  : in std_logic_vector(7 downto 0) := (others => '0');
		s_axis_bsb_tvalid : in std_logic                    := '0';
		s_axis_bsb_tlast  : in std_logic                    := '0';
		s_axis_bsb_tready : out std_logic;
		m_axis_bsb_tdata  : out std_logic_vector(7 downto 0);
		m_axis_bsb_tvalid : out std_logic;
		m_axis_bsb_tlast  : out std_logic;
		m_axis_bsb_tready : in std_logic                    := '0';
		bsb_clk           : in std_logic                    := '0';
		bsb_rst           : in std_logic                    := '0'
	);
end entity rawpack;

architecture impl of rawpack is

	constant STREAMS_PER_LINK: integer := 2; -- streams (channels) on each link: two 12-bit channels are 76.8 Gb/s, two 14-bit channels are 89.6 Gb/s
	constant SAMPLE_BITS: integer := 12; -- bits sent for each sample when the control register sample_bits is 12
	constant ADC_SAMPLE_BITS: integer := 14; -- bits sent for each sample when the control register sample_bits is 14: the ADC sample as it is
	constant NUMBER_OF_STREAMS: integer := NUMBER_OF_LINKS * STREAMS_PER_LINK; -- stream s is on link s / STREAMS_PER_LINK
	constant MAX_STREAMS: integer := 4; -- streams in the register map
	constant MAX_LINKS: integer := 2; -- links in the register map
	constant SAMPLES_PER_WORD: integer := 8;
	constant IN_BITS_PER_SAMPLE: integer := 16; -- capture bus sample width (sample is MSB-aligned)
	constant BITS_PER_SAMPLE: integer := SAMPLE_BITS; -- bits sent per sample: the MSBs of the capture bus sample
	constant CHAN_WIDTH: integer := SAMPLES_PER_WORD * BITS_PER_SAMPLE; -- 96 bits per clock for one channel
	constant CHAN_WIDTH_14: integer := SAMPLES_PER_WORD * ADC_SAMPLE_BITS; -- 112 bits per clock for one channel
	constant PAIR_WIDTH: integer := 2 * CHAN_WIDTH_14; -- 224 bits: two consecutive input words of one channel (192 of them with 12-bit samples)
	constant GEARBOX_STEP: integer := 256 - PAIR_WIDTH; -- 32: the gearbox moves by this number of bits, or by two times this number with 12-bit samples
	constant MAX_BLOCKS_14: integer := 76; -- blocks_per_packet with 14-bit samples: 76 x 112 = 8512 bytes of samples (MTU of 9000)
	constant FORMAT_VERSION: std_logic_vector(7 downto 0) := X"04";
	constant LINK_ADDRESS_BYTES: integer := 24; -- MAC, IP and port registers of a link
	constant LINK1_BASE: integer := 30; -- first address register of link 1

	-- bsb_regs indexes this vector from 0 (byte 0 bit 7 = element 0), so the range must be ascending
	constant DEFAULT_CONTROL_BYTES: std_logic_vector(0 to 55 * 8 - 1) :=
		"0000000" & DEFAULT_ENABLE &                                                    -- byte 0
		'0' & to_slv(DEFAULT_CHAN_B, 3) & '0' & to_slv(DEFAULT_CHAN_A, 3) &             -- byte 1
		to_slv(DEFAULT_BLOCKS_PER_PACKET, 8) &                                          -- byte 2
		X"00" &                                                                         -- byte 3
		DEFAULT_MAC_DEST_ADDR & DEFAULT_MAC_SRC_ADDR &                                  -- bytes 4-15
		DEFAULT_IP_DEST_ADDR & DEFAULT_IP_SRC_ADDR &                                    -- bytes 16-23
		DEFAULT_IP_DEST_PORT & DEFAULT_IP_SRC_PORT &                                    -- bytes 24-27
		'0' & to_slv(DEFAULT_CHAN_D, 3) & '0' & to_slv(DEFAULT_CHAN_C, 3) &             -- byte 28
		"0000" & DEFAULT_STREAM_ENABLE &                                                -- byte 29
		DEFAULT_MAC_DEST_ADDR_1 & DEFAULT_MAC_SRC_ADDR_1 &                              -- bytes 30-41
		DEFAULT_IP_DEST_ADDR_1 & DEFAULT_IP_SRC_ADDR_1 &                                -- bytes 42-49
		DEFAULT_IP_DEST_PORT_1 & DEFAULT_IP_SRC_PORT_1 &                                -- bytes 50-53
		to_slv(SAMPLE_BITS, 8);                                                         -- byte 54

	signal control_bytes: slv8_array(0 to 54);
	signal status_bytes: slv8_array(0 to 31);

	signal cmd_dat_int_tdata: std_logic_vector(7 downto 0);
	signal cmd_dat_int_tvalid: std_logic;
	signal cmd_dat_int_tlast: std_logic;
	signal cmd_rdy_int_tready: std_logic;
	signal rply_dat_int_tdata: std_logic_vector(7 downto 0);
	signal rply_dat_int_tvalid: std_logic;
	signal rply_dat_int_tlast: std_logic;
	signal rply_rdy_int_tready: std_logic;
	signal ctrl_rst_int: std_logic;

	type u3_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of unsigned(2 downto 0);
	type u48_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of unsigned(47 downto 0);
	type slv256_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of std_logic_vector(255 downto 0);
	type slv256_link_array is array (0 to NUMBER_OF_LINKS - 1) of std_logic_vector(255 downto 0);
	type slv48_link_array is array (0 to NUMBER_OF_LINKS - 1) of slv48;
	type slv32_link_array is array (0 to NUMBER_OF_LINKS - 1) of slv32;
	type slv16_link_array is array (0 to NUMBER_OF_LINKS - 1) of slv16;
	type u17_link_array is array (0 to NUMBER_OF_LINKS - 1) of unsigned(16 downto 0);
	type u20_link_array is array (0 to NUMBER_OF_LINKS - 1) of unsigned(19 downto 0);
	type u11_link_array is array (0 to NUMBER_OF_LINKS - 1) of unsigned(10 downto 0);
	type int_link_array is array (0 to NUMBER_OF_LINKS - 1) of integer range 0 to STREAMS_PER_LINK - 1;

	-- Registered control values
	signal enable: std_logic := '0';
	signal stream_en: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '0'); -- streams that are sent
	signal stream_mask: std_logic_vector(3 downto 0) := (others => '0'); -- the same, for the header
	signal link_en: std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0'); -- links with at least one stream
	signal sel: u3_stream_array := (others => (others => '0')); -- channel of each stream
	signal samples_14_bits: std_logic := '0'; -- '1': the samples are sent with 14 bits. '0': with 12 bits. From the control register sample_bits.
	signal blocks_per_packet: unsigned(7 downto 0) := (others => '0'); -- units of 64 samples. With 14-bit samples it is a multiple of 4.
	signal last_block: unsigned(7 downto 0) := (others => '0'); -- gearbox blocks of a packet, minus one. A gearbox block is 64 samples (12 bits) or 128 samples (14 bits).
	signal last_word: unsigned(10 downto 0) := (others => '0'); -- last data word of a packet: 3 * blocks_per_packet - 1 (12 bits), 7 * blocks_per_packet / 2 - 1 (14 bits)
	signal fifo_words_per_packet: unsigned(10 downto 0) := (others => '1'); -- the data words and the information word
	signal phase_step: unsigned(2 downto 0) := "010"; -- 2 with 12-bit samples, 1 with 14-bit samples
	signal sample_bits_byte: std_logic_vector(7 downto 0); -- bits in each sample, for the header and the status
	signal src_port_mask: std_logic_vector(7 downto 0);
	signal mac_dest, mac_src: slv48_link_array;
	signal ip_dest, ip_src: slv32_link_array;
	signal port_dest, port_src: slv16_link_array;

	-- Frame tracking, one per data source
	signal frame_ctr: u48_array(0 to NUMBER_OF_SOURCES - 1) := (others => (others => '0'));
	type u11_array_t is array (natural range <>) of unsigned(10 downto 0);
	signal word_ctr: u11_array_t(0 to NUMBER_OF_SOURCES - 1) := (others => (others => '0'));

	-- Stage 0: channel selection
	type slv128_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of std_logic_vector(127 downto 0);
	signal ch0: slv128_stream_array;
	signal v0: std_logic := '0';
	signal ts0: unsigned(47 downto 0);
	signal w0: unsigned(10 downto 0);
	signal src: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '0'); -- data source of the channel of each stream

	-- Stage R: the samples rounded to SAMPLE_BITS, in time order
	type chan_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of std_logic_vector(CHAN_WIDTH - 1 downto 0);
	signal pr: chan_stream_array;
	signal vr: std_logic := '0';
	signal tsr: unsigned(47 downto 0);
	signal wr: unsigned(10 downto 0);
	-- The same stage for 14-bit samples: the samples as they are, in time order
	type chan14_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of std_logic_vector(CHAN_WIDTH_14 - 1 downto 0);
	signal pr14: chan14_stream_array;

	-- Stage 1: two consecutive input words joined
	type pair_stream_array is array (0 to NUMBER_OF_STREAMS - 1) of std_logic_vector(PAIR_WIDTH - 1 downto 0);
	signal d1: pair_stream_array;
	signal v1: std_logic := '0';
	signal ts1: unsigned(47 downto 0);
	signal w1: unsigned(10 downto 0) := (others => '1');

	-- Stage 2: gearbox of each stream (3:4 with 12-bit samples, 7:8 with 14-bit samples)
	signal running: std_logic := '0';
	signal phase: unsigned(2 downto 0) := (others => '0'); -- position in the block: the output word takes 32 * phase bits of the new pair. It goes up by phase_step for each pair.
	-- Copies of the phase for the output multiplexers (256 multiplexers of 8 inputs for each stream):
	-- one copy for each 32 bits of the output word of each stream, so that no copy has a long net
	type u3_lane_array is array (0 to 7) of unsigned(2 downto 0);
	type u3_phase_array is array (0 to NUMBER_OF_STREAMS - 1) of u3_lane_array;
	signal gphase: u3_phase_array := (others => (others => (others => '0')));
	attribute dont_touch: string;
	attribute dont_touch of gphase: signal is "true";
	signal block_ctr: unsigned(7 downto 0) := (others => '0'); -- block number in the packet
	signal hold: pair_stream_array;
	signal stream_number: unsigned(7 downto 0) := (others => '0'); -- run number. Not cleared by rst, so a restart after a reset is visible

	-- Packet FIFO of each stream (block RAM). For each packet it holds one information word (frame
	-- and word number of the first sample), then the data words. It holds a complete packet of its
	-- stream while a packet of the other stream of the link is sent: at most about 1.4 packets (380
	-- words with the largest packets of 12-bit samples, 390 words with those of 14-bit samples).
	constant FIFO_ADDR_WIDTH: integer := 9; -- 512 words
	type fifo_ptr_array is array (0 to NUMBER_OF_STREAMS - 1) of unsigned(FIFO_ADDR_WIDTH downto 0);
	signal fifo_wr_data: slv256_stream_array;
	signal fifo_wr_en: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '0');
	signal fifo_wr_ptr, fifo_rd_ptr: fifo_ptr_array := (others => (others => '0'));
	signal fifo_q: slv256_stream_array; -- word at fifo_rd_ptr, two clocks later
	signal fifo_overflow: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '0');
	signal fifo_empty: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '1');
	signal packet_ready: std_logic_vector(0 to NUMBER_OF_STREAMS - 1) := (others => '0'); -- a complete packet is in the FIFO
	signal fifo_overflow_sticky: std_logic := '0';

	-- Header
	signal udp_length, ip_length: unsigned(15 downto 0);
	signal csum_a: unsigned(16 downto 0);
	signal csum_b, csum_c: u17_link_array;
	signal csum_total: u20_link_array;
	signal ip_checksum: slv16_link_array;
	signal header1: slv256_link_array; -- first header word of each link
	signal header2: slv256_stream_array; -- second header word of each stream, without the fields that change with each packet

	-- Packet sequencer of each link
	type tx_state_type is (IDLE, START, SEND_HEADER1, SEND_HEADER2, SEND_DATA);
	type tx_state_array is array (0 to NUMBER_OF_LINKS - 1) of tx_state_type;
	signal tx_state: tx_state_array := (others => IDLE);
	signal tx_stream: int_link_array := (others => 0); -- stream of the packet in progress, counted in the link
	signal last_stream: int_link_array := (others => STREAMS_PER_LINK - 1); -- stream of the previous packet
	signal rd_word_ctr: u11_link_array := (others => (others => '0')); -- data words read from the FIFO
	signal tx_word_ctr: u11_link_array := (others => (others => '0')); -- data words sent
	signal tx_idle: std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '1');
	signal packet_ctr: u48_stream_array := (others => (others => '0'));
	signal pkt_tdata: slv256_link_array;
	signal pkt_tvalid: std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0');
	signal pkt_tlast: std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0');
	signal raw_active: std_logic := '0'; -- the module is not completely stopped
	signal link_active: std_logic_vector(0 to NUMBER_OF_LINKS - 1) := (others => '0'); -- the raw streams own the output of the link
	-- Link 0 with a pass-through bus
	constant GAP_TIMEOUT: integer := 255; -- clocks with no word in the middle of an upstream frame after which the frame is closed
	signal up_open: std_logic := '0'; -- the upstream bus is in the middle of a frame (followed on every clock, whoever has the link)
	signal raw_owns: std_logic := '0'; -- the raw streams have the output of link 0. It changes only between two upstream frames.
	signal gap_ctr: unsigned(7 downto 0) := (others => '0');

	attribute ram_style: string;

begin

	-- Bridge the BSB bus to the clk domain so all the registers are synchronous to the data path.
	bsb_fifo0: entity work.bsb_async_fifo
		port map (
			cmd_a_tdata   => s_axis_bsb_tdata,
			cmd_a_tvalid  => s_axis_bsb_tvalid,
			cmd_a_tlast   => s_axis_bsb_tlast,
			cmd_a_tready  => s_axis_bsb_tready,
			rply_a_tdata  => m_axis_bsb_tdata,
			rply_a_tvalid => m_axis_bsb_tvalid,
			rply_a_tlast  => m_axis_bsb_tlast,
			rply_a_tready => m_axis_bsb_tready,
			a_clk         => bsb_clk,

			cmd_b_tdata   => cmd_dat_int_tdata,
			cmd_b_tvalid  => cmd_dat_int_tvalid,
			cmd_b_tlast   => cmd_dat_int_tlast,
			cmd_b_tready  => cmd_rdy_int_tready,
			rply_b_tdata  => rply_dat_int_tdata,
			rply_b_tvalid => rply_dat_int_tvalid,
			rply_b_tlast  => rply_dat_int_tlast,
			rply_b_tready => rply_rdy_int_tready,
			b_clk         => clk,

			rst       => bsb_rst,
			b_rst_out => ctrl_rst_int
		);

	-- Memory Map
	-- ------------------------------------------------------------------------------------------
	-- |  Page   | Addr |Bit(s)|     Name            | Description                               |
	-- |---------|------|------|---------------------|-------------------------------------------|
	-- | CONTROL |  0   |  0   | enable              | '1': send the enabled streams. '0': stop  |
	-- |         |  1   | 2:0  | chan_a              | Channel of stream A (0-7)                 |
	-- |         |      | 6:4  | chan_b              | Channel of stream B (0-7)                 |
	-- |         |  2   | 7:0  | blocks_per_packet   | Blocks of 64 samples per packet (96 bytes with 12-bit samples, 112 bytes with 14-bit samples). 12 bits: 4 to 90. 14 bits: a multiple of 4 from 4 to 76 (the firmware takes the multiple of 4 below, and 76 at most). (*) |
	-- |         |  3   | 7:0  | src_port_mask       | UDP source port = src_port + (packet counter and mask) |
	-- |         | 4-9  | 47:0 | mac_dest            | Link 0: destination MAC address           |
	-- |         |10-15 | 47:0 | mac_src             | Link 0: source MAC address                |
	-- |         |16-19 | 31:0 | ip_dest             | Link 0: destination IP address            |
	-- |         |20-23 | 31:0 | ip_src              | Link 0: source IP address                 |
	-- |         |24-25 | 15:0 | port_dest           | Link 0: UDP destination port of stream A  |
	-- |         |26-27 | 15:0 | port_src            | Link 0: UDP source port                   |
	-- |         | 28   | 2:0  | chan_c              | Channel of stream C (0-7)                 |
	-- |         |      | 6:4  | chan_d              | Channel of stream D (0-7)                 |
	-- |         | 29   | 3:0  | stream_enable       | Streams to send: bit 0 = A, 1 = B (link 0), 2 = C, 3 = D (link 1). (*) |
	-- |         |30-53 |      | (link 1)            | Link 1: same registers as bytes 4-27. port_dest is the port of stream C. |
	-- |         | 54   | 7:0  | sample_bits         | Number of bits of a sample: 12 (after a reset) or 14. Another value gives 12. (*) |
	-- | STATUS  |  0   |  0   | running             | Samples are being packed                  |
	-- |         |      |  1   | raw_active          | The module is not completely stopped      |
	-- |         |      |  2   | fifo_overflow       | Packet FIFO overflow (sticky until reset). The streams are not valid after an overflow: reset. |
	-- |         |      | 5:4  | link_active         | The raw streams own the output of link 0 (bit 4), link 1 (bit 5) |
	-- |         |  1   | 7:0  | packet_ctr          | Low 8 bits of the packet counter of stream A |
	-- |         |  2   | 7:0  | source_sel          | Data source of each channel (bit 0 = channel 0) |
	-- |         | 3-8  | 47:0 | packet_ctr_a        | Packet counter of stream A (48 bits): packets sent since the last start. The bytes are read one at a time: read it when the stream is stopped. |
	-- |         | 9-14 | 47:0 | packet_ctr_b        | Packet counter of stream B                |
	-- |         |15-20 | 47:0 | packet_ctr_c        | Packet counter of stream C                |
	-- |         |21-26 | 47:0 | packet_ctr_d        | Packet counter of stream D                |
	-- |         | 27   | 3:0  | number_of_streams   | Streams in this firmware (2 or 4)         |
	-- |         |      | 7:4  | number_of_links     | 100G links in this firmware (1 or 2)      |
	-- |         | 28   | 7:0  | sample_bits         | Bits in each sample (12 or 14): the setting that the module has taken |
	-- |         | 29   | 7:0  | format_version      | Packet format version (4)                 |
	-- |         | 30   |  0   | rounded             | '1': the samples are rounded (12 bits). '0': the bits below the sample are dropped (14 bits: an ADC sample has none). |
	-- |         |      |  1   | sample_bits_14_support | '1': the firmware can send 14-bit samples (control register ``sample_bits``) |
	-- |         | 31   | 7:0  | blocks_per_packet   | The value that the module has taken (with 14-bit samples: a multiple of 4, 76 at most) |
	-- ------------------------------------------------------------------------------------------
	-- (*) Taken into account only while the module is completely stopped (raw_active = 0).
	bsb_regs0: entity work.bsb_regs
		generic map (
			DEFAULT_CONTROL_BYTES   => DEFAULT_CONTROL_BYTES,
			NUMBER_OF_CONTROL_BYTES => control_bytes'Length(1),
			NUMBER_OF_STATUS_BYTES  => status_bytes'Length(1)
		)
		port map (
			s_axis_bsb_tdata  => cmd_dat_int_tdata,
			s_axis_bsb_tvalid => cmd_dat_int_tvalid,
			s_axis_bsb_tlast  => cmd_dat_int_tlast,
			s_axis_bsb_tready => cmd_rdy_int_tready,
			m_axis_bsb_tdata  => rply_dat_int_tdata,
			m_axis_bsb_tvalid => rply_dat_int_tvalid,
			m_axis_bsb_tlast  => rply_dat_int_tlast,
			m_axis_bsb_tready => rply_rdy_int_tready,
			bsb_clk           => clk,
			bsb_rst           => ctrl_rst_int,

			control_bytes => control_bytes,
			status_bytes  => status_bytes
		);

	sample_bits_byte <= to_slv(ADC_SAMPLE_BITS, 8) when samples_14_bits = '1' else to_slv(SAMPLE_BITS, 8);

	status_proc: process(all) begin
		status_bytes(0) <= (0 => running, 1 => raw_active, 2 => fifo_overflow_sticky, others => '0');
		for l in 0 to NUMBER_OF_LINKS - 1 loop
			status_bytes(0)(4 + l) <= link_active(l);
		end loop;
		status_bytes(1) <= std_logic_vector(packet_ctr(0)(7 downto 0));
		status_bytes(2) <= reverse_bits_and_dir(source_sel_in);
		for s in 0 to MAX_STREAMS - 1 loop
			if s < NUMBER_OF_STREAMS then
				status_bytes(3 + 6 * s to 8 + 6 * s) <= to_slv8_array(packet_ctr(s));
			else
				status_bytes(3 + 6 * s to 8 + 6 * s) <= (others => (others => '0'));
			end if;
		end loop;
		status_bytes(27) <= to_slv(NUMBER_OF_LINKS, 4) & to_slv(NUMBER_OF_STREAMS, 4);
		status_bytes(28) <= sample_bits_byte;
		status_bytes(29) <= FORMAT_VERSION;
		status_bytes(30) <= (0 => not samples_14_bits, 1 => '1', others => '0');
		status_bytes(31) <= std_logic_vector(blocks_per_packet);
	end process status_proc;

	-- Register the control values and pre-compute everything that depends only on them. These
	-- values are static while the stream is running.
	ctrl_proc: process(all)
		variable bpp: unsigned(10 downto 0);
		variable ip_header: std_logic_vector(20 * 8 - 1 downto 0);
		variable udp_header: std_logic_vector(8 * 8 - 1 downto 0);
		variable fold: unsigned(16 downto 0);
		variable port_src_eff, port_dest_eff: unsigned(15 downto 0);
		variable flags: std_logic_vector(7 downto 0);
		variable chan_byte: std_logic_vector(7 downto 0);
		variable base: integer;
		variable l: integer range 0 to NUMBER_OF_LINKS - 1;
		variable any: std_logic;
		variable bpp_v: unsigned(7 downto 0);
		variable n: unsigned(10 downto 0);
	begin
		if rising_edge(clk) then
			enable <= control_bytes(0)(0);
			for s in 0 to NUMBER_OF_STREAMS - 1 loop
				if s < 2 then
					sel(s) <= unsigned(control_bytes(1)(4 * s + 2 downto 4 * s));
				else
					sel(s) <= unsigned(control_bytes(28)(4 * (s - 2) + 2 downto 4 * (s - 2)));
				end if;
			end loop;
			-- The streams to send, the port option and the packet size are taken only while the module
			-- is completely stopped, so a change made while it runs (or before the last packet is out)
			-- cannot corrupt a packet.
			if not raw_active then
				stream_mask <= (others => '0');
				for s in 0 to NUMBER_OF_STREAMS - 1 loop
					stream_en(s) <= control_bytes(29)(s);
					stream_mask(s) <= control_bytes(29)(s);
				end loop;
				-- 14-bit samples: 128 samples make 7 output words, and a packet must have an even number of
				-- words (the path to the 100G MAC takes two words at a time). So a packet has a multiple of
				-- 4 blocks of 64 samples, and 76 at most (the MTU of 9000).
				bpp_v := unsigned(control_bytes(2));
				if control_bytes(54) = to_slv(ADC_SAMPLE_BITS, 8) then
					bpp_v(1 downto 0) := "00";
					if bpp_v > MAX_BLOCKS_14 then
						bpp_v := to_unsigned(MAX_BLOCKS_14, 8);
					elsif bpp_v = 0 then
						bpp_v := to_unsigned(4, 8);
					end if;
				end if;
				blocks_per_packet <= bpp_v;
				samples_14_bits <= to_std_logic(control_bytes(54) = to_slv(ADC_SAMPLE_BITS, 8));
			end if;
			for k in 0 to NUMBER_OF_LINKS - 1 loop
				any := '0';
				for i in 0 to STREAMS_PER_LINK - 1 loop
					any := any or stream_en(k * STREAMS_PER_LINK + i);
				end loop;
				link_en(k) <= any;
			end loop;
			src_port_mask <= control_bytes(3);
			for k in 0 to NUMBER_OF_LINKS - 1 loop
				base := 4 when k = 0 else LINK1_BASE;
				mac_dest(k) <= std_logic_vector(to_unsigned(control_bytes(base to base + 5)));
				mac_src(k) <= std_logic_vector(to_unsigned(control_bytes(base + 6 to base + 11)));
				ip_dest(k) <= std_logic_vector(to_unsigned(control_bytes(base + 12 to base + 15)));
				ip_src(k) <= std_logic_vector(to_unsigned(control_bytes(base + 16 to base + 19)));
				port_dest(k) <= std_logic_vector(to_unsigned(control_bytes(base + 20 to base + 21)));
				port_src(k) <= std_logic_vector(to_unsigned(control_bytes(base + 22 to base + 23)));
			end loop;

			-- Packet geometry. 12 bits: a gearbox block is 64 samples in 3 data words. 14 bits: a gearbox
			-- block is 128 samples (2 blocks of the register) in 7 data words.
			bpp := resize(blocks_per_packet, 11);
			n := shift_right(bpp, 1);
			if samples_14_bits then
				last_block <= n(7 downto 0) - 1;
				last_word <= shift_left(n, 3) - n - 1;
				fifo_words_per_packet <= shift_left(n, 3) - n + 1;
				phase_step <= "001";
			else
				last_block <= blocks_per_packet - 1;
				last_word <= shift_left(bpp, 1) + bpp - 1;
				fifo_words_per_packet <= shift_left(bpp, 1) + bpp + 1;
				phase_step <= "010";
			end if;

			-- Lengths: UDP header (8) + raw stream header (22) + 32 bytes per data word
			udp_length <= 30 + shift_left(resize(last_word + 1, 16), 5);
			ip_length <= 20 + udp_length;

			-- IP header checksum of each link, computed over three clocks. Constant header words:
			-- 0x4500 (version/length/DSCP), 0x0000 (ID), 0x4000 (don't fragment), 0x4011 (TTL 64, UDP).
			csum_a <= resize(ip_length, 17) + X"4500";
			for k in 0 to NUMBER_OF_LINKS - 1 loop
				csum_b(k) <= resize(unsigned(ip_src(k)(31 downto 16)), 17) + unsigned(ip_src(k)(15 downto 0));
				csum_c(k) <= resize(unsigned(ip_dest(k)(31 downto 16)), 17) + unsigned(ip_dest(k)(15 downto 0));
				csum_total(k) <= resize(csum_a, 20) + csum_b(k) + csum_c(k) + X"8011";
				fold := resize(csum_total(k)(15 downto 0), 17) + csum_total(k)(19 downto 16);
				fold := resize(fold(15 downto 0), 17) + fold(16 downto 16); -- add the carry back (1's complement sum)
				ip_checksum(k) <= not std_logic_vector(fold(15 downto 0));
			end loop;

			-- Header words. The first byte on the wire is the most significant byte.
			for s in 0 to NUMBER_OF_STREAMS - 1 loop
				l := s / STREAMS_PER_LINK;
				ip_header := X"4500" & std_logic_vector(ip_length) & X"0000" & X"4000" & X"40" & X"11" & ip_checksum(l) & ip_src(l) & ip_dest(l);
				header1(l) <= mac_dest(l) & mac_src(l) & X"0800" & ip_header(20 * 8 - 1 downto 2 * 8);
				-- Rotating the source port lets the receiving NIC spread the packets over its receive queues
				port_src_eff := unsigned(port_src(l)) + unsigned(packet_ctr(s)(7 downto 0) and unsigned(src_port_mask));
				port_dest_eff := unsigned(port_dest(l)) + (s mod STREAMS_PER_LINK); -- each stream has its own port
				udp_header := std_logic_vector(port_src_eff) & std_logic_vector(port_dest_eff) & std_logic_vector(udp_length) & X"0000";
				flags := (0 => src(s), 1 => not samples_14_bits, 7 => fifo_overflow_sticky, others => '0'); -- bit 1: the samples are rounded (12 bits)
				flags(5 downto 2) := stream_mask;
				chan_byte := '0' & to_slv(s, 3) & '0' & std_logic_vector(sel(s));
				-- The packet counter, the frame and word numbers and the run number are set when the packet is sent
				header2(s) <= ip_header(15 downto 0) & udp_header &
				              X"5241" & FORMAT_VERSION & flags & chan_byte &
				              std_logic_vector(blocks_per_packet) &
				              X"000000000000" & X"000000000000" & X"0000" & X"00" & sample_bits_byte;
			end loop;
		end if;
	end process ctrl_proc;

	-- Count the frames and words of every data source, like UCAP does, so the frame numbers are
	-- valid whichever source is selected.
	frame_proc: process(all) begin
		if rising_edge(clk) then
			for src in 0 to NUMBER_OF_SOURCES - 1 loop
				if s_axis_raw_tvalid(src) then
					word_ctr(src) <= word_ctr(src) + 1;
					if s_axis_raw_tlast(src) then
						word_ctr(src) <= (others => '0');
						frame_ctr(src) <= frame_ctr(src) + 1;
					end if;
				end if;
			end loop;
			if raw_rst then
				word_ctr <= (others => (others => '0'));
				frame_ctr <= (others => (others => '0'));
			end if;
		end if;
	end process frame_proc;

	-- Stages 0, R and 1: select the channel of each stream, reduce each sample to SAMPLE_BITS, and
	-- join two consecutive input words (an even word of the frame, then the odd word that follows)
	-- into one 192-bit word. Frames have an even number of words, so the word number tells which
	-- half a word is.
	sel_proc: process(all)
		variable s0: integer range 0 to NUMBER_OF_SOURCES - 1;
		variable hi: integer;
		variable x: signed(BITS_PER_SAMPLE - 1 downto 0);
	begin
		if rising_edge(clk) then
			for s in 0 to NUMBER_OF_STREAMS - 1 loop
				src(s) <= source_sel_in(to_integer(sel(s)));
				ch0(s) <= s_axis_raw_tdata(to_integer(sel(s)));
			end loop;
			s0 := to_integer(unsigned'("" & source_sel_in(to_integer(sel(0)))));
			v0 <= s_axis_raw_tvalid(s0);
			ts0 <= frame_ctr(s0);
			w0 <= word_ctr(s0);

			-- Stage R. Sample n in time order is in input slot 7-n (the first sample is in the MSBs of
			-- the capture word). It goes to position n, so that the output bit stream is in time order.
			-- Rounding adds the first dropped bit (half of the new step). The largest value stays as it
			-- is: it cannot go up.
			for s in 0 to NUMBER_OF_STREAMS - 1 loop
				for n in 0 to SAMPLES_PER_WORD - 1 loop
					hi := (SAMPLES_PER_WORD - n) * IN_BITS_PER_SAMPLE - 1;
					x := signed(ch0(s)(hi downto hi - BITS_PER_SAMPLE + 1));
					if ch0(s)(hi - BITS_PER_SAMPLE) = '1' and x /= to_signed(2 ** (BITS_PER_SAMPLE - 1) - 1, BITS_PER_SAMPLE) then
						x := x + 1;
					end if;
					pr(s)((n + 1) * BITS_PER_SAMPLE - 1 downto n * BITS_PER_SAMPLE) <= std_logic_vector(x);
					-- 14-bit samples: the 14 MSBs of the capture bus sample, with no change
					pr14(s)((n + 1) * ADC_SAMPLE_BITS - 1 downto n * ADC_SAMPLE_BITS) <= ch0(s)(hi downto hi - ADC_SAMPLE_BITS + 1);
				end loop;
			end loop;
			vr <= v0;
			tsr <= ts0;
			wr <= w0;

			-- Stage 1
			v1 <= '0';
			for s in 0 to NUMBER_OF_STREAMS - 1 loop
				-- The pair starts at bit 0 of d1: 192 bits with 12-bit samples, 224 bits with 14-bit samples
				if vr then
					if samples_14_bits then
						if wr(0) = '0' then
							d1(s)(CHAN_WIDTH_14 - 1 downto 0) <= pr14(s);
						else
							d1(s)(2 * CHAN_WIDTH_14 - 1 downto CHAN_WIDTH_14) <= pr14(s);
						end if;
					else
						if wr(0) = '0' then
							d1(s)(CHAN_WIDTH - 1 downto 0) <= pr(s);
						else
							d1(s)(2 * CHAN_WIDTH - 1 downto CHAN_WIDTH) <= pr(s);
						end if;
					end if;
				end if;
			end loop;
			if vr then
				if wr(0) = '0' then
					ts1 <= tsr;
					w1 <= wr;
				else
					v1 <= '1';
				end if;
			end if;

			if rst then
				v0 <= '0';
				vr <= '0';
				v1 <= '0';
				w1 <= (others => '1'); -- not a frame start: a pair without its first word cannot start the stream
			end if;
		end if;
	end process sel_proc;

	-- Stage 2: gearbox of each stream.
	--
	-- 14-bit samples: eight 224-bit pairs make seven 256-bit words (a block of 128 samples). ``phase``
	-- goes from 0 to 7. Output word ``phase`` - 1 of a block is made of the last 256 - 32 * phase bits
	-- of the previous pair and the first 32 * phase bits of the new pair, so no output is produced on
	-- the first pair of a block.
	--
	-- 12-bit samples: four 192-bit pairs make three 256-bit words (a block of 64 samples). The same
	-- multiplexers are used: ``phase`` goes by steps of 2 (0, 2, 4, 6), and ``hold`` gets the pair 32
	-- bits higher, so that its last bit is at bit 223 as with the 224-bit pairs. The output words are
	-- then the same as those of a gearbox that moves by 64 bits on 192-bit words.
	--
	-- On the first pair of a packet, the free slot is used to write the information word of the
	-- packet in the FIFO.
	gbx_proc: process(all)
		variable accept: boolean;
		variable word: std_logic_vector(255 downto 0);
	begin
		if rising_edge(clk) then
			fifo_wr_en <= (others => '0');
			accept := FALSE;

			if v1 then
				if running then
					if phase = 0 and block_ctr = 0 and enable = '0' then
						running <= '0'; -- stop on a packet boundary so the last packets are complete
					else
						accept := TRUE;
					end if;
				elsif enable = '1' and w1 = 0 then
					running <= '1'; -- start on the first word of a frame
					stream_number <= stream_number + 1;
					accept := TRUE;
				end if;
			end if;

			if accept then
				for s in 0 to NUMBER_OF_STREAMS - 1 loop
					if samples_14_bits then
						hold(s) <= d1(s);
					else
						hold(s)(PAIR_WIDTH - 1 downto GEARBOX_STEP) <= d1(s)(2 * CHAN_WIDTH - 1 downto 0);
					end if;
					for l in 0 to 7 loop -- each 32 bits of the output word, with its copy of the phase
						word := (others => '0');
						word(58 downto 0) := std_logic_vector(ts1) & std_logic_vector(w1); -- information word (phase 0)
						for p in 1 to 7 loop
							if gphase(s)(l) = p then
								word := d1(s)(GEARBOX_STEP * p - 1 downto 0) & hold(s)(PAIR_WIDTH - 1 downto GEARBOX_STEP * (p - 1));
							end if;
						end loop;
						fifo_wr_data(s)(32 * l + 31 downto 32 * l) <= word(32 * l + 31 downto 32 * l);
						gphase(s)(l) <= gphase(s)(l) + phase_step;
					end loop;
					if (phase /= 0 or block_ctr = 0) and stream_en(s) = '1' then
						fifo_wr_en(s) <= '1';
					end if;
				end loop;

				phase <= phase + phase_step; -- 7 + 1 and 6 + 2 are 0: the next block
				if phase + phase_step = 0 then
					if block_ctr = last_block then
						block_ctr <= (others => '0');
					else
						block_ctr <= block_ctr + 1;
					end if;
				end if;
			end if;

			if rst then
				running <= '0';
				phase <= (others => '0');
				gphase <= (others => (others => (others => '0')));
				block_ctr <= (others => '0');
				fifo_wr_en <= (others => '0');
			end if;
		end if;
	end process gbx_proc;

	-- Packet FIFOs
	fifo_gen: for s in 0 to NUMBER_OF_STREAMS - 1 generate
		type fifo_ram_type is array (0 to 2 ** FIFO_ADDR_WIDTH - 1) of std_logic_vector(255 downto 0);
		signal fifo_ram: fifo_ram_type;
		attribute ram_style of fifo_ram: signal is "block";
		signal ram_q: std_logic_vector(255 downto 0);
		signal level: unsigned(FIFO_ADDR_WIDTH downto 0);
	begin
		level <= fifo_wr_ptr(s) - fifo_rd_ptr(s);

		fifo_proc: process(all) begin
			if rising_edge(clk) then
				fifo_overflow(s) <= '0';
				if fifo_wr_en(s) then
					if level(FIFO_ADDR_WIDTH) then -- full: the word is dropped
						fifo_overflow(s) <= '1';
					else
						fifo_ram(to_integer(fifo_wr_ptr(s)(FIFO_ADDR_WIDTH - 1 downto 0))) <= fifo_wr_data(s);
						fifo_wr_ptr(s) <= fifo_wr_ptr(s) + 1;
					end if;
				end if;
				-- Read: the block RAM register, then its output register
				ram_q <= fifo_ram(to_integer(fifo_rd_ptr(s)(FIFO_ADDR_WIDTH - 1 downto 0)));
				fifo_q(s) <= ram_q;

				packet_ready(s) <= to_std_logic(level >= fifo_words_per_packet);
				fifo_empty(s) <= to_std_logic(level = 0);
				if rst then
					fifo_wr_ptr(s) <= (others => '0');
					packet_ready(s) <= '0';
				end if;
			end if;
		end process fifo_proc;
	end generate fifo_gen;

	-- Packet sequencer of each link. A packet is sent when it is complete in its FIFO, and the
	-- streams of the link take turns. For each packet: read the information word, send the two
	-- header words, then the data words. A word read from a FIFO is available two clocks later:
	--
	--   state         FIFO word read    word sent
	--   START         information
	--   SEND_HEADER1  data 0            header 1
	--   SEND_HEADER2  data 1            header 2 (with the information word)
	--   SEND_DATA     data 2, 3, ...    data 0, 1, ...
	tx_proc: process(all)
		variable cand: integer range 0 to STREAMS_PER_LINK - 1;
		variable found: boolean;
		variable s: integer range 0 to NUMBER_OF_STREAMS - 1; -- stream of the packet in progress on the link
	begin
		if rising_edge(clk) then
			for l in 0 to NUMBER_OF_LINKS - 1 loop
				pkt_tvalid(l) <= '0';
				pkt_tlast(l) <= '0';
				s := l * STREAMS_PER_LINK + tx_stream(l);

				case tx_state(l) is
					when IDLE =>
						-- The stream after the previous one first, so that the streams take turns
						found := FALSE;
						for k in 1 to STREAMS_PER_LINK loop
							cand := (last_stream(l) + k) mod STREAMS_PER_LINK;
							-- Link 0 with a pass-through bus: no packet before the raw streams have the link
							if not found and packet_ready(l * STREAMS_PER_LINK + cand) = '1' and (l /= 0 or not PASS_THROUGH or raw_owns = '1') then
								tx_stream(l) <= cand;
								tx_state(l) <= START;
								found := TRUE;
							end if;
						end loop;

					when START =>
						fifo_rd_ptr(s) <= fifo_rd_ptr(s) + 1;
						rd_word_ctr(l) <= (others => '0');
						tx_state(l) <= SEND_HEADER1;

					when SEND_HEADER1 =>
						fifo_rd_ptr(s) <= fifo_rd_ptr(s) + 1;
						rd_word_ctr(l) <= rd_word_ctr(l) + 1;
						pkt_tdata(l) <= header1(l);
						pkt_tvalid(l) <= '1';
						tx_state(l) <= SEND_HEADER2;

					when SEND_HEADER2 =>
						fifo_rd_ptr(s) <= fifo_rd_ptr(s) + 1;
						rd_word_ctr(l) <= rd_word_ctr(l) + 1;
						pkt_tdata(l)(255 downto 128) <= header2(s)(255 downto 128);
						pkt_tdata(l)(127 downto 80) <= std_logic_vector(packet_ctr(s));
						pkt_tdata(l)(79 downto 32) <= fifo_q(s)(58 downto 11); -- frame number of the first sample
						pkt_tdata(l)(31 downto 16) <= "00000" & fifo_q(s)(10 downto 0); -- word number of the first sample
						pkt_tdata(l)(15 downto 0) <= std_logic_vector(stream_number) & header2(s)(7 downto 0);
						pkt_tvalid(l) <= '1';
						packet_ctr(s) <= packet_ctr(s) + 1;
						tx_word_ctr(l) <= (others => '0');
						tx_state(l) <= SEND_DATA;

					when SEND_DATA =>
						if rd_word_ctr(l) <= last_word then
							fifo_rd_ptr(s) <= fifo_rd_ptr(s) + 1;
							rd_word_ctr(l) <= rd_word_ctr(l) + 1;
						end if;
						-- The gearbox words are little-endian (stream bit 0 in bit 0); cge sends the most significant byte first.
						pkt_tdata(l) <= reverse_bytes(fifo_q(s));
						pkt_tvalid(l) <= '1';
						tx_word_ctr(l) <= tx_word_ctr(l) + 1;
						if tx_word_ctr(l) = last_word then
							pkt_tlast(l) <= '1';
							last_stream(l) <= tx_stream(l);
							tx_state(l) <= IDLE;
						end if;
				end case;
			end loop;

			if or fifo_overflow then
				fifo_overflow_sticky <= '1';
			end if;

			-- A run that starts from the stopped state starts with the packet counters at zero. The
			-- counters of all streams are then equal for the packets that cover the same time, whatever
			-- was sent before (a run with fewer streams advances only their counters, and can leave the
			-- turn to the second stream of a link). The counters keep their value after the streams
			-- stop, so that the host can read them. The transmitters are idle here: raw_active is still
			-- '0' on the first clock cycle of ``enable``.
			if enable = '1' and raw_active = '0' then
				packet_ctr <= (others => (others => '0'));
				last_stream <= (others => STREAMS_PER_LINK - 1); -- the first stream of each link is sent first
			end if;

			if rst then
				tx_state <= (others => IDLE);
				last_stream <= (others => STREAMS_PER_LINK - 1);
				fifo_rd_ptr <= (others => (others => '0'));
				packet_ctr <= (others => (others => '0'));
				fifo_overflow_sticky <= '0';
				pkt_tvalid <= (others => '0');
				pkt_tlast <= (others => '0');
			end if;
		end if;
	end process tx_proc;

	idle_gen: for l in 0 to NUMBER_OF_LINKS - 1 generate
		tx_idle(l) <= to_std_logic(tx_state(l) = IDLE);
	end generate idle_gen;

	-- Output selection. ``raw_active`` tells that the module is not completely stopped: the settings
	-- are frozen. On each link, the raw streams own the output from ``enable`` until the last packet
	-- of the link is out, if at least one stream of the link is enabled.
	out_proc: process(all)
		variable wr_any, empty_all, open_n: std_logic;
	begin
		if rising_edge(clk) then
			raw_active <= enable or running or (or fifo_wr_en) or not (and fifo_empty) or not (and tx_idle);
			for l in 0 to NUMBER_OF_LINKS - 1 loop
				wr_any := '0';
				empty_all := '1';
				for i in 0 to STREAMS_PER_LINK - 1 loop
					wr_any := wr_any or fifo_wr_en(l * STREAMS_PER_LINK + i);
					empty_all := empty_all and fifo_empty(l * STREAMS_PER_LINK + i);
				end loop;
				link_active(l) <= (link_en(l) and (enable or running)) or wr_any or not empty_all or not tx_idle(l);

				m_axis_out_tdata(l) <= pkt_tdata(l);
				m_axis_out_tvalid(l) <= pkt_tvalid(l);
				m_axis_out_tlast(l) <= pkt_tlast(l);
			end loop;

			-- Link 0 with a pass-through bus. The link changes hands only between two upstream frames.
			if PASS_THROUGH then
				open_n := up_open; -- state of the upstream bus after the word of this clock
				if s_axis_in_tvalid then
					open_n := not s_axis_in_tlast;
				end if;
				up_open <= open_n;
				gap_ctr <= (others => '0');
				if raw_owns then
					-- Give the link back when the raw streams are done, at the start of an upstream frame
					if link_active(0) = '0' and pkt_tvalid(0) = '0' and open_n = '0' then
						raw_owns <= '0';
					end if;
				else
					m_axis_out_tdata(0) <= s_axis_in_tdata;
					m_axis_out_tvalid(0) <= s_axis_in_tvalid;
					m_axis_out_tlast(0) <= s_axis_in_tlast;
					if link_active(0) then
						if open_n = '0' then
							raw_owns <= '1'; -- the upstream frame in progress is complete
						elsif s_axis_in_tvalid = '0' then
							-- The upstream transmitter stopped in the middle of a frame (cge would put the
							-- first raw packet at the end of it): close the frame with one last word.
							gap_ctr <= gap_ctr + 1;
							if gap_ctr = GAP_TIMEOUT then
								m_axis_out_tdata(0) <= (others => '0');
								m_axis_out_tvalid(0) <= '1';
								m_axis_out_tlast(0) <= '1';
								raw_owns <= '1';
							end if;
						end if;
					end if;
				end if;
			end if;

			if rst then
				m_axis_out_tvalid <= (others => '0');
				m_axis_out_tlast <= (others => '0');
				up_open <= '0';
				raw_owns <= '0';
			end if;
		end if;
	end process out_proc;

end architecture impl;

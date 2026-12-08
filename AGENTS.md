# Agent notes — chfpgalite

Standing instructions and durable knowledge for AI agents working in this
repository. Maintained at the user's request; keep this file curated and
concise.

## Ground rules

- **Never create git commits unless explicitly asked.** Implement changes in
  the working tree and report; the user decides when to commit. When asked,
  use atomic commits with descriptive messages in the `type (scope): summary`
  style; bug fixes go in separate commits explaining both cause and solution.
- Store durable repo knowledge in this file, not in custom side files.
- The user compiles bitstreams themselves; prepare sources and verify, then
  hand off.
- The repo lives at git@github.com:winterlandcosmology/chfpga.git (moved from
  bitbucket.org/winterlandcosmology/chfpgalite in Nov 2026). The move rewrote
  history (only `hooks/README` dropped), so most commit hashes changed;
  hashes quoted from before the move may be stale — look the commit up by
  subject.

## Build environment

- Vivado 2022.2: `source /tools/Xilinx/Vivado/2022.2/settings64.sh` (user
  alias: `act_vivado_2022`). The environment does not persist between shell
  invocations — source it in every command that needs Vivado tools.
- Projects are script-generated (`tcl/project_sources.tcl` +
  `create_project.tcl`); never GUI-edit `.xpr` files. `make <config>
  project|bitstream|clean`.
- Style: `cd hdl && vsg -c vsg_rules.yaml -f <files>` (vsg at
  /usr/local/bin/vsg). Beware `vsg --fix`: it mass-reformats legacy files far
  beyond whitespace — do not mix that churn into functional commits.
- `xvhdl` aborts the whole invocation at the first failing file, and units
  depending on ungenerated Xilinx IP cannot be analyzed outside the project —
  "not compiled in library" cascades there are expected, not code errors.
- xsim 2022.2 does not support VHDL-2008 force assignments (`<<signal ...>> <= force`); force
  internal signals from Tcl with `add_force`/`remove_forces` (`xsim -tclbatch`) instead.
- Vivado cannot pass VHDL enum generics via the project `generic` property
  (values get ASCII-encoded), so testbench projects needing enum generics are
  sim-only.

## Corner turn / ct_prober

- The ct_prober capture probe (cookie 0xA2, BSB port 6) captures whole CT
  packets verbatim (TLAST-delimited, size-agnostic), so it sees the flags
  blocks whenever the corner turn is configured with send_flags. shuffle16
  packet sizes: 517/1029 words (1/2 frames per packet, flags off) and
  582/1159 words (flags on) — all fit the 2048-word capture FIFO
  (3/1/3/1 packets per burst respectively). The header comment table in
  ct_prober.vhd previously claimed 597/1221 and that flags-on fpp=2 does
  not fit; those numbers were wrong and are corrected in the working tree.
  The pychfpga ct_prober test suite uses flags-off fpp=1 as its canonical
  algorithm-test operating point and reconfigures to flags-on for the
  flags tests.
- **Empty CT data flags** (fixed Dec 2026; first fixed build
  `chfpga_ice_ct_2026_dec_3.bit`, 0 errors/critical warnings, WNS +0.255 ns,
  not yet validated on hardware): the per-bin data-flags words must carry the scaler's 4-bit
  requantization overflow (bit c = input c); the ADC/FFT overflow go in the
  frame-flags word and the gain bank is never exported through the CT
  (2017 design, bct_engine docs, pychfpga pack_data_flags_words). Regression
  from bd1477b9 (Jonah Warshawsky, 2025-07-24, variable-width TUSER for the
  prober-based scaler/gain-bank tests): the scaler TUSER became
  {ADC 0, FFT 1, gain bank 2, bin-0 (tdata(15:0), odd) ovf 3, bin-1
  (tdata(31:16), even) ovf 4}, but chan.vhd still cropped it to 3:0 and the
  SCALER_LOW/HIGH constants stayed 1/2, so chan_bin_sel read the FFT and
  gain-bank bits (TLAST only) and the block was ~all zero on every ICE CT
  bitstream since (aug11, sep24; on silicon only lane 7's last flags word,
  0xFFFF = forced FFT overflow). Every active branch (jfc/dev, ice_ct,
  ice_corr16, crs_ct) has the same lines. Fix: chan.vhd out_dat_tuser =
  chan_out_tuser() (chfpga_package) = {even ovf 3, odd ovf 2, FFT 1, ADC 0}
  for 2 bins/word, today's 4 LSBs otherwise (CRS bit-identical; uct_engine
  has no TUSER); TUSER_EVEN/ODD_SCALER_OVERFLOW_BIT = 3/2 on that bus;
  SCALER_LOW/HIGH removed. The prober path (chan.vhd cap0_tuser, gain bank
  in SERIAL_FLAGS) and packet geometry are unchanged; only ice_ct needs a
  rebuild (corr16/kc705 have no chan_bin_sel). Verified by
  `run_chan_bin_sel_flags.sh` (chan_bin_sel_flags_testbench, xsim: shuffle256
  and shuffle16 CB1 cases bit-exact; `-p REV` reruns against a pre-fix
  revision and must FAIL, reproducing the silicon leak of the FFT-overflow
  flag into the last flags word) and by ice_ct/ice_corr16 RTL elaboration (warnings
  identical to the pre-fix tree). Hardware tests: pychfpga
  test_data_flags_scaler (bench) and test_data_flags_shuffle256 (crate).
- Known defect #2 (reconnected GPU path, found on the bench, NOT yet
  fixed): a GPU core reset (GPU.RESET pulse) released while the
  corner-turn stream is running intermittently (~1 attempt in 3) leaves
  one lane's 10G TX FIFO permanently wedged - the MAC accepts s_axis
  words the moment the fabric reset deasserts while the FIFO/GTX are
  still completing reset; the dropped words desynchronize the header and
  data FIFOs and both overflow continuously (stickies re-assert within
  100 ms of every OVERFLOW_RESET) until the next core reset. Candidate
  RTL fix: hold the axis_gpu tvalid gate until TX resetdone AND the FIFO
  wr_rst_busy are clear, and re-enable only at a packet (TLAST) boundary.
  Software workaround until then: retry the core reset until the overflow
  flags stay quiet (see _gpu_clean_start in pychfpga's ct_prober_test.py).
  Not rate- or packet-size-dependent (flags-on fpp=1 and fpp=2 behave
  identically; TEST_ENABLE off).
- Two unrelated QSFP domains on ICE, routinely confused. (a) The two
  *motherboard* QSFP+ cages carry the X-engine offload: 8 TX-only 10GBASE-R
  links at 10.3125 Gbd (322.27 MHz word clock, xge_array LINK_SPEED=1),
  xge lanes 0-3 = cage A on GTX quad 116, 4-7 = cage B on quad 117, both fed
  by the single 156.25 MHz MGTREFCLK0_116 (pin F6). (b) The *backplane* QSFP
  carries the crate-to-crate corner-turn shuffle: only 4 links per board, on
  GTX quad 113 (CT links 15-18, CT lanes 20-23), at 7.8125 Gbd/244.14 MHz
  (BP_LINK_SPEED=0) like the 15 backplane PCB links - this is the clock that
  becomes ct_clk. Those 4 links are used only in shuffle512; shuffle256
  bypasses them (CT lanes 16-19 are the bypass path straight from CB2 to
  CB3). So "2 QSFP ports" and "4 QSFP links" refer to different connectors.
- GPU 10G link wire format (ice_ct): 8 TX-only lanes out the two
  motherboard QSFP+ cages (lanes 0-3 on GTX quad 116, 4-7 on 117),
  standard 10GBASE-R — 10.3125 Gbd, 64b/66b with the standard scrambler,
  156.25 MHz refclk, no autoneg, no FEC, no flow control. xge_udp_mac_tx
  emits real Ethernet/IPv4/UDP frames (FCS appended, no ARP, no minimum-
  frame padding, UDP checksum 0 = legal "none", UDP source port 0).
  ice_ct compiles xge_array's defaults (chfpga.vhd generic map is
  commented out): src MAC 12:34:56:78:9A:BC, dst MAC ff:ff:ff:ff:ff:ff
  (broadcast), 10.10.10.11 → 10.10.10.10, UDP dst port 41000. Setting
  DEST_ADDR_MODE=1 repurposes registers per lane i: dst IP =
  TEST_PACKET_LENGTH<<16 | i, dst port = TEST_PACKET_PERIOD, dst MAC =
  0000:(TEST_PACKET_LENGTH):00:(i). Receivers need fixed-10G ports
  (autoneg/FEC off) and MTU ≥ ~4.8 KB (shuffle256 flags-on fpp=2 is a
  4756-byte UDP payload); TEST_ENABLE sends test packets without the
  corner turn running. A QSFP28 NIC (e.g. E810-C) must be in a 10G
  breakout port option (devlink port split / epct); a passive QSFP+/28
  DAC cage-to-cage carries 4 lanes.
- BSB address hierarchy: top router bits 18:16, bct_engine router bits 15:14,
  crossbar routers bits 13:9 (5-bit port index, 9-bit space per port,
  matching pychfpga's `port << 9`). The crossbar ADDRESS_MASKs were fixed to
  this layout in 22d993e8 — keep any new sub-router consistent with it.
- Several corner-turn status registers are declared but never driven in the
  RTL and always read zero: chan_crossbar's INPUT_FRAME_CTR/ALIGN_FRAME_CTR
  and lane monitor. Do not use them as dataflow indicators; the live
  counters are chan_bin_sel.IN_FRAME_CTR and the shuffle_crossbar
  INPUT/ALIGN/OUTPUT_FRAME_CTRs. The GPU link's FRAME_CTR counts frames
  entering the 10G MAC TX path: dead on bitstreams predating the aug11
  ct_out reconnection, live since. CROSSBAR3.OUTPUT_FRAME_CTR remains the
  canonical corner-turn dataflow indicator (works with or without GPU
  links).
- Bring-up ordering matters: release the corner turn (corr_reset) before the
  channelizers (`chFPGA.reset()` does the canonical sequence), then trig and
  sync — otherwise the chan-to-CT stream never starts.
- shuffle256 output packet (per lane k, slot s 1-based, crate c): 4-word
  header with w0 = STREAM_ID16<<16 | 0x14CF, STREAM_ID16 = 0x2000 | c<<8 |
  (s-1)<<4 | k; w1 carries only the send_flags bit reliably — the CB2/CB3
  header-population registers (four_bits, bins, channels) are never written
  by software and read zero. Data: per frame 8 bins x 64 words, each bin =
  256 bytes in ascending global channel order (LSB byte first). Flags: per
  frame 64 data-flags words (word L of a bin covers channels 32L..32L+31)
  and 16 frame-flags words (words 2L/2L+1 = source slots 2L+1/2L+2, each
  {FFT[31:16], ADC[15:0]}). One packet-flags trailer word: bits 0-7 =
  per-CB3-input-lane error, 8 = missing/short frame, 9 = overlong,
  10 = CRC, 11 = FIFO overflow, bits 12+ = CB2's packet flags shifted.
  Totals: 597/1189 words (flags on, 1/2 frames per packet), 517/1029 off.
  The bin at packet position p is absolute bin 16p + (s-1). (Derivation from
  the three selection maps gives 128p + 16k + (s-1) for GPU lane k: CB1 keeps
  bins 16q + (s-1), CB3 lane k keeps positions q = 8p + k. Confirm on a capture
  before relying on either formula.)
- More dead/never-driven status in the shuffle path (verified in RTL):
  shuffle_crossbar's DATA_TIMEOUT_MON (status0 bit7), HAD_TIMEOUT,
  CAPTURE_DONE, TIMEOUT_PERIOD/USE_TIMEOUT controls (unused), and
  xglink_array's rx_frame_ctr (assignment commented out). The live
  lane-absent indicator is MISSING_FRAME (align32's SOF-window check).
  align32 is instantiated without ENABLE_MONITORING_LOGIC, so the
  LANE_MONITOR_SOURCE machinery is inert. LANE_MONITOR_SEL values above 7
  index past the OUTPUT_FRAME_CTR/PACKET_ERROR_CTR arrays.

## Corner turn: aligner, output framing, trailer (Sept 2026 investigation)

- **align32 window semantics** (CROSSBAR2/3), measured with
  `hdl/testbenches/align32_skew_testbench.vhd` (`run_align32_skew.sh`, xsim,
  real SHUFFLE_CROSSBAR_ALIGN_FIFO model): lane 0 (the internal bypass, always
  the fastest lane) opens the window at its header; a lane is accepted iff its
  header reaches its FIFO output within [-(L-1), W+2-L] cycles of lane 0's,
  with L = 3 (FIFO write-to-valid latency), i.e. [-2, +54] for W=55. Late ->
  that packet's lane is dropped (junk in its slot, packet still emitted,
  MISSING_FRAME + BAD_FRAME_LENGTH + BAD_TVALID; BAD_FRAME_LENGTH pulses twice).
  Early by more than 2 -> the lane is dropped on every packet, permanently (a
  flushed lane has nothing queued to hold its next header). Back-to-back
  packets need 1 idle cycle, not 2. FIFO occupancy: 135/512 at W=250 in sim,
  213/512 at W=200 on the crate; align FIFO writes are gated by almost_full
  with no error flag (silent loss if it ever fills). The hardware never
  compares header timestamps: every stage's TIMESTAMP is a local packet counter
  (x frames_per_packet) reset with the module, so cross-board alignment rests
  on the common sync plus window << packet period; verify with the
  FRAME_NUMBER_CAPTURE deltas after every sync.
- **CB2 window is a software value**: RTL default 100 (`DEFAULT_CONTROL_BYTES`
  byte 2), pychfpga forced 55 for years; crate skew survey found 43-56 cycles,
  so the tail dropped ~1% of packets on the slowest board pairs at 55 and zero
  at >= 60. pychfpga now programs 100 (CB3: 110). The same default bytes encode
  ignore_lane = 0x1032 (lanes 1,4,5,12) and a bogus lane map; only pychfpga's
  writes make the module usable.
- **DELAY_CAPTURE protocol**: set LANE_MONITOR_SEL first, then pulse
  LANE_MONITOR_RESET (which also clears the stickies and counters), read after
  > 10 us; value = header skew + 1; SEL=0 returns a different register; a lane
  earlier than lane 0 reads about period + skew. PACKET_ERROR_CTR is 16-bit
  and saturates within a second above ~7% error rate.
- **Per-lane output strobes** (fixed in the working tree, Sept 2026):
  `bct_engine`, `chfpga.vhd` (GPU links, ct_prober, correlator feed) and
  `ct_prober` carry one TVALID/TLAST per lane (vector index = lane number;
  lane 0 at the MSBs of the packed data word). The 2017 design did this
  (7ea1889f); 270a1b6a (2025-07-02) collapsed the engine output to lane 0's
  strobe while the GPU path was disconnected, and 037447ed (2026-08-11) fanned
  that single strobe out to the 10G links. Effect on shuffle128/256/512 (any
  mode with CROSSBAR3 bin selectors active): lane k was sent with k x
  words-per-bin copies of header word 0 in front (8 per lane in shuffle256, 16
  in shuffle512) and lost its last k x words-per-bin words. Bypass modes
  (shuffle16, chord16, chan*, corr*) and level-1 builds were unaffected. The
  stagger itself is by design: bin selector k starts its packet only when its
  first selected bin (position k, spacing 8) is complete.
- **shuffle_bin_sel trailer pollution** (fixed in the working tree): bin
  selectors wrote all sublane data FIFOs but read only first_lane..last_lane;
  in shuffle256 CB2 reads 2 of 4 sublanes per output, the other two FIFOs
  overflowed and their stale heads were OR-ed into the packet-flags word at
  end_of_packet, making the trailer data-dependent (0x4FF with bit 31 set, or
  0x55555000 under the funcgen pattern). CB3 read that bit 31 as a CRC error on
  every lane and its PACKET_ERROR_CTR saturated. `sublane_active`, derived from
  FIRST_LANE/LAST_LANE, now gates the writes and masks the OR; shuffle512 (0,3)
  and CB3 (0,7) are unchanged. pychfpga's `sublane_mask` on FIFO_OVERFLOW is now
  unnecessary.
- **ct_prober arming** (fixed): bursts start only on a packet's first word
  (`sel_tfirst`), removing the 1-in-30 one-word-shifted capture.
- **Flags (trailer) word of an N-input bin_sel**: bits 0..N-1 = per remapped
  input lane any-error; N+0 missing/short (tvalid=0 at the trailer), N+1 too
  long, N+2 "CRC" = bit 31 of the incoming trailer, N+3 FIFO overflow sticky;
  N+4..31 = upstream trailer << (N+4), zeroed for a lane that had an error.
  Masks: CB2 0x00070000, CB3 0x70000700. In the GPU packet bits 12-27 are CB2's
  per-input-lane bits and 28-30 CB2's summary. CB1 (`chan_bin_sel`) writes an
  all-zero trailer and has no missing/bad-lane status registers, so CB1 aligner
  drops are invisible everywhere downstream.
- All 18 legacy corner-turn testbenches reference removed ports
  (`sof_window_start`, `frame_clk_sel`, `CMD_DAT`) and do not compile;
  `align32_skew_testbench` and `chan_bin_sel_flags_testbench` (Dec 2026;
  configures chan_bin_sel over BSB with tb_package, IP from the ICE
  gen/synth wrappers, stubs the never-elaborated UltraScale+ FIFO) are the
  working ones.
- Side finding, not acted on: `xglink_array` hard-codes `EXAMPLE_SIMULATION => 1`
  and `SIM => TRUE` into the synthesized `xglink_core`, so the RX startup FSM
  skips the equalizer adaptation wait in hardware.

## Correlator (UCORR44 / UCMAC44_ARRAY, Nov 2026 investigation)

- **ICE corr16 bank aliasing** (fixed in d960bb01, bench-validated): UCMAC44_ARRAY put
  the accumulation/readout bank bit at RAM address bit 11 while sizing the XPM
  RAM as `2*NPROD` words. ICE corr16 has NPROD=512 (1024-word RAM), so bits
  11:10 were dropped and both banks shared the same 512 words: the readout read
  the accumulator restarting after the bank switch (bin k = f*|x|^2, f = frame
  at which bin k was read, independent of N), and the READOUT_BIN word
  self-accumulated after the readout finished (the only bin scaling with N).
  Every UCORR44 ICE corr16 bitstream had it; the build logs show
  `[XPM_MEMORY 30-16]/[30-19] addressable range exceeds the memory size`. The
  bank bit now sits at bit `width(NPROD)` and the RAM holds `2**(width+1)`
  words: same BRAM count, and bit-identical for NPROD=2048 (CRS corr8/32/64,
  the only other UCORR44 users). `no_accum=1` hides the bug. Treat any
  `XPM_MEMORY 30-16/30-19` synthesis warning as an error.
- After the fix the READOUT_BIN (bin 0 of each core) carries no valid data by
  design (its read slot is stolen for the readout); hosts must mask it.
- ICE readout timing: a 690-byte packet (10 + 136*5) exceeds the 512-clock
  frame, so a core captures at most one bin every 2 frames, and core 1 starts
  only after core 0 has finished (daisy chain). A full two-core readout takes
  >= 2048 frames at line rate (~3100-3300 at the bench's output rate), so
  integration periods below ~4096 overrun.
- **Saturation flags** (Nov 2026): pychfpga's UCorrPacketProcessor (and legacy
  CORR.py) count bit 37 (real, byte-4 mask 0x20) and bit 36 (imag, 0x10) of each
  5-byte product as accumulator saturation. Until Nov 2026 vb/hirax packed
  `resize(ram_dout, 40)`, so those bits were always 0 and the host sat counts
  were always zero; `pack_product()` now sets them (fixed in the working tree,
  the flag half of jfc/dev 16a1ec57 only, one bin per packet unchanged). The
  accumulator itself is correct: overflow clamps each part to
  +2^17-1 / -2^17 and the clamp value is sticky until the next integration (a
  part that lands exactly on a clamp value also sticks and counts as
  saturated). The rest of 16a1ec57, 8-bin AXIS aggregation, needs pychfpga
  jfc/dev's decoder (it accepts 1-8 records per datagram) and, on ICE, jumbo
  frames (8 x 690 B); its BINS_PER_FRAME_LOG2 generic is not plumbed above
  UCORR44.
  `ucmac44_sat_testbench` (`run_ucmac44_sat.sh [-s source]`) checks values and
  flags against a reference model; `ucmac44_product_table_testbench` checked all
  65536 (A, B) products: swap=0 gives A*conj(B), swap=1 conj(A)*B, exactly as
  documented, with and without accumulation.
- xsim 2022.2 leaves a port undriven ('U') when its actual is a function call
  (`port => f`); drive it from a signal. In UCMAC44 a 'U' swap silently selects
  the wrong conjugation branches.
- Not fixed: STREAM_ID = (corr_id + CORR_NUMBER)<<11
  | bin collides across boards when corr_id = slot-1 (core 1 of slot k equals
  core 0 of slot k+1).
- Testbenches (xsim, VHDL-2008 external names): `ucorr44_ice_readout_testbench`
  (`run_ucorr44_ice_readout.sh`; one core, decodes packets and checks N|x|^2 and
  the aliasing model, ends with RESULT: PASS/FAIL; RAM_AW defaults to the fixed
  RTL's 10, use 12 for pre-fix RTL; NCHAN=4 gives a reduced model ~15x faster
  than NCHAN=16, which runs ~1 frame/s) and
  `ucorr44_ice_array_testbench` (`run_ucorr44_ice_array.sh`; two cores, output
  FIFO back-pressure; `-e` prints the elaborated generics). xsim 2022.2 does
  not evaluate XPM's per-access out-of-range assertion, does not support
  external names for constants, and needs `glbl` for xpm_cdc. Run parallel
  elaborations in separate build directories.

## Scaler gain banks (Nov 2026 investigation, nothing fixed)

- scaler.vhd holds two coefficient banks; the active one, `current_gain_bank`,
  addresses the RAM's MSB. It loads from `next_gain_bank` (control byte 1
  bit 4) at every input-frame TLAST, either unconditionally
  (`synchronize_gain_bank_switch`=0, the default) or only when the scaler's
  local `frame_ctr` *equals* control bytes 6-9. `frame_ctr` resets with the
  channelizer, not with the global timestamp; a target already in the past
  never fires until the 32-bit counter wraps (~3 h).
- The active bank is visible in three places: (1) STATUS byte 0 bit 6
  (`CURRENT_GAIN_BANK`, a live register); (2) TUSER bit 2 on each frame's last
  output word, which reaches the prober raw-data header as byte 3 bit 5
  (SERIAL_FLAGS bit 1) for scaler-source captures (ADC-source captures carry
  0), and, on bitstreams built before the Dec 2026 data-flags fix, the CT
  data-flags block as the mislabeled "SCALER_HIGH" bit (see the Corner turn
  section); (3) nowhere else (correlator, CT packets and GPU packets carry
  no bank after the fix). Exporting it to the X-engine would need a packet
  format change; CHORD/CRS switch banks on a schedule instead (uct_engine
  and UCAP carry no TUSER at all).
- The TUSER bank flag is off by one frame at a switch: the bank updates at the
  input TLAST of frame N, so frame N's output TLAST (a few pipeline clocks
  later) already reports the new bank, though all of frame N used the old one
  (the scaler.vhd "Todo: make sure the gain flag is synchronized").

## 1 GbE UDP MAC: ARP-triggered transmit slips (Dec 2026)

- ICE (SGMII) and KC705 (GMII) builds send control replies and capture/correlator
  data through the FPGA's own MAC (`hdl/data_links/1G_UDP_MAC/udp_mac_tx.vhd`):
  a byte FIFO (TLAST in bit 8) plus a frame FIFO (length + 2-bit port, written
  on the TLAST byte); the back end reads one frame word, sends the headers, then
  reads exactly `length` bytes. CRS/ZCU111 (`BSB_INTERFACE = AXIS`) hand control
  and capture streams to the Zynq ARM, whose Linux stack answers ARP; the
  CGE/XGE data links are TX-only. Only ICE/KC705 are affected.
- **Bug** (verified on crate 012 by frost, 2026-12-04; reproduced in xsim):
  STDBY and INTERFRAME read a frame word without checking `send_arp`, and
  PREAMBLE count 7 diverted to the ARP reply, dropping that word. Its payload
  stayed in the byte FIFO, so every later frame went out with its own length and
  port but shifted bytes (control replies full of `cf41..` correlator headers,
  no sticky flag, reg19 clean) until a UDP stack reset. Window: ~9 clocks at
  every frame start (simulation: 27 of 2617 ARP offsets with idle gaps, i.e.
  9 per frame; ~0.18 % at corr16's 24 400 frames/s vs 0.21 % per ARP request
  measured), the whole frame time when another frame is queued. A second ARP
  during an ARP reply was also dropped (TX_ARP cleared `send_arp` every clock).
  Separately, the reset branch did not clear the FIFO read enables, so a UDP
  stack reset during a payload left `tx_fifo_rd_en` high and the FIFOs slipped
  again right after the recovery (reproduced in xsim).
- **Fix** (Dec 2026; first committed builds `chfpga_ice_ct_2026_12_07.bit` and
  `chfpga_ice_corr16_2026_12_07.bit`, not yet ARP-storm tested on the bench): the ARP vs
  frame decision is taken before any frame word is read (STDBY and end of
  INTERFRAME; ARP first, at most one between two frames), latched in
  `tx_is_arp` and used at PREAMBLE count 7; the `arp_request` edge detector sits
  after the state machine so a request arriving on a decision clock is kept;
  reset clears both read enables. Latency: none added; a data frame can wait one
  ARP reply (~0.7 us) when they coincide.
- **Testbench** `udp_mac_tx_arp_testbench` (`run_udp_mac_tx_arp.sh [-p REV]`;
  untracked until reviewed): drives udp_mac_tx with corr16-like frames, sweeps
  one ARP request over every clock offset (queued and spaced traffic, double
  ARP), decodes the GMII output (preamble, Eth/IP/UDP, ARP fields, FCS) and
  checks every payload, plus a mid-payload reset case. `-p REV` runs every case
  against a pre-fix udp_mac_tx and must fail. Monitors (TLAST check, counters,
  a status register) were prototyped and deliberately left out to keep the fix
  minimal; the TLAST check is the piece worth adding if silent slips ever
  recur from another cause.

## Channelizer capture probe (prober.vhd, Dec 2026)

- Each capture burst is `burst_length + 1` consecutive frames of the selected
  source, sent as one packet per frame (10-byte header + 512 words = 2058 B,
  frame index in STREAM_ID(15:12), the burst's first-frame timestamp) through
  bsb_master and the 1 GbE MAC. Capture slots: frame 0 of each primary period
  and every 2^(sub_period+1) frames after it.
- **Burst start on a frame boundary** (fixed Dec 2026): the slot test
  (`is_first_frame_of_burst`) is true on every word of a slot frame, so a burst
  could start mid-frame when the previous readout's acknowledge arrived late, or
  right after a soft reset (released at an arbitrary word). The first packet was
  then short (1062 B after every reset on SN030), and when the acknowledge
  landed on a TLAST word the burst lost a frame count and later sent a
  full-length packet labelled frame 0 that carried another frame. `src_tfirst`
  (the next valid word starts a frame; cleared on reset and on a source change)
  now gates the burst start and the overrun test, as `sel_tfirst` does in
  ct_prober (3805c945).
- **Empty trailing packet** (fixed Dec 2026): after the last frame's TLAST the
  readout went back to SEND_HEADER and, its 2-bit `burst_ctr` having wrapped,
  sent a 10-byte header with no data and no TLAST, which bsb_master closed after
  its 256-cycle timeout with a 0x55 byte: an 11-byte stray packet after every
  burst (5 packets per 4-frame burst). The read-side `burst_ctr` is now 3 bits
  (frame index and flags use its 2 LSBs), and SEND_HEADER ends the burst and
  acknowledges the readout when a frame has been sent and the data FIFO is
  empty, as ct_prober does. ct_prober's read counter has the same 2-bit width
  but cannot reach a 4-packet burst (FIFO size), so it was left alone.
- **Skipped slots** (Dec 2026): a slot that comes while no burst is being
  captured but the previous readout is unfinished is skipped and sets the sticky
  `overrun` (STATUS byte 0 bit 1). STATUS bytes 1-2 (big-endian) now hold
  `skip_count`, one per skipped slot (that branch runs only on a slot frame's
  first word since the burst-start fix), saturating at 0xFFFF, cleared with
  `overrun` by soft reset. Slots that land inside a burst being captured are not
  counted. It is an in_clk counter read without resynchronization, so the host
  must read it twice. Older bitstreams have one STATUS byte. STATUS byte 0
  bits 7:6 are not driven ('U' in simulation).
- **Testbench** `prober_burst_testbench` (`run_prober_burst.sh [-p REV]`;
  untracked until reviewed): prober + bsb_master with one probe, frames whose
  words carry frame and word numbers, configured over BSB; checks every packet
  (2058 B, one whole frame, frame indices in order, data frame = header
  timestamp + frame index) after a soft reset, with the readout acknowledge
  delayed into a slot frame (mid-frame and on its TLAST) and for 1-4 frame
  bursts; an 11-byte stray (empty header + 0x55) fails every case. The `skips`
  case (CHECK_SKIPS, period 136, sub_period 5) compares `skip_count` with a
  model at every slot, reads STATUS bytes 0-2 over BSB and checks the soft-reset
  clear; bsb_regs sends its dummy reply byte as the last command byte is taken,
  so collect replies in a separate process. Holding the bsb_master handshake inside a packet for more than its
  256-cycle timeout makes bsb_master cut the packet, so test stalls must sit at
  a packet boundary.

## Frame-time capture (gpio.vhd, Dec 2026)

- pychfpga's `capture_frame_time_async` writes core register 12 bit 28
  (`manual_event_sample_trig`, a bsb_clk = clk125 flop) 0 then 1 and polls
  register 14 bit 30 (`event_sample_done`); `event_capture_blk` runs on
  `event_ctr_clk` = chan_clk(0), the 200 MHz ADC word clock, and arms a capture
  of the frame counter and IRIG-B time on the next frame boundary.
- **Missed captures** (fixed Dec 2026): the trigger bit fed `event_proc`
  unsynchronized (the edge detector, its `_dly` flop and the done clear). The
  ADC clock groups are asynchronous in the constraints, so the path was untimed;
  in the routed 12-04 ice_ct the `_dly` flop and the arm logic saw it ~0.5 ns
  apart (report_cdc CDC-1), and a write landing in that window lost the edge.
  On crate 012 some boards missed ~20 % of single attempts and others never,
  stable per board and bitstream: consistent with clk125 and the ADC clock
  being frequency-locked, so a write can land at only 5 phases of the 40 ns
  common period. `man_trig_cdc1` (xpm_cdc_single, like `man_trig_cdc0` in the
  refclk capture) now synchronizes the trigger; the arm and the done clear see
  it ~4 chan_clk cycles later, and the capture is still the first frame after
  the arm.
- Still unsynchronized, harmless: `event_sample_done` is read into register 14
  without a synchronizer (its async_reg attribute sits on the source flop), so
  one poll can read a stale value; the host polls again.

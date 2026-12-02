.. title:: ucorr44_array

*************************************************************************
:entity:`UCORR44_ARRAY` (*UCORR44_ARRAY.vhd*): (4+4) bit Correlator Array
*************************************************************************

.. parse:: hdl/corr/UCORR44_ARRAY.vhd

.. default-role:: vhdl:entity

Entity documentation
--------------------

.. autoentity:: UCORR44_ARRAY

Parameters
----------

- **PLATFORM_TYPE:** FPGA platform type (``platform_type_enum``), passed to each :entity:`UCORR44` instance and to the output FIFO to select the appropriate hard-macro primitives.
- **NCORR:** Number of :entity:`UCORR44` correlator cores instantiated in the array (default 1).
- **NCHAN:** Number of antenna channels to correlate per core (default 8). Each core computes ``NCHAN × (NCHAN+1) / 2`` unique complex products.
- **NBINS_PER_CORR:** Number of frequency bins processed by each correlator before decimation (default 2048).
- **BIN_DECIMATION_FACTOR:** Only 1 out of every ``BIN_DECIMATION_FACTOR`` consecutive bins is correlated, reducing resource usage when the full bin rate is not needed (default 1, no decimation).
- **N_BITS_PER_BIN:** Bit width of each complex sample: 8 (4-bit real + 4-bit imaginary, the default) or 16 (8 + 8 bits). With 16 the cores use ``UCMAC88_ARRAY`` (exact products, wider sums); this needs one clock for each bin (``NCHAN`` samples of a bin on one clock).
- **CROSS_BITS**, **AUTO_BITS:** With ``N_BITS_PER_BIN`` = 16: the bits of each part of the sum of a cross-product, and of the sum of an autocorrelation (defaults 24 and 30; corr8 uses 22 and 26).
- **URAM_TOTAL:** UltraRAMs for all the correlators (default 64). The other memories of the accumulators are block RAMs.
- **GAIN_SWITCH_SUPPORT:** ``TRUE`` if ``integ_last_frame`` is connected to the scalers. It is reported in the status bytes only (default ``FALSE``).
- **PARALLEL_READOUT:** ``TRUE``: the correlators are read at the same time and send their result records in turn. ``FALSE`` (default): the daisy chain, one correlator after the other.
- **SOFT_NINTEG:** Power-on default integration period in input frames (default 8192). Overridable at run time via the BSB control interface.
- **SOFT_AUTOCORR_ONLY:** Power-on default for the autocorrelation-only mode (default ``FALSE``).
- **READOUT_BINS:** Array of ``NCORR`` integers specifying, for each correlator, which frequency bin within each decimation block is sacrificed to the readout cycle (default 0 for all cores).
- **INPUT_WIDTH:** Total width of the input data bus in bits (default 256). The bus is divided into ``NCORR`` equal sections, with correlator 0 in the most-significant bits.

Interface
---------

Data input
~~~~~~~~~~

- ``s_axis_data_tdata``: ``INPUT_WIDTH``-bit non-blocking AXI4-Stream input. Data is arranged MSB-first as ``(Corr0,Chan0), (Corr0,Chan1), …, (CorrN−1, ChanM−1)``. Each channel sample has ``N_BITS_PER_BIN`` bits, with the real part in the upper half and the imaginary part in the lower half.
- ``s_axis_data_tvalid``, ``s_axis_data_tlast``: AXI4-Stream valid and last flags; ``tlast`` marks the last word of each input frame.
- ``integ_last_frame``: Output, '1' while the frame in the correlators is the last frame of an integration, if ``gain_switch_enable`` (control byte 3 bit 5) is set. A scaler that waits for it changes its gain bank at the end of its frame (see the page of the scaler). This is correct only if the delay from the input of the scalers to the correlators and back is less than one frame.
- ``clk``: Clock for input data and correlator logic.
- ``rst``: Synchronous reset.

Data output
~~~~~~~~~~~

- ``m_axis_data_tdata``: 8-bit blocking AXI4-Stream carrying byte-serialized integrated-product frames (header + data) from all ``NCORR`` correlators in a single stream: one correlator after the other (the daisy chain), or one record of each in turn (``PARALLEL_READOUT``).
- ``m_axis_data_tvalid``, ``m_axis_data_tlast``, ``m_axis_data_tready``: AXI4-Stream handshake signals.
- ``out_clk``: Clock for the output stream. An asynchronous FIFO bridges ``clk`` and ``out_clk``.

Control (BSB)
~~~~~~~~~~~~~

- ``s_axis_bsb_tdata/tvalid/tlast/tready``: BSB (byte-stream bus) control command input shared by all correlators.
- ``m_axis_bsb_tdata/tvalid/tlast/tready``: BSB reply output.
- ``bsb_clk``: Clock for the BSB control interface.
- ``bsb_rst``: Reset for the BSB control interface.

Implementation details
----------------------

Architecture
~~~~~~~~~~~~

The array instantiates ``NCORR`` :entity:`UCORR44` cores and one :entity:`generic_fifo` output FIFO. The incoming wide data bus is split and pipelined into per-correlator streams. The readout outputs of all cores are daisy-chained: the output of core *i* is fed as the cascade input of core *i* - 1, so data flows through the chain and exits from core 0 into the shared output FIFO. A :entity:`bsb_regs` instance exposes control and status registers for the entire array.

With ``PARALLEL_READOUT`` there is no chain. Each core takes its record of a bin at the same time as the others, and sends it when it has the grant. One grant is for one record; the grants go to the cores in turn, when the output FIFO has room for a record. An output frame has 8 records (with 4 cores: 2 bins of each core). With 4 cores a readout takes one quarter of the frames that the chain needs, so the integration period can be shorter (5,120 frames for corr8).

Registers of the gain switch and of the (8+8)-bit correlator
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~

The array has 23 status bytes (6 before these functions). A host can tell the two: firmware with 6 status bytes uses only 3 bits of their address.

- Control byte 3 bit 5, ``gain_switch_enable``: '1' (the value after a reset) lets ``integ_last_frame`` go to the scalers.
- Status byte 0 bit 4: ``PARALLEL_READOUT``.
- Status byte 5 bit 4: ``GAIN_SWITCH_SUPPORT``. Bits 7:5 are 0.
- Status bytes 6 to 11: the timestamp of the first frame of the integration in progress (the timestamp of its result records).
- Status bytes 12 to 19: 0.
- Status bytes 20 and 21: ``CROSS_BITS`` and ``AUTO_BITS`` with ``N_BITS_PER_BIN`` = 16, or 0 (the correlator has (4+4)-bit inputs).
- Status byte 22: format of the products in the result records: 1 with ``N_BITS_PER_BIN`` = 16 (see ``UCMAC88_ARRAY``), or 0.

Limits
~~~~~~

- The integration period (control bytes 1 and 2) has no synchronizer: write it only while the correlators are in reset.
- A reset does not clear a result record that is not fully sent: its last bytes go out after the restart, in front of the first record.
- With ``PARALLEL_READOUT``, the logic that gives the grants is reset by ``rst`` only. After a user reset alone (control byte 0 bit 7) no record is sent until ``rst``: use the two resets together.

Clocking
~~~~~~~~

Input data and correlator logic run on ``clk``. Integrated-product output runs on ``out_clk``. The asynchronous output FIFO bridges the two clock domains. The BSB interface runs on ``bsb_clk``. Software-controlled reset signals are re-synchronized to ``clk`` using XPM CDC cells.

Principle of operations
~~~~~~~~~~~~~~~~~~~~~~~~

On each input clock the wide input bus is split and de-multiplexed into ``NCORR`` streams of ``NCHAN_PER_CLK`` channels each. Each stream is passed to a :entity:`UCORR44` core, which assembles full-bin snapshots and computes all correlation products across the integration period. At the end of each integration period the captured products are serialized to 8-bit words and streamed through the daisy chain to the output FIFO, where they can be consumed by the downstream control link running on ``out_clk``.


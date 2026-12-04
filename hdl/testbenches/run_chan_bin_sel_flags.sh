#!/usr/bin/env bash
# Compile and run the chan_bin_sel data-flags testbench with xsim (Vivado 2022.2).
#
# Usage: hdl/testbenches/run_chan_bin_sel_flags.sh [-p REV] [-d build_dir] [GENERIC=value ...]
#
# Without GENERIC arguments, runs the three standard cases (CROSSBAR1 as pychfpga sets it up):
#   s256  shuffle256: 64 bins, spacing 16, offsets 8/15 alternating (both word halves,
#         includes bin 1023), data flags not combined, 2 frames per packet
#   s16e  shuffle16: 128 bins, spacing 8, offset 2 (even half), combined, 1 frame per packet
#   s16o  shuffle16: 128 bins, spacing 8, offset 7 (odd half, includes bin 1023), combined,
#         2 frames per packet
# GENERIC=value arguments run a single case with those testbench generics instead
# (NBINS SPACING OFFSET ALT_OFFSET COMBINE FPP NPACKETS QUIET_PACKETS VALID_PERIOD).
#
#   -p REV  Pre-fix control: take hdl/chfpga_package.vhd and hdl/ct/chan_bin_sel.vhd from git
#           revision REV and use the pre-fix chan.vhd assignment
#           out_dat_tuser <= fifo_out_tuser(3 downto 0). Every case is then expected to FAIL.
#   -d DIR  Build directory (default <repo>/temp/chan_bin_sel_flags[_prefix]; temp/ is git-ignored).
#
# Exit status is nonzero unless every case prints "RESULT: PASS" (with -p: unless every case
# prints "RESULT: FAIL"). Logs: <build_dir>/xsim_<case>.log.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
VIVADO_SETTINGS=${VIVADO_SETTINGS:-/tools/Xilinx/Vivado/2022.2/settings64.sh}
PREFIX_REV=""
BUILD=""
while getopts "p:d:" opt; do
    case $opt in
        p) PREFIX_REV=$OPTARG ;;
        d) BUILD=$OPTARG ;;
        *) sed -n '2,24p' "$0"; exit 2 ;;
    esac
done
shift $((OPTIND - 1))
BUILD=${BUILD:-$REPO/temp/chan_bin_sel_flags${PREFIX_REV:+_prefix}}

mkdir -p "$BUILD/src"
cd "$BUILD"
# shellcheck disable=SC1090
source "$VIVADO_SETTINGS" > /dev/null

if [ -n "$PREFIX_REV" ]; then
    git -C "$REPO" show "$PREFIX_REV:hdl/chfpga_package.vhd" > src/chfpga_package.vhd
    git -C "$REPO" show "$PREFIX_REV:hdl/ct/chan_bin_sel.vhd" > src/chan_bin_sel.vhd
    PKG=src/chfpga_package.vhd
    BINSEL=src/chan_bin_sel.vhd
    SHIM_ASSIGN="chan_tuser <= scaler_tuser(3 downto 0); -- pre-fix chan.vhd: fifo_out_tuser(3 downto 0)"
else
    PKG=$REPO/hdl/chfpga_package.vhd
    BINSEL=$REPO/hdl/ct/chan_bin_sel.vhd
    SHIM_ASSIGN="chan_tuser <= chan_out_tuser(scaler_tuser, 2, 2); -- chan.vhd on ICE: FFT_TUSER_BITS_PER_WORD=2, 2 bins per word"
fi

# chan.vhd out_dat_tuser assignment, and a stub for the UltraScale+ data FIFO that chan_bin_sel
# instantiates in a generate branch the ICE (KINTEX7) platform never elaborates.
cat > src/support.vhd <<EOF
library ieee;
use ieee.std_logic_1164.all;
use work.chfpga_package.all;
entity chan_out_tuser_shim is
	port (scaler_tuser: in std_logic_vector(4 downto 0); chan_tuser: out std_logic_vector(3 downto 0));
end entity;
architecture a of chan_out_tuser_shim is
begin
	$SHIM_ASSIGN
end architecture;

library ieee;
use ieee.std_logic_1164.all;
entity chdist_data_embed_fifo_up is
	port (
		srst, clk, wr_en, rd_en: in std_logic;
		din: in std_logic_vector(35 downto 0);
		dout: out std_logic_vector(35 downto 0);
		full, valid, empty, overflow: out std_logic
	);
end entity;
architecture stub of chdist_data_embed_fifo_up is
begin
	assert false report "chdist_data_embed_fifo_up stub elaborated" severity failure;
end architecture;
EOF

IP=$REPO/hdl/platforms/ice/ip_cores
xvhdl -2008 --work work \
    "$PKG" \
    "$REPO/hdl/testbenches/tb_package.vhd" \
    "$REPO/hdl/bsb/bsb_regs.vhd" \
    "$IP/MASK_RAM/gen/synth/MASK_RAM.vhd" \
    "$IP/CHDIST_DATA_EMBED_FIFO/gen/synth/CHDIST_DATA_EMBED_FIFO.vhd" \
    "$IP/CHDIST_SCALER_FLAGS_FIFO/gen/synth/CHDIST_SCALER_FLAGS_FIFO.vhd" \
    "$IP/CHDIST_FRAME_FIFO/gen/synth/CHDIST_FRAME_FIFO.vhd" \
    src/support.vhd \
    "$BINSEL" \
    "$REPO/hdl/testbenches/chan_bin_sel_flags_testbench.vhd" > xvhdl.log ||
    { grep -E 'ERROR' xvhdl.log; exit 1; }

if [ $# -gt 0 ]; then
    CASES=("custom $*")
else
    CASES=(
        "s256 NBINS=64 SPACING=16 OFFSET=8 ALT_OFFSET=15 COMBINE=0 FPP=2"
        "s16e NBINS=128 SPACING=8 OFFSET=2 ALT_OFFSET=-1 COMBINE=1 FPP=1"
        "s16o NBINS=128 SPACING=8 OFFSET=7 ALT_OFFSET=-1 COMBINE=1 FPP=2"
    )
fi

status=0
for c in "${CASES[@]}"; do
    read -r name generics <<< "$c"
    gargs=()
    for g in $generics; do gargs+=(-generic_top "$g"); done
    xelab -debug typical --timescale 1ns/1ps \
        -L fifo_generator_v13_2_7 -L blk_mem_gen_v8_4_5 -L unisim \
        "${gargs[@]}" work.chan_bin_sel_flags_testbench -s "tb_$name" > "xelab_$name.log" ||
        { grep -E 'ERROR' "xelab_$name.log"; exit 1; }
    xsim "tb_$name" -R --onfinish quit --log "xsim_$name.log" > /dev/null
    summary=$(grep -o 'SUMMARY:.*' "xsim_$name.log" | head -1 || true)
    if grep -q 'RESULT: PASS' "xsim_$name.log"; then result=PASS; else result=FAIL; fi
    echo "$name: $result  ${summary#SUMMARY: }"
    if [ -n "$PREFIX_REV" ]; then
        [ "$result" = FAIL ] || status=1
    else
        [ "$result" = PASS ] || status=1
    fi
done
exit $status

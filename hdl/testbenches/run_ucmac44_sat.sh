#!/usr/bin/env bash
# Compile and run the UCMAC44_ARRAY accumulator/saturation testbench with xsim (Vivado 2022.2).
#
# Usage:
#   hdl/testbenches/run_ucmac44_sat.sh [-s ucmac_source.vhd] [-d build_dir] [GENERIC=value ...]
#
#   -s   UCMAC44_ARRAY source to test (default: hdl/corr/UCMAC44_ARRAY.vhd)
#   GENERIC=value  testbench generics: NCMAC NPROD N_INTEG N_INTEGS EXPECT_FLAGS
#
# Runs in about a minute. Build directory defaults to <repo>/temp/ucmac44_sat (git-ignored).
# Mismatch details: <build_dir>/ucmac44_sat_n<N>.txt. Exit status is nonzero unless the
# simulator log contains "RESULT: PASS".
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
VIVADO_SETTINGS=${VIVADO_SETTINGS:-/tools/Xilinx/Vivado/2022.2/settings64.sh}
UCMAC=$REPO/hdl/corr/UCMAC44_ARRAY.vhd
BUILD=""
while getopts "s:d:" opt; do
    case $opt in
        s) UCMAC=$(readlink -f "$OPTARG") ;;
        d) BUILD=$OPTARG ;;
        *) exit 2 ;;
    esac
done
shift $((OPTIND - 1))
BUILD=${BUILD:-$REPO/temp/ucmac44_sat}
GEN=()
for g in "$@"; do
    GEN+=(-generic_top "$g")
done

mkdir -p "$BUILD"
cd "$BUILD"
# shellcheck disable=SC1090
source "$VIVADO_SETTINGS" >/dev/null
xvhdl -2008 --work work \
    "$REPO/hdl/chfpga_package.vhd" \
    "$UCMAC" \
    "$REPO/hdl/testbenches/ucmac44_sat_testbench.vhd" > xvhdl.log
xelab -debug off -O3 --timescale 1ns/1ps --relax --ignore_assertions "${GEN[@]}" \
    -L xpm -L unisim work.ucmac44_sat_testbench -s ucmac44_sat > xelab.log
xsim ucmac44_sat -R --onfinish quit --log xsim.log > /dev/null
grep 'RESULT:' xsim.log
grep '^SUMMARY' ucmac44_sat_n*.txt
grep -q 'RESULT: PASS' xsim.log

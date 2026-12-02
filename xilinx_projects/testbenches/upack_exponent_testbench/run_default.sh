#!/bin/bash
# Compiles and runs the testbench of the packetizer (upack) with the registers of a reset and no write from the host.
# Needs the Vivado environment (source setenv.sh from the repository root).
#
# Usage: ./run_default.sh [EB=3]
# Prints "UPACK DEFAULT TEST PASSED" on success (about 1 minute). Work files go in ./work_default (not versioned).
set -e
here=$(cd "$(dirname "$0")" && pwd)
hdl=$here/../../../hdl
mkdir -p "$here/work_default" && cd "$here/work_default"
generics=()
for g in "$@"; do generics+=(-generic_top "$g"); done
rm -rf xsim.dir/upack_default_tb  # never run an old snapshot when the compilation fails
xvlog -nolog "$XILINX_VIVADO/data/verilog/src/glbl.v" > /dev/null
xvhdl -2008 -nolog "$hdl/chfpga_package.vhd" "$hdl/bsb/bsb_regs.vhd" "$hdl/bsb/bsb_async_fifo.vhd" "$hdl/ct/upack.vhd" \
	"$hdl/testbenches/upack_default_testbench.vhd" > compile.log 2>&1 \
	|| { grep ERROR compile.log; echo "Failure: compilation error"; exit 1; }
xelab -nolog -L xpm -L unisim work.upack_default_testbench work.glbl -s upack_default_tb "${generics[@]}" > elaborate.log 2>&1 \
	|| { grep ERROR elaborate.log; echo "Failure: elaboration error"; exit 1; }
xsim upack_default_tb -nolog -R | grep -E 'PASSED|Failure|Error|ERROR' | grep -vE 'SLEEP_CHECK|EMPTY_CHECK' | head -5

#!/bin/sh
# Builds the simulation server: sim/build.sh <top module> <output dir> <source files...>
# Extra Verilator options (for example -GMEAS_LOG2=10) go into VERILATOR_FLAGS.
set -e
top=$1; out=$2; shift 2
here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$out"
verilator --cc --exe --build -j 0 -O3 -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
    --x-initial unique --prefix Vtop --top-module "$top" --Mdir "$out" -o simv \
    $VERILATOR_FLAGS "$@" "$here/sim_main.cpp" >"$out/build.log" 2>&1 || { cat "$out/build.log"; exit 1; }

#!/bin/sh
# Pre-layout area and critical path of each block with yosys/abc. usage: LIB=cells.lib syn/run.sh [module ...]
# Sub-blocks listed in KEEP are mapped on their own and counted by syn/report.py.
set -e
: "${LIB:?set LIB to a liberty file}"
out=build/syn; mkdir -p $out
mods=${*:-kvc_bfadd kvc_fifo2 kvc_packer kvc_unpacker kvc_code_reader kvc_wht kvc_encoder kvc_decoder kvc_bias}
one() {
  m=$1; src="rtl/kvc_pkg.sv rtl/$m.sv"; keep=
  case $m in
    kvc_encoder) src="$src rtl/kvc_max.sv"; keep="rtl/kvc_wht.sv" ;;
    kvc_decoder) keep="rtl/kvc_wht.sv" ;;
    kvc_code_reader)         keep="rtl/kvc_unpacker.sv" ;;
    kvc_bias)                keep="rtl/kvc_bfadd.sv rtl/kvc_ram.sv" ;;
    kvc_fifo2)               par="chparam -set W 537 kvc_fifo2;" ;;
  esac
  lib=; [ -n "$keep" ] && lib="read_verilog -sv -lib $keep;"
  yosys -q -p "read_verilog -sv $src; $lib $par hierarchy -check -top $m; synth -flatten -top $m; \
    dfflibmap -liberty $LIB; tee -o $out/$m.abc abc -liberty $LIB -script +strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;upsize;dnsize;topo;stime,-p; \
    opt_clean; tee -o $out/$m.stat stat -liberty $LIB" > $out/$m.log 2>&1 || { tail -5 $out/$m.log; exit 1; }
}
for m in $mods; do one $m & done; wait
python3 syn/report.py $out

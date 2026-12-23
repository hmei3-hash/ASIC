#!/bin/bash
# Pre-layout area, delay and energy of one row of the 4.1x codec's decoder matrix, for the full-rate
# (64 products per cycle) and the half-rate decoder (32). The decoder has 128 rows.
#
#   LIB=cells.lib SV2V=sv2v STA=sta [CLOCK_NS=1] soc/syn/decode.sh OUT_DIR
set -eu
: "${LIB:?}" "${STA:?}" "${SV2V:=sv2v}" "${CLOCK_NS:=1}"
here=$(cd "$(dirname "$0")" && pwd); kvm=$(cd "$here/../.." && pwd)
mkdir -p "$1"; out=$(cd "$1" && pwd)
python3 -B "$here/decode_stimulus.py" "$out"
row() { # PRODUCTS
  mkdir -p "$out/dot$1"; cd "$out/dot$1"
  sed "s/K  = 64/K  = $1/" "$kvm/rtl/kvm_dot.sv" > dot.sv
  "$SV2V" "$kvm/rtl/kvm_pkg.sv" dot.sv "$kvm/rtl/kvm_sum.sv" > in.v
  yosys -q -l log -p "read_verilog in.v; synth -flatten -top kvm_dot; dfflibmap -liberty $LIB; \
    abc -liberty $LIB -script +strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;upsize;dnsize;topo;stime,-p; \
    opt_clean -purge; setundef -zero; write_json net.json" > /dev/null 2>&1
  echo "dot$1: $(python3 -B "$here/buffer.py" net.json "$LIB" "$STA")"
  for i in 0 1 2 3; do
    python3 -B "$here/power.py" net.json "$LIB" "$out/dot$1_$i.json" "$STA" "$CLOCK_NS" > "$out/dot$1_$i.pow"
    echo "dot$1 row $i: $(awk -v t="$CLOCK_NS" '/^Total/ {printf "%.1f pJ per cycle", $5 * t * 1000}' "$out/dot$1_$i.pow")"
  done
}
row 64 & row 32 & wait

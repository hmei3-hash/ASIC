#!/bin/bash
# Pre-layout area, delay and energy of the attention engine and of the conventional design it
# replaces: the codec's decompressor followed by BF16 lanes (baseline/kvb_lanes.sv).
#
#   LIB=cells.lib SV2V=sv2v [STA=sta CLOCK_NS=1] soc/syn/run.sh OUT_DIR
#
# Lanes are mapped for one query; a unit has four. kva_vsum (4.1x format) shares its input and read-out
# between queries, so it is mapped for one and for two; four cost vsum1 + 3 * (vsum2 - vsum1).
# Needs yosys, python3 with numpy, cc.
set -eu
: "${LIB:?}" "${SV2V:=sv2v}" "${CLOCK_NS:=1}"
here=$(cd "$(dirname "$0")" && pwd); rtl=$here/../rtl; codec=$(cd "$here/../.." && pwd)
mkdir -p "$1"; out=$(cd "$1" && pwd)
sed 's/QUERIES = 4;/QUERIES = 1;/' "$rtl/kva_pkg.sv" > "$out/pkg1.sv"
sed 's/rd_row\]/0]/' "$rtl/kva_accum.sv" > "$out/accum1.sv"
sed 's/QUERIES = 4/QUERIES = 1/; s/rd_row\]/0]/' "$here/baseline/kvb_lanes.sv" > "$out/lanes1.sv"
for q in 1 2; do
  sed "s/QUERIES = 4/QUERIES = $q/; s/RW     = \$clog2(QUERIES)/RW     = 1/" "$rtl/kva_vsum.sv" > "$out/vsum$q.sv"
done

map() { # NAME TOP FILES...
  local n=$1 top=$2; shift 2
  mkdir -p "$out/$n"; cd "$out/$n"
  "$SV2V" "$@" > in.v
  yosys -q -l log -p "read_verilog in.v; synth -noshare -flatten -top $top; dfflibmap -liberty $LIB; \
    abc -liberty $LIB -script +strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;upsize;dnsize;topo;stime,-p; \
    opt_clean -purge; setundef -zero; write_json net.json" > /dev/null 2>&1
  echo "$n: $(python3 -B "$here/buffer.py" net.json "$LIB" ${STA:-})"
}
map score1 kva_score "$out/pkg1.sv" "$rtl/kva_score.sv" &
map accum1 kva_accum "$out/pkg1.sv" "$out/accum1.sv" &
map lanes1 kvb_lanes "$out/lanes1.sv" &
map transform kva_transform "$rtl/kva_pkg.sv" "$rtl/kva_transform.sv" & wait
map decoder kvc_decoder "$codec/rtl/kvc_pkg.sv" "$codec/rtl/kvc_decoder.sv" "$codec/rtl/kvc_wht.sv" &
map bfadd kvc_bfadd "$codec/rtl/kvc_pkg.sv" "$codec/rtl/kvc_bfadd.sv" & wait
map vsum1 kva_vsum "$out/vsum1.sv" & map vsum2 kva_vsum "$out/vsum2.sv" & wait

[ -n "${STA:-}" ] || exit 0
python3 -B "$here/stimulus.py" "$out"
energy() { # NETLIST STIMULUS
  python3 "$here/power.py" "$out/$1/net.json" "$LIB" "$out/$2.json" "$STA" "$CLOCK_NS" > "$out/$2.pow"
  echo "$2: $(awk -v t="$CLOCK_NS" '/^Total/ {printf "%.1f pJ per cycle", $5 * t * 1000}' "$out/$2.pow")"
}
energy score1 score_k4 & energy accum1 accum_v2 & energy lanes1 lanes_k4 & wait
energy score1 score_k3 & energy accum1 accum_v3 & energy lanes1 lanes_v2 & wait
energy decoder decoder_k4 & energy decoder decoder_v2 & wait
cp "$out/vsum.json" "$out/vsum_2q.json"
energy vsum1 vsum & energy vsum2 vsum_2q & wait   # two cycles per block

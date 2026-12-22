#!/bin/bash
# Pre-layout area, delay and energy of the attention engine and of the conventional design it
# replaces: the codec's decompressor followed by BF16 lanes (baseline/kvb_lanes.sv).
#
#   LIB=cells.lib KVC=codec_checkout SV2V=sv2v [STA=sta CLOCK_NS=1] syn/run.sh OUT_DIR
#
# Lanes are mapped for one query; a unit has four. Needs yosys, python3 with numpy, cc.
set -eu
: "${LIB:?}" "${KVC:?}" "${SV2V:=sv2v}" "${CLOCK_NS:=1}"
here=$(cd "$(dirname "$0")" && pwd); rtl=$here/../rtl
mkdir -p "$1"; out=$(cd "$1" && pwd); KVC=$(cd "$KVC" && pwd)
sed 's/QUERIES = 4;/QUERIES = 1;/' "$rtl/kva_pkg.sv" > "$out/pkg1.sv"
sed 's/rd_row\]/0]/' "$rtl/kva_accum.sv" > "$out/accum1.sv"
sed 's/QUERIES = 4/QUERIES = 1/; s/rd_row\]/0]/' "$here/baseline/kvb_lanes.sv" > "$out/lanes1.sv"

map() { # NAME TOP FILES...
  local n=$1 top=$2; shift 2
  mkdir -p "$out/$n"; cd "$out/$n"
  "$SV2V" "$@" > in.v
  yosys -q -l log -p "read_verilog in.v; synth -noshare -flatten -top $top; dfflibmap -liberty $LIB; \
    tee -o abc.txt abc -liberty $LIB -script +strash;&get,-n;&dch,-f;&nf;&put;buffer,-c;upsize;dnsize;topo;stime,-p; \
    opt_clean -purge; setundef -zero; tee -o stat.txt stat -liberty $LIB; write_json net.json" > /dev/null 2>&1
  echo "$n: $(awk '/Chip area/ {print $NF}' stat.txt) um2, $(grep -o 'Delay = *[0-9.]* ps' abc.txt | tail -1)"
}
map score1 kva_score "$out/pkg1.sv" "$rtl/kva_score.sv" &
map accum1 kva_accum "$out/pkg1.sv" "$out/accum1.sv" &
map lanes1 kvb_lanes "$out/lanes1.sv" &
map transform kva_transform "$rtl/kva_pkg.sv" "$rtl/kva_transform.sv" & wait
map decoder kvc_decoder "$KVC/rtl/kvc_pkg.sv" "$KVC/rtl/kvc_decoder.sv" "$KVC/rtl/kvc_wht.sv" &
map bfadd kvc_bfadd "$KVC/rtl/kvc_pkg.sv" "$KVC/rtl/kvc_bfadd.sv" & wait

[ -n "${STA:-}" ] || exit 0
python3 -B "$here/stimulus.py" "$KVC" "$out"
energy() { # NETLIST STIMULUS
  python3 "$here/power.py" "$out/$1/net.json" "$LIB" "$out/$2.json" "$STA" "$CLOCK_NS" > "$out/$2.pow"
  echo "$2: $(awk -v t="$CLOCK_NS" '/^Total/ {printf "%.1f pJ per block", $5 * t * 1000}' "$out/$2.pow")"
}
energy score1 score_k4 & energy accum1 accum_v2 & energy lanes1 lanes_k4 & wait
energy score1 score_k3 & energy accum1 accum_v3 & energy lanes1 lanes_v2 & wait
energy decoder decoder_k4 & energy decoder decoder_v2 & wait

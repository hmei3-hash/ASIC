#!/bin/sh
# Build kvt_top with Verilator, for both decoder sizes, and compare it with the Python models.
#   [REAL="tables.npz ref.npz"] run_tile.sh [SEEDS]
set -eu
cd "$(dirname "$0")"
seeds=${1:-6} out=${OUT:-/tmp/tile_tb}
kvm=$(cd ../.. && pwd)
mkdir -p "$out"; rm -f "$out"/s[0-9]*.txt
src="$kvm/rtl/kvm_pkg.sv $(ls "$kvm"/rtl/kvm_*.sv | grep -v kvm_pkg) $kvm/rtl/kvc_fifo2.sv ../rtl/kva_vsum.sv ../rtl/kvt_top.sv"
for g in 8 4; do
  verilator --cc --exe --build -j 2 -O3 -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY -Wno-UNOPTFLAT \
    --assert --x-initial unique -CFLAGS -O1 --Mdir "$out/obj$g" --top kvt_top -GG=$g $src "$PWD/tb_tile.cpp" -o tb_tile \
    > "$out/build$g.log" 2>&1 || { tail -30 "$out/build$g.log"; exit 1; } &
done
wait
one() {
  python3 -B gen_tile.py "$out/v$1.bin" "$1" 24 0 ${REAL:-}
  for g in 8 4; do for stall in 0 30 80; do
    echo "G=$g seed $1 $("$out/obj$g/tb_tile" "$out/v$1.bin" "$1" $stall 128 1)"
  done; done
}
# Rate with long runs, no stalls, and the memory share of one of 32 and of 24 tiles at 85% of 2 TB/s
rate() {
  python3 -B gen_tile.py "$out/r.bin" 99 6 1500 ${REAL:-}
  for g in 8 4; do for bytes in 54 73 128; do
    echo "G=$g rate $("$out/obj$g/tb_tile" "$out/r.bin" 1 0 $bytes 0)"
  done; done
}
rate > "$out/rate.txt" &
s=1
while [ $s -le "$seeds" ]; do
  one $s > "$out/s$s.txt" &
  [ $((s % 3)) -eq 0 ] && wait
  s=$((s + 1))
done
wait
cat "$out"/s[0-9]*.txt "$out/rate.txt"
[ "$(cat "$out"/s[0-9]*.txt "$out/rate.txt" | grep -c ' ok: ')" = $((seeds * 6 + 6)) ]

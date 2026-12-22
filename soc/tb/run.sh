#!/bin/sh
# Build kva_top with Verilator and compare it with the Python model. Usage: run.sh [ROUNDS]
set -eu
cd "$(dirname "$0")"
rounds=${1:-60}
out=${OUT:-/tmp/kva_tb}
mkdir -p "$out"
verilator --cc --exe --build -j 4 -O3 -Wall -Wno-UNUSEDSIGNAL --assert --x-initial unique \
  -CFLAGS -O1 --Mdir "$out/obj" --top kva_top \
  ../rtl/kva_pkg.sv ../rtl/kva_score.sv ../rtl/kva_accum.sv ../rtl/kva_transform.sv ../rtl/kva_top.sv \
  "$PWD/tb_kva.cpp" -o tb_kva > "$out/build.log" 2>&1 || { tail -30 "$out/build.log"; exit 1; }
pids=
for job in 1:0 2:30 3:70; do
  seed=${job%:*} stall=${job#*:}
  ( python3 -B gen_vectors.py "$seed" "$rounds" > "$out/v$seed.txt"
    "$out/obj/tb_kva" "$out/v$seed.txt" "$stall" ) &
  pids="$pids $!"
done
for p in $pids; do wait "$p"; done

#!/bin/sh
# Build kva_vsum with Verilator and compare it with the Python model. Usage: run_vsum.sh [ROUNDS]
set -eu
cd "$(dirname "$0")"
rounds=${1:-60}
out=${OUT:-/tmp/vsum_tb}
mkdir -p "$out"
verilator --cc --exe --build -j 4 -O3 -Wall --assert --x-initial unique -CFLAGS -O1 --Mdir "$out/obj" \
  --top kva_vsum ../rtl/kva_vsum.sv "$PWD/tb_vsum.cpp" -o tb_vsum > "$out/build.log" 2>&1 \
  || { tail -30 "$out/build.log"; exit 1; }
pids=
for job in 1:0 2:30 3:70; do
  seed=${job%:*} stall=${job#*:}
  ( python3 -B gen_vsum.py "$seed" "$rounds" > "$out/v$seed.txt"
    "$out/obj/tb_vsum" "$out/v$seed.txt" "$stall" ) &
  pids="$pids $!"
done
for p in $pids; do wait "$p"; done

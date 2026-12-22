#!/bin/sh
# Code reader plus attention engine, end to end. Usage: run_kvc.sh KVC_DIR   (a checkout of the codec)
set -eu
kvc=$(cd "$1" && pwd)
cd "$(dirname "$0")"
out=${OUT:-/tmp/kva_kvc_tb}
mkdir -p "$out"
verilator --cc --exe --build -j 4 -O3 -Wno-fatal --x-initial unique --Mdir "$out/obj" --top tb_kva_kvc \
  "$kvc/rtl/kvc_pkg.sv" "$kvc/rtl/kvc_code_reader.sv" "$kvc/rtl/kvc_unpacker.sv" "$kvc/rtl/kvc_fifo2.sv" \
  ../rtl/kva_pkg.sv ../rtl/kva_score.sv ../rtl/kva_accum.sv ../rtl/kva_transform.sv ../rtl/kva_top.sv \
  "$PWD/tb_kva_kvc.sv" "$PWD/tb_kva_kvc.cpp" -o tb > "$out/build.log" 2>&1 || { tail -30 "$out/build.log"; exit 1; }
python3 -B gen_attention.py "$kvc" 1 6 > "$out/v.txt"
"$out/obj/tb" "$out/v.txt" 0
"$out/obj/tb" "$out/v.txt" 40

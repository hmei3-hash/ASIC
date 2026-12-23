#!/bin/sh
# Runs the ten testbenches of the protocol emulator with the FPGA memories of
# rtl/protocol/proto_mems.sv in place of the latch memory and the IHP SRAM macro.
#   scripts/test_proto_mems.sh <checkout of protocol-emulator-asic> [seed]      needs Icarus Verilog
root=$(cd "$(dirname "$0")/.." && pwd)
chip=$(cd "$1" && pwd) || exit 1
seed=${2:-0}
out=$(mktemp -d); trap 'rm -rf "$out"' EXIT
src=$(ls "$chip"/src/*.sv | grep -vE '/(instructmem|clock_gate|trace_mem)\.sv$')
cd "$chip/test" || exit 1
for tb in fifo_tb engine_tb recorder_tb top_tb proto_tb bus_tb duo_tb rec_tb ext_tb host_tb; do
    ( iverilog -g2012 -DSIM -DFUNCTIONAL -s $tb -o "$out/$tb" $src "$root/rtl/protocol/proto_mems.sv" $tb.sv >"$out/$tb.log" 2>&1
      vvp "$out/$tb" +seed=$seed >>"$out/$tb.log" 2>&1 ) &
done
wait
fail=0
for tb in fifo_tb engine_tb recorder_tb top_tb proto_tb bus_tb duo_tb rec_tb ext_tb host_tb; do
    if grep -q "^PASS $tb" "$out/$tb.log" && ! grep -q FAIL "$out/$tb.log"; then echo "PASS $tb"
    else echo "FAIL $tb"; tail -5 "$out/$tb.log"; fail=1; fi
done
exit $fail

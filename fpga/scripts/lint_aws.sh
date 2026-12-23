#!/bin/sh
# Lints the generated CL top against the port list and templates of the HDK, without Vivado.
# scripts/lint_aws.sh <project> ; needs AWS_FPGA_REPO_DIR and Verilator.
# AWS_CLK_GEN and sh_ddr are replaced by empty modules with the ports of the HDK sources.
set -e
root=$(cd "$(dirname "$0")/.." && pwd)
hdk=$AWS_FPGA_REPO_DIR/hdk
"$root/scripts/build_cl.py" "$1" --assemble-only
cl=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))['cl'])" "$root/aws/projects/$1.json")
stub=$root/build/lint/$cl; mkdir -p "$stub"
sed -n '/^module aws_clk_gen/,/^ *);/p' "$hdk/common/lib/aws_clk_gen.sv" >"$stub/aws_clk_gen.sv"
echo endmodule >>"$stub/aws_clk_gen.sv"
verilator --lint-only -sv -Wno-fatal -Wno-DECLFILENAME --top-module "$cl" \
    -I"$hdk/common/shell_stable/design/interfaces" -I"$root/build/cl/$cl/design" \
    "$stub/aws_clk_gen.sv" "$hdk/common/shell_stable/design/sh_ddr/sh_ddr.stub.sv" \
    "$root/build/cl/$cl"/design/*.sv >"$stub/lint.log" 2>&1 || { cat "$stub/lint.log"; exit 1; }
# Messages about the HDK's own files are not ours to fix; any other one fails the lint.
if grep -E '^%(Error|Warning)' "$stub/lint.log" | grep -vE 'aws_clk_gen.sv|sh_ddr.stub.sv|_template.inc|cl_ports.vh'; then exit 1; fi
echo "lint of $cl: ok"

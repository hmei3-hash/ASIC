# FPGA validation on AWS EC2 F2

Work in progress. Runs existing designs on the FPGA of an AWS F2 instance (AMD VU47P): first the [protocol emulator](https://github.com/hmei3-hash/protocol-emulator-asic), then accelerator kernels.

**State: simulation only. Nothing here has been through Vivado or on an FPGA yet.** Read [HANDOFF.md](HANDOFF.md) first.

| Path | Content |
|---|---|
| `rtl/common/` | shared framework: AXI-Lite bridge with clock crossing, run control, counters, RAM, trace |
| `rtl/smoke/` | small design that proves the framework |
| `rtl/protocol/` | protocol emulator on FPGA, **unfinished** |
| `sim/`, `tests/` | Verilator simulation server, Python tests; `sim/tb_smoke.sv` is a plain testbench |
| `host/fvhost/` | Python host library, the same for simulator and F2 |
| `aws/`, `scripts/` | CL top, constraints, build script, checks |
| `local/` | scripts for the free Vivado Standard edition |
| `docs/interface.md` | register map and port contract |

```
python3 -m unittest discover -s tests                     # needs Verilator 5
scripts/check_mutations.py                                # the tests must catch 12 injected faults
AWS_FPGA_REPO_DIR=<aws-fpga> scripts/lint_aws.sh smoke    # CL top against the AWS port list
scripts/test_proto_mems.sh <protocol-emulator-asic>       # needs Icarus Verilog
```

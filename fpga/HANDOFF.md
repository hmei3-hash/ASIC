# Handoff: state on 2026-12-23

For someone who takes over without the earlier conversation. Read this, then `docs/interface.md`.

This repository is public. Details of the second project (accelerator kernels, not public) and of the AWS account are deliberately not here; they are in a private document that the owner has.

## 1. Goal and scope
Put existing RTL on the FPGA of an AWS F2 instance and measure it: function, clock rate, throughput, latency, error rate, utilization.

Scope as the owner set it on 2026-12-22:
1. **Protocol emulator first**: full functional deployment; timing, throughput, latency and reliability; external pin tests only where hardware allows.
2. **The accelerator kernels after that.**
3. The pipelined CPU is **out** of the FPGA plan. Do not add FPGA code for it.
4. Shared infrastructure only where these two need it. No extra abstraction.

Rules that stay in force:
- **Ask the owner for explicit approval before starting anything on AWS that costs money.** AWS Budgets is not a hard limit.
- No F2 launch before the F-instance Spot quota is granted (24 vCPUs for one f2.6xlarge). Not F1.
- Finish simulation and regression before asking for paid resources. Use F2 only to run finished images, a cheaper instance to compile.
- Terminate right after a test, then check that no EBS volume, snapshot or IP address is left.
- Keep simulated, synthesized, post-route and measured numbers apart. Do not turn FPGA area, speed or power into ASIC claims. No signal-integrity claims: F2 has no pins for external signals.
- Do not redesign validated RTL.

## 2. What is done and what is not

| Part | State | Evidence |
|---|---|---|
| `rtl/common`, `rtl/smoke` | works in simulation | 10 Python tests pass; 12 of 12 injected faults are caught (2026-12-22) |
| `sim/tb_smoke.sv` | passes in Icarus 12 and Verilator 5.020 | for the Vivado simulator, not run there |
| `host/fvhost` on the simulator | works | same tests |
| `F2Transport` | written against the SDK source, **never run** | |
| `aws/`, `scripts/build_cl.py` | assembles the CL directory; top lints against the HDK port list | **never run in Vivado**; Tcl and XDC untested |
| `local/xsim.tcl`, `local/precheck.tcl` | written | **never run**, no Vivado was available |
| `rtl/protocol/proto_mems.sv` | works | all 10 testbenches of the emulator pass with it, seeds 0 and 1 |
| `proto_spi_host`, `proto_stream`, `proto_hist`, `jtag_target`, `swd_target`, `i2c_target` | **draft**: Verilator lint clean, never simulated | |
| Top module and host tests of the protocol emulator | **not started** | |
| AFI creation, deploy, result collection, cleanup scripts | **not started** | |
| Report parser, plots, validation report | **not started** | |
| Accelerator kernels on FPGA | **not started** | |

No Vivado build, no AFI, no F2 run exists, so there is no Fmax, no utilization and no measured number of any kind.

## 3. Repositories
- **This one**, branch `fpga-f2-validation`, directory `fpga/`, started from `main` at 069edad. The rest of the repository is another project (KV-cache compression).
- **`hmei3-hash/protocol-emulator-asic`**, `main` at 1026f11, holds the current RTL. The many other branches are merged or experiments. `src/`, `test/` and `programs/` are the same as at 02a5c86, the commit that was audited; the newer commits add UVM tests and a layout experiment. Its rules (`AGENTS.md`): RTL is frozen, competition deadline **18 January 2027 AoE**, `info.yaml` must list exactly the files in `src/`. So **no FPGA file goes into that repository's `src/`**.
- **AWS HDK**: `github.com/aws/aws-fpga`, branch `f2`, checked at c067141 (release 2.4.1).

## 4. Framework: decisions and reasons
- **Two clocks.** Shell clock 250 MHz fixed; the design runs on `clk_extra_b0` of the AWS clock generator, whose frequency software can change. One build can so be tested at several frequencies. A frequency above the post-route Fmax is not a valid operating point.
- **Four-phase handshake instead of an AXI clock converter**: no vendor IP, simulates anywhere. Slow (one access at a time), enough for control. Bulk data would need PCIS/DMA, not built.
- **Local timeout of 4 us.** The shell gives up after 8 us; a stopped `clk_dut` must not hang PCIe. The bridge uses the shell's reset, so identification works while the generated clocks are in reset.
- **On-chip clock measurement**: results carry the measured frequency, not the requested one.
- **Signature plus short trace** (`fv_trace`): long runs are checked by a 64-bit signature that `host/fvhost/signature.py` recomputes; the first records locate an error.
- **The build copies the HDK flow** into `build/cl/<cl>` and inserts two pieces into `build_level_1_cl.tcl`: extra reports after routing, and `read_checkpoint -incremental` when `--reference` is given. It stops with a message if the HDK script changed.
- **CL IDs** `0xF006_1D0F` / `0x1D51_FEDC`.

Easy to get wrong:
- In `fpga_clkgen_wrapper.set_dynamic`, the last argument must be **0**. With 1 the SDK ignores the frequencies. Whole MHz only.
- After loading an AFI, call `deassert_resets`, otherwise the generated clocks stay in reset. `F2Transport` does.
- The clock generator instance must be called `AWS_CLK_GEN`.
- `sh_ddr` must be instantiated even when DDR is unused (`unused_ddr_template.inc`).
- UltraRAM has no initial contents (from memory, check UG573): the host loads it after every AFI load.
- FPGA builds put all sources into one directory, so file names must be unique.
- Under Icarus, piping `iverilog` into `head` can kill it and leave no output file. Redirect to a file.

## 5. Protocol emulator: what the audit found
Top `tt_um_hmei3_protocol_engine`: 2 engines, 32 x 16-bit program each, 8-byte FIFOs, a recorder, configured over an SPI port.

**Blockers for an FPGA**
1. `src/instructmem.sv` uses 1088 latches behind gated clocks (`clock_gate.sv`).
2. `src/trace_mem.sv` instantiates the IHP SRAM macro `RM_IHPSG13_1P_256x16_c2_bm_bist`.

Both are solved outside `src/` by `rtl/protocol/proto_mems.sv`: modules with the same names and ports. Compile the chip's sources **without** `instructmem.sv`, `clock_gate.sv`, `trace_mem.sv`, plus that file.

**Other facts that shape the wrapper**
- The only host port is SPI, SCK at most clk / 4: at 62.5 MHz at most 1.95 MB/s before overhead. This, not the engines, can limit throughput. The FPGA needs an SPI master inside (`proto_spi_host`).
- `uio` is already split into in, out and enable. Open-drain wires become an AND of all drivers in the wrapper.
- The JTAG, SWD, I2C and SPI targets in `test/*.sv` use delays and queues and cannot be synthesized, hence `proto_targets.sv`.
- The chip was laid out for 62.5 MHz. The slowest `clk_extra_b0` recipe is B1 (125 MHz): build with that and set 62 MHz at run time.

**Trial synthesis**, Yosys 0.33 `synth_xilinx -family xcup`, with the replacement memories: about 1,490 LUT, 1,570 FF, one RAMB18. A rough size only; not Vivado, no timing.

## 6. Protocol emulator: planned wrapper
Design so far; change it if something simpler works.
- `proto_spi_host`: one SPI transfer with a programmable SCK half period (2 clocks is the fastest allowed). Two users: the host through registers (load programs, single transfers) and `proto_stream`.
- `proto_stream`: sends pseudo-random bytes, reads them back, counts byte and bit errors, records the latency of every byte. Works from the ready pins (register `0x0B`: TX engine 1, RX engine 2). `lockstep` mode is for one engine that does both, such as SPI, where a length byte precedes each burst.
- `proto_hist`: latency minimum, maximum, sum and a 2048-bin histogram. The host computes P99 from the bins.
- `jtag_target`, `swd_target`, `i2c_target`: devices to talk to. SPI and UART can loop MOSI to MISO and TX to RX; PS/2 uses one engine as keyboard and the other as computer.
- Still missing: the **top** (pin multiplexer between loopback and targets, optional inverted or corrupted bit for error-detection tests, timestamps of line edges with `fv_trace` for bit timing, FIFO levels for occupancy) and an event counter list.

Three errors were found by reading the drafts and corrected on 2026-12-23 without a simulation: in `swd_target` the read/write bit and the register address were taken from the wrong bits after the request had shifted once, and `i2c_target` skipped bit 6 of every byte it sent. Expect more until they are simulated.

Programs per protocol (`programs/*.mem`, 38 words: 0-31 program, 32-34 to `0x08`-`0x0A`, 35 to `0x06`, 36 to `0x07`, 37 to `0x0C`): `uart_tx`/`uart_rx` (8 clocks per bit), `spi_ctrl` to `spi_ctrl3`, `jtag`, `swd`, `ps2_dev`/`ps2_rx`, `i2c_write`/`i2c_read`, `usb_*`, `can_*`, `manchester_tx`. The comment on top of each `.asm` explains pins and host bytes. `test/host.svh` shows the load sequence, `test/ext_tb.sv` the JTAG and SWD byte streams.

## 7. AWS and Vivado facts (checked 2026-12-22)
- FPGA `xcvu47p-fsvh2892-2-e`. HDK 2.4.1 supports Vivado 2024.1, 2024.2, 2025.1 and 2025.2, **not 2026.1**.
- FPGA Developer AMI 1.19.4, us-east-1: `ami-01d857e067d2bbed4` (Vivado 2025.2, Ubuntu 24.04). Includes the license for this FPGA, works on ordinary instances. An AWS engineer on re:Post suggests r7a.2xlarge or m8azn.3xlarge for builds.
- Free local Vivado: Standard edition does not support the VU47P. It does support XCKU5P (same family), which `local/precheck.tcl` uses. The AMD page read was for 2025.1; 2025.2 should be the same, check when installing. From 2026.1 the free tier is Windows only.
- Prices, us-east-1: f2.6xlarge $1.98/h on demand, Spot about $0.58 to $0.64; r7a.2xlarge $0.61/h on demand, Spot about $0.21. Look them up again before use.
- F2 is not in us-east-2. The Spot quota is L-88CF9481 ("All F Spot Instance Requests").
- **Build time**: AWS examples take 30 to 90 min. No own measurement; `build_cl.py` records the minutes and CPU count of every build.
- **Incremental builds**: the AMD guide (UG909) allows them for designs with a reconfigurable partition, which is what the AWS shell is, with best results at 95 % matching cells. Keep the routed checkpoint of each good build and pass it with `--reference`. Not tried. `--flow ImplCL --tag T` repeats only placement and routing.

## 8. Next steps, in order
1. Simulate the drafts. Smallest first step: chip + `proto_mems` + `proto_spi_host` + `proto_stream` + `proto_hist` with UART loopback (engine 0 sends, engine 1 receives).
2. Write `rtl/protocol/proto_top.sv` with the standard ports, `aws/projects/protocol.json` (recipe B1; the source list may use environment variables, for example `$PROTO_DIR/src/engine.sv`) and `tests/test_protocol.py`. Add UART, SPI, JTAG, SWD, PS/2, then I2C.
3. Add an error-injection test: a corrupted line must be counted. Extend `scripts/check_mutations.py` to the new modules.
4. Have the owner install Vivado Standard 2025.2 and run `local/xsim.tcl` and `local/precheck.tcl` (commands are in the files). This is the first contact with Vivado and costs nothing.
5. Write the scripts for AFI creation, launch (dry run by default, explicit approval flag, one-time Spot, terminate on shutdown, time limit), result upload and cleanup audit. Test them against a fake AWS client.
6. **Ask for approval**, then build `smoke` on a compile instance. Expect problems in `fv_cdc.xdc` and `post_route.tcl` first: check in the timing summary that every path between the two clocks is covered by a constraint.
7. After the quota is granted and with approval: load the smoke AFI, run `FV_TARGET=f2 python3 -m unittest discover -s tests`, then the protocol emulator. Terminate and check for leftovers.
8. Then the accelerator kernels.

## 9. Commands and results on 2026-12-23
| Command (in `fpga/`) | Result |
|---|---|
| `python3 -m unittest discover -s tests` | 10 tests OK |
| `scripts/lint_aws.sh smoke` | ok |
| `scripts/test_proto_mems.sh <checkout at 1026f11>` with seeds 0 and 1 | 10 of 10 testbenches PASS each |
| `scripts/check_mutations.py` (2026-12-22) | 12 of 12 faults found |

Tools: Verilator 5.020, Icarus Verilog 12, Yosys 0.33, Python 3.13. The Python code needs 3.10 or newer and only the standard library.

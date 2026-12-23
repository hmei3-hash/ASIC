# Interface between a project and the shared framework

A project is one SystemVerilog top module with the port list of `rtl/smoke/smoke_top.sv`. The same module runs in the simulator (`sim/sim_main.cpp`) and on F2 (`aws/common/cl_fv_body.vh`).

**Ports.** `clk_main`, `rst_main_n`: 250 MHz shell clock. `s_*`: AXI-Lite slave in `clk_main`, 32-bit, one access at a time, no `wstrb`. `clk_dut`, `rst_dut_n`: clock and reset of the design under test. Parameters: `BUILD_ID` (set by the build to the first 32 bits of the commit), `MEAS_LOG2` (clock measurement window, 10 in simulation, 16 on F2).

**Inside**, instantiate `fv_core` and name the instance **`u_core`**: the timing constraints in `aws/common/fv_cdc.xdc` find the clock crossings by that name.

## Registers
Byte addresses. 64-bit values: read the low word first, it latches the high word.

| Address | Access | Meaning |
|---|---|---|
| `0x000` | R | magic `0x46563031` |
| `0x004`, `0x008` | R | project ID, build ID |
| `0x00C` | RW | scratch |
| `0x010` | W / R | start clock measurement / bit 0 busy |
| `0x014`, `0x018` | R | `clk_dut` cycles in the window, window length in `clk_main` cycles |
| `0x01C` | RW | bus accesses that timed out, a write clears it |
| `0x100` | W | bit 0 start, 1 stop, 2 clear counters |
| `0x104` | R | bit 0 running, 1 done, 2 error, 3 watchdog expired, 4 stopped by the host |
| `0x108` | RW | watchdog limit in cycles, 0 = none |
| `0x10C` | RW | bit 0 holds the design in reset, 1 after power-up |
| `0x110`, `0x114` | R | run cycles |
| `0x118` | R | number of event counters |
| `0x200` + 8 i | R | event counter i |
| `0x1000` and up | | the project's own registers and memories |

Registers below `0x100` live in `clk_main` and answer even when `clk_dut` is stopped.

| Read value | Cause |
|---|---|
| `0xDEADC10C` | no answer from `clk_dut` within 1000 `clk_main` cycles (4 us; the AWS shell gives up after 8 us) |
| `0xDEADBACC` | the project did not raise `p_ack` within 64 cycles |
| `0xDEADBEEF` | address not used |

## Signals towards the project (all in `clk_dut`)
- `p_req` is one cycle long, with `p_we`, `p_addr`, `p_wdata`, which then stay stable. Answer with a one-cycle `p_ack` (and `p_rdata`) at most 60 cycles later, for writes too.
- `dut_start` is high in the first cycle of `dut_run`. Raise `dut_done` for the last cycle of the run, with `dut_error` valid in that cycle.
- Cycle count = clocks with `dut_run` = 1, the `dut_done` cycle included.
- `ev_inc` holds one increment of `EVW` bits per event counter. Counted only during `dut_run`.

## Host side
`host/fvhost`: `Device(transport, project_id)` with `run(max_cycles)`, `reset()`, `set_clock(mhz)`, `dut_mhz()`. `SimTransport` starts a simulator, `F2Transport` uses the AWS SDK bindings. `transport.evidence` is `simulated` or `measured`; write it into every result file.

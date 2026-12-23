#!/usr/bin/env python3
"""Checks that the smoke tests notice broken RTL: applies one fault at a time and expects a failure."""
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FAULTS = [
    ("rtl/common/fv_axil.sv", "if (!ack_s) begin", "begin", "new request before the last ack is gone"),
    ("rtl/common/fv_axil.sv", "tmr >= 16'(TIMEOUT)", "tmr >= 16'(4*TIMEOUT)", "timeout beyond the shell limit"),
    ("rtl/common/fv_axil.sv", "else if (!x_ack) begin", "else begin", "a request runs twice"),
    ("rtl/common/fv_axil.sv", "timeouts <= timeouts + 16'd1;", "", "timeouts are not counted"),
    ("rtl/common/fv_core.sv", "cycles[31:0] == limit - 32'd1", "cycles[31:0] == limit", "watchdog one cycle late"),
    ("rtl/common/fv_core.sv", "run_q <= dut_run & rst_dut_n;", "run_q <= 1'b1;", "events counted outside a run"),
    ("rtl/common/fv_core.sv", "ev_cnt[i] <= '0;", ";", "event counters not cleared"),
    ("rtl/common/fv_core.sv", "win_q ? meas_cnt + 32'd1 : 32'd1", "meas_cnt + 32'd1", "clock measurement adds up"),
    ("rtl/common/fv_core.sv", "hold    <= 1'b1;", "hold    <= 1'b0;", "DUT not held in reset after power-up"),
    ("rtl/common/fv_trace.sv", "wr_cnt < 32'(DEPTH)", "1'b1", "trace overwrites the first records"),
    ("rtl/common/fv_trace.sv", "64'h42F0E1EBA9EA3693", "64'h42F0E1EBA9EA3692", "wrong polynomial"),
    ("rtl/smoke/smoke_top.sv", "prod + b", "prod + b + 32'(i2 == 10'd511)", "one wrong result"),
]


def run(fault):
    file, old, new, _ = fault
    with tempfile.TemporaryDirectory() as tmp:
        for d in ("rtl", "sim", "host", "tests"):
            shutil.copytree(ROOT / d, Path(tmp, d))
        p = Path(tmp, file)
        text = p.read_text()
        if text.count(old) != 1:
            sys.exit(f"{file}: {old!r} is there {text.count(old)} times")
        p.write_text(text.replace(old, new))
        try:
            return subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests", "-f"], cwd=tmp,
                                  capture_output=True, timeout=300).returncode != 0
        except subprocess.TimeoutExpired:
            return True


with ThreadPoolExecutor(os.cpu_count()) as ex:
    found = list(ex.map(run, FAULTS))
for f, ok in zip(FAULTS, found):
    print("found " if ok else "MISSED", f[3])
sys.exit(0 if all(found) else 1)

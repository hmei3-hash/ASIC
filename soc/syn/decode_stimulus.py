"""Input sequences for power.py: one row of the 4.1x codec's decoder matrix (kvm_dot).

    decode_stimulus.py OUT_DIR

A row multiplies the components of a block by one row of the matrix, 64 or 32 per cycle, so both
inputs change on every cycle. Gaussian components with falling spread, at 3.8 bits on average.
"""
import json
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "model"))
import kvm_model as kvm

WARMUP, CYCLES, ROWS = 20, 120, 4

rng = np.random.default_rng(5)
sd = np.exp(-np.arange(128) / 128 * 3.5)
basis = np.linalg.qr(rng.normal(size=(128, 128)))[0]
tab = kvm.make_table(basis, sd, np.zeros(128), kvm.allocate(sd[None] ** 2, 3.8)[0], False)
n = WARMUP + CYCLES
header, codes = kvm.encode(kvm.to_bf16((rng.normal(size=(n, 128)) * sd) @ basis.T), tab)
amp, _ = kvm.dequantise(header, codes, tab)
c = np.clip((amp * tab.d * 2 >> tab.ds) + 1 >> 1, -2047, 2047)


def pack(values, bits):
    return sum((int(v) & ((1 << bits) - 1)) << (i * bits) for i, v in enumerate(values))


for k in (64, 32):
    beats = 128 // k
    for row in range(ROWS):
        part = lambda v, i: v[k * (i % beats):][:k]
        cycles = [{"a": pack(part(tab.u[17 * row], i), 8), "b": pack(part(c[i // beats], i), 12)} for i in range(n)]
        data = {"const": {"en": 1}, "cycles": cycles, "skip": WARMUP}
        (Path(sys.argv[1]) / f"dot{k}_{row}.json").write_text(json.dumps(data))

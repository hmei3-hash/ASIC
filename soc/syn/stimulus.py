"""Input sequences for power.py: one block per cycle of Gaussian K or V through the codec.

    stimulus.py OUT_DIR
"""
import json
import sys
from pathlib import Path

import numpy as np

root = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(root / "model"), str(root.parent / "model")]
import kva_model as kva
import kvc_model as kvc

WARMUP, CYCLES = 20, 40
# Bits per component in the 4.1x format, for each group of 8: 3.8 on average, most for the largest.
WIDTHS = [8, 7, 6, 5, 5, 4, 4, 4, 3, 3, 3, 3, 2, 2, 1, 1]


def pack(values, bits):
    return sum((int(v) & ((1 << bits) - 1)) << (i * bits) for i, v in enumerate(values))


def write(name, const, cycle):
    cycles = [{"rst_n": 0}, {"rst_n": 0}, {"clear": 1}] + [dict(cycle(i), in_valid=1) for i in range(WARMUP + CYCLES)]
    data = {"const": dict(const, rst_n=1), "cycles": cycles, "skip": WARMUP}
    (Path(sys.argv[1]) / f"{name}.json").write_text(json.dumps(data))


rng = np.random.default_rng(3)
n = WARMUP + CYCLES
signs = np.asarray(kvc.SIGNS).astype(np.int64)
q = kvc.to_bf16(rng.normal(size=128))
q_code, q_exp = kva.load_query(q, signs)
top = lambda b: int(((np.asarray(b).astype(np.int64) >> 7) & 255).max())
w = np.exp(-rng.exponential(2, size=n))
w /= w.max()
w_fix, w_bf = np.minimum((w * 65536).astype(np.int64), 65535), kvc.to_bf16(w)
levels = {f"cfg_lvl{m}": pack(kvc.LVL[m], 10) for m in (2, 3, 4)}
for mode in (4, 3, 2):
    header, codes = kvc.encode(kvc.to_bf16(rng.normal(size=(n, 128))), mode)
    raw = kvc.decode(header, codes, mode)
    codes = (codes >> (mode - 1)) << 3 | (codes & ((1 << (mode - 1)) - 1))
    block = lambda i: {"in_header": int(header[i]), "in_codes": pack(codes[i], 4)}
    data = lambda i: {"in_data": pack(raw[i], 16), "in_weight": int(w_bf[i])}
    write(f"score_k{mode}", {"q_code": pack(q_code, 8), "q_exp": q_exp & 1023, "in_mode": mode % 4, "out_ready": 1}, block)
    write(f"accum_v{mode}", {"eref": int((header >> 8).max()), "in_mode": mode % 4},
          lambda i: dict(block(i), in_weight=int(w_fix[i])))
    write(f"lanes_k{mode}", {"query": pack(q, 16), "is_v": 0, "eref": top(q) + top(raw)}, data)
    write(f"lanes_v{mode}", {"is_v": 1, "eref": top(w_bf) + top(raw)}, data)
    side = "v" if mode == 2 else "k"
    write(f"decoder_{side}{mode}", dict(levels, cfg_signs=pack(signs, 1), in_mode=mode % 4, out_ready=1), block)

# One beat of 64 components per cycle, two beats per block.
width = np.repeat(WIDTHS, 8)
top_code = 1 << (width - 1)
comp = np.clip(np.floor(rng.normal(size=(n, 128)) * top_code / 2.5), -top_code, top_code - 1).astype(np.int64)
scale = rng.integers(120, 124, size=n) << 8 | rng.integers(0, 256, size=n)
write("vsum", {"eref": 123, "in_live": (1 << 64) - 1, "rd_valid": 0, "out_ready": 0, "rd_row": 0, "headroom": 0},
      lambda i: {"in_half": i % 2, "in_header": int(scale[i // 2]), "in_weight": int(w_fix[i // 2]) * 0x10001,
                 "in_codes": pack(comp[i // 2, 64 * (i % 2):][:64], 8)})

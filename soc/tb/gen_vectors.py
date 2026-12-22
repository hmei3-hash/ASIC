"""Write stimulus and expected results for tb_kva.cpp, computed with kva_model.

One line per item, hex fields, most significant digit first:
    S signs | L query beat*4 | K blocks | B header mode codes | E 4 scores | A blocks eref clear |
    W header mode codes weights | D query eref beat*4
"""
import functools
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "model"))
import kva_model as kva


def pack(values, bits):
    v = 0
    for i, x in enumerate(values):
        v |= (int(x) & ((1 << bits) - 1)) << (i * bits)
    return f"{v:0{(len(values) * bits + 3) // 4}x}"


def bf16(x):
    return (np.asarray(x, dtype=np.float32).view(np.uint32) >> 16).astype(np.int64)


def queries(rng, kind):
    if kind == "random bits":
        return rng.integers(0, 1 << 16, size=(4, 128))
    if kind == "zero":
        return np.zeros((4, 128), dtype=np.int64)
    if kind == "single":
        q = np.zeros((4, 128), dtype=np.int64)
        q[np.arange(4), rng.integers(128, size=4)] = bf16(rng.normal(size=4))
        return q
    if kind == "largest":
        return np.where(rng.random((4, 128)) < 0.5, 0x7F7F, 0xFF7F) if rng.random() < 0.5 else np.full((4, 128), 0x7F80)
    if kind == "tiny":
        return rng.integers(0, 0x0300, size=(4, 128)) | rng.integers(0, 2, size=(4, 128)) << 15
    return bf16(rng.normal(size=(4, 128)) * 2.0 ** rng.integers(-20, 20))


def blocks(rng, kind, n, mode, qcodes):
    codes = rng.integers(0, 2, size=(n, 128)) << 3 | rng.integers(0, 1 << (mode - 1), size=(n, 128))
    if kind == "random bits":
        header = rng.integers(0, 1 << 16, size=n)
    elif kind == "largest":
        # Every term of query 0 has the same sign and full magnitude.
        codes = np.where(qcodes[0] < 0, 8, 0)[None, :] | np.full((n, 128), (1 << (mode - 1)) - 1)
        header = np.full(n, 0x80FF)
    else:
        header = rng.integers(118, 134, size=n) << 8 | rng.integers(0, 256, size=n)
    header[rng.random(n) < 0.05] = 0
    return header, codes


@functools.cache
def saturating_sum(mode):
    """Weight, header mantissa and block count whose sum rounds up past the 16-bit drain input."""
    w, m, n = np.meshgrid(np.arange(0xFF00, 0x10000), np.arange(256), np.arange(2, 400), indexing="ij")
    top = kva.LEVELS[mode][(1 << (mode - 1)) - 1]
    total = n * ((w * (256 | m) * top + (1 << 18)) >> 19)
    sh = np.maximum(kva.ilog2(total) - 14, 1)
    i = np.argmax((total + ((1 << sh) >> 1)) >> sh)
    return int(w.flat[i]), int(m.flat[i]), int(n.flat[i])


def main(seed, rounds):
    rng = np.random.default_rng(seed)
    out = []
    kinds = ["normal", "random bits", "largest", "zero", "single", "tiny"]
    for r in range(rounds):
        kind = kinds[r % len(kinds)]
        signs = rng.integers(0, 2, size=128) if r else np.zeros(128, dtype=np.int64)
        out.append(f"S {pack(signs, 1)}")
        q = queries(rng, kind)
        loaded = []
        for i in rng.permutation(4):
            out.append(f"L {i} " + " ".join(pack(q[i, b * 32:b * 32 + 32], 16) for b in range(4)))
        loaded = [kva.load_query(x, signs) for x in q]
        qc = np.array([x[0] for x in loaded])
        for _ in range(2):
            n, mode = int(rng.integers(1, 80)), int(rng.integers(2, 5))
            header, codes = blocks(rng, kind, n, mode, qc)
            s = np.array([kva.score(c, e, header, codes, mode) for c, e in loaded])
            out.append(f"K {n:x}")
            for b in range(n):
                out.append(f"B {header[b]:x} {mode} {pack(codes[b], 4)}")
            for b in range(n):
                out.append(f"E {pack(s[:, b], 32)}")
            # A new query right behind the pass must not disturb blocks still in flight.
            i = int(rng.integers(4))
            q[i] = queries(rng, "normal")[i]
            loaded[i] = kva.load_query(q[i], signs)
            out.append(f"L {i} " + " ".join(pack(q[i, b * 32:b * 32 + 32], 16) for b in range(4)))
        acc = np.zeros((4, 128), dtype=np.int64)
        qc = np.array([x[0] for x in loaded])
        for part in range(1 if kind == "largest" else int(rng.integers(1, 3))):
            n, mode = int(rng.integers(1, 120)), int(rng.integers(2, 4))
            header, codes = blocks(rng, kind, n, mode, qc)
            w = rng.integers(0, 1 << 16, size=(n, 4)) >> rng.integers(0, 16, size=(n, 1))
            if kind == "largest":
                w[:] = 0xFFFF
                if part == 0:
                    top, m, n = saturating_sum(mode)
                    header, codes = np.full(n, 0x8000 | m), np.full((n, 128), (1 << (mode - 1)) - 1)
                    w = np.full((n, 4), top)
            if part == 0:
                eref = int((header >> 8).max())
            header = np.where(header >> 8 > eref, 0, header)
            acc = kva.accumulate(acc, w, header, codes, mode, eref)
            out.append(f"A {n:x} {eref:x} {int(part == 0)}")
            for b in range(n):
                out.append(f"W {header[b]:x} {mode} {pack(codes[b], 4)} {pack(w[b], 16)}")
        for i in rng.permutation(4):
            y = kva.drain(acc[i], eref, signs)
            out.append(f"D {i} {eref:x} " + " ".join(pack(y[b * 32:b * 32 + 32], 16) for b in range(4)))
    print("\n".join(out))


if __name__ == "__main__":
    main(int(sys.argv[1]), int(sys.argv[2]))

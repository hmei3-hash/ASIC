"""Stimulus and expected results for tb_vsum.cpp, computed with kva_vsum_model.

One line per item, hex fields, most significant digit first:
    S eref clear | B half header live codes weights | R row headroom exponent beat*2
"""
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "model"))
import kva_vsum_model as vs
from gen_vectors import pack


def blocks(rng, kind, n):
    width = rng.integers(1, 9, size=128)
    codes = rng.integers(-(1 << (width - 1)), 1 << (width - 1), size=(n, 128))
    header = rng.integers(118, 134, size=n) << 8 | rng.integers(0, 256, size=n)
    w = rng.integers(0, 1 << 16, size=(n, 4)) >> rng.integers(0, 16, size=(n, 1))
    if kind == "random bits":
        header = rng.integers(0, 1 << 16, size=n)
    if kind == "largest":                # every product at full scale, one sign per component
        codes = np.broadcast_to(np.where(rng.random(128) < 0.5, 127, -128), (n, 128))
        header, w = np.full(n, 0xFFFF), np.full((n, 4), 0xFFFF)
    if kind == "small":                  # sums that need no shift on the way out
        codes, w = rng.integers(-4, 4, size=(n, 128)), rng.integers(0, 256, size=(n, 4))
        header = np.full(n, 0x8000)
    if kind == "lowest":                 # a header of 0 differs from the smallest scale only by its flag
        header, w = rng.integers(0, 1024, size=n), rng.integers(0xF000, 0x10000, size=(n, 4))
    header = np.where(rng.random(n) < (0 if kind == "largest" else 0.05), 0, header)
    return header, codes, w


def rounding_up():
    """Weight and block count whose sum of largest terms rounds up past the output mantissa."""
    w, n = np.meshgrid(np.arange(8, 0x10000, 8), np.arange(2, 400), indexing="ij")
    total = 255 * n * (w >> 3)
    sh = np.maximum(np.frexp(total.astype(float))[1] - (vs.OUT_BITS - 1), 1)
    i = np.argmax((total + ((1 << sh) >> 1)) >> sh)
    assert (total + ((1 << sh) >> 1)).flat[i] >> sh.flat[i] == 1 << (vs.OUT_BITS - 1)
    return int(w.flat[i]), int(n.flat[i])


def main(seed, rounds):
    rng = np.random.default_rng(seed)
    kinds = ["normal", "random bits", "largest", "small", "lowest", "round up"]
    for r in range(rounds):
        kind = kinds[r % len(kinds)]
        live = rng.random(128) < rng.choice([1.0, 0.8])
        if r % 5 == 4:
            live[64 * int(rng.integers(2)):][:64] = False
        acc = np.zeros((4, 128), dtype=np.int64)
        for part in range(1 if kind == "round up" else int(rng.integers(1, 3))):
            n = int(rng.integers(1, 150))
            if kind == "largest" and r == 2 and part == 0:
                n = vs.MAX_BLOCKS - 150
            header, codes, w = blocks(rng, kind, n)
            if kind == "round up":
                weight, n = rounding_up()
                header, codes, w = np.full(n, 0x8000), np.full((n, 128), 127), np.full((n, 4), weight)
            if part == 0:
                eref = int((header >> 8).max())
            header = np.where(header >> 8 > eref, 0, header)
            acc = vs.accumulate(acc, w, header, codes, live, eref)
            print(f"S {eref:x} {int(part == 0)}")
            for b in range(n):
                for h in range(2):
                    on, c = live[64 * h:64 * h + 64], codes[b, 64 * h:64 * h + 64]
                    if on.any():
                        print(f"B {h} {header[b]:x} {pack(on, 1)} {pack(c, 8)} {pack(w[b], 16)}")
        for i in rng.permutation(4):
            free = 0 if kind == "round up" else int(rng.integers(8))
            man, e = vs.drain(acc[i], eref, free)
            print(f"R {i} {free} {e & 4095:x} " + " ".join(pack(man[b * 64:b * 64 + 64], 18) for b in range(2)))


if __name__ == "__main__":
    main(int(sys.argv[1]), int(sys.argv[2]))

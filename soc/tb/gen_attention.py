"""One full attention pass per round, from packed codec memory to BF16 output, for tb_kva_kvc.cpp.

Prints the vectors, and on stderr how far the engine's output is from attention on the same
K and V without compression, next to the loss of the codec alone.

    gen_attention.py KVC_DIR SEED ROUNDS
"""
import sys
from pathlib import Path

import numpy as np

root = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(root / "model"), str(Path(sys.argv[1]) / "model")]
import kva_model as kva
import kvc_model as kvc
from gen_vectors import pack


def attention(q, k, v):
    s = q @ k.T / np.sqrt(128)
    a = np.exp(s - s.max(axis=1, keepdims=True))
    return a / a.sum(axis=1, keepdims=True) @ v


def memory(header, codes, mode, first):
    """Memory words that hold the run of blocks from `first` on, and its offset in 16-bit units."""
    size = kvc.block_bits(mode)
    bits = 0
    for i, (h, c) in enumerate(zip(header, codes)):
        bits |= kvc.pack_int(h, c, mode) << (i * size)
    start, end = first * size, len(header) * size
    words = [(bits >> (w * 512)) & ((1 << 512) - 1) for w in range(start // 512, (end + 511) // 512)]
    return start % 512 // 16, [f"{w:0128x}" for w in words]


def reader_codes(codes, mode):
    return (codes >> (mode - 1)) << 3 | (codes & ((1 << (mode - 1)) - 1))


def relative(x, ref):
    return np.sqrt(((x - ref) ** 2).sum() / (ref ** 2).sum())


rng = np.random.default_rng(int(sys.argv[2]))
signs = np.asarray(kvc.SIGNS).astype(np.int64)
f64 = lambda b: kvc.from_bf16(b).astype(np.float64)
for r in range(int(sys.argv[3])):
    km, vm = [(4, 2), (3, 3), (4, 3)][r % 3]
    first, n = int(rng.integers(0, 40)), int(rng.integers(100, 900))
    k, v = rng.normal(size=(2, first + n, 128))
    q = rng.normal(size=(4, 128)) + 0.3 * k[rng.integers(first, first + n, size=4)]
    k, v, q = (kvc.to_bf16(x) for x in (k, v, q))
    print(f"S {pack(signs, 1)}")
    loaded = [kva.load_query(x, signs) for x in q]
    for i in range(4):
        print(f"L {i} " + " ".join(pack(q[i, b * 32:b * 32 + 32], 16) for b in range(4)))

    hk, ck = kvc.encode(k, km)
    offset, words = memory(hk, ck, km, first)
    s = np.array([kva.score(c, e, hk[first:], reader_codes(ck[first:], km), km) for c, e in loaded])
    print(f"K {n:x} {km % 4} {offset} " + " ".join(words))
    for b in range(n):
        print(f"E {pack(s[:, b], 32)}")

    s = s.view(np.float32).astype(np.float64) / kva.LEVEL_SCALE[km] / np.sqrt(128)
    w = np.minimum(np.exp(s - s.max(axis=1, keepdims=True)) * 65536, 65535).astype(np.int64)
    hv, cv = kvc.encode(v, vm)
    offset, words = memory(hv, cv, vm, first)
    eref = int((hv >> 8).max())
    acc = kva.accumulate(np.zeros((4, 128)), w.T, hv[first:], reader_codes(cv[first:], vm), vm, eref)
    print(f"A {n:x} {vm % 4} {offset} {eref:x} " + " ".join(words))
    for b in range(n):
        print(f"W {pack(w[:, b], 16)}")
    out = np.array([kva.drain(row, eref, signs) for row in acc])
    for i in range(4):
        print(f"D {i} {eref:x} " + " ".join(pack(out[i, b * 32:b * 32 + 32], 16) for b in range(4)))

    exact = attention(f64(q), f64(k[first:]), f64(v[first:]))
    codec = attention(f64(q), f64(kvc.decode(hk, ck, km))[first:], f64(kvc.decode(hv, cv, vm))[first:])
    engine = f64(out) / kva.LEVEL_SCALE[vm] / (w.sum(axis=1, keepdims=True) / 65536)
    print(f"K{km} V{vm} {n:4d} tokens: error of decompress-first {relative(codec, exact):.4f}, "
          f"of the engine {relative(engine, exact):.4f}", file=sys.stderr)

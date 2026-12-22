"""Write test bursts and the reference model's answers for tb_kvc.cpp.

usage: gen_vectors.py OUT SEED BURSTS [TRACE:BLOCKS_PER_TOKEN ...]
A trace is real KV data NAME.bf16 (little-endian BF16, one row per token) with its channel
means in NAME.mean.bf16. Without traces the stimulus is synthetic.
"""
import pathlib
import struct
import sys

import numpy as np

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "model"))
import kvc_model as m  # noqa: E402


def stimulus(rng, n):
    """n blocks, each drawn from one of the data classes."""
    out = np.zeros((n, m.N), dtype=np.uint16)
    for b in range(n):
        kind = rng.integers(12)
        g = rng.normal(size=m.N)
        if kind <= 2:
            x = m.to_bf16(g * 10.0 ** rng.uniform(-4, 4))
        elif kind == 3:  # a few very large channels
            x = m.to_bf16(g * np.where(rng.random(m.N) < 0.03, 100, 1))
        elif kind == 4:  # any bit pattern, including Inf, NaN and subnormals
            x = rng.integers(0, 65536, m.N)
        elif kind == 5:  # wide exponent range, exercises alignment shifts
            x = m.to_bf16(g * 2.0 ** rng.integers(-20, 1, m.N))
        elif kind == 6:
            x = np.zeros(m.N)
        elif kind == 7:  # one non-zero value
            x = np.zeros(m.N)
            x[rng.integers(m.N)] = rng.integers(0, 65536)
        elif kind == 8:  # matches the sign pattern: all energy in one coefficient
            x = np.where(m.SIGNS, 0xBF80, 0x3F80) ^ (0x8000 * rng.integers(2))
        elif kind == 9:  # near the top of the range, output saturation
            x = rng.integers(0x7E00, 0x7F80, m.N) | (rng.integers(2, size=m.N) << 15)
        elif kind == 10:  # near the bottom, header and output underflow
            x = rng.integers(0, 0x0C00, m.N) | (rng.integers(2, size=m.N) << 15)
        else:  # full-scale, sign-aligned: largest transform and sum values
            x = np.where(m.SIGNS, 0xC07F, 0x407F)
        out[b] = x
    return out


def bias_table(rng):
    """32 blocks of means: ordinary, large, zero and arbitrary bit patterns."""
    t = m.to_bf16(rng.normal(size=(32, m.N)) * 10.0 ** rng.uniform(-3, 3, (32, 1)))
    t[7] = 0
    t[8] = rng.integers(0, 65536, m.N)
    return t


def load_traces(args):
    table, traces = np.zeros((32, m.N), dtype=np.uint16), []
    base = 0
    for a in args:
        path, blocks = a.rsplit(":", 1)
        blocks = int(blocks)
        if base + blocks > 32:
            sys.exit("the traces need more than 32 bias entries")
        data = np.fromfile(path, dtype="<u2").reshape(-1, m.N)
        table[base:base + blocks] = np.fromfile(path.replace(".bf16", ".mean.bf16"), dtype="<u2").reshape(-1, m.N)
        traces.append((data, base, blocks))
        base += blocks
    return table, traces


def main():
    out, seed, bursts = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    rng = np.random.default_rng(seed)
    table, traces = load_traces(sys.argv[4:])
    if not traces:
        table = bias_table(rng)
    with open(out, "wb") as f:
        f.write(struct.pack("<I", bursts))
        f.write(table.astype("<u2").tobytes())
        for i in range(bursts):
            mode = int(rng.choice(m.MODES))
            n = 32 if i % 4 == 0 else int(rng.integers(1, 70))
            if traces:
                t, base, blocks = traces[i % len(traces)]
                at = int(rng.integers(len(t) - n + 1))
                x, first, en = t[at:at + n], at % blocks, 1
            else:
                x, en = stimulus(rng, n), int(rng.integers(4) > 0)
                base, blocks = int(rng.integers(32)), int(rng.integers(1, 33))
                first = int(rng.integers(blocks))
            entry = (base + (first + np.arange(n)) % blocks) % 32
            mean = table[entry] if en else np.zeros((n, m.N), dtype=np.uint16)
            if not traces:  # data close to, or equal to, its mean
                near = rng.random(n) < 0.3
                noise = m.to_bf16(m.from_bf16(mean) * (1 + rng.normal(size=mean.shape) * 0.02 * rng.integers(0, 2, (n, 1))))
                x = np.where(near[:, None], noise, x)
            h, c = m.encode(x, mode, mean)
            y = m.decode(h, c, mode, mean)
            stream = 0
            for b in range(n):
                stream |= m.pack_int(h[b], c[b], mode) << (b * m.block_bits(mode))
            words = -(-n * m.block_bits(mode) // 512)
            f.write(struct.pack("<7I", mode, n, words, en, base, first, blocks))
            f.write(x.astype("<u2").tobytes())
            f.write((((x >> 7) & 255) == 255).any(axis=1).astype("u1").tobytes())
            f.write(stream.to_bytes(words * 64, "little"))
            f.write(y.astype("<u2").tobytes())


main()

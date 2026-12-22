"""Check that attention can run on kvc codes without decompressing them.

The codec stores k as signs * WHT(codes) * scale, and the transform is orthogonal, so

    q . k          = WHT(signs * q) . codes * scale            one transform per query
    sum_i a_i v_i  = signs * WHT(sum_i a_i * scale_i * codes_i)  one transform per output

A code has only 2, 4 or 8 magnitudes. For a key, each query value is therefore added to one of
that many bins and the bins are multiplied at the end. For a value, the few possible products
are formed once per block and each lane selects one. Neither needs a multiplier per lane.

    python3 compressed_attention.py --kvc-dir DIR    DIR holds kvc_model.py
"""
import argparse
import sys

import numpy as np

N = 128


def bf16(kvc, x):
    return kvc.from_bf16(kvc.to_bf16(x)).astype(np.float64)


def split(kvc, header, codes, mode):
    """Header and codes to (scale per block, sign per code, magnitude index per code)."""
    scale = (256 | (header & 255)) / 256 * 2.0 ** ((header >> 8) - 135)
    sign = 1 - 2 * (codes >> (mode - 1))
    return np.where(header >> 8, scale, 0), sign, codes & ((1 << (mode - 1)) - 1)


def attention(q, k, v):
    s = q @ k.T / np.sqrt(N)
    a = np.exp(s - s.max(axis=1, keepdims=True))
    return a / a.sum(axis=1, keepdims=True) @ v


def compressed_attention(kvc, q, kc, k_mode, vc, v_mode):
    signs = 1 - 2.0 * kvc.SIGNS
    hadamard = kvc.wht(np.eye(N, dtype=np.int64))
    qt = bf16(kvc, (q * signs) @ hadamard)

    scale, sign, idx = split(kvc, *kc, k_mode)
    levels = kvc.LVL[k_mode][:1 << (k_mode - 1)]
    bins = np.stack([qt @ (sign * (idx == i)).T for i in range(len(levels))])
    s = np.tensordot(levels, bins, 1) * scale / np.sqrt(N)
    a = np.exp(s - s.max(axis=1, keepdims=True))
    a = bf16(kvc, a / a.sum(axis=1, keepdims=True))

    scale, sign, idx = split(kvc, *vc, v_mode)
    levels = np.array(kvc.LVL[v_mode][:1 << (v_mode - 1)])
    acc = (a * scale) @ (sign * levels[idx])
    return acc @ hadamard * signs


def error(x, ref):
    return float(np.sqrt(((x - ref) ** 2).sum() / (ref ** 2).sum()))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--kvc-dir", required=True)
    ap.add_argument("--tokens", type=int, default=8192)
    args = ap.parse_args()
    sys.path.insert(0, args.kvc_dir)
    import kvc_model as kvc

    rng = np.random.default_rng(0)
    k, v = rng.normal(size=(2, args.tokens, N))
    q = rng.normal(size=(32, N)) + 0.3 * k[rng.integers(args.tokens, size=32)]
    k, v, q = (bf16(kvc, x) for x in (k, v, q))
    exact = attention(q, k, v)
    print("relative RMS error of the attention output, synthetic Gaussian data")
    for km, vm in ((4, 4), (3, 3), (4, 2)):
        kc, vc = kvc.encode(kvc.to_bf16(k), km), kvc.encode(kvc.to_bf16(v), vm)
        decoded = attention(q, *(kvc.from_bf16(kvc.decode(*c, m)).astype(np.float64)
                                 for c, m in ((kc, km), (vc, vm))))
        direct = compressed_attention(kvc, q, kc, km, vc, vm)
        print(f"  K{km} V{vm}: codec loss {error(decoded, exact):.4f}   "
              f"direct vs decompress-first {error(direct, decoded):.5f}")
        if error(direct, decoded) > 0.02:
            sys.exit("direct attention does not match decompress-first attention")

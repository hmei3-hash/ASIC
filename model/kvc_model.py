"""Bit-exact reference model of the KV cache compression unit (kvc).

One block is 128 BF16 values (2048 bits). It becomes a 16-bit header plus
128 codes of 2, 3 or 4 bits:

    mode 2: 272 bits (7.53x)   mode 3: 400 bits (5.12x)   mode 4: 528 bits (3.88x)

Keys at 4 bits and values at 2 bits also average 400 bits, i.e. 5.12x.
A static per-channel mean (BF16, one block of means per block of data) can be
subtracted before encoding and added back after decoding.

Every integer operation here corresponds to one in rtl/; keep them in step.
"""
import math

import numpy as np

N = 128
LOGN = 7
MODES = (2, 3, 4)

# Fixed pseudo-random signs; bit i set means input i is negated. Same constant as kvc_pkg::SIGNS.
SIGNS_HEX = "9e3779b97f4a7c15f39cc0605cedc834"
SIGNS = np.array([(int(SIGNS_HEX, 16) >> i) & 1 for i in range(N)], dtype=bool)


def lloyd_max(bits):
    """Positive-side thresholds and levels, for a unit Gaussian, in units of E|y|."""
    pdf = lambda t: math.exp(-t * t / 2) / math.sqrt(2 * math.pi)
    cdf = lambda t: 0.5 * (1 + math.erf(t / math.sqrt(2)))
    n = 1 << (bits - 1)
    lv = [(i + 0.5) * 3.0 / n for i in range(n)]
    for _ in range(20000):
        th = [0.0] + [(a + b) / 2 for a, b in zip(lv, lv[1:])] + [40.0]
        lv = [(pdf(a) - pdf(b)) / (cdf(b) - cdf(a)) for a, b in zip(th, th[1:])]
    k = math.sqrt(math.pi / 2)  # sigma / E|y|
    return [t * k for t in th[1:-1]], [v * k for v in lv]


# Unsigned Q2.8 tables, 7 thresholds and 8 levels per mode; unused entries sit at full scale.
THR, LVL = {}, {}
for _b in MODES:
    _t, _l = lloyd_max(_b)
    THR[_b] = [round(t * 256) for t in _t] + [1023] * (7 - len(_t))
    LVL[_b] = [round(v * 256) for v in _l] + [1023] * (8 - len(_l))


def block_bits(mode):
    return 16 + N * mode


def wht(x):
    """Unnormalised Walsh-Hadamard transform, natural order, last axis."""
    x = np.array(x, dtype=np.int64)
    for s in range(LOGN):
        h = 1 << s
        y = x.reshape(x.shape[:-1] + (N // (2 * h), 2, h))
        x = np.stack([y[..., 0, :] + y[..., 1, :], y[..., 0, :] - y[..., 1, :]], axis=-2).reshape(x.shape)
    return x


def ilog2(v):
    """Position of the leading one; 0 for v == 0. Exact for v < 2**53."""
    return np.maximum(np.frexp(np.asarray(v, dtype=np.float64))[1] - 1, 0).astype(np.int64)


def bf_add(a, b, subtract=False):
    """BF16 a + b or a - b on bit patterns, with the rounding of rtl/kvc_bfadd.sv."""
    a, b = np.broadcast_arrays(np.asarray(a, dtype=np.int64), np.asarray(b, dtype=np.int64))
    if subtract:
        b = b ^ 0x8000

    def magnitude(v):
        e = (v >> 7) & 255
        return np.where(e == 255, 0x7F7F, np.where(e == 0, 0, v & 0x7FFF))

    am, bm = magnitude(a), magnitude(b)
    swap = bm > am
    hi, lo, sign = np.where(swap, bm, am), np.where(swap, am, bm), np.where(swap, b, a) & 0x8000
    sig = lambda v: np.where(v >> 7, 128 | (v & 127), 0) << 4
    e = hi >> 7
    aligned = sig(lo) >> np.minimum(e - (lo >> 7), 15)
    r = np.where((a ^ b) & 0x8000, sig(hi) - aligned, sig(hi) + aligned)
    q = ilog2(r)
    n = (((r << (12 - q)) >> 4) + 1) >> 1
    e = e + q - 11 + (n >> 8)
    out = np.where(e >= 255, 0x7F7F, (e << 7) | np.where(n >> 8, 0, n & 127))
    return np.where((r == 0) | (e <= 0), 0, sign | out)


def encode(x, mode, mean=None):
    """x: uint16 BF16 bits, shape (B, 128). Returns header (B,) and codes (B, 128).
    mean: optional BF16 bits, broadcastable to x.

    A code is {sign, magnitude index}. Subnormals are read as zero, Inf/NaN as the
    largest finite magnitude.
    """
    x = bf_add(x, 0 if mean is None else mean, subtract=True)
    sign, exp, man = (x >> 15) & 1, (x >> 7) & 255, x & 127
    sig = np.where(exp == 0, 0, 128 | man) << 3
    emax = exp.max(axis=1)
    sh = np.minimum(emax[:, None] - exp, 15)
    mag = (sig + ((1 << sh) >> 1)) >> sh
    y = wht(np.where(sign.astype(bool) ^ SIGNS, -mag, mag))

    ay = np.abs(y)
    total = ay.sum(axis=1)
    assert total.max(initial=0) < 1 << 22
    p = ilog2(total)
    m = np.where(p >= 8, total >> np.maximum(p - 8, 0), total << np.maximum(8 - p, 0))  # 1.8 mantissa
    eh = emax - 24 + p
    live = (total != 0) & (eh > 0)

    t = (np.array(THR[mode])[None, :] * m[:, None]) >> (23 - p)[:, None]
    n = (1 << (mode - 1)) - 1
    idx = (ay[:, :, None] > t[:, None, :n]).sum(axis=2)
    codes = ((y < 0).astype(np.int64) << (mode - 1)) | idx
    header = (eh << 8) | (m & 255)
    return np.where(live, header, 0), np.where(live[:, None], codes, 0)


def decode(header, codes, mode, mean=None):
    header, codes = np.asarray(header, dtype=np.int64), np.asarray(codes, dtype=np.int64)
    eh, m = header >> 8, 256 | (header & 255)
    lv = (np.array(LVL[mode])[None, :] * m[:, None] + 128) >> 8
    mag = np.take_along_axis(lv, codes & ((1 << (mode - 1)) - 1), axis=1)
    z = wht(np.where((codes >> (mode - 1)) & 1, -mag, mag))
    neg = (z < 0) ^ SIGNS
    a = np.abs(z)
    q = ilog2(a)
    sig = np.where(q >= 8, (a >> np.maximum(q - 8, 0)), a << np.maximum(8 - q, 0))  # 1.7 plus round bit
    sig = (sig + 1) >> 1
    e = eh[:, None] - 8 + q + (sig >> 8)
    man = np.where(sig >> 8, 0, sig & 127)
    out = (e << 7) | man
    out = np.where(e >= 255, 0x7F7F, out)
    zero = (a == 0) | (e <= 0) | (eh[:, None] == 0)
    out = np.where(zero, 0, out | (neg.astype(np.int64) << 15))
    return bf_add(out, 0 if mean is None else mean).astype(np.uint16)


def pack_int(header, codes, mode):
    """One block as a Python int: header in bits 15:0, then code 0 upward."""
    v = int(header)
    for i, c in enumerate(codes):
        v |= int(c) << (16 + i * mode)
    return v


def to_bf16(f):
    """Float array to BF16 bits, round to nearest even."""
    u = np.asarray(f, dtype=np.float32).view(np.uint32).astype(np.uint64)
    return ((u + 0x7FFF + ((u >> 16) & 1)) >> 16).astype(np.uint16)


def from_bf16(b):
    return (np.asarray(b, dtype=np.uint32) << 16).view(np.float32)


def roundtrip(f, mode, mean=None):
    """Float array (..., multiple of 128) through the codec; drop-in for quality tests.
    mean: optional float array, broadcastable to f."""
    f = np.asarray(f, dtype=np.float32)
    m = to_bf16(np.broadcast_to(0.0 if mean is None else mean, f.shape)).reshape(-1, N)
    h, c = encode(to_bf16(f).reshape(-1, N), mode, m)
    return from_bf16(decode(h, c, mode, m)).reshape(f.shape)


if __name__ == "__main__":
    rng = np.random.default_rng(0)
    data = {
        "gaussian": rng.normal(size=(4000, N)),
        "laplace": rng.laplace(size=(4000, N)),
        "outlier channels": rng.normal(size=(4000, N)) * np.where(np.arange(N) % 41 == 3, 20, 1),
    }
    for name, d in data.items():
        for b in MODES:
            r = roundtrip(d, b)
            snr = 10 * np.log10((d ** 2).sum() / ((d - r) ** 2).sum())
            print(f"{name:17s} {b} bit  {2048 / block_bits(b):.2f}x  SNR {snr:5.2f} dB")

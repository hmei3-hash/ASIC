"""Bit-exact reference model of the direct attention engine (kva).

The engine computes attention on kvc codes without decompressing them. Every integer
operation here corresponds to one in rtl/kva_*.sv; keep them in step.

A code is {sign, 3-bit magnitude index}, the format of kvc_code_reader. A header is
{eh[7:0], m[7:0]}; the block scale is (256 | m) * 2**(eh - 135), and header 0 is a zero block.
Levels are 5-bit integers, so results are too large by LEVEL_SCALE[mode]. That factor is the
same for a whole pass and software folds it into the softmax scale and the output scale.
"""
import numpy as np

N = 128
QUERIES = 4
Q_BITS = 8                     # transformed query, signed
T_BITS = 12                    # weighted value added to an accumulator, signed
MAX_BLOCKS = 1 << 15           # per accumulation, without overflow of a 27-bit accumulator

# Lloyd-Max levels of kvc rounded to 5-bit integers; unused entries are zero.
LEVELS = {2: [6, 20, 0, 0, 0, 0, 0, 0],
          3: [3, 9, 16, 26, 0, 0, 0, 0],
          4: [1, 4, 7, 10, 13, 17, 22, 29]}
LEVEL_SCALE = {2: 10.554, 3: 9.546, 4: 8.416}


def ilog2(v):
    return np.maximum(np.frexp(np.asarray(v, dtype=np.float64))[1] - 1, 0).astype(np.int64)


def wht(x):
    """Constant geometry, as in the RTL. Seven rounds give natural order."""
    x = np.asarray(x, dtype=np.int64)
    for _ in range(7):
        a, b = x[..., :N // 2], x[..., N // 2:]
        x = np.stack([a + b, a - b], axis=-1).reshape(x.shape)
    return x


def shift_round(mag, sh, limit):
    """Right shift with round half up, saturated."""
    mag, sh = np.asarray(mag, dtype=np.int64), np.asarray(sh, dtype=np.int64)
    return np.minimum((mag + ((np.int64(1) << sh) >> 1)) >> sh, limit)


def with_sign(neg, mag):
    return np.where(neg, -mag, mag)


def load_query(q, signs):
    """q: uint16 BF16 bits (128,). Returns codes (128,) and exponent eq; value = codes * 2**eq."""
    q = np.asarray(q, dtype=np.int64)
    sign, exp, man = (q >> 15) & 1, (q >> 7) & 255, q & 127
    man, exp = np.where(exp == 255, 127, man), np.where(exp == 255, 254, exp)
    sig = np.where(exp == 0, 0, 128 | man) << 3
    emax = int(exp.max())
    mag = shift_round(sig, np.minimum(emax - exp, 15), 2047)
    y = wht(with_sign(sign ^ signs, mag))
    p = int(ilog2(np.bitwise_or.reduce(np.abs(y))))
    sh = max(p - (Q_BITS - 2), 0)
    codes = with_sign(y < 0, shift_round(np.abs(y), sh, (1 << (Q_BITS - 1)) - 1))
    return codes, emax - 137 + sh


def levels(codes, mode):
    lv = np.array(LEVELS[mode])[codes & 7]
    return with_sign(codes >> 3, lv)


def score(qcodes, eq, header, codes, mode):
    """One query against blocks: header (B,), codes (B, 128). Returns float32 bits (B,)."""
    header = np.asarray(header, dtype=np.int64)
    dot = levels(codes, mode) @ qcodes
    prod = dot * (256 | (header & 255))
    mag = np.abs(prod)
    p = ilog2(mag)
    man = np.where(p >= 23, mag >> np.maximum(p - 23, 0), mag << np.maximum(23 - p, 0)) & 0x7FFFFF
    e = p + eq + (header >> 8) - 8
    out = np.where(e >= 255, 0x7F7FFFFF, (np.clip(e, 0, 255) << 23) | man)
    out = np.where((e <= 0) | (mag == 0) | (header == 0), 0, out | ((prod < 0).astype(np.int64) << 31))
    return out.astype(np.uint32)


def accumulate(acc, weights, header, codes, mode, eref):
    """acc (4, 128) += weights * blocks, at 2 or 3 bits per value.

    weights: (B, 4), unsigned Q0.16. eref >= every eh.
    """
    header, weights = np.asarray(header, dtype=np.int64), np.asarray(weights, dtype=np.int64)
    acc = np.array(acc, dtype=np.int64)
    u = weights * (256 | (header & 255))[:, None]
    sh = np.clip(eref - (header >> 8), 0, 31) + 19
    lv = levels(codes, mode)
    for i in range(len(header)):
        if header[i]:
            t = shift_round(u[i][:, None] * np.abs(lv[i])[None, :], sh[i], (1 << (T_BITS - 1)) - 1)
            acc += with_sign(lv[i][None, :] < 0, t)
    return acc


def drain(acc, eref, signs):
    """One accumulator row (128,) to BF16 bits (128,)."""
    p = int(ilog2(np.bitwise_or.reduce(np.abs(acc))))
    sh = max(p - 14, 0)
    y = wht(with_sign(acc < 0, shift_round(np.abs(acc), sh, 32767)))
    a = np.abs(y)
    p = ilog2(a)
    sig = np.where(p >= 8, a >> np.maximum(p - 8, 0), a << np.maximum(8 - p, 0))
    sig = (sig + 1) >> 1
    e = p + sh + eref - 5 + (sig >> 8)
    out = np.where(e >= 255, 0x7F7F, (np.clip(e, 0, 255) << 7) | np.where(sig >> 8, 0, sig & 127))
    neg = (y < 0) ^ signs.astype(bool)
    return np.where((a == 0) | (e <= 0), 0, out | (neg.astype(np.int64) << 15)).astype(np.uint16)

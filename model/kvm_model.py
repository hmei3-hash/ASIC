"""Bit-exact reference model of the learned-basis codec (kvm).

A block is 128 BF16 values of one token. The codec is
    align -> undo RoPE (keys) -> subtract mean -> 128 x 128 matrix -> scale -> quantise
and the decoder runs the same steps backwards. Matrix, widths, scales and means come from
offline calibration and are static, so every block has a fixed, known size.

Components are sorted by falling variance and share one code width (0..8 bits) per group of
8, so a group is a whole number of bytes. A block is a 16-bit header {exponent, mantissa}
followed by its groups, each as 8 two's complement codes, component 0 in the low bits.

Every integer operation here corresponds to one in rtl/kvm_*.sv; keep them in step.
"""
import dataclasses
import math

import numpy as np

N, GROUP, NG = 128, 8, 16
FIX = 18      # aligned input sample, signed
ROT = 20      # rotated sample, signed
XW = 10       # encoder matrix input, signed
CW = 12       # decoder matrix input, signed
STAGES = 12   # CORDIC iterations
PH = 18       # phase bits used by the CORDIC, one turn = 2**PH
GAIN = math.prod(math.sqrt(1 + 4.0 ** -i) for i in range(STAGES))
ATAN = [round(math.atan(2.0 ** -i) / (2 * math.pi) * 2 ** PH) for i in range(STAGES)]

# Best uniform mid-rise step for a unit Gaussian, by code width (index 0 unused)
STEP = [0, 1.5956, 0.9957, 0.5860, 0.3352, 0.1881, 0.1041, 0.0569, 0.0308]


@dataclasses.dataclass
class Table:
    """What the hardware stores for one 128 x 128 matrix. Exponents are plain integers."""
    u: np.ndarray         # (128 channels, 128 components), -127..127
    width: np.ndarray     # (16,) code width per group, never increasing
    em: np.ndarray        # (128,) encoder scale em / 256 * 2**-es; 0 or 128..255
    es: np.ndarray        # (128,) 0..31
    kq: np.ndarray        # (16,) quantiser gain, 15 bits, 6 of them fraction
    ee: int               # added to the header exponent
    enc_mean: np.ndarray  # (128,) int16
    enc_me: int
    d: np.ndarray         # (128,) decoder step, 0..1023
    ds: int               # right shift after the step product
    de: int               # added to the exponent of the decoder matrix output
    dec_mean: np.ndarray  # (128,) int16
    dec_me: int
    rotated: bool         # keys: undo RoPE before encoding, redo it after decoding

    @property
    def bits(self):
        return 16 + GROUP * int(self.width.sum())


def _fix_mean(mean):
    top = np.abs(mean).max()
    if top == 0:
        return np.zeros(N, dtype=np.int64), -200
    e = math.frexp(top)[1] - 15
    return np.clip(np.round(mean / 2.0 ** e), -32767, 32767).astype(np.int64), e


def make_table(basis, sd, mean, width, rotated):
    """basis: orthonormal (128, 128), column i is component i, by falling sd. mean: per channel,
    with RoPE undone for keys. width: 16 group widths. rotated: True for keys."""
    basis, sd, mean = (np.asarray(a, dtype=np.float64) for a in (basis, sd, mean))
    width = np.asarray(width, dtype=np.int64)
    assert (np.diff(width) <= 0).all() and 0 <= width.min() and 0 < width.max() <= 8
    gain = GAIN if rotated else 1.0   # each CORDIC pass scales by this
    on = np.repeat(width, GROUP) > 0
    n_on = int(on.sum())
    sd = np.maximum(sd, sd[0] * 1e-6)
    col = np.abs(basis).max(0) / 127
    u = np.round(basis / col).astype(np.int64)

    r = np.where(on, col / sd, 0)     # component / sd = r * (matrix output) / gain
    top = r.max() * 256 / 255
    fr, ex = np.frexp(np.where(on, r / top, 0.5))
    em = np.where(on, np.minimum(np.round(fr * 256), 255), 0).astype(np.int64)
    es = np.where(on, np.minimum(-ex, 31), 0).astype(np.int64)
    step = np.array([STEP[w] for w in width])
    kq = np.round(64 * math.sqrt(n_on) / np.maximum(step, 1e-9)) * (width > 0)
    ee = 128 - round(math.log2(gain * math.sqrt(n_on) / top))

    d = np.repeat(step, GROUP) * sd * col * top / (2 * gain ** 2 * math.sqrt(n_on))
    de = math.ceil(math.log2(d.max() / 1023))
    d = np.round(d / 2.0 ** de).astype(np.int64)
    peak = float((d * 2.0 ** np.repeat(width, GROUP)).max() * 511)
    ds = max(0, math.ceil(math.log2(peak / (2 ** (CW - 1) - 1))))
    enc_mean, enc_me = _fix_mean(mean * gain)
    dec_mean, dec_me = _fix_mean(mean / gain)
    return Table(u, width, em, es, kq.astype(np.int64), ee, enc_mean, enc_me,
                 d, ds, de + ds - ee - 8, dec_mean, dec_me, rotated)


def table_words(tab, head_dim=128):
    """The table as (kind, word, 64 bytes) writes for the load port, see rtl/kvm_tables.sv."""
    out = []
    for g in range(NG):
        for s in range(16):
            out.append((0, g << 4 | s, tab.u[8 * s:8 * s + 8, 8 * g:8 * g + 8].astype(np.int8).tobytes()))
    scalar = sum(int(w) << 4 * i for i, w in enumerate(tab.width))
    for at, width, v in ((64, 5, tab.ds), (69, 12, tab.de), (81, 12, tab.dec_me), (96, 12, tab.ee), (108, 12, tab.enc_me)):
        scalar |= (int(v) & ((1 << width) - 1)) << at
    out.append((1, 0, scalar.to_bytes(64, "little")))
    lane = np.stack(pairs(head_dim), axis=1).ravel()
    for word, v in ((1, tab.d), (5, tab.es << 8 | tab.em), (9, tab.dec_mean), (13, tab.enc_mean[lane])):
        for q in range(4):
            out.append((1, word + q, (v[32 * q:32 * q + 32] & 0xFFFF).astype("<u2").tobytes()))
    out.append((1, 17, tab.kq.astype("<u2").tobytes() + bytes(32)))
    return out


def freq_words(freq):
    return [(2, q, freq[16 * q:16 * q + 16].astype("<u4").tobytes()) for q in range(4)]


def ilog2(v):
    """Position of the leading one; 0 for v == 0. Exact for 0 <= v < 2**62."""
    v = np.asarray(v, dtype=np.int64)
    hi = v >> 31
    f = lambda a: np.frexp(a.astype(np.float64))[1].astype(np.int64) - 1
    return np.where(hi > 0, f(hi) + 31, np.maximum(f(v & 0x7FFFFFFF), 0))


def shift(v, s):
    """v * 2**s, rounding down."""
    s = np.asarray(s)
    return np.where(s >= 0, v << np.clip(s, 0, 62), v >> np.clip(-s, 0, 62))


def _add_mean(v, e, mean, me):
    """v * 2**e + mean * 2**me on the larger exponent."""
    top = np.maximum(e, me)
    return shift(v, e - top) + shift(np.broadcast_to(mean, v.shape), me - top), top


def _normalise(v, e, width):
    """Shift each row so that its largest value just fits in `width` signed bits; round half up."""
    top = np.bitwise_or.reduce(v ^ (v >> 63), axis=1)[:, None]
    s = ilog2(top) - (width - 2)
    out = shift(2 * v, -s) + 1 >> 1
    lim = (1 << (width - 1)) - 1
    return np.clip(out, -lim, lim), e + s, top[:, 0] == 0


def pairs(head_dim):
    """Channel numbers of the 64 rotated pairs. Frequency table entry p belongs to pair p."""
    h = head_dim // 2
    a = np.arange(N).reshape(-1, 2, h)
    return a[:, 0].ravel(), a[:, 1].ravel()


def freq_table(inv_freq, head_dim):
    """64 entries of rotation per token, in turns, Q0.32."""
    f = np.round(np.asarray(inv_freq, dtype=np.float64) / (2 * math.pi) * 2 ** 32).astype(np.int64)
    assert len(f) == head_dim // 2
    return np.tile(f, N // head_dim)


def rotate(v, pos, freq, head_dim, undo):
    """Rotate each channel pair by pos * freq turns, times GAIN. One shift-add step per stage."""
    a, b = pairs(head_dim)
    ph = ((np.asarray(pos, dtype=np.int64)[:, None] * freq) & 0xFFFFFFFF) >> (32 - PH)
    if undo:
        ph = -ph
    ph = (ph + (1 << (PH - 1)) & ((1 << PH) - 1)) - (1 << (PH - 1))
    far = np.abs(2 * ph + 1) > 1 << (PH - 1)     # outside +-1/4 turn
    x, y = np.where(far, -v[:, a], v[:, a]), np.where(far, -v[:, b], v[:, b])
    ph = np.where(far, ph - np.where(ph < 0, -1, 1) * (1 << (PH - 1)), ph)
    for i, t in enumerate(ATAN):
        s = ph < 0
        x, y = np.where(s, x + (y >> i), x - (y >> i)), np.where(s, y - (x >> i), y + (x >> i))
        ph = np.where(s, ph + t, ph - t)
    out = np.empty_like(v)
    out[:, a], out[:, b] = x, y
    return out


def _isqrt(v):
    r = np.sqrt(v.astype(np.float64)).astype(np.int64)
    r -= r * r > v
    return r + ((r + 1) * (r + 1) <= v)


def encode(x, tab, pos=None, freq=None, head_dim=128):
    """x: BF16 bits (B, 128), all coded with the same table. Returns headers (B,) and codes (B, 128)."""
    x = np.asarray(x, dtype=np.int64)
    exp, man = (x >> 7) & 255, x & 127
    man = np.where(exp == 255, 127, man)          # Inf/NaN: largest finite value
    exp = np.minimum(exp, 254)
    sig = np.where(exp == 0, 0, 128 | man) << (FIX - 9)
    emax = exp.max(axis=1, keepdims=True)
    v = sig >> np.minimum(emax - exp, 31)
    v = np.where(x >> 15 & 1, -v, v)
    if tab.rotated:
        v = rotate(v, pos, freq, head_dim, undo=True)
    v, e = _add_mean(v, emax - 134 - (FIX - 9), -tab.enc_mean << 4, tab.enc_me - 4)
    v, e, dead = _normalise(v, e, XW)

    t = np.rint(v.astype(np.float64) @ tab.u.astype(np.float64)).astype(np.int64)
    z = t * tab.em >> (8 + tab.es)
    total = (z * z).sum(axis=1)
    a = ilog2(total) >> 1
    m = _isqrt(shift(total, 16 - 2 * a))          # 256..511
    rcp = (1 << 18) // np.maximum(m, 1)
    zn = shift(z, (14 - a)[:, None])
    kq, w = np.repeat(tab.kq, GROUP), np.repeat(tab.width, GROUP)
    q = (zn * rcp[:, None] >> 10) * kq >> 20
    half = 1 << np.maximum(w - 1, 0)
    q = np.where(w > 0, np.clip(q, -half, half - 1), 0)
    eh = np.minimum(a + e[:, 0] + tab.ee, 255)
    live = ~dead & (total != 0) & (eh > 0)
    return np.where(live, eh << 8 | m & 255, 0), np.where(live[:, None], q, 0)


def dequantise(header, codes, tab):
    """Amplitudes fed to the inverse transform and their exponent."""
    m = np.where(header == 0, 0, 256 | header & 255)
    w = np.repeat(tab.width, GROUP)
    return np.where(w > 0, (2 * codes + 1) * m[:, None], 0), header >> 8


def inverse(amp, e, tab, pos=None, freq=None, head_dim=128):
    """amp: (B, 128) signed 18-bit amplitudes per component. Returns BF16 bits (B, 128)."""
    c = (amp * tab.d * 2 >> tab.ds) + 1 >> 1
    lim = (1 << (CW - 1)) - 1
    c = np.clip(c, -lim, lim)
    s = np.rint(c.astype(np.float64) @ tab.u.T.astype(np.float64)).astype(np.int64)
    v, e = _add_mean(s, np.asarray(e)[:, None] + tab.de, tab.dec_mean << 10, tab.dec_me - 10)
    v, e, dead = _normalise(v, e, ROT - 2)
    if tab.rotated:
        v = rotate(v, pos, freq, head_dim, undo=False)
    a = np.abs(v)
    q = ilog2(a)
    sig = shift(a, 8 - q) + 1 >> 1                # 1.7 after rounding, bit 8 is the carry
    e = e + q + 127 + (sig >> 8)
    out = np.where(e >= 255, 0x7F7F, e << 7 | np.where(sig >> 8, 0, sig & 127))
    return np.where((a == 0) | (e <= 0) | dead[:, None], 0, out | (v < 0).astype(np.int64) << 15).astype(np.uint16)


def decode(header, codes, tab, pos=None, freq=None, head_dim=128):
    header, codes = np.asarray(header, dtype=np.int64), np.asarray(codes, dtype=np.int64)
    return inverse(*dequantise(header, codes, tab), tab, pos, freq, head_dim)


def pack_int(header, codes, tab):
    """One block as a Python int, tab.bits long."""
    v, at = int(header), 16
    for i, c in enumerate(codes):
        w = int(tab.width[i // GROUP])
        v |= (int(c) & ((1 << w) - 1)) << at
        at += w
    return v


def allocate(var, target, even_rows=None):
    """Group widths by reverse water-filling. var: (blocks, 128) component variances, falling along
    each row; blocks may span layers. target: mean code bits per value. even_rows: list of row index
    lists (one token vector each) whose widths must sum to an even number."""
    v = np.log2(np.maximum(np.asarray(var, dtype=np.float64), 1e-30)).reshape(-1, NG, GROUP).mean(2) / 2
    lo, hi = -80.0, 80.0
    for _ in range(80):
        t = (lo + hi) / 2
        b = np.clip(np.round(v - t), 0, 8)
        lo, hi = (t, hi) if b.mean() > target else (lo, t)
    b = np.clip(np.round(v - hi), 0, 8).astype(np.int64)
    b[:, 0] = np.maximum(b[:, 0], 1)
    for rows in even_rows or []:
        if b[rows].sum() % 2:         # drop the least useful bit
            best = None
            for r in rows:
                for g in range(NG):
                    last = g == NG - 1 or b[r, g + 1] < b[r, g]
                    if last and b[r, g] > (g == 0):
                        cost = v[r, g] - b[r, g]
                        best = min(best or (cost, r, g), (cost, r, g))
            b[best[1], best[2]] -= 1
    return b


def to_bf16(f):
    """Float array to BF16 bits, round to nearest even."""
    u = np.asarray(f, dtype=np.float32).view(np.uint32).astype(np.uint64)
    return ((u + 0x7FFF + ((u >> 16) & 1)) >> 16).astype(np.uint16)


def from_bf16(b):
    return (np.asarray(b, dtype=np.uint32) << 16).view(np.float32)

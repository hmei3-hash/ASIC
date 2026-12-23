"""Bit-exact model of kva_vsum, the weighted sum of V blocks in the 4.1x learned-basis format.

A block is 128 signed codes q of up to 8 bits and a header {eh[7:0], m[7:0]}; header 0 is a zero
block. Component j of the block is

    (2 * q[j] + 1) * (256 | m) * 2**eh * step[j],    or 0 if the format gives component j no bits.

step[j] is fixed per layer and holds all constant factors. It is left out of the sum and applied once to the result, before the
inverse transform. Weights are unsigned Q0.16. Scale them so that the largest of a pass is near 1:
products below 2**-14 of full scale are lost. If they are scaled by a power of two, subtract it from
the exponent of the result, because the mean that the codec adds belongs to weights that sum to 1.
"""
import numpy as np

N = 128
QUERIES = 4
U_BITS = 14                    # weight times block scale, unsigned
A_BITS = 38                    # accumulator, signed
OUT_BITS = 18                  # mantissa of the result, signed
MAX_BLOCKS = 1 << 15           # per sum, without overflow


def accumulate(acc, weights, header, codes, live, eref):
    """acc (4, 128) += weights (B, 4) * blocks (B, 128). eref >= every eh; live masks components."""
    header, weights = np.asarray(header, dtype=np.int64), np.asarray(weights, dtype=np.int64)
    sh = np.clip(eref - (header >> 8), 0, 31) + 25 - U_BITS
    full = weights * (256 | (header & 255))[:, None]
    u = (full + (np.int64(1) << (sh[:, None] - 1))) >> sh[:, None]
    u = np.where(header[:, None] == 0, 0, u)
    terms = np.where(np.asarray(live, dtype=bool), 2 * np.asarray(codes, dtype=np.int64) + 1, 0)
    return np.asarray(acc, dtype=np.int64) + u.T @ terms


def headroom(step, step_shift, limit):
    """Free bits that keep mantissa * step >> step_shift within the limit of the inverse transform.

    The codec sizes its step product for single blocks, whose components with short codes are small.
    In a sum any component can be the largest."""
    worst = float(np.max(step)) * ((1 << (OUT_BITS - 1)) - 1) / 2.0 ** step_shift
    return max(int(np.ceil(np.log2(worst / limit))), 0)


def drain(row, eref, free=0):
    """One accumulator row to (mantissas, exponent): component j is mantissa * 2**exponent * step[j]."""
    row = np.asarray(row, dtype=np.int64)
    top = int(np.bitwise_or.reduce(row ^ (row >> 63)))
    sh = max(top.bit_length() + free - (OUT_BITS - 1), 0)
    man = np.minimum((row + ((1 << sh) >> 1)) >> sh, (1 << (OUT_BITS - 1)) - 1)
    return man, sh + eref + 9 - U_BITS

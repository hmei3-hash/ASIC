"""Software copy of the signature in rtl/common/fv_trace.sv."""
POLY = 0x42F0E1EBA9EA3693
M64 = (1 << 64) - 1


def signature(records):
    """records: iterable of tuples of 32-bit words, word 0 = data[31:0]."""
    sig = 0
    for rec in records:
        fold = 0
        for i, w in enumerate(rec):
            r = 11 * i % 64
            fold ^= ((w << r) | (w >> (64 - r))) & M64
        sig = ((sig << 1) & M64) ^ (POLY if sig >> 63 else 0) ^ fold
    return sig

"""Test vectors for kvm_top from the reference model.

usage: gen_kvm.py OUT SEED RUNS [TABLES.npz REF.npz]

Without the two .npz files, matrices, widths and data are random and include the awkward cases:
zero-width groups, 8-bit groups, zero blocks, Inf/NaN, denormals, huge and tiny values. With
them, one layer of a real model is used: its calibrated tables and its recorded KV cache.

File, little-endian: u32 {head64, writes, runs, sums}; writes of {u32 kind, mat, word; 64 bytes};
runs; sums. See tb/tb_kvm.cpp for the last two.
"""
import os
import struct
import sys

import numpy as np

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import kvm_model as kvm

NMAT = 8


def random_setup(rng):
    head_dim = int(rng.choice([64, 128]))
    freq = kvm.freq_table(1e4 ** (-np.arange(head_dim // 2) / (head_dim // 2)), head_dim)
    tables, rows = [], []
    for m in range(NMAT):
        basis = np.linalg.qr(rng.normal(size=(128, 128)))[0]
        sd = np.sort(np.exp(rng.normal(size=128) * rng.choice([0.3, 1, 2])))[::-1] * 10.0 ** rng.integers(-3, 4)
        kind = rng.integers(4)
        width = [np.sort(rng.integers(0, 9, 16))[::-1], np.full(16, rng.integers(1, 9)),
                 np.r_[rng.integers(1, 9), np.zeros(15, int)],
                 kvm.allocate(sd[None] ** 2, 3.8)[0]][kind].copy()
        if m in (3, 7):     # the widest first beat there is: 66 bytes with G = 8
            width = np.r_[np.full(8, 8), np.sort(rng.integers(0, 9, 8))[::-1]]
        width[0] = max(width[0], 1)
        mean = rng.normal(size=128) * sd.mean() * rng.choice([0, 1, 30])
        tables.append(kvm.make_table(basis, sd, mean, width, m < 4))
        rows.append((basis, sd, mean))

    def blocks(mats, pos):
        x = np.empty((len(mats), 128), np.uint16)
        for i, m in enumerate(mats):
            basis, sd, mean = rows[m]
            v = basis @ (rng.normal(size=128) * sd) * rng.choice([1, 1, 0.1, 5]) + mean
            x[i] = kvm.to_bf16(v)
            special = rng.integers(16)
            at = rng.integers(0, 128, 3)
            if special == 0:
                x[i] = 0
            elif special == 1:
                x[i, at] = [0x7F80, 0xFF80, 0x7FC1]
            elif special == 2:
                x[i] = rng.integers(0, 65536, 128)
            elif special == 3:
                x[i, at] = [0x0001, 0x8000, 0x007F]
            elif special == 4:
                x[i] = rng.integers(0, 2, 128) << 15 | rng.integers(1, 12) << 7 | rng.integers(0, 128, 128)
            elif special == 5:
                x[i] = 0
                x[i, at[0]] = rng.integers(0, 65536)
        return x

    def run():
        rot = bool(rng.integers(2))
        length = int(rng.integers(1, 5))
        base = (0 if rot else 4) + int(rng.integers(0, 5 - length))
        first, n = int(rng.integers(length)), int(rng.choice([1, 2, 3, 5, 17, 40]))
        pos = int(rng.integers(0, 1 << int(rng.integers(1, 21))))
        pos = min(pos, (1 << 20) - n)
        mats = base + (first + np.arange(n)) % length
        p = pos + (first + np.arange(n)) // length
        return rot, base, first, length, pos, mats, p, blocks(mats, p)
    return head_dim, freq, tables, run


def real_setup(rng, tables_npz, ref_npz):
    t, r = np.load(tables_npz), np.load(ref_npz)
    head_dim = int(t["head_dim"])
    freq = kvm.freq_table(t["inv_freq"], head_dim)
    layer = int(rng.integers(t["width_g8"].shape[1]))
    nb = t["width_g8"].shape[2]
    tables = []
    for kind in (0, 1):
        for b in range(nb):
            tables.append(kvm.make_table(t["coef_float"][kind, layer, b].T, t["std"][kind, layer, b],
                                         t["mean"][kind, layer, 128 * b:128 * b + 128],
                                         t["width_g8"][kind, layer, b], kind == 0))
    x, positions = r["x_bf16"][:, layer], r["pos"]

    def run():
        kind = int(rng.integers(2))
        n = int(rng.choice([1, 7, 32, 64]))
        # recorded tokens need not be consecutive, so take a stretch that is
        ok = [s for s in range(len(positions)) if s + n // nb + 1 < len(positions)
              and positions[s + n // nb + 1] - positions[s] == n // nb + 1]
        s, first = int(rng.choice(ok)), int(rng.integers(nb))
        k = first + np.arange(n)
        mats, tok = kind * nb + k % nb, s + k // nb
        data = x[kind].reshape(len(positions), nb, 128)[tok, k % nb]
        return kind == 0, kind * nb, first, nb, int(positions[s]), mats, positions[tok], data
    return head_dim, freq, tables, run


def main():
    out, seed, runs = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
    rng = np.random.default_rng(seed)
    head_dim, freq, tables, run = real_setup(rng, *sys.argv[4:6]) if len(sys.argv) > 4 else random_setup(rng)
    writes = [(k, 0, w, d) for k, w, d in kvm.freq_words(freq)]
    for m, tab in enumerate(tables):
        writes += [(k, m, w, d) for k, w, d in kvm.table_words(tab, head_dim)]
    sums = 4 * runs
    with open(out, "wb") as f:
        f.write(struct.pack("<4I", head_dim == 64, len(writes), runs, sums))
        for k, m, w, d in writes:
            f.write(struct.pack("<3I", k, m, w) + d)
        err = power = bits = values = 0.0
        for _ in range(runs):
            rot, base, first, length, pos, mats, p, x = run()
            n = len(mats)
            header, codes = np.zeros(n, np.int64), np.zeros((n, 128), np.int64)
            dec = np.zeros((n, 128), np.uint16)
            for m in np.unique(mats):
                i = mats == m
                header[i], codes[i] = kvm.encode(x[i], tables[m], p[i], freq, head_dim)
                dec[i] = kvm.decode(header[i], codes[i], tables[m], p[i], freq, head_dim)
            packed = b"".join(kvm.pack_int(h, c, tables[m]).to_bytes(tables[m].bits // 8, "little")
                              for h, c, m in zip(header, codes, mats))
            sizes = np.array([tables[m].bits // 8 for m in mats])
            f.write(struct.pack("<7I", rot, base, first, length, pos, n, len(packed)))
            f.write(mats.astype("<u4").tobytes() + sizes.astype("<u4").tobytes())
            f.write(((x >> 7 & 255) == 255).any(1).astype("<u4").tobytes())
            f.write(x.astype("<u2").tobytes() + packed)
            f.write(header.astype("<u2").tobytes() + codes.astype("i1").tobytes() + dec.astype("<u2").tobytes())
            if len(sys.argv) > 4:
                a, b = kvm.from_bf16(x).astype(float), kvm.from_bf16(dec).astype(float)
                err, power = err + ((a - b) ** 2).sum(), power + (a ** 2).sum()
            bits, values = bits + 8 * len(packed), values + x.size
        for _ in range(sums):
            m = int(rng.integers(len(tables)))
            tab = kvm.dataclasses.replace(tables[m], rotated=False)
            on = np.repeat(tab.width, 8) > 0
            amp = rng.integers(-1 << 17, 1 << 17, 128) >> rng.integers(0, 17)
            amp = np.where(on, amp, 0)
            e = int(rng.integers(-40, 300))
            want = kvm.inverse(amp[None], np.array([e]), tab)[0]
            f.write(struct.pack("<2Ii", m, int(tab.width[8] > 0) + 1, e))
            f.write(amp.astype("<i4").tobytes() + want.astype("<u2").tobytes())
    note = f", error {10 * np.log10(err / power):.2f} dB" if power else ""
    print(f"{out}: {runs} runs, {16 * values / bits:.3f}x{note}")


main()

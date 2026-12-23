"""Test vectors for kvt_top from the reference models of the codec and of kva_vsum.

usage: gen_tile.py OUT SEED RUNS BLOCKS [TABLES.npz REF.npz]

Without the .npz files, matrices and data are random. With them, one layer of a real model is used:
its calibrated tables, its recorded K and V, and weights from a softmax over the decoded K.
BLOCKS is the length of every run, or 0 for random lengths.

File, little-endian: u32 {head64, table writes, K runs, V runs}; writes of {u32 kind, mat, word;
64 bytes}; K runs; V runs. See tb_tile.cpp for the last two.
"""
import struct
import sys
from pathlib import Path

import numpy as np

root = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(root / "model"), str(root.parent / "model")]
import kva_vsum_model as vs
import kvm_model as kvm

NMAT = 8                       # 0-3 for K, 4-7 for V


def random_setup(rng):
    head_dim = int(rng.choice([64, 128]))
    freq = kvm.freq_table(1e4 ** (-np.arange(head_dim // 2) / (head_dim // 2)), head_dim)
    tables, rows = [], []
    for m in range(NMAT):
        basis = np.linalg.qr(rng.normal(size=(128, 128)))[0]
        sd = np.sort(np.exp(rng.normal(size=128) * rng.choice([0.3, 1, 2])))[::-1] * 10.0 ** rng.integers(-3, 4)
        width = [np.sort(rng.integers(0, 9, 16))[::-1], np.full(16, rng.integers(1, 9)),
                 np.r_[rng.choice([1, rng.integers(1, 9)]), np.zeros(15, int)], kvm.allocate(sd[None] ** 2, 3.8)[0]][rng.integers(4)].copy()
        width[0] = max(width[0], 1)
        mean = rng.normal(size=128) * sd.mean() * rng.choice([0, 1, 30])
        tables.append(kvm.make_table(basis, sd, mean, width, m < 4))
        rows.append((basis, sd, mean))

    def data(m, n):
        basis, sd, mean = rows[m]
        v = (rng.normal(size=(n, 128)) * sd * rng.choice([1, 1, 0.1, 5], size=(n, 1))) @ basis.T + mean
        x = kvm.to_bf16(v)
        x[rng.random(n) < 0.05] = 0
        return x, int(rng.integers(0, (1 << 20) - n))
    return head_dim, freq, tables, data


def real_setup(rng, tables_npz, ref_npz):
    t, r = np.load(tables_npz), np.load(ref_npz)
    head_dim = int(t["head_dim"])
    layer = int(rng.integers(t["width_g8"].shape[1]))
    nb = t["width_g8"].shape[2]
    tables = [kvm.make_table(t["coef_float"][k, layer, b % nb].T, t["std"][k, layer, b % nb],
                             t["mean"][k, layer][128 * (b % nb):][:128], t["width_g8"][k, layer, b % nb], k == 0)
              for k in (0, 1) for b in range(4)]
    x = r["x_bf16"][:, layer]

    def data(m, n):
        """Recorded blocks in random order, as if at consecutive positions."""
        at = rng.integers(0, x.shape[1], n)
        return x[m // 4, at][:, 128 * (m % 4 % nb):][:, :128], int(rng.integers(0, 4096))
    return head_dim, kvm.freq_table(t["inv_freq"], head_dim), tables, data


def packed(header, codes, tab):
    return b"".join(kvm.pack_int(h, c, tab).to_bytes(tab.bits // 8, "little") for h, c in zip(header, codes))


def attention(rng, k):
    """Weights (n, 4) of four queries that resemble some of the keys. They sum to 1."""
    k = kvm.from_bf16(k).astype(float)
    k = np.nan_to_num(k / max(np.abs(k).max(), 1e-30))
    q = k[rng.integers(0, len(k), 4)] + rng.normal(size=(4, 128)) * k.std()
    s = k @ q.T
    s *= rng.choice([1, 4, 12]) / max(s.std(), 1e-30)
    w = np.exp(s - s.max(0))
    return w / w.sum(0)


def main():
    out, seed, runs, blocks = sys.argv[1], *map(int, sys.argv[2:5])
    rng = np.random.default_rng(seed)
    head_dim, freq, tables, data = real_setup(rng, *sys.argv[5:7]) if len(sys.argv) > 5 else random_setup(rng)
    writes = [(k, 0, w, d) for k, w, d in kvm.freq_words(freq)]
    free = []
    for m, tab in enumerate(tables):
        on = np.repeat(tab.width, 8) > 0
        free.append(min(vs.headroom(tab.d[on], tab.ds, 2047), 7))
        for k, w, d in kvm.table_words(tab, head_dim):
            if (k, w) == (1, 0):
                d = (int.from_bytes(d, "little") | free[m] << 120).to_bytes(64, "little")
            writes.append((k, m, w, d))
    err = np.zeros(3)
    with open(out, "wb") as f:
        f.write(struct.pack("<4I", head_dim == 64, len(writes), runs, runs))
        for k, m, w, d in writes:
            f.write(struct.pack("<3I", k, m, w) + d)
        vruns = []
        for r in range(runs):
            n = blocks or int(rng.choice([1, 2, 3, 7, 40, 150]))
            m = int(rng.integers(4))
            x, pos = data(m, n)
            p = pos + np.arange(n)
            h, c = kvm.encode(x, tables[m], p, freq, head_dim)
            dec = kvm.decode(h, c, tables[m], p, freq, head_dim)
            mem = packed(h, c, tables[m])
            f.write(struct.pack("<4I", m, n, pos, len(mem)) + mem + x.astype("<u2").tobytes() + dec.astype("<u2").tobytes())

            m = 4 + int(rng.integers(4))
            tab = tables[m]
            x, _ = data(m, n)
            h, c = kvm.encode(x, tab)
            w = attention(rng, dec)
            wexp = int(np.floor(-np.log2(w.max())))
            w16 = np.minimum(np.round(w * 2.0 ** (wexp + 16)), 65535).astype(np.int64)
            top = int((h >> 8).max())
            slack = min(int(rng.integers(3)), 255 - top)
            eref = top + slack
            acc = vs.accumulate(np.zeros((4, 128)), w16, h, c, np.repeat(tab.width, 8) > 0, eref)
            want = np.empty((4, 128), np.uint16)
            for q in range(4):
                man, e = vs.drain(acc[q], eref, free[m])
                want[q] = kvm.inverse(man[None], np.array([e - wexp]), tab)[0]
            mem = packed(h, c, tab)
            vruns.append(struct.pack("<6I", m, n, len(mem), eref, wexp, slack) + mem + x.astype("<u2").tobytes() + w16.astype("<u2").tobytes()
                         + want.astype("<u2").tobytes())
            exact = w.T @ kvm.from_bf16(x).astype(float)
            first = w.T @ kvm.from_bf16(kvm.decode(h, c, tab)).astype(float)
            err += [((kvm.from_bf16(want) - exact) ** 2).sum(), ((first - exact) ** 2).sum(), (exact ** 2).sum()]
        f.write(b"".join(vruns))
    if len(sys.argv) > 5:
        a, b = np.sqrt(err[:2] / err[2])
        print(f"{out}: relative error of the sums {a:.4f}; decompressing every V block first {b:.4f}")


if __name__ == "__main__":
    main()

"""Run whole K/V tensors through the bit-exact kvm model, with calibrated tables."""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import kvm_model as kvm


class Codec:
    """tables: path of a <model>_tables.npz with width_g8, coef_float, std, mean, inv_freq, head_dim."""

    def __init__(self, tables):
        t = np.load(tables)
        self.head_dim = int(t["head_dim"])
        self.freq = kvm.freq_table(t["inv_freq"], self.head_dim)
        _, self.layers, self.nb, _ = t["width_g8"].shape
        coef, std, mean, width = (t[k] for k in ("coef_float", "std", "mean", "width_g8"))
        self.tables = {(j, l, b): kvm.make_table(coef[j, l, b].T, std[j, l, b], mean[j, l, 128 * b:128 * b + 128],
                                                 width[j, l, b], j == 0)
                       for j in (0, 1) for l in range(self.layers) for b in range(self.nb)}
        self.bits_per_value = sum(tab.bits for tab in self.tables.values()) / (128 * len(self.tables))

    def __call__(self, x, pos=None):
        """x: BF16 bits (uint16), (2 [K, V], layers, tokens, values), K as cached, that is with RoPE.
        pos: token positions, default 0, 1, 2, ... Returns the decoded BF16 bits, same shape."""
        x = np.asarray(x)
        pos = np.arange(x.shape[2]) if pos is None else np.asarray(pos)
        out = np.empty_like(x)
        for (j, l, b), tab in self.tables.items():
            at = slice(128 * b, 128 * b + 128)
            h, q = kvm.encode(x[j, l, :, at], tab, pos, self.freq, self.head_dim)
            out[j, l, :, at] = kvm.decode(h, q, tab, pos, self.freq, self.head_dim)
        return out

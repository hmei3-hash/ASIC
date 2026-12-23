"""First-order performance model of the inference SoC, with and without the KV codec.

One decode step reads every weight it touches once (shared by the batch) and the
whole KV cache of every sequence. A step takes as long as its slowest resource:
external memory, the KV units (decoders or attention engines), the matrix units or
the on-chip network. All four are assumed to overlap perfectly, so results are upper
bounds, not cycle counts.

    python3 soc_model.py            print every table
    python3 soc_model.py --json F   also write the numbers to F
"""
import argparse
import json
from dataclasses import dataclass, replace

GB = 1e9
BLOCK_VALUES = 128
RAW_BLOCK_BYTES = 256          # 128 BF16 values
KVC_PORT_BYTES = 64            # memory-side port of kvc_top, per cycle


@dataclass(frozen=True)
class Model:
    name: str
    layers: int
    heads: int
    kv_heads: int
    head_dim: int
    params: float              # all weights held in memory
    dense_params: float        # weights read on every step
    expert_params: float = 0   # MoE: weights of all experts in all layers
    experts: int = 0           # MoE: experts per layer; 0 for dense models
    experts_used: int = 0      # experts used per token per layer

    @property
    def kv_values(self):
        """Values appended to the cache per token, K and V together."""
        return 2 * self.layers * self.kv_heads * self.head_dim

    def params_read(self, batch):
        """Expected distinct weights read per step, with uniform expert routing."""
        if not self.experts:
            return self.dense_params
        hit = 1 - (1 - self.experts_used / self.experts) ** batch
        return self.dense_params + self.expert_params * hit

    @property
    def params_per_token(self):
        if not self.experts:
            return self.dense_params
        return self.dense_params + self.expert_params * self.experts_used / self.experts


@dataclass(frozen=True)
class Codec:
    """k_bytes and v_bytes are the stored size of a 128-value block."""
    name: str
    k_bytes: float
    v_bytes: float
    in_tile: bool = True       # decode beside the matrix unit, not at the memory controller
    hardware: bool = True      # needs a KV unit that takes one block per cycle
    direct_k: bool = False     # K codes are scored in the KV unit, not decompressed for the matrix unit
    direct_v: bool = False     # the same for the weighted sum of V
    split_cycles: int = 0      # cycles per block if K and V have their own ports side by side; 0: one shared
    inverse_macs: int = 0      # multiplications to decompress one block; 0 if the transform only adds

    @property
    def decoded_share(self):
        """Share of the blocks that are decompressed before attention."""
        return 1 - (self.direct_k + self.direct_v) / 2

    @property
    def ratio(self):
        return 2 * RAW_BLOCK_BYTES / (self.k_bytes + self.v_bytes)


@dataclass(frozen=True)
class Soc:
    name: str
    tiles: int
    macs: int                  # BF16 MACs per tile per cycle
    ghz: float
    mem_gbs: float             # peak external bandwidth
    mem_gb: float
    mem_eff: float = 0.85      # achievable share of peak bandwidth
    mac_eff: float = 0.80      # achievable share of peak MACs
    noc_bytes: int = 64        # network port of a tile, per cycle
    kv_queries: int = 4        # query heads a direct attention engine serves at once

    @property
    def tflops(self):
        return 2 * self.tiles * self.macs * self.ghz / 1e3


# Published configurations. dense_params leaves out the input embedding when it is a separate table.
LLAMA_8B = Model("Llama-3.1-8B", 32, 32, 8, 128, 8.03e9, 7.50e9)
QWEN3_30B_A3B = Model("Qwen3-30B-A3B", 48, 32, 4, 128, 30.5e9, 1.23e9, 28.99e9, 128, 8)

RAW = Codec("BF16, no compression", 256, 256, hardware=False)
LOSSLESS = Codec("lossless 1.33x", 192, 192)
INT8 = Codec("8-bit 2x", 128, 128, hardware=False)
KVC_44 = Codec("kvc K4 V4 (3.88x)", 66, 66)
KVC_33 = Codec("kvc K3 V3 (5.12x)", 50, 50)
KVC_42 = Codec("kvc K4 V2 (5.12x)", 66, 34)
KVC_44_DIRECT = Codec("kvc K4 V4 direct", 66, 66, direct_k=True, direct_v=True)   # kva has no 4-bit V yet
KVC_33_DIRECT = Codec("kvc K3 V3 direct", 50, 50, direct_k=True, direct_v=True)
# Learned 128x128 orthogonal basis, 3.8 bits per value plus a 16-bit scale per block. K is stored with
# its rotary rotation removed, so a query would need a different transform for every token: K has to
# be decompressed and rotated again. V carries no rotation and can still be summed as codes.
# The even K/V split is an assumption; only the sum affects memory.
KLT_BYTES = (3.8 * BLOCK_VALUES + 16) / 8
KLT = Codec("klt 4.1x", KLT_BYTES, KLT_BYTES, direct_v=True, split_cycles=2, inverse_macs=BLOCK_VALUES ** 2)
KLT_HALF = replace(KLT, name="klt 4.1x, 32 rows", split_cycles=4)   # half the decoder multipliers
# The same with the rotation left in K, so K is scored as codes too. Costs a further 2.4 points of
# accuracy (95% CI 1.3 to 3.6) over 1,838 questions on Qwen2.5-1.5B and Llama-3.2-1B.
KLT_ROTATED = Codec("klt 4.1x, K rotated", KLT_BYTES, KLT_BYTES, direct_k=True, direct_v=True, split_cycles=2)
CODECS = (RAW, LOSSLESS, INT8, KVC_44, KVC_33, KVC_42, KVC_44_DIRECT, KVC_33_DIRECT, KLT, KLT_ROTATED)

# One HBM4 stack (2 TB/s, JESD270-4) and a 256-bit LPDDR5X-8533 board.
# 24 tiles with the full-rate 4.1x decoder is our working default; it has not been confirmed as final.
# The earlier 32-tile chip stays for comparison, with the same number of MACs in total.
SOC_HBM = Soc("H1: 1x HBM4, 24 tiles", 24, 1024, 1.0, 2048, 48, noc_bytes=128)
SOC_HBM_32 = Soc("H1: 1x HBM4, 32 tiles", 32, 768, 1.0, 2048, 48)
SOC_LPDDR = Soc("L1: LPDDR5X-256", 4, 512, 1.0, 273, 64)

WEIGHT_BYTES = 1.0             # 8-bit weights


def kv_bytes_per_token(m, c):
    return m.kv_values / BLOCK_VALUES * (c.k_bytes + c.v_bytes) / 2


def max_batch(s, m, c, ctx, reserve=0.05):
    room = s.mem_gb * GB * (1 - reserve) - m.params * WEIGHT_BYTES
    return max(0, int(room // (kv_bytes_per_token(m, c) * ctx)))


def step(s, m, c, ctx, batch):
    """Seconds each resource needs for one decode step of `batch` sequences at context `ctx`."""
    cyc = s.ghz * 1e9
    blocks = m.kv_values / BLOCK_VALUES * ctx * batch
    kv = kv_bytes_per_token(m, c) * ctx * batch
    weights = m.params_read(batch) * WEIGHT_BYTES
    writes = kv_bytes_per_token(m, c) * batch
    on_noc = kv if c.in_tile else blocks * RAW_BLOCK_BYTES
    # Every query head in a group multiplies the same K or V block.
    group = m.heads // m.kv_heads
    kv_macs = blocks * c.decoded_share * BLOCK_VALUES * group
    macs = kv_macs + m.params_per_token * batch
    # A KV unit takes one block per cycle, or less if its memory port is the limit.
    passes = -(-group // s.kv_queries)
    port = blocks / 2 * (max(passes if c.direct_k else 1, c.k_bytes / KVC_PORT_BYTES)
                         + max(passes if c.direct_v else 1, c.v_bytes / KVC_PORT_BYTES))
    if c.split_cycles:
        port = blocks / 2 * c.split_cycles * max(passes if c.direct_k else 1, passes if c.direct_v else 1)
    t = {
        "memory": (kv + weights + writes) / (s.mem_gbs * GB * s.mem_eff),
        "kv unit": port / (s.tiles * cyc) if c.hardware else 0.0,
        "matrix": macs / (s.tiles * s.macs * cyc * s.mac_eff),
        "network": (on_noc + weights) / (s.tiles * s.noc_bytes * cyc),
    }
    return t, kv / (kv + weights + writes)


def inverse_macs_per_cycle(s, m, c, ctx, batch):
    """Multipliers per tile that decompression keeps busy when it just keeps up with the other resources."""
    t, _ = step(s, m, c, ctx, batch)
    blocks = m.kv_values / BLOCK_VALUES * ctx * batch * c.decoded_share
    return blocks * c.inverse_macs / (max(t.values()) * s.ghz * 1e9 * s.tiles)


def prefill_seconds(s, m, ctx):
    """Lower bound for reading one prompt: weight multiplications only, matrix units fully shared."""
    return ctx * m.params_per_token / (s.tiles * s.macs * s.ghz * 1e9 * s.mac_eff)


def run(s, m, c, ctx, batch):
    t, share = step(s, m, c, ctx, batch)
    limit = max(t, key=t.get)
    return {"soc": s.name, "model": m.name, "codec": c.name, "ctx": ctx, "batch": batch,
            "tok_s": batch / t[limit], "tok_s_user": 1 / t[limit], "limit": limit, "kv_share": share,
            "ms": {k: v * 1e3 for k, v in t.items()}}


def best_batch(s, m, c, ctx, min_user_rate):
    """Largest throughput that fits in memory and keeps every user at min_user_rate."""
    rows = [run(s, m, c, ctx, b) for b in range(1, max_batch(s, m, c, ctx) + 1)]
    rows = [r for r in rows if r["tok_s_user"] >= min_user_rate]
    return max(rows, key=lambda r: r["tok_s"], default=None)


def show(title, rows):
    print(f"\n{title}")
    for r in rows:
        ms = "  ".join(f"{k} {v:6.2f}" for k, v in r["ms"].items())
        print(f"  {r['model']:14s} {r['codec']:21s} ctx {r['ctx']:6d} batch {r['batch']:3d}  "
              f"{r['tok_s']:7.0f} tok/s  {r['tok_s_user']:6.1f} per user  KV {r['kv_share']:4.0%}  "
              f"limit {r['limit']:7s} | ms: {ms}")


def tables():
    out = {}
    out["same_batch"] = [run(SOC_HBM, m, c, 32768, 8) for m in (LLAMA_8B, QWEN3_30B_A3B) for c in CODECS]
    out["best_batch"] = [r for s, m, ctx in ((SOC_HBM, LLAMA_8B, 32768), (SOC_HBM, LLAMA_8B, 131072),
                                             (SOC_HBM, QWEN3_30B_A3B, 32768), (SOC_LPDDR, LLAMA_8B, 32768))
                         for c in CODECS if (r := best_batch(s, m, c, ctx, 10 if s is SOC_HBM else 2))]
    out["best_batch_32_tiles"] = [best_batch(SOC_HBM_32, LLAMA_8B, c, 32768, 10) for c in CODECS]
    out["context"] = [run(SOC_HBM, LLAMA_8B, c, ctx, 8)
                      for ctx in (2048, 8192, 32768, 65536) for c in (RAW, INT8, KVC_33)]
    # Sizing studies, one parameter at a time, around the 32-tile chip.
    out["tiles"] = [dict(run(replace(SOC_HBM_32, tiles=n, macs=512), LLAMA_8B, KVC_33_DIRECT, 32768, 32), tiles=n)
                    for n in (8, 16, 24, 32, 40, 48, 64)]
    out["placement"] = [run(SOC_HBM_32, LLAMA_8B, replace(KVC_33, in_tile=p, name=KVC_33.name + n), 32768, 32)
                        for p, n in ((True, " in tile"), (False, " at memory"))]
    out["matrix_size"] = [dict(run(replace(SOC_HBM_32, macs=n), LLAMA_8B, c, 32768, 37), macs=n)
                          for n in (256, 512, 1024) for c in (KVC_33, KVC_33_DIRECT)]
    out["klt_full_memory"] = [dict(run(s, LLAMA_8B, c, 32768, max_batch(s, LLAMA_8B, c, 32768)), macs=n)
                              for n in (512, 768) for s in (replace(SOC_HBM_32, macs=n),) for c in (KLT, KLT_HALF, KLT_ROTATED)]
    # Around either chip: total multipliers and network width stay as in the 32-tile one.
    out["klt_tiles"] = [dict(run(replace(SOC_HBM, tiles=n, macs=768 * 32 // n, noc_bytes=64 * 32 // n), LLAMA_8B, c,
                                 32768, max_batch(SOC_HBM, LLAMA_8B, c, 32768)), tiles=n)
                        for n in (16, 20, 24, 28, 32) for c in (KLT, KLT_HALF)]
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--json")
    args = ap.parse_args()
    result = tables()
    for s in (SOC_HBM, SOC_HBM_32, SOC_LPDDR):
        print(f"{s.name}: {s.tiles} tiles, {s.tflops:.1f} TFLOPS BF16, {s.mem_gbs} GB/s, {s.mem_gb} GB, "
              f"prefill of 32768 tokens on {LLAMA_8B.name} at least {prefill_seconds(s, LLAMA_8B, 32768):.1f} s")
    for name, rows in result.items():
        show(name, rows)
    batch = max_batch(SOC_HBM, LLAMA_8B, KLT, 32768)
    print(f"\n{KLT.name}, batch {batch}, {SOC_HBM.tiles} tiles: decompressing K keeps "
          f"{inverse_macs_per_cycle(SOC_HBM, LLAMA_8B, KLT, 32768, batch):.0f} 8-bit multipliers busy per tile")
    if args.json:
        with open(args.json, "w") as f:
            json.dump(result, f, indent=1)

# Inference SoC

A Transformer inference SoC built around the KV cache codec (`kvc`, at the top of this
repository). It has a Linux host CPU, an array of matrix/vector tiles, and one KV unit in each
tile, so the on-chip network and the external memory both carry compressed KV data.

The architecture and the reasons behind it: https://claude.ai/artifact/BQz1wNR9ys2USfSzFbNHvL

## Performance model

    cd soc/model
    python3 soc_model.py
    python3 -m unittest

Only needs Python 3. The numbers are upper bounds: memory, KV units, matrix units and network are
assumed to overlap perfectly.

The model covers two codec formats. The 5.12x one, with the Walsh-Hadamard transform, is what the
RTL here implements; it lowers accuracy on reading questions by about 6 points on Qwen2.5-1.5B and
Llama-3.2-1B. The 4.1x one (`KLT`), with a learned 128x128 basis, loses less but stores K without
its rotary rotation. K then has to be decompressed, at 16,384 multiplications per block, and only V
can be used as codes. This is the format chosen for the next version.

## Direct attention engine for the 5.12x format (`kva`)

`rtl/kva_top.sv` computes attention for four queries on compressed blocks, one block per cycle,
without decompressing them. The codec's transform is orthogonal, so the engine transforms each
query once, takes dot products with the stored K codes, sums the stored V codes with the attention
weights, and transforms each sum back once. Softmax is done outside.

- K blocks may use 2, 3 or 4 bits per value, V blocks 2 or 3. Heads have 128 dimensions.
- If the codec subtracts a static mean, K needs no correction as long as every K in the softmax,
  raw ones included, has the mean subtracted: the missing term is the same for all tokens. Add the
  mean of V to the output once.
- Results are too large by a constant per mode, `LEVEL_SCALE` in `model/kva_model.py`; fold it into
  the softmax and output scales.

`model/kva_model.py` is the bit-exact definition.

## Weighted sum of V for the 4.1x format (`kva_vsum`)

`rtl/kva_vsum.sv` sums the stored V codes with the attention weights of four queries, 64 components
per cycle, so a block takes two cycles. K is decompressed by the codec instead.

- The codec multiplies each sum by the step size of its component, applies the inverse transform
  once per query, and adds the mean of V.
- `headroom` is static per matrix; `headroom()` in the model computes it. Without it the codec's step
  product clips: in a sum, a component with short codes can be the largest.
- Weights are unsigned Q0.16 and are rounded, with the block scale, to 14 bits. Scale them so that
  the largest weight of a pass is near 1, by a power of two, and subtract it from `out_exp`: the mean
  is only right for weights that sum to 1.

`model/kva_vsum_model.py` is the bit-exact definition.

## Tests and synthesis

    soc/tb/run.sh        # engine alone, random and corner cases, random back-pressure
    soc/tb/run_kvc.sh    # behind the codec's code reader, from packed memory words
    soc/tb/run_vsum.sh   # kva_vsum alone
    LIB=cells.lib SV2V=sv2v STA=sta soc/syn/run.sh OUT_DIR    # area, delay and energy

The tests need Verilator, numpy and a C++ compiler. `syn/run.sh` also maps the conventional
alternative for the 5.12x format, the codec's decompressor followed by BF16 lanes, for comparison.

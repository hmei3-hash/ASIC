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

The model covers two codec formats. The 5.12x one, with the Walsh-Hadamard transform, is what `kva`
implements; it lowers accuracy on reading questions by about 6 points on Qwen2.5-1.5B and
Llama-3.2-1B. The 4.1x one (`KLT`), with a learned 128x128 basis, loses less but stores K without
its rotary rotation. K then has to be decompressed, at 16,384 multiplications per block, and only V
can be used as codes. This is the chosen format, and `kvt_top` implements it.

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

## KV unit of a tile for the 4.1x format (`kvt_top`)

`rtl/kvt_top.sv` joins the codec (`kvm_top`) to `kva_vsum`. It writes raw blocks as compressed memory
words, decodes K, and turns stored V plus attention weights into four finished BF16 sums. K and V run
at the same time. Comments in the file describe every port.

- Outside this unit: scoring K, softmax, addresses, and the tokens stored raw.
- Each head is its own run, because one command sums blocks of one matrix.
- `wh_exp` reports the exponent of every block written. Keep the largest per run: a later V command
  needs it as `vc_eref`.
- The headroom of a matrix goes into bits [122:120] of its scalar table word.

Rate with the calibrated tables of either test model, runs of 1,500 tokens and no stalls:

| decoder | cycles per pair of K and V blocks | codec logic, sky130 | chip upper bound, 32 / 24 units |
|---|---|---|---|
| `G=8`, 64 components per cycle | 2.02 | 14.8 M NAND2 | 1,373 / 1,373 tokens/s |
| `G=4`, 32 components per cycle | 4.03 | 8.9 M NAND2 | 954 / 715 tokens/s |

**The default is `G=8` with 24 units.** We chose it as a working default; it is not confirmed as
final. Halving the decoder saves 40% of the codec but half of its rate. 24 full-rate units still
keep up with one HBM4 stack; 16 of them match 32 half-rate units with 17% less codec logic. The chip
bounds are from `soc_model.py` (Llama-3.1-8B, 32K context, full memory) with the same total of
multipliers. `SOC_HBM` is the 24-unit chip and `SOC_HBM_32` the earlier one.

24 units leave little margin: the KV units need 24.5 ms per step and the memory 25.5 ms. They also
need a network port of 128 bytes per cycle; with 64 bytes the bound falls to 1,211 tokens/s. With 24
units the 5.12x format is limited by its KV units, to 1,431 tokens/s instead of 1,725.

The decoder matrix takes 8.4 nJ per K block at 45 nm, the same at either rate (`syn/decode.sh`;
Gaussian data, without wires, glitches, clock tree or the reads of the matrix memory). At
1,373 tokens/s that is about 97 W at 45 nm. An advanced node will need far less, but how much has not
been measured.

## Tests and synthesis

    soc/tb/run.sh        # engine alone, random and corner cases, random back-pressure
    soc/tb/run_kvc.sh    # behind the codec's code reader, from packed memory words
    soc/tb/run_vsum.sh   # kva_vsum alone
    soc/tb/run_tile.sh   # kvt_top: raw blocks to memory words, back to decoded K and finished V sums
    python3 soc/tb/faults.py vsum|tile   # do the tests notice broken RTL?
    LIB=cells.lib SV2V=sv2v STA=sta soc/syn/run.sh OUT_DIR    # area, delay and energy
    LIB=cells.lib SV2V=sv2v STA=sta soc/syn/decode.sh OUT_DIR # one row of the 4.1x decoder matrix

The tests need Verilator, numpy and a C++ compiler. `syn/run.sh` also maps the conventional
alternative for the 5.12x format, the codec's decompressor followed by BF16 lanes, for comparison.

[NOTES.md](NOTES.md) (in Chinese) has tool versions, the reasons behind the design, and what is left to do.

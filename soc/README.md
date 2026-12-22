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
can be used as codes. There is no RTL for it.

## Direct attention engine (`kva`)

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

    soc/tb/run.sh        # engine alone, random and corner cases, random back-pressure
    soc/tb/run_kvc.sh    # behind the codec's code reader, from packed memory words
    LIB=cells.lib SV2V=sv2v STA=sta soc/syn/run.sh OUT_DIR    # area, delay and energy

The tests need Verilator, numpy and a C++ compiler. `syn/run.sh` also maps the conventional
alternative, the codec's decompressor followed by BF16 lanes, for comparison.

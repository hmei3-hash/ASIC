# Inference SoC

A Transformer inference SoC built around the KV cache codec (`kvc`). It has a Linux host CPU,
an array of matrix/vector tiles, and one codec in each tile, so the on-chip network and the
external memory both carry compressed KV data.

The architecture and the reasons behind it: https://claude.ai/artifact/BQz1wNR9ys2USfSzFbNHvL

`model/soc_model.py` is the performance model behind the numbers in that document. It needs
only Python 3.

    cd soc/model
    python3 soc_model.py
    python3 -m unittest

The model gives upper bounds: it assumes memory, decoders, matrix units and network overlap
perfectly. It says nothing about output quality at a given KV compression ratio.

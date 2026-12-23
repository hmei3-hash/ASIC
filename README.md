# KV cache compression units

Two versions of the same on-chip IP for transformer inference: it compresses KV cache data on
the way to memory and expands it on the way back. Both are lossy with a known, fixed size.

| | kvm (`kvm_*`) | kvc (`kvc_*`) |
|---|---|---|
| transform | learned 128 x 128 matrix per block position, RoPE undone for keys | Walsh-Hadamard, adders only |
| ratio vs BF16 | 4.08x per block, 4.06x at 4096 tokens with 4 stored raw | 3.88x at 4 bits, up to 7.53x with large accuracy loss |
| reading accuracy vs BF16, Qwen / Llama | -0.4 / -2.2 points | -2.5 at 3.88x / not measured |
| needs per model | calibrated tables | optional channel means |
| logic, sky130, pre-layout | 55 mm2, or 33 mm2 at half the decode rate, plus 256 KB of memory | 5.2 mm2 |

# kvm: learned-basis unit

## Codec

A block is 128 BF16 values of one token. `model/kvm_model.py` is the bit-exact definition.

1. Align to one exponent. For keys, undo RoPE. Subtract the channel means.
2. Multiply by a 128 x 128 matrix of 8-bit coefficients. The components come out sorted by
   falling variance. Scale each, then divide the block by its rms.
3. Quantise uniformly. Each group of 8 components has its own width, 0 to 8 bits, fixed per
   matrix by calibration; groups of width 0 are not stored. The tested tables average 3.8 bits.
4. Store a 16-bit header {exponent, mantissa} and the groups, each a whole number of bytes.

Decoding runs the steps backwards. Block sizes depend only on the matrix, so any block can be
found and read alone. The unit issues no addresses and does not handle raw tokens.

## RTL

`kvm_top.sv` documents every port; `docs/kvm-notes.md` (in Chinese) has the design reasons,
known limits and next steps. Default size: 8 matrices on chip, 64 components decoded per
cycle (`G=8`). `G=4` halves the decode matrix.

| path | rate without stalls | latency |
|---|---|---|
| write | 16 cycles per block | about 110 cycles to the first memory word |
| read, decoded BF16 | 2 cycles per block, 4 with `G=4`; 1 or 2 if the upper groups are empty | about 32 cycles from the first memory word |
| read, codes only | the same, on its own port at the same time | |

The code port is for values: attention can sum codes x score x header mantissa and hand the
finished sum to the `ac` port, so one inverse transform serves a whole attention row.

Tables load through one 512-bit port, 274 words per matrix (`table_words()` in the model builds
them, `kvm_tables.sv` lists the layout). Two copies are held, for writing and for reading.

`kvm_apply.py` runs whole K/V tensors through the model for quality tests.

## Quality

Change against uncompressed BF16 in percentage points, paired, with 95% intervals, measured
with the bit-exact model on 1,838 questions at about 4K tokens of context.

| | all questions | reading only |
|---|---|---|
| Qwen2.5-1.5B | +0.8 [-0.5, +2.1] | -0.4 [-2.0, +1.2] |
| Llama-3.2-1B | -1.2 [-2.4, 0.0] | **-2.2 [-3.9, -0.4]** |

**Llama loses about 2 points of reading, so the format is not lossless in quality.** It beats
KIVI-style 4-bit quantisation (3.7x) by 1.3 points [+0.2, +2.3]. Sharing one width per group
costs 0.8 points [0.1, 1.6] against one width per component, in exchange for a simpler unpacker.
Larger models, longer contexts and long-form reasoning have not been tested.

## Results so far

- **Function:** RTL matches the model bit for bit, for `G=4` and `G=8`, at 0, 30 and 80% random
  stalls: random matrices and data with awkward values, and recorded KV data with calibrated
  tables of both models. `tb/mutate_kvm.py` injects
  12 bugs one at a time and the tests catch all of them.
- **Synthesis, pre-layout, sky130 HD, typical corner:** 55.5 mm2 or 14.8 M NAND2 equivalents
  with `G=8`; 43 mm2 of it is the decode matrix. With `G=4`, 33.3 mm2 or 8.9 M. Matrix memory
  (2 x 128 KB) and 9 KB of small memories are not included. The slowest logic is 5.2 ns, without
  wires, clock-to-output or setup. This is a 130 nm process; no advanced node has been tried and
  power has not been estimated.
- **Not done:** formal proofs, place and route, FPGA, gate-level simulation.

# kvc: Hadamard unit

One block of 128 BF16 values (2048 bits) per cycle in each direction. Its compression ratio is
fixed by construction:

| mode | bits per block, header included | ratio vs BF16 |
|---|---|---|
| 2 bit | 272 | 7.53x |
| 3 bit | 400 | **5.12x** |
| 4 bit | 528 | 3.88x |

Keys at 4 bits with values at 2 bits also averages 5.12x. **Use 4 bits for both unless you have
measured the quality of a lower rate on your model:** the 5x settings lose accuracy, see below. These ratios exclude the static mean
table (one BF16 value per channel per layer, once per model) and any tokens stored raw.

## Codec

1. Subtract a static per-channel mean (optional, from a 32-block table).
2. Convert to block fixed point, flip signs by a fixed pattern, apply a 128-point
   Walsh-Hadamard transform. Adders only.
3. Scale by the mean magnitude of the block and quantise with a Lloyd-Max table.
4. Store a 16-bit scale and 128 codes. Blocks have a fixed size, so any block can be read alone.

`model/kvc_model.py` is the bit-exact definition; `roundtrip()` drops into quality tests.

## RTL

| file | role |
|---|---|
| `kvc_top.sv`, `kvc_top_fixed.sv` | the unit; the second ties the default signs and tables |
| `kvc_bias.sv`, `kvc_bfadd.sv`, `kvc_ram.sv` | mean table and BF16 adders |
| `kvc_encoder.sv`, `kvc_decoder.sv`, `kvc_wht.sv`, `kvc_max.sv` | codec |
| `kvc_packer.sv` | blocks to 512-bit words, can append to a partly filled word |
| `kvc_code_reader.sv`, `kvc_unpacker.sv` | words to header and codes, any run of blocks; usable alone |
| `kvc_fifo2.sv` | two-entry FIFO that cuts the ready path |

All streams are valid/ready. The unit issues no addresses: block *b* of a buffer starts at
16-bit granule *b* x 17, 25 or 33 (2, 3, 4 bit). 32 blocks fill 17, 25 or 33 whole words, so
allocate in multiples of 32 blocks to avoid padding. `mode` is coded 2, 3, 0 for 2, 3, 4 bits.

Tests cover Inf/NaN, underflow, saturation and cancellation.

## Quality

Accuracy change against uncompressed BF16 in percentage points, paired, with 95% intervals.
About 4K tokens of context, static means subtracted, first 4 tokens stored raw, computed with
the bit-exact model.

| setting | model | reading (SQuAD) | retrieval |
|---|---|---|---|
| keys 4, values 2 bit, 5.1x | Qwen2.5-1.5B | -5.8 [-9.2, -2.8] | -17.5 |
| keys 4, values 2 bit, 5.1x | Llama-3.2-1B | -6.7 [-9.7, -3.9] | not listed |
| keys and values 4 bit, 3.9x | Qwen2.5-1.5B | -2.5 | -3.3 |

For scale, KIVI-style 4-bit quantisation (3.7x) loses 2.1 and 2.4 points of reading on the two
models. Without mean subtraction Qwen2.5 fails completely. Larger models, longer contexts and
long-form reasoning have not been tested.

## Results so far

- **Function:** RTL matches the model bit for bit on synthetic data and on KV data from
  Qwen2.5-1.5B and SmolLM2-1.7B.
- **Latency without stalls:** about 23 cycles from the first raw block to the first memory word,
  about 15 from the first memory word to the first raw block.
- **Synthesis, pre-layout, sky130 HD, typical corner:** 5.2 mm2 or 1.38 M NAND2 equivalents,
  without the two mean tables (32 x 2048 bits each). The slowest register-to-register logic is
  4.3 ns, without wires, clock-to-output, setup or enable fan-out. This is a 130 nm process;
  the clock rate in an advanced node has not been measured. Power has not been estimated.
- **Not done:** formal proofs, place and route, FPGA, gate-level simulation.

# Run

    make -j4 test    # both units; needs verilator, python3, numpy. Also test-kvm, test-kvc
    make lint
    make synth-kvm LIB=/path/to/sky130_fd_sc_hd__tt_025C_1v80.lib    # needs yosys; synth for kvc

Every output bit is compared with the models under random back-pressure. Real data: for kvm
`REAL="tables.npz ref.npz"`, for kvc `TRACES="K.bf16:<blocks per token> ..."`.

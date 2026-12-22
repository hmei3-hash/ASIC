# kvc: KV cache compression unit

On-chip IP for transformer inference. It compresses KV cache data on the way to memory and
expands it on the way back, one block of 128 BF16 values (2048 bits) per cycle.
**The codec is lossy.** Its compression ratio is fixed by construction:

| mode | bits per block, header included | ratio vs BF16 |
|---|---|---|
| 2 bit | 272 | 7.53x |
| 3 bit | 400 | **5.12x** |
| 4 bit | 528 | 3.88x |

Keys at 4 bits with values at 2 bits also averages 5.12x. These ratios exclude the static mean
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

## Run

    make -j4 test    # needs verilator, python3, numpy
    make lint
    make synth LIB=/path/to/sky130_fd_sc_hd__tt_025C_1v80.lib    # needs yosys

Tests compare every output bit with the model, under random back-pressure, on synthetic data
that covers Inf/NaN, underflow, saturation and cancellation. Real KV data can be used with
`TRACES="K.bf16:<blocks per token> ..."`.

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

// Constants shared by the KV cache compression unit. Keep in step with model/kvc_model.py.
package kvc_pkg;
  localparam int N      = 128;   // BF16 values per block
  localparam int LOGN   = 7;
  localparam int RAW_W  = 2048;  // N * 16
  localparam int BLK_W  = 528;   // largest compressed block: 16-bit header + 128 * 4
  localparam int MEM_W  = 512;   // memory-side word
  localparam int FIX_W  = 12;    // signed block-fixed-point sample
  localparam int WHT_W  = 19;    // FIX_W + LOGN: the transform is exact
  localparam int THR_W  = 70;    // 7 thresholds, unsigned Q2.8
  localparam int LVL_W  = 80;    // 8 levels, unsigned Q2.8

  // Bits per value. 2'd1 is not a legal mode.
  localparam logic [1:0] MODE2 = 2'd2;
  localparam logic [1:0] MODE3 = 2'd3;
  localparam logic [1:0] MODE4 = 2'd0;

  // Bit i set: input i is negated before the transform.
  localparam logic [N-1:0] SIGNS = 128'h9e3779b97f4a7c15f39cc0605cedc834;

  // Lloyd-Max quantisers for a Gaussian, in units of the mean magnitude. Entry 0 is the LSB field.
  localparam logic [THR_W-1:0] THR2 = {{6{10'd1023}}, 10'd315};
  localparam logic [THR_W-1:0] THR3 = {{4{10'd1023}}, 10'd561, 10'd337, 10'd161};
  localparam logic [THR_W-1:0] THR4 = {10'd770, 10'd591, 10'd461, 10'd353, 10'd257, 10'd168, 10'd83};
  localparam logic [LVL_W-1:0] LVL2 = {{6{10'd1023}}, 10'd485, 10'd145};
  localparam logic [LVL_W-1:0] LVL3 = {{4{10'd1023}}, 10'd690, 10'd431, 10'd243, 10'd79};
  localparam logic [LVL_W-1:0] LVL4 = {10'd877, 10'd664, 10'd519, 10'd403, 10'd302, 10'd211, 10'd125, 10'd41};

  // Compressed block size in 16-bit granules: 17, 25 or 33.
  function automatic logic [5:0] granules(input logic [1:0] mode);
    case (mode)
      MODE2:   granules = 6'd17;
      MODE3:   granules = 6'd25;
      default: granules = 6'd33;
    endcase
  endfunction
endpackage

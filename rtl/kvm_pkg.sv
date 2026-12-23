// Constants of the learned-basis codec (kvm). Keep in step with model/kvm_model.py.
package kvm_pkg;
  localparam int N      = 128;   // BF16 values per block, and matrix size
  localparam int NG     = 16;    // component groups; the 8 codes of a group share one width
  localparam int RAW_W  = 2048;
  localparam int MEM_W  = 512;
  localparam int FIX_W  = 18;    // CORDIC input, signed
  localparam int ROT_W  = 20;    // CORDIC output, signed
  localparam int XW     = 10;    // encoder matrix input, signed
  localparam int CW     = 12;    // decoder matrix input, signed
  localparam int AMP_W  = 18;    // decoder component amplitude, signed
  localparam int EXP_W  = 12;    // internal exponents, signed
  localparam int PH_W   = 18;    // CORDIC phase, one turn = 2**PH_W
  localparam int STAGES = 12;    // CORDIC iterations, two per clock
  localparam int ROT_LAT = 1 + STAGES / 2;

  // atan(2**-i) in units of 2**-PH_W turns
  function automatic logic [PH_W-1:0] atan(input int i);
    case (i)
      0:       atan = 18'd32768;
      1:       atan = 18'd19344;
      2:       atan = 18'd10221;
      3:       atan = 18'd5188;
      4:       atan = 18'd2604;
      5:       atan = 18'd1303;
      6:       atan = 18'd652;
      7:       atan = 18'd326;
      8:       atan = 18'd163;
      9:       atan = 18'd81;
      10:      atan = 18'd41;
      default: atan = 18'd20;
    endcase
  endfunction

  // Cycles from kvm_dot inputs to its output
  function automatic int dot_lat(input int k);
    dot_lat = 1 + ($clog2(k) + 1) / 2;
  endfunction
endpackage

// Shared constants of the direct attention engine. Keep in step with soc/model/kva_model.py.
package kva_pkg;
  localparam int N       = 128;  // values per block
  localparam int QUERIES = 4;    // queries served at once
  localparam int QW      = 8;    // transformed query, signed
  localparam int LW      = 5;    // level magnitude
  localparam int TW      = 12;   // weighted value, signed
  localparam int AW      = 27;   // accumulator, signed; no overflow in 2**15 blocks
  localparam int EW      = 10;   // query exponent, signed

  localparam logic [1:0] OP_LOAD  = 2'd0;  // take one query and transform it
  localparam logic [1:0] OP_SCORE = 2'd1;  // stream K blocks, return scores
  localparam logic [1:0] OP_ACCUM = 2'd2;  // stream V blocks and weights, accumulate
  localparam logic [1:0] OP_DRAIN = 2'd3;  // transform one accumulator row and return it

  // Lloyd-Max levels of kvc, rounded to integers. Modes are coded as in kvc: 2, 3, 0 for
  // 2, 3, 4 bits per value.
  function automatic logic [LW-1:0] level(input logic [1:0] mode, input logic [2:0] idx);
    case ({mode, idx})
      {2'd2, 3'd0}: level = 5'd6;
      {2'd2, 3'd1}: level = 5'd20;
      {2'd3, 3'd0}: level = 5'd3;
      {2'd3, 3'd1}: level = 5'd9;
      {2'd3, 3'd2}: level = 5'd16;
      {2'd3, 3'd3}: level = 5'd26;
      {2'd0, 3'd0}: level = 5'd1;
      {2'd0, 3'd1}: level = 5'd4;
      {2'd0, 3'd2}: level = 5'd7;
      {2'd0, 3'd3}: level = 5'd10;
      {2'd0, 3'd4}: level = 5'd13;
      {2'd0, 3'd5}: level = 5'd17;
      {2'd0, 3'd6}: level = 5'd22;
      {2'd0, 3'd7}: level = 5'd29;
      default:      level = 5'd0;
    endcase
  endfunction
endpackage

// Memory words in, one block per cycle out, still in the transform domain: the 16-bit
// header and 128 codes, each widened to {sign, 3-bit magnitude index}. A consumer that
// works on codes directly can use this in place of the full decoder: coefficient i is
//   (-1)**sign * LVL[mode][index]/256 * (1 + header[7:0]/256) * 2**(header[15:8] - 127)
// and the original block is SIGNS * WHT(coefficients). A zero header means a zero block.
module kvc_code_reader (
  input  logic              clk,
  input  logic              rst_n,
  input  logic              cmd_valid,
  output logic              cmd_ready,
  input  logic [1:0]        cmd_mode,
  input  logic [4:0]        cmd_offset,
  input  logic [9:0]        cmd_blocks,
  input  logic              in_valid,
  output logic              in_ready,
  input  logic [kvc_pkg::MEM_W-1:0]  in_data,
  output logic              out_valid,
  input  logic              out_ready,
  output logic [15:0]       out_header,
  output logic [kvc_pkg::N*4-1:0]    out_codes,
  output logic [1:0]        out_mode,
  output logic              out_last
);
  logic [kvc_pkg::BLK_W-1:0] blk;
  kvc_unpacker u_unpack (
    .clk, .rst_n, .cmd_valid, .cmd_ready, .cmd_mode, .cmd_offset, .cmd_blocks,
    .in_valid, .in_ready, .in_data,
    .out_valid, .out_ready, .out_data(blk), .out_mode, .out_last);

  assign out_header = blk[15:0];
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_code
    always_comb
      case (out_mode)
        kvc_pkg::MODE2:   out_codes[i*4+:4] = {blk[16+i*2+1], 2'b0, blk[16+i*2]};
        kvc_pkg::MODE3:   out_codes[i*4+:4] = {blk[16+i*3+2], 1'b0, blk[16+i*3+:2]};
        default: out_codes[i*4+:4] = blk[16+i*4+:4];
      endcase
  end
endmodule

// The codec's code reader wired straight into the attention engine: packed 512-bit memory
// words in, scores and outputs out. Checks that the two block formats agree.
module tb_kva_kvc (
  input  logic          clk, rst_n,
  input  logic [127:0]  signs,
  input  logic          rd_valid,
  output logic          rd_ready,
  input  logic [1:0]    rd_mode,
  input  logic [4:0]    rd_offset,
  input  logic [9:0]    rd_blocks,
  input  logic          mem_valid,
  output logic          mem_ready,
  input  logic [511:0]  mem_data,
  input  logic          cmd_valid,
  output logic          cmd_ready,
  input  logic [1:0]    cmd_op, cmd_query,
  input  logic [15:0]   cmd_blocks,
  input  logic [7:0]    cmd_eref,
  input  logic          cmd_clear,
  input  logic          q_valid,
  output logic          q_ready,
  input  logic [511:0]  q_data,
  input  logic          w_valid,
  output logic          w_ready,
  input  logic [63:0]   w_data,
  output logic          score_valid,
  input  logic          score_ready,
  output logic [127:0]  score_data,
  output logic          out_valid,
  input  logic          out_ready,
  output logic [511:0]  out_data
);
  logic         blk_valid, blk_ready;
  logic [15:0]  blk_header;
  logic [511:0] blk_codes;
  logic [1:0]   blk_mode;
  kvc_code_reader u_reader (
    .clk, .rst_n, .cmd_valid(rd_valid), .cmd_ready(rd_ready), .cmd_mode(rd_mode),
    .cmd_offset(rd_offset), .cmd_blocks(rd_blocks), .in_valid(mem_valid), .in_ready(mem_ready),
    .in_data(mem_data), .out_valid(blk_valid), .out_ready(blk_ready), .out_header(blk_header),
    .out_codes(blk_codes), .out_mode(blk_mode), .out_last());
  kva_top u_kva (.*);
endmodule

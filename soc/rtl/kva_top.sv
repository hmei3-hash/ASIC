// Direct attention engine: attention of four queries over a stream of kvc blocks, without
// decompressing them. One command at a time; cmd_ready returns when the command has finished.
//
//   OP_LOAD  cmd_query         4 beats of q_data (128 BF16 values)
//   OP_SCORE cmd_blocks        that many K blocks in, as many score beats out (4 x float32)
//   OP_ACCUM cmd_blocks, eref  that many V blocks (2 or 3 bit) and weight beats in; cmd_clear
//                              starts a new sum of at most 2**15 blocks
//   OP_DRAIN cmd_query, eref   4 beats of out_data (128 BF16 values)
//
// Scores and outputs are too large by the level scale of the mode (see kva_model.LEVEL_SCALE).
module kva_top
  import kva_pkg::*;
(
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic [N-1:0]          signs,      // sign pattern of the codec; static
  input  logic                  cmd_valid,
  output logic                  cmd_ready,
  input  logic [1:0]            cmd_op,
  input  logic [1:0]            cmd_query,
  input  logic [15:0]           cmd_blocks, // at least 1
  input  logic [7:0]            cmd_eref,
  input  logic                  cmd_clear,
  input  logic                  q_valid,
  output logic                  q_ready,
  input  logic [511:0]          q_data,
  input  logic                  blk_valid,
  output logic                  blk_ready,
  input  logic [15:0]           blk_header,
  input  logic [N*4-1:0]        blk_codes,
  input  logic [1:0]            blk_mode,
  input  logic                  w_valid,
  output logic                  w_ready,
  input  logic [QUERIES*16-1:0] w_data,
  output logic                  score_valid,
  input  logic                  score_ready,
  output logic [QUERIES*32-1:0] score_data,
  output logic                  out_valid,
  input  logic                  out_ready,
  output logic [511:0]          out_data
);
  logic                    active, started;
  logic [1:0]              op, query;
  logic [15:0]             left;
  logic [7:0]              eref;
  logic [QUERIES*N*QW-1:0] q_code;
  logic [QUERIES*EW-1:0]   q_exp;

  logic take, s_valid, s_ready, s_busy, a_valid, a_busy, t_start, t_busy;
  logic qc_write;
  logic [1:0] qc_beat;
  logic [32*QW-1:0] qc_data;
  logic signed [EW-1:0] qc_exp;
  logic [N*AW-1:0] row;

  assign cmd_ready = !active;
  assign take      = cmd_valid && cmd_ready;
  assign t_start   = active && !started && (op == OP_LOAD || op == OP_DRAIN);

  assign s_valid   = active && op == OP_SCORE && left != '0 && blk_valid;
  assign a_valid   = active && op == OP_ACCUM && left != '0 && blk_valid && w_valid;
  assign w_ready   = a_valid;
  assign blk_ready = a_valid || (s_valid && s_ready);

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      active  <= 1'b0;
      started <= 1'b0;
      left    <= '0;
    end else if (take) begin
      active  <= 1'b1;
      started <= 1'b0;
      left    <= cmd_blocks;
    end else if (active) begin
      started <= 1'b1;
      if (op == OP_SCORE || op == OP_ACCUM) begin
        if (blk_ready) left <= left - 16'd1;
        if (left == '0 && !s_busy && !a_busy) active <= 1'b0;
      end else if (started && !t_busy) active <= 1'b0;
    end

  always_ff @(posedge clk)
    if (take) begin
      op    <= cmd_op;
      query <= cmd_query;
      eref  <= cmd_eref;
    end

  for (genvar q = 0; q < QUERIES; q++) begin : g_query
    always_ff @(posedge clk)
      if (qc_write && query == 2'(q)) q_exp[q*EW+:EW] <= qc_exp;
    for (genvar b = 0; b < 4; b++) begin : g_beat
      always_ff @(posedge clk)
        if (qc_write && query == 2'(q) && qc_beat == 2'(b)) q_code[(q*4+b)*32*QW+:32*QW] <= qc_data;
    end
  end

  kva_transform u_transform (
    .clk, .rst_n, .signs, .start(t_start), .drain(op == OP_DRAIN), .eref, .busy(t_busy),
    .q_valid, .q_ready, .q_data, .qc_write, .qc_beat, .qc_data, .qc_exp, .row,
    .out_valid, .out_ready, .out_data
  );

  kva_score u_score (
    .clk, .rst_n, .q_code, .q_exp, .in_valid(s_valid), .in_ready(s_ready),
    .in_header(blk_header), .in_codes(blk_codes), .in_mode(blk_mode),
    .out_valid(score_valid), .out_ready(score_ready), .out_score(score_data), .busy(s_busy)
  );

  kva_accum u_accum (
    .clk, .rst_n, .clear(take && cmd_op == OP_ACCUM && cmd_clear), .eref,
    .in_valid(a_valid), .in_header(blk_header), .in_codes(blk_codes), .in_mode(blk_mode),
    .in_weight(w_data), .rd_row(query), .rd_data(row), .busy(a_busy)
  );
endmodule

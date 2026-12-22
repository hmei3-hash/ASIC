// KV cache compression unit: independent write (compress) and read (decompress) paths
// between a 2048-bit compute-side stream and a 512-bit memory-side stream.
module kvc_top (
  input  logic             clk,
  input  logic             rst_n,

  // Sign pattern and quantiser tables; tie to kvc_pkg::SIGNS / THRx / LVLx unless tuned
  // for a model. Data must be read with the configuration it was written with.
  input  logic [kvc_pkg::N-1:0]     cfg_signs,
  input  logic [kvc_pkg::THR_W-1:0] cfg_thr2, cfg_thr3, cfg_thr4,
  input  logic [kvc_pkg::LVL_W-1:0] cfg_lvl2, cfg_lvl3, cfg_lvl4,

  // Per-channel means, written to both paths; see kvc_bias
  input  logic             bt_we,
  input  logic [6:0]       bt_addr,
  input  logic [kvc_pkg::MEM_W-1:0] bt_data,

  // Write path. One command per burst; tie wc_valid high and wc_offset low if every
  // burst starts on a word boundary.
  input  logic             wc_valid,
  output logic             wc_ready,
  input  logic [4:0]       wc_offset,
  input  logic [kvc_pkg::MEM_W-1:0] wc_head,
  input  logic             wr_valid,
  output logic             wr_ready,
  input  logic [kvc_pkg::RAW_W-1:0] wr_data,
  input  logic [1:0]       wr_mode,
  input  logic             wr_last,
  input  logic             wr_bias_en,    // subtract bias table entry wr_bias_idx
  input  logic [4:0]       wr_bias_idx,
  output logic             wr_nonfinite,  // one-cycle pulse per block that held Inf/NaN
  output logic             mw_valid,
  input  logic             mw_ready,
  output logic [kvc_pkg::MEM_W-1:0] mw_data,
  output logic             mw_last,

  // Read path
  input  logic             rc_valid,
  output logic             rc_ready,
  input  logic [1:0]       rc_mode,
  input  logic [4:0]       rc_offset,
  input  logic [9:0]       rc_blocks,
  input  logic             rc_bias_en,    // add back entries base+first, ..., base+len-1, base, ...
  input  logic [4:0]       rc_bias_base,
  input  logic [4:0]       rc_bias_first,
  input  logic [5:0]       rc_bias_len,   // blocks per token vector, 1..32
  input  logic             mr_valid,
  output logic             mr_ready,
  input  logic [kvc_pkg::MEM_W-1:0] mr_data,
  output logic             rd_valid,
  input  logic             rd_ready,
  output logic [kvc_pkg::RAW_W-1:0] rd_data,
  output logic             rd_last
);
  logic             e_valid, e_ready, e_last, e_nf, p_valid, p_ready, p_last;
  logic [kvc_pkg::BLK_W-1:0] e_data, p_data;
  logic [1:0]       e_mode, p_mode;

  logic             x_valid, x_ready, x_last, x_nf;
  logic [kvc_pkg::RAW_W-1:0] x_data;
  logic [1:0]       x_mode;

  kvc_bias #(.SUB(1'b1), .TAG_W(3)) u_wbias (
    .clk, .rst_n, .tbl_we(bt_we), .tbl_addr(bt_addr), .tbl_data(bt_data),
    .in_valid(wr_valid), .in_ready(wr_ready), .in_data(wr_data),
    .in_bias_en(wr_bias_en), .in_bias_idx(wr_bias_idx), .in_tag({wr_last, wr_mode}),
    .out_valid(x_valid), .out_ready(x_ready), .out_data(x_data), .out_tag({x_last, x_mode}),
    .out_nonfinite(x_nf));
  kvc_encoder #(.TAG_W(2)) u_enc (
    .clk, .rst_n, .cfg_signs, .cfg_thr2, .cfg_thr3, .cfg_thr4,
    .in_valid(x_valid), .in_ready(x_ready), .in_data(x_data), .in_mode(x_mode), .in_tag({x_nf, x_last}),
    .out_valid(e_valid), .out_ready(e_ready), .out_data(e_data), .out_mode(e_mode), .out_tag({e_nf, e_last}));
  assign wr_nonfinite = e_valid && e_ready && e_nf;
  kvc_fifo2 #(.W(kvc_pkg::BLK_W + 3)) u_wfifo (
    .clk, .rst_n,
    .in_valid(e_valid), .in_ready(e_ready), .in_data({e_last, e_mode, e_data}),
    .out_valid(p_valid), .out_ready(p_ready), .out_data({p_last, p_mode, p_data}));
  kvc_packer u_pack (
    .clk, .rst_n,
    .cmd_valid(wc_valid), .cmd_ready(wc_ready), .cmd_offset(wc_offset), .cmd_head(wc_head),
    .in_valid(p_valid), .in_ready(p_ready), .in_data(p_data), .in_mode(p_mode), .in_last(p_last),
    .out_valid(mw_valid), .out_ready(mw_ready), .out_data(mw_data), .out_last(mw_last));

  logic             c_valid, c_ready, c_last, d_valid, d_ready, d_last;
  logic [15:0]      c_header, d_header;
  logic [kvc_pkg::N*4-1:0]   c_codes, d_codes;
  logic [1:0]       c_mode, d_mode;

  kvc_code_reader u_read (
    .clk, .rst_n,
    .cmd_valid(rc_valid), .cmd_ready(rc_ready), .cmd_mode(rc_mode), .cmd_offset(rc_offset), .cmd_blocks(rc_blocks),
    .in_valid(mr_valid), .in_ready(mr_ready), .in_data(mr_data),
    .out_valid(c_valid), .out_ready(c_ready), .out_header(c_header), .out_codes(c_codes),
    .out_mode(c_mode), .out_last(c_last));
  // Bias entry for each block of the open run
  logic       b_en, c_ben, d_ben;
  logic [4:0] b_base, b_pos, c_bidx, d_bidx;
  logic [5:0] b_len;
  assign c_ben  = b_en;
  assign c_bidx = b_base + b_pos;
  always_ff @(posedge clk)
    if (rc_valid && rc_ready) begin
      b_en   <= rc_bias_en;
      b_base <= rc_bias_base;
      b_pos  <= rc_bias_first;
      b_len  <= rc_bias_len;
    end else if (c_valid && c_ready) begin
      b_pos <= ({1'b0, b_pos} + 6'd1 >= b_len) ? 5'd0 : b_pos + 5'd1;
    end

  kvc_fifo2 #(.W(kvc_pkg::N * 4 + 25)) u_rfifo (
    .clk, .rst_n,
    .in_valid(c_valid), .in_ready(c_ready), .in_data({c_ben, c_bidx, c_last, c_mode, c_header, c_codes}),
    .out_valid(d_valid), .out_ready(d_ready), .out_data({d_ben, d_bidx, d_last, d_mode, d_header, d_codes}));
  logic             z_valid, z_ready, z_ben, z_last;
  logic [4:0]       z_bidx;
  logic [kvc_pkg::RAW_W-1:0] z_data;
  kvc_decoder #(.TAG_W(7)) u_dec (
    .clk, .rst_n, .cfg_signs, .cfg_lvl2, .cfg_lvl3, .cfg_lvl4,
    .in_valid(d_valid), .in_ready(d_ready), .in_header(d_header), .in_codes(d_codes), .in_mode(d_mode),
    .in_tag({d_ben, d_bidx, d_last}),
    .out_valid(z_valid), .out_ready(z_ready), .out_data(z_data), .out_tag({z_ben, z_bidx, z_last}));
  kvc_bias #(.SUB(1'b0), .TAG_W(1)) u_rbias (
    .clk, .rst_n, .tbl_we(bt_we), .tbl_addr(bt_addr), .tbl_data(bt_data),
    .in_valid(z_valid), .in_ready(z_ready), .in_data(z_data),
    .in_bias_en(z_ben), .in_bias_idx(z_bidx), .in_tag(z_last),
    .out_valid(rd_valid), .out_ready(rd_ready), .out_data(rd_data), .out_tag(rd_last),
    .out_nonfinite());
endmodule

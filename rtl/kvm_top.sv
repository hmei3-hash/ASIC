// KV cache compression unit, learned-basis format: independent write (compress) and read
// (decompress) paths between a 2048-bit compute-side stream and a 512-bit memory-side stream.
//
// A run is a row of blocks stored without gaps: tokens at consecutive positions, each made of
// `len` blocks that use matrices base, base+1, ..., base+len-1. A run may start inside a token
// (`first`). It is written and read under one command.
//
// Two read ports work at the same time. rc/mr/rd returns decoded BF16 blocks. vc/vr/cq returns
// the codes themselves, for values: attention sums codes * score * header mantissa in the code
// domain and hands the finished sum to ac, so one inverse transform serves a whole row.
module kvm_top #(
  parameter int NMAT = 8,   // matrices held on chip, a power of two, at least 2
  parameter int G    = 8,   // component groups decoded per cycle, 4 or 8
  localparam int MW  = $clog2(NMAT),
  localparam int BW  = $clog2(kvm_pkg::NG / G)
) (
  input  logic                              clk,
  input  logic                              rst_n,
  input  logic                              cfg_head64,   // RoPE head size 64, not 128

  // Table load, both paths at once; see kvm_tables. Not while a run that uses it is open.
  input  logic                              bt_we,
  input  logic [1:0]                        bt_kind,
  input  logic [MW-1:0]                     bt_mat,
  input  logic [7:0]                        bt_word,
  input  logic [kvm_pkg::MEM_W-1:0]         bt_data,

  // Write path
  input  logic                              wc_valid,
  output logic                              wc_ready,
  input  logic [5:0]                        wc_offset,    // byte offset in the first word
  input  logic [kvm_pkg::MEM_W-1:0]         wc_head,      // that word's present contents
  input  logic [MW-1:0]                     wc_base,
  input  logic [MW-1:0]                     wc_first,
  input  logic [MW:0]                       wc_len,
  input  logic [15:0]                       wc_blocks,
  input  logic                              wc_rot,       // keys: undo RoPE
  input  logic [19:0]                       wc_pos,       // position of the first token
  input  logic                              wr_valid,
  output logic                              wr_ready,
  input  logic [kvm_pkg::RAW_W-1:0]         wr_data,
  output logic                              wr_nonfinite,
  output logic                              wh_valid,     // pulse per encoded block, in order
  output logic [MW-1:0]                     wh_mat,       // its matrix
  output logic [7:0]                        wh_exp,       // its header exponent, 0 if all zero
  output logic                              mw_valid,
  input  logic                              mw_ready,
  output logic [kvm_pkg::MEM_W-1:0]         mw_data,
  output logic                              mw_last,

  // Read path: decoded blocks
  input  logic                              rc_valid,
  output logic                              rc_ready,
  input  logic [5:0]                        rc_offset,
  input  logic [MW-1:0]                     rc_base,
  input  logic [MW-1:0]                     rc_first,
  input  logic [MW:0]                       rc_len,
  input  logic [15:0]                       rc_blocks,
  input  logic                              rc_rot,       // keys: redo RoPE
  input  logic [19:0]                       rc_pos,
  input  logic                              mr_valid,
  output logic                              mr_ready,
  input  logic [kvm_pkg::MEM_W-1:0]         mr_data,
  input  logic                              mr_last,      // last word of the run
  output logic                              rd_valid,
  input  logic                              rd_ready,
  output logic [kvm_pkg::RAW_W-1:0]         rd_data,
  output logic                              rd_last,
  output logic                              rd_sum,       // this block came in on ac

  // Read path: codes
  input  logic                              vc_valid,
  output logic                              vc_ready,
  input  logic [5:0]                        vc_offset,
  input  logic [MW-1:0]                     vc_base,
  input  logic [MW-1:0]                     vc_first,
  input  logic [MW:0]                       vc_len,
  input  logic [15:0]                       vc_blocks,
  input  logic                              vr_valid,
  output logic                              vr_ready,
  input  logic [kvm_pkg::MEM_W-1:0]         vr_data,
  input  logic                              vr_last,
  output logic                              cq_valid,
  input  logic                              cq_ready,
  output logic [15:0]                       cq_header,    // {exponent, mantissa}
  output logic [G*64-1:0]                   cq_codes,     // q, 8-bit signed; stands for 2q+1
  output logic [G-1:0]                      cq_mask,      // groups that are present
  output logic [MW-1:0]                     cq_mat,
  output logic [BW-1:0]                     cq_beat,
  output logic                              cq_blk_last,
  output logic                              cq_tok_last,
  output logic                              cq_run_last,

  // Component sums in. Beats of a block in order; groups of zero width must be 0.
  // The matrix input is 12 bits: amp * d >> ds saturates at +-2047 (d, ds from the table), so
  // sums need headroom that single codes do not. The mean is added once, so weights must sum
  // to 1, and a raw token takes part in a sum with its mean already subtracted.
  input  logic                              ac_valid,
  output logic                              ac_ready,
  input  logic [G*8*kvm_pkg::AMP_W-1:0]     ac_amp,
  input  logic signed [kvm_pkg::EXP_W-1:0]  ac_exp,       // same scale as the header exponent
  input  logic [MW-1:0]                     ac_mat,
  input  logic [BW-1:0]                     ac_beat,
  input  logic                              ac_blk_last,
  input  logic                              ac_last       // shown as rd_last
);
  localparam int AW = kvm_pkg::AMP_W;
  localparam int EW = kvm_pkg::EXP_W;

  // Write path. The packer's command waits here while the encoder still holds earlier runs.
  logic                      ec_ready, pq_ready, pc_valid, pc_ready, go_w;
  logic [5:0]                pc_offset;
  logic [kvm_pkg::MEM_W-1:0] pc_head;
  logic                      e_valid, e_ready, e_last, p_valid, p_ready, p_last;
  logic [79:0]               e_data, p_data;
  logic [3:0]                e_bytes, p_bytes;
  assign wc_ready = ec_ready && pq_ready;
  assign go_w     = wc_valid && wc_ready;
  kvc_fifo2 #(.W(kvm_pkg::MEM_W + 6)) u_wcq (
    .clk, .rst_n, .in_valid(go_w), .in_ready(pq_ready), .in_data({wc_offset, wc_head}),
    .out_valid(pc_valid), .out_ready(pc_ready), .out_data({pc_offset, pc_head}));
  kvm_encoder #(.NMAT(NMAT)) u_enc (
    .clk, .rst_n, .cfg_head64, .bt_we, .bt_kind, .bt_mat, .bt_word, .bt_data,
    .cmd_valid(go_w), .cmd_ready(ec_ready), .cmd_base(wc_base), .cmd_first(wc_first), .cmd_len(wc_len),
    .cmd_blocks(wc_blocks), .cmd_rot(wc_rot), .cmd_pos(wc_pos),
    .in_valid(wr_valid), .in_ready(wr_ready), .in_data(wr_data), .nonfinite(wr_nonfinite),
    .hd_valid(wh_valid), .hd_mat(wh_mat), .hd_exp(wh_exp),
    .out_valid(e_valid), .out_ready(e_ready), .out_data(e_data), .out_bytes(e_bytes), .out_last(e_last));
  kvc_fifo2 #(.W(85)) u_wfifo (
    .clk, .rst_n, .in_valid(e_valid), .in_ready(e_ready), .in_data({e_last, e_bytes, e_data}),
    .out_valid(p_valid), .out_ready(p_ready), .out_data({p_last, p_bytes, p_data}));
  kvm_packer u_pack (
    .clk, .rst_n, .cmd_valid(pc_valid), .cmd_ready(pc_ready), .cmd_offset(pc_offset), .cmd_head(pc_head),
    .in_valid(p_valid), .in_ready(p_ready), .in_data(p_data), .in_bytes(p_bytes), .in_last(p_last),
    .out_valid(mw_valid), .out_ready(mw_ready), .out_data(mw_data), .out_last(mw_last));

  // Read path: codes
  logic tbl_w;
  assign tbl_w = bt_we && bt_kind == 2'd1 && bt_word == 8'd0;
  kvm_reader #(.NMAT(NMAT), .G(G)) u_vread (
    .clk, .rst_n, .tbl_we(tbl_w), .tbl_mat(bt_mat), .tbl_width(bt_data[63:0]),
    .cmd_valid(vc_valid), .cmd_ready(vc_ready), .cmd_offset(vc_offset), .cmd_base(vc_base), .cmd_first(vc_first),
    .cmd_len(vc_len), .cmd_blocks(vc_blocks), .cmd_rot(1'b0),
    .in_valid(vr_valid), .in_ready(vr_ready), .in_data(vr_data), .in_last(vr_last),
    .out_valid(cq_valid), .out_ready(cq_ready), .out_header(cq_header), .out_codes(cq_codes), .out_mask(cq_mask),
    .out_mat(cq_mat), .out_beat(cq_beat), .out_blk_last(cq_blk_last), .out_rot(), .out_run_first(),
    .out_tok_last(cq_tok_last), .out_run_last(cq_run_last));

  // Read path: decoded blocks
  localparam int CW = 16 + G * 64 + G + MW + BW + 5;
  logic            rr_ready, ps_ready, go_r;
  logic            c_valid, c_ready, d_valid, d_ready;
  logic [15:0]     c_header, d_header;
  logic [G*64-1:0] c_codes, d_codes;
  logic [G-1:0]    c_mask, d_mask;
  logic [MW+BW+4:0] c_tag, d_tag;
  assign rc_ready = rr_ready && (ps_ready || !rc_rot);
  assign go_r     = rc_valid && rc_ready;
  kvm_reader #(.NMAT(NMAT), .G(G)) u_read (
    .clk, .rst_n, .tbl_we(tbl_w), .tbl_mat(bt_mat), .tbl_width(bt_data[63:0]),
    .cmd_valid(go_r), .cmd_ready(rr_ready), .cmd_offset(rc_offset), .cmd_base(rc_base), .cmd_first(rc_first),
    .cmd_len(rc_len), .cmd_blocks(rc_blocks), .cmd_rot(rc_rot),
    .in_valid(mr_valid), .in_ready(mr_ready), .in_data(mr_data), .in_last(mr_last),
    .out_valid(c_valid), .out_ready(c_ready), .out_header(c_header), .out_codes(c_codes), .out_mask(c_mask),
    .out_mat(c_tag[5+BW+:MW]), .out_beat(c_tag[5+:BW]), .out_blk_last(c_tag[4]), .out_rot(c_tag[3]),
    .out_run_first(c_tag[2]), .out_tok_last(c_tag[1]), .out_run_last(c_tag[0]));
  kvc_fifo2 #(.W(CW)) u_rfifo (
    .clk, .rst_n, .in_valid(c_valid), .in_ready(c_ready), .in_data({c_header, c_codes, c_mask, c_tag}),
    .out_valid(d_valid), .out_ready(d_ready), .out_data({d_header, d_codes, d_mask, d_tag}));

  // Codes to amplitudes: (2q + 1) * mantissa
  logic              q_valid, q_ready, q_blk, q_rot, q_first, q_tok, q_last;
  logic [G*8*AW-1:0] q_amp;
  logic [7:0]        q_exp;
  logic [MW-1:0]     q_mat;
  logic [BW-1:0]     q_beat;
  logic signed [9:0] man;
  assign d_ready  = !q_valid || q_ready;
  assign man      = (d_header == 16'd0) ? 10'sd0 : {2'b01, d_header[7:0]};
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)                   q_valid <= 1'b0;
    else if (!q_valid || q_ready) q_valid <= d_valid;
  always_ff @(posedge clk)
    if (!q_valid || q_ready) begin
      q_exp <= d_header[15:8];
      {q_mat, q_beat, q_blk, q_rot, q_first, q_tok, q_last} <=
        d_tag;
    end
  for (genvar i = 0; i < 8 * G; i++) begin : g_amp
    logic signed [8:0] odd;
    assign odd = {d_codes[i*8+:8], 1'b1};
    always_ff @(posedge clk)
      if (!q_valid || q_ready) q_amp[i*AW+:AW] <= d_mask[i/8] ? AW'(odd * man) : '0;
  end

  // The inverse transform takes whole blocks from either source, alternating when both wait
  logic i_valid, i_ready, i_blk, sel, mid, prefer;
  assign sel     = mid ? prefer : (ac_valid && (prefer || !q_valid));
  assign i_valid = sel ? ac_valid : q_valid;
  assign i_blk   = sel ? ac_blk_last : q_blk;
  assign ac_ready = sel && i_ready;
  assign q_ready  = !sel && i_ready;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      mid    <= 1'b0;
      prefer <= 1'b0;
    end else if (i_valid && i_ready) begin
      mid    <= !i_blk;
      prefer <= i_blk ? !sel : sel;
    end
  kvm_inverse #(.NMAT(NMAT), .G(G)) u_inv (
    .clk, .rst_n, .cfg_head64, .bt_we, .bt_kind, .bt_mat, .bt_word, .bt_data,
    .pos_valid(go_r && rc_rot), .pos_ready(ps_ready), .pos(rc_pos),
    .in_valid(i_valid), .in_ready(i_ready), .in_amp(sel ? ac_amp : q_amp),
    .in_exp(sel ? ac_exp : $signed({4'b0, q_exp})), .in_mat(sel ? ac_mat : q_mat), .in_beat(sel ? ac_beat : q_beat),
    .in_blk_last(i_blk), .in_rot(!sel && q_rot), .in_run_first(!sel && q_first), .in_tok_last(!sel && q_tok),
    .in_run_last(sel ? ac_last : q_last), .in_sum(sel),
    .out_valid(rd_valid), .out_ready(rd_ready), .out_data(rd_data), .out_last(rd_last), .out_sum(rd_sum));
endmodule

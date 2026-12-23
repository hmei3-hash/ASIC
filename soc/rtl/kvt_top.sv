// KV unit of one tile for the 4.1x learned-basis format: the codec (kvm_top) joined to the
// weighted sum of V (kva_vsum).
//
//   write   raw K/V blocks -> memory words                           (the codec, unchanged)
//   K read  memory words -> decoded BF16 blocks on rd                (the codec, unchanged)
//   V sum   memory words + attention weights -> four BF16 sums on rd, marked rd_sum
//
// K read and V sum run at the same time and share the inverse transform. The matrix unit takes rd,
// scores K and forms the weights. It also handles tokens stored raw: it adds weight * (V - mean) of
// each to the sum, because the codec adds the mean once, for weights that sum to 1.
//
// One V command sums one run of blocks of one matrix, so each head is stored as its own run.
module kvt_top #(
  parameter int NMAT = 8,
  parameter int G    = 8,   // component groups decoded per cycle, 4 or 8
  localparam int MW  = $clog2(NMAT)
) (
  input  logic                              clk,
  input  logic                              rst_n,
  input  logic                              cfg_head64,

  // Table load, see kvm_tables. This unit also takes bits [122:120] of kind 1, word 0: the headroom
  // of sums that use the matrix, headroom() in soc/model/kva_vsum_model.py.
  input  logic                              bt_we,
  input  logic [1:0]                        bt_kind,
  input  logic [MW-1:0]                     bt_mat,
  input  logic [7:0]                        bt_word,
  input  logic [kvm_pkg::MEM_W-1:0]         bt_data,

  // Write path, see kvm_top
  input  logic                              wc_valid,
  output logic                              wc_ready,
  input  logic [5:0]                        wc_offset,
  input  logic [kvm_pkg::MEM_W-1:0]         wc_head,
  input  logic [MW-1:0]                     wc_base,
  input  logic [MW-1:0]                     wc_first,
  input  logic [MW:0]                       wc_len,
  input  logic [15:0]                       wc_blocks,
  input  logic                              wc_rot,
  input  logic [19:0]                       wc_pos,
  input  logic                              wr_valid,
  output logic                              wr_ready,
  input  logic [kvm_pkg::RAW_W-1:0]         wr_data,
  output logic                              wr_nonfinite,
  output logic                              mw_valid,
  input  logic                              mw_ready,
  output logic [kvm_pkg::MEM_W-1:0]         mw_data,
  output logic                              mw_last,
  output logic                              wh_valid,     // a block was encoded: its header exponent.
  output logic [MW-1:0]                     wh_mat,       // Keep the largest of each run for vc_eref.
  output logic [7:0]                        wh_exp,

  // K read, see kvm_top
  input  logic                              rc_valid,
  output logic                              rc_ready,
  input  logic [5:0]                        rc_offset,
  input  logic [MW-1:0]                     rc_base,
  input  logic [MW-1:0]                     rc_first,
  input  logic [MW:0]                       rc_len,
  input  logic [15:0]                       rc_blocks,
  input  logic                              rc_rot,
  input  logic [19:0]                       rc_pos,
  input  logic                              mr_valid,
  output logic                              mr_ready,
  input  logic [kvm_pkg::MEM_W-1:0]         mr_data,
  input  logic                              mr_last,

  // V sum
  input  logic                              vc_valid,
  output logic                              vc_ready,
  input  logic [5:0]                        vc_offset,
  input  logic [MW-1:0]                     vc_mat,
  input  logic [15:0]                       vc_blocks,    // 1 to 2**15
  input  logic [7:0]                        vc_eref,      // the largest wh_exp of the run, or more
  input  logic [5:0]                        vc_wexp,      // weights below are the true ones times 2**vc_wexp
  input  logic                              vr_valid,
  output logic                              vr_ready,
  input  logic [kvm_pkg::MEM_W-1:0]         vr_data,
  input  logic                              vr_last,
  input  logic                              aw_valid,     // one per block
  output logic                              aw_ready,
  input  logic [4*16-1:0]                   aw_data,      // four queries, unsigned Q0.16

  // Decoded K blocks and finished sums, in any interleaving; the sums of a command come in query order
  output logic                              rd_valid,
  input  logic                              rd_ready,
  output logic [kvm_pkg::RAW_W-1:0]         rd_data,
  output logic                              rd_last,      // last block of the run, or fourth sum
  output logic                              rd_sum
);
  localparam int BW = $clog2(kvm_pkg::NG / G);
  localparam int AW = kvm_pkg::AMP_W;
  localparam int EW = kvm_pkg::EXP_W;
  localparam int K  = 8 * G;

  logic             cq_valid, cq_ready, cq_blk_last, cq_run_last;
  logic [15:0]      cq_header;
  logic [G*64-1:0]  cq_codes;
  logic [G-1:0]     cq_mask;
  logic [BW-1:0]    cq_beat;
  logic             ac_valid, ac_ready, ac_blk_last;
  logic [K*AW-1:0]  ac_amp;
  logic signed [EW-1:0] ac_exp;
  logic [BW-1:0]    ac_beat;

  // The settings of a run wait here while the reader already fetches its codes.
  logic          code_ready, set_ready, s_valid, s_pop, go;
  logic [MW-1:0] s_mat;
  logic [7:0]    s_eref;
  logic [5:0]    s_wexp;
  assign vc_ready = code_ready && set_ready;
  assign go       = vc_valid && vc_ready;
  kvc_fifo2 #(.W(MW + 14)) u_set (
    .clk, .rst_n, .in_valid(go), .in_ready(set_ready), .in_data({vc_mat, vc_eref, vc_wexp}),
    .out_valid(s_valid), .out_ready(s_pop), .out_data({s_mat, s_eref, s_wexp}));

  logic [NMAT*3-1:0] headroom;
  always_ff @(posedge clk)
    if (bt_we && bt_kind == 2'd1 && bt_word == 8'd0) headroom[bt_mat*3+:3] <= bt_data[120+:3];

  kvm_top #(.NMAT(NMAT), .G(G)) u_codec (
    .clk, .rst_n, .cfg_head64, .bt_we, .bt_kind, .bt_mat, .bt_word, .bt_data,
    .wc_valid, .wc_ready, .wc_offset, .wc_head, .wc_base, .wc_first, .wc_len, .wc_blocks, .wc_rot, .wc_pos,
    .wr_valid, .wr_ready, .wr_data, .wr_nonfinite, .mw_valid, .mw_ready, .mw_data, .mw_last,
    .wh_valid, .wh_mat, .wh_exp,
    .rc_valid, .rc_ready, .rc_offset, .rc_base, .rc_first, .rc_len, .rc_blocks, .rc_rot, .rc_pos,
    .mr_valid, .mr_ready, .mr_data, .mr_last,
    .rd_valid, .rd_ready, .rd_data, .rd_last, .rd_sum,
    .vc_valid(go), .vc_ready(code_ready), .vc_offset, .vc_base(vc_mat), .vc_first('0), .vc_len((MW+1)'(1)), .vc_blocks,
    .vr_valid, .vr_ready, .vr_data, .vr_last,
    .cq_valid, .cq_ready, .cq_header, .cq_codes, .cq_mask, .cq_mat(), .cq_beat, .cq_blk_last,
    .cq_tok_last(), .cq_run_last,
    .ac_valid, .ac_ready, .ac_amp, .ac_exp, .ac_mat(s_mat), .ac_beat, .ac_blk_last, .ac_last(row == 2'd3));

  // ---- Sequencer: clear, sum a run, then hand the four sums to the inverse transform ----
  typedef enum logic [1:0] {CLEAR, SUM, READ, SEND} state_t;
  state_t     state;
  logic [1:0] row;
  logic       take, busy, row_ready, ac_done, v_valid;
  assign take     = state == SUM && cq_valid && aw_valid;
  assign cq_ready = state == SUM && aw_valid;
  assign aw_ready = take && cq_blk_last;
  assign ac_done  = ac_valid && ac_ready && ac_blk_last;
  assign s_pop    = ac_done && row == 2'd3;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      state <= CLEAR;
      row   <= '0;
    end else case (state)
      CLEAR: if (s_valid) state <= SUM;
      SUM:   if (take && cq_blk_last && cq_run_last) state <= READ;
      READ:  if (!v_valid && !busy && row_ready) state <= SEND;
      SEND:  if (ac_done) begin
        row   <= row + 2'd1;
        state <= row == 2'd3 ? CLEAR : READ;
      end
    endcase

  // ---- Codes to beats of 64 components ----
  logic         v_half;
  logic [15:0]  v_header;
  logic [63:0]  v_live;
  logic [511:0] v_codes;
  logic [63:0]  v_weight;
  if (G == 8) begin : g_in8
    assign v_valid  = take;
    assign v_half   = cq_beat[0];
    assign v_header = cq_header;
    assign v_codes  = cq_codes;
    assign v_weight = aw_data;
    for (genvar i = 0; i < 64; i++) begin : g_live
      assign v_live[i] = cq_mask[i/8];
    end
  end else begin : g_in4
    always_ff @(posedge clk or negedge rst_n)
      if (!rst_n) v_valid <= 1'b0;
      else        v_valid <= take && (cq_beat[0] || cq_blk_last);
    always_ff @(posedge clk)
      if (take) begin
        v_half   <= cq_beat[1];
        v_header <= cq_header;
        v_weight <= aw_data;
        v_codes[cq_beat[0]*256+:256] <= cq_codes;
        for (int i = 0; i < 32; i++) v_live[int'(cq_beat[0])*32+i] <= cq_mask[i/8];
        if (!cq_beat[0]) v_live[32+:32] <= '0;
      end
  end

  logic                 o_valid, o_ready;
  logic [64*AW-1:0]     o_data;
  logic signed [EW-1:0] o_exp;
  kva_vsum u_sum (
    .clk, .rst_n, .eref(s_eref), .clear(state == CLEAR), .in_valid(v_valid), .in_half(v_half),
    .in_header(v_header), .in_live(v_live), .in_codes(v_codes), .in_weight(v_weight), .busy,
    .rd_valid(state == READ && !v_valid && !busy), .rd_ready(row_ready), .rd_row(row),
    .headroom(headroom[s_mat*3+:3]), .out_valid(o_valid), .out_ready(o_ready), .out_data(o_data), .out_exp(o_exp));

  // ---- Sums to the inverse transform ----
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)                    ac_beat <= '0;
    else if (ac_valid && ac_ready) ac_beat <= ac_beat + 1'b1;
  assign ac_valid    = o_valid;
  assign ac_blk_last = &ac_beat;
  assign ac_exp      = o_exp - EW'({1'b0, s_wexp});
  if (G == 8) begin : g_out8
    assign ac_amp  = o_data;
    assign o_ready = ac_ready;
  end else begin : g_out4
    assign ac_amp  = o_data[ac_beat[0]*32*AW+:32*AW];
    assign o_ready = ac_ready && ac_beat[0];
  end
endmodule

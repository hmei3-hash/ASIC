// Memory words in, component codes out, G groups (8*G components) per beat. A block is a
// 16-bit header and then its groups, each `width` bytes long; blocks follow each other with
// no gaps. Only groups of non-zero width are produced, at least one beat per block.
// A command names a run of blocks: byte offset of the first one, and the matrices
// base+first, ..., base+len-1, base, ... (len blocks make up one token).
// The last memory word of a run carries in_last.
module kvm_reader #(
  parameter int NMAT = 8,
  parameter int G    = 8,
  localparam int MW  = $clog2(NMAT),
  localparam int BW  = $clog2(kvm_pkg::NG / G)
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      tbl_we,
  input  logic [MW-1:0]             tbl_mat,
  input  logic [63:0]               tbl_width,    // 4 bits per group
  input  logic                      cmd_valid,
  output logic                      cmd_ready,
  input  logic [5:0]                cmd_offset,
  input  logic [MW-1:0]             cmd_base,
  input  logic [MW-1:0]             cmd_first,
  input  logic [MW:0]               cmd_len,
  input  logic [15:0]               cmd_blocks,
  input  logic                      cmd_rot,
  input  logic                      in_valid,
  output logic                      in_ready,
  input  logic [kvm_pkg::MEM_W-1:0] in_data,
  input  logic                      in_last,
  output logic                      out_valid,
  input  logic                      out_ready,
  output logic [15:0]               out_header,
  output logic [G*64-1:0]           out_codes,     // 8-bit signed, sign-extended
  output logic [G-1:0]              out_mask,      // group has a non-zero width
  output logic [MW-1:0]             out_mat,
  output logic [BW-1:0]             out_beat,
  output logic                      out_blk_last,  // last beat of the block
  output logic                      out_rot,
  output logic                      out_run_first, // block flags, same on all its beats
  output logic                      out_tok_last,
  output logic                      out_run_last
);
  localparam int SW = 7;  // byte counts up to 66
  localparam int TW = MW + BW + 5;

  logic [NMAT*64-1:0] width;
  always_ff @(posedge clk) if (tbl_we) width[tbl_mat*64+:64] <= tbl_width;

  // Beat sequencer: one descriptor per beat, registered
  logic            d_valid;
  logic            run, rot, first_blk;
  logic [MW-1:0]   base, pos;
  logic [MW:0]     len;
  logic [15:0]     blocks;
  logic [BW-1:0]   beat;
  logic            draining;  // all beats issued, words of this run still to come
  logic            seen_last;
  logic [MW-1:0]   mat;
  logic [63:0]     mw;
  logic [G*4-1:0]  bw;
  logic            more, tok_last, seq_go, d_ready;
  logic [G*SW-1:0] off_c;
  logic [SW-1:0]   need_c;

  assign cmd_ready = !run && !draining && !d_valid;
  assign mat       = base + pos;
  assign mw        = width[mat*64+:64];
  assign bw        = mw[beat*(G*4)+:G*4];
  if (G == kvm_pkg::NG) begin : g_one
    assign more = 1'b0;
  end else begin : g_more
    logic [kvm_pkg::NG/G-1:0] live;  // widths never increase, so the first of a beat decides
    for (genvar b = 0; b < kvm_pkg::NG / G; b++) begin : g_live
      assign live[b] = mw[b*G*4+:4] != 4'd0;
    end
    assign more = (beat != '1) && live[beat+1'b1];
  end
  assign tok_last = ({1'b0, pos} + 1'b1 == len);
  always_comb begin
    need_c = (beat == '0) ? SW'(2) : SW'(0);
    off_c  = '0;
    for (int g = 0; g < G; g++) begin
      off_c[g*SW+:SW] = need_c;
      need_c = need_c + SW'(bw[g*4+:4]);
    end
  end

  logic [SW-1:0]   d_need;
  logic [G*SW-1:0] d_off;
  logic [G*4-1:0]  d_w;
  logic [TW-1:0]   d_tag;
  logic            d_first, take;
  assign d_ready = !d_valid || take;
  assign seq_go  = run && d_ready;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      run       <= 1'b0;
      draining  <= 1'b0;
      d_valid   <= 1'b0;
    end else begin
      if (cmd_valid && cmd_ready) begin
        run      <= cmd_blocks != 16'd0;
        draining <= cmd_blocks != 16'd0;
      end else begin
        if (seq_go && !more && blocks == 16'd1) run <= 1'b0;
        if (!run && !d_valid && seen_last)      draining <= 1'b0;
      end
      if (d_ready) d_valid <= run;
    end
  always_ff @(posedge clk) begin
    if (cmd_valid && cmd_ready) begin
      base      <= cmd_base;
      pos       <= cmd_first;
      len       <= cmd_len;
      blocks    <= cmd_blocks;
      rot       <= cmd_rot;
      beat      <= '0;
      first_blk <= 1'b1;
    end else if (seq_go) begin
      beat <= more ? beat + 1'b1 : '0;
      if (!more) begin
        pos       <= tok_last ? '0 : pos + 1'b1;
        blocks    <= blocks - 16'd1;
        first_blk <= 1'b0;
      end
    end
    if (seq_go) begin
      d_need  <= need_c;
      d_off   <= off_c;
      d_w     <= bw;
      d_first <= beat == '0;
      d_tag   <= {mat, beat, !more, rot, first_blk, tok_last, blocks == 16'd1};
    end
  end

  // Byte buffer: 129 bytes. The widest beat is 66 bytes (header and 8 groups of 8-bit codes),
  // so a word must still be accepted when 65 are held.
  logic [1031:0] buf_q, buf_pop;
  logic [7:0]    cnt, cnt_pop;
  logic          skip, push, en;
  logic [5:0]    offset;
  assign take     = d_valid && en && cnt >= {1'b0, d_need};
  assign cnt_pop  = take ? cnt - {1'b0, d_need} : cnt;
  assign buf_pop  = take ? buf_q >> {d_need, 3'b0} : buf_q;
  assign in_ready = draining && !seen_last && cnt_pop <= 8'd65;
  assign push     = in_valid && in_ready;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      cnt       <= 8'd0;
      seen_last <= 1'b0;
      buf_q     <= '0;
    end else if (cmd_valid && cmd_ready) begin
      cnt       <= 8'd0;
      seen_last <= 1'b0;
      buf_q     <= '0;
    end else begin
      if (push) seen_last <= in_last;
      if (push && skip) begin
        cnt   <= 8'd64 - {2'b0, offset};
        buf_q <= {520'b0, in_data} >> {offset, 3'b0};
      end else if (push) begin
        cnt   <= cnt_pop + 8'd64;
        buf_q <= buf_pop | ({520'b0, in_data} << {cnt_pop[6:0], 3'b0});
      end else begin
        cnt   <= cnt_pop;
        buf_q <= buf_pop;
      end
    end
  always_ff @(posedge clk)
    if (cmd_valid && cmd_ready) begin
      skip   <= 1'b1;
      offset <= cmd_offset;
    end else if (push) begin
      skip <= 1'b0;
    end

  // Three output stages: cut the beat, align each group, expand the codes
  logic [2:0]        vld;
  logic [66*8-1:0]   b1;
  logic [G*SW-1:0]   off1;
  logic [G*4-1:0]    w1, w2;
  logic [15:0]       h2;
  logic              first1;
  logic [TW-1:0]     tag1, tag2, tag3;
  logic [G*64-1:0]   g2;
  assign en        = !out_valid || out_ready;
  assign out_valid = vld[2];
  assign {out_mat, out_beat, out_blk_last, out_rot, out_run_first, out_tok_last, out_run_last} = tag3;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[1:0], take};
  always_ff @(posedge clk)
    if (en) begin
      b1     <= buf_q[66*8-1:0];
      off1   <= d_off;
      w1     <= d_w;
      first1 <= d_first;
      tag1   <= d_tag;
      w2     <= w1;
      tag2   <= tag1;
      if (vld[0] && first1) h2 <= b1[15:0];
      tag3       <= tag2;
      out_header <= h2;
    end
  for (genvar g = 0; g < G; g++) begin : g_grp
    logic [66*8-1:0] sh;
    logic [3:0]      w;
    logic [63:0]     d;
    assign sh = b1 >> {off1[g*SW+:SW], 3'b0};
    assign w  = w2[g*4+:4];
    assign d  = g2[g*64+:64];
    always_ff @(posedge clk)
      if (en) begin
        g2[g*64+:64] <= sh[63:0];
        out_mask[g]  <= w != 4'd0;
      end
    for (genvar i = 0; i < 8; i++) begin : g_code
      always_ff @(posedge clk)
        if (en)
          case (w)
            4'd1:    out_codes[(g*8+i)*8+:8] <= {8{d[i]}};
            4'd2:    out_codes[(g*8+i)*8+:8] <= {{6{d[i*2+1]}}, d[i*2+:2]};
            4'd3:    out_codes[(g*8+i)*8+:8] <= {{5{d[i*3+2]}}, d[i*3+:3]};
            4'd4:    out_codes[(g*8+i)*8+:8] <= {{4{d[i*4+3]}}, d[i*4+:4]};
            4'd5:    out_codes[(g*8+i)*8+:8] <= {{3{d[i*5+4]}}, d[i*5+:5]};
            4'd6:    out_codes[(g*8+i)*8+:8] <= {{2{d[i*6+5]}}, d[i*6+:6]};
            4'd7:    out_codes[(g*8+i)*8+:8] <= {d[i*7+6], d[i*7+:7]};
            4'd8:    out_codes[(g*8+i)*8+:8] <= d[i*8+:8];
            default: out_codes[(g*8+i)*8+:8] <= 8'd0;
          endcase
    end
  end
endmodule

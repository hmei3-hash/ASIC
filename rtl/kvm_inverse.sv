// Component amplitudes in, BF16 values out: step size, inverse matrix, mean, RoPE.
// Takes 8*G components per beat. The amplitude of a component stands for amp * 2**exp; the
// table supplies the rest, so amplitudes may be single codes ((2q+1) * header mantissa) or
// sums of weighted codes accumulated elsewhere. in_exp counts on the last beat of a block.
module kvm_inverse #(
  parameter int NMAT = 8,
  parameter int G    = 8,
  localparam int MW  = $clog2(NMAT),
  localparam int BW  = $clog2(kvm_pkg::NG / G),
  localparam int K   = 8 * G
) (
  input  logic                             clk,
  input  logic                             rst_n,
  input  logic                             cfg_head64,  // RoPE pairs i, i+32 instead of i, i+64
  input  logic                             bt_we,
  input  logic [1:0]                       bt_kind,
  input  logic [MW-1:0]                    bt_mat,
  input  logic [7:0]                       bt_word,
  input  logic [kvm_pkg::MEM_W-1:0]        bt_data,
  input  logic                             pos_valid,   // start position of each rotated run
  output logic                             pos_ready,
  input  logic [19:0]                      pos,
  input  logic                             in_valid,
  output logic                             in_ready,
  input  logic [K*kvm_pkg::AMP_W-1:0]      in_amp,
  input  logic signed [kvm_pkg::EXP_W-1:0] in_exp,
  input  logic [MW-1:0]                    in_mat,
  input  logic [BW-1:0]                    in_beat,
  input  logic                             in_blk_last,
  input  logic                             in_rot,
  input  logic                             in_run_first,
  input  logic                             in_tok_last,
  input  logic                             in_run_last,
  input  logic                             in_sum,       // passed through to out_sum
  output logic                             out_valid,
  input  logic                             out_ready,
  output logic [kvm_pkg::RAW_W-1:0]        out_data,
  output logic                             out_last,
  output logic                             out_sum
);
  localparam int N   = kvm_pkg::N;
  localparam int EW  = kvm_pkg::EXP_W;
  localparam int AW  = kvm_pkg::AMP_W;
  localparam int CW  = kvm_pkg::CW;
  localparam int FW  = kvm_pkg::FIX_W;
  localparam int RW  = kvm_pkg::ROT_W;
  localparam int DW  = 8 + CW + $clog2(K);     // one beat's dot product
  localparam int SW  = 8 + CW + $clog2(N);     // whole block
  localparam int DL  = kvm_pkg::dot_lat(K);
  localparam int A0  = 3 + DL;                 // stage whose output is the last beat's product
  localparam int ACC = A0 + 1;
  localparam int C0  = ACC + 6;                // normalised, enters the CORDIC
  localparam int LAT = C0 + kvm_pkg::ROT_LAT + 3;

  logic       we_mat, we_scalar, we_gain, we_freq;
  logic [3:0] we_step, we_scale, we_dmean, we_emean;
  kvm_tables u_map (.we(bt_we), .kind(bt_kind), .word(bt_word), .we_mat, .we_scalar, .we_step,
                    .we_scale, .we_dmean, .we_emean, .we_gain, .we_freq);

  // Scalars: {me[11:0], de[11:0], ds[4:0]} at bits 64 up, after the group widths
  logic [NMAT*29-1:0] scalars;
  always_ff @(posedge clk) if (we_scalar) scalars[bt_mat*29+:29] <= bt_data[64+:29];

  // Pipeline control. Index k = after stage k+1.
  logic [LAT-1:0]    vld, rot, rfirst, tlast, rlast, sum, bfirst, blast;
  logic [LAT*MW-1:0] mat;
  logic              en, ph_ready, ph_wait;
  assign ph_wait   = vld[C0-1] && blast[C0-1] && rot[C0-1] && rfirst[C0-1] && !ph_ready;
  assign en        = (!out_valid || out_ready) && !ph_wait;
  assign in_ready  = en;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[LAT-2:0], in_valid};
    else if (out_valid && out_ready) vld[LAT-1] <= 1'b0;
  always_ff @(posedge clk)
    if (en) begin
      rot    <= {rot[LAT-2:0], in_rot};
      rfirst <= {rfirst[LAT-2:0], in_run_first};
      tlast  <= {tlast[LAT-2:0], in_tok_last};
      rlast  <= {rlast[LAT-2:0], in_run_last};
      sum    <= {sum[LAT-2:0], in_sum};
      bfirst <= {bfirst[LAT-2:0], in_beat == '0};
      blast  <= {blast[LAT-2:0], in_blk_last};
      mat    <= {mat[(LAT-1)*MW-1:0], in_mat};
    end
  assign out_valid = vld[LAT-1] && blast[LAT-1];
  assign out_last  = rlast[LAT-1];
  assign out_sum   = sum[LAT-1];

  // Stage 1: step table. Stage 2: product. Stage 3: scale, round, saturate.
  logic [K*AW-1:0]   amp1;
  logic [BW-1:0]     beat1;
  logic [K*10-1:0]   step1;
  logic [4:0]        ds2;
  logic [K*CW-1:0]   c3;
  always_ff @(posedge clk)
    if (en) begin
      amp1  <= in_amp;
      beat1 <= in_beat;
      ds2   <= scalars[mat[0+:MW]*29+:5];
    end
  // One 512-bit table word holds the steps of 4 groups
  for (genvar q = 0; q < G / 4; q++) begin : g_step
    logic [4*8*10-1:0] wd, rd;
    logic              we;
    logic [MW+BW-1:0]  wa;
    logic [1:0]        wq;
    always_comb begin
      wq = 2'd0;
      for (int i = 0; i < 4; i++) if (we_step[i]) wq = 2'(i);
    end
    if (G == 4) begin : g_a4
      assign we = |we_step;
      assign wa = {bt_mat, wq};
    end else begin : g_a8
      assign we = |we_step && wq[0] == 1'(q);
      assign wa = {bt_mat, wq[1]};
    end
    for (genvar i = 0; i < 32; i++) begin : g_w
      assign wd[i*10+:10] = bt_data[i*16+:10];
    end
    kvm_ram #(.DEPTH(NMAT * kvm_pkg::NG / G), .W(320)) u_ram (
      .clk, .we, .waddr(wa), .wdata(wd), .re(en), .raddr({in_mat, in_beat}), .rdata(rd));
    assign step1[q*320+:320] = rd;
  end
  for (genvar i = 0; i < K; i++) begin : g_deq
    logic signed [AW-1:0]  a;
    logic signed [10:0]    d;
    logic signed [AW+10:0] p, p2, sh;
    logic signed [AW+10:0] rnd;
    assign a   = amp1[i*AW+:AW];
    assign d   = {1'b0, step1[i*10+:10]};
    assign p   = a * d;
    assign sh  = (p2 <<< 1) >>> ds2;
    assign rnd = (sh + 29'sd1) >>> 1;
    always_ff @(posedge clk)
      if (en) begin
        p2 <= p;
        c3[i*CW+:CW] <= (rnd > 2047) ? 12'sd2047 : (rnd < -2047) ? -12'sd2047 : rnd[CW-1:0];
      end
  end

  // Matrix rows arrive with c3: read in stage 3
  logic [BW-1:0]     beat2;
  logic [N*K*8-1:0]  u3;
  always_ff @(posedge clk) if (en) beat2 <= beat1;
  for (genvar g = 0; g < G; g++) begin : g_mg
    for (genvar s = 0; s < 16; s++) begin : g_ms
      logic [511:0]     rd;
      logic             we;
      logic [MW+BW-1:0] wa;
      assign we = we_mat && bt_word[3:0] == 4'(s) && bt_word[4+:$clog2(G)] == ($clog2(G))'(g);
      assign wa = {bt_mat, bt_word[7-:BW]};
      kvm_ram #(.DEPTH(NMAT * kvm_pkg::NG / G), .W(512)) u_ram (
        .clk, .we, .waddr(wa), .wdata(bt_data), .re(en), .raddr({mat[MW+:MW], beat2}), .rdata(rd));
      for (genvar j = 0; j < 8; j++) begin : g_mj
        assign u3[((s*8+j)*K+g*8)*8+:64] = rd[j*64+:64];
      end
    end
  end

  // Dot products, then accumulate over the beats of a block
  logic [N*SW-1:0] acc;
  for (genvar j = 0; j < N; j++) begin : g_row
    logic signed [DW-1:0] dot;
    kvm_dot #(.K(K), .AW(8), .BW(CW)) u_dot (.clk, .en, .a(u3[j*K*8+:K*8]), .b(c3), .y(dot));
    always_ff @(posedge clk)
      if (en && vld[A0-1]) acc[j*SW+:SW] <= SW'(dot) + (bfirst[A0-1] ? '0 : acc[j*SW+:SW]);
  end

  // Exponent bookkeeping travels beside the matrix
  logic [ACC*EW-1:0]    edly;
  logic signed [EW-1:0] es_a, me_a, es_b, me_b, top_b;
  logic [4:0]           rs_b, rm_b, rs_c, rm_c;
  logic [28:0]          sc_a;
  always_ff @(posedge clk) if (en) edly <= {edly[(ACC-1)*EW-1:0], in_exp};
  assign sc_a = scalars[mat[(ACC-1)*MW+:MW]*29+:29];
  function automatic logic [4:0] clamp31(input logic signed [EW-1:0] v);
    clamp31 = (v > 31) ? 5'd31 : v[4:0];
  endfunction

  // Stage ACC+1: exponents. ACC+2: shift amounts. ACC+3: align. ACC+4: add. Then normalise.
  logic [N*SW-1:0]      acc_b, acc_c;
  logic [N*26-1:0]      ma;               // means << 10
  logic [N*28-1:0]      v_d;
  logic [N*16-1:0]      mean_rd;
  logic signed [EW-1:0] top_c, top_d, top_e, top_f;
  localparam int VW = 28;
  for (genvar q = 0; q < 4; q++) begin : g_mean
    kvm_ram #(.DEPTH(NMAT), .W(512)) u_ram (
      .clk, .we(we_dmean[q]), .waddr(bt_mat), .wdata(bt_data), .re(en),
      .raddr(mat[(ACC-1)*MW+:MW]), .rdata(mean_rd[q*512+:512]));
  end
  assign es_a  = $signed(edly[(ACC-1)*EW+:EW]) + $signed(sc_a[5+:12]);
  assign me_a  = $signed(sc_a[17+:12]) - 12'sd10;
  assign top_b = (es_b > me_b) ? es_b : me_b;
  assign rs_b  = clamp31(top_b - es_b);
  assign rm_b  = clamp31(top_b - me_b);
  always_ff @(posedge clk)
    if (en) begin
      es_b  <= es_a;
      me_b  <= me_a;
      acc_b <= acc;
      rs_c  <= rs_b;
      rm_c  <= rm_b;
      acc_c <= acc_b;
      top_c <= top_b;
      top_d <= top_c;
      top_e <= top_d;
      top_f <= top_e;
    end
  for (genvar j = 0; j < N; j++) begin : g_add
    logic signed [SW-1:0] sa, ss;
    logic signed [25:0]   mm, ms;
    assign sa = acc_c[j*SW+:SW];
    assign mm = ma[j*26+:26];
    always_ff @(posedge clk)
      if (en) begin
        ma[j*26+:26] <= {mean_rd[j*16+:16], 10'b0};
        ss <= sa >>> rs_c;
        ms <= mm >>> rm_c;
        v_d[j*VW+:VW] <= VW'(ss) + VW'(ms);
      end
  end

  // Stage ACC+5: leading one of the block. ACC+6: shift and round to FIX_W bits.
  logic [VW-1:0]        any_c;
  logic [4:0]           p_c, p_e;
  logic                 dead_e;
  logic [N*VW-1:0]      v_e;
  logic [N*FW-1:0]      x_f;
  logic signed [EW-1:0] exp_f;
  logic                 dead_f;
  always_comb begin
    any_c = '0;
    for (int j = 0; j < N; j++) any_c = any_c | (v_d[j*VW+:VW] ^ {VW{v_d[j*VW+VW-1]}});
    p_c = 5'd0;
    for (int b = 0; b < VW; b++) if (any_c[b]) p_c = 5'(b);
  end
  always_ff @(posedge clk)
    if (en) begin
      p_e    <= p_c;
      dead_e <= any_c == '0;
      v_e    <= v_d;
      exp_f  <= top_f + EW'({1'b0, p_e}) - EW'(FW - 2);
      dead_f <= dead_e;
    end
  for (genvar j = 0; j < N; j++) begin : g_norm
    logic [FW-1:0] x_c;
    kvm_round #(.W(VW), .OW(FW)) u_round (.v(v_e[j*VW+:VW]), .p(p_e), .y(x_c));
    always_ff @(posedge clk) if (en) x_f[j*FW+:FW] <= x_c;
  end

  // RoPE
  logic [64*kvm_pkg::PH_W-1:0] ph;
  logic [N*RW-1:0]             r_g;
  logic                        fire;
  assign fire = en && vld[C0-1] && blast[C0-1] && rot[C0-1];
  kvm_phase u_phase (
    .clk, .rst_n, .tbl_we(we_freq), .tbl_addr(bt_word[1:0]), .tbl_data(bt_data),
    .pos_valid, .pos_ready, .pos, .start_ready(ph_ready),
    .use_en(fire), .use_first(rfirst[C0-1]), .use_tok_last(tlast[C0-1]), .ph);
  kvm_rotate u_rot (.clk, .en, .rot(rot[C0-1]), .head64(cfg_head64), .undo(1'b0), .x(x_f), .ph, .y(r_g));

  // Back to BF16
  localparam int RL = kvm_pkg::ROT_LAT;
  logic [(RL+2)*EW-1:0] edly2;
  logic [RL+1:0]        ddly;
  logic signed [EW-1:0] e_i;
  always_ff @(posedge clk)
    if (en) begin
      edly2 <= {edly2[(RL+1)*EW-1:0], exp_f};
      ddly  <= {ddly[RL:0], dead_f};
    end
  assign e_i = edly2[(RL+1)*EW+:EW];
  for (genvar j = 0; j < N; j++) begin : g_float
    logic signed [RW-1:0] v;
    logic [RW-1:0]        a_h, nrm;
    logic                 s_h, s_i, z_i;
    logic [4:0]           q_c, q_i;
    logic [8:0]           n_i, sig;
    logic signed [EW-1:0] e;
    assign v = r_g[j*RW+:RW];
    always_comb begin
      q_c = 5'd0;
      for (int b = 0; b < RW; b++) if (a_h[b]) q_c = 5'(b);
    end
    assign nrm = a_h << (5'd19 - q_c);
    assign sig = {1'b0, n_i[8:1]} + {8'b0, n_i[0]};
    assign e   = e_i + EW'({1'b0, q_i}) + 12'sd127 + EW'({1'b0, sig[8]});
    always_ff @(posedge clk)
      if (en) begin
        a_h <= v[RW-1] ? -v : v;
        s_h <= v[RW-1];
        s_i <= s_h;
        z_i <= a_h == '0;
        q_i <= q_c;
        n_i <= nrm[RW-1-:9];
        if (z_i || ddly[RL+1] || e <= 0) out_data[j*16+:16] <= 16'd0;
        else if (e >= 255)               out_data[j*16+:16] <= {s_i, 15'h7f7f};
        else                             out_data[j*16+:16] <= {s_i, e[7:0], sig[6:0]};
      end
  end
endmodule

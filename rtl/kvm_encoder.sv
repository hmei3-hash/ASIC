// Compresses one 128-value block every 16 cycles: 8 channels per cycle on the way into the
// matrix, 8 components per cycle on the way out. Everything runs on one fixed schedule:
// beat t of a block is at stage s (s registers after the input register) s + t cycles after
// the block was accepted, and a stalled output freezes the whole pipeline. at15[s] marks the
// cycle in which the block's last beat is at stage s, when block-wide results are complete.
//
//   s 0-4     pick 4 channel pairs, align them to the block's largest exponent, find angles
//   s 4-11    undo RoPE
//   s 11-13   subtract the mean; s 13-30 wait for the block's peak; s 31 normalise to 10 bits
//   s 47-52   matrix, one group of 8 components per cycle; s 54 scale to similar variance
//   s 54-97   wait for the block's rms (sum of squares, square root, reciprocal)
//   s 97-102  quantise and pack
module kvm_encoder #(
  parameter int NMAT = 8,
  localparam int MW  = $clog2(NMAT)
) (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      cfg_head64,
  input  logic                      bt_we,
  input  logic [1:0]                bt_kind,
  input  logic [MW-1:0]             bt_mat,
  input  logic [7:0]                bt_word,
  input  logic [kvm_pkg::MEM_W-1:0] bt_data,
  input  logic                      cmd_valid,
  output logic                      cmd_ready,
  input  logic [MW-1:0]             cmd_base,
  input  logic [MW-1:0]             cmd_first,
  input  logic [MW:0]               cmd_len,
  input  logic [15:0]               cmd_blocks,  // at least 1
  input  logic                      cmd_rot,
  input  logic [19:0]               cmd_pos,     // position of the run's first token
  input  logic                      in_valid,
  output logic                      in_ready,
  input  logic [kvm_pkg::RAW_W-1:0] in_data,
  output logic                      nonfinite,   // pulse per block that held Inf/NaN
  output logic                      hd_valid,    // pulse per block, in order, ahead of its bytes
  output logic [MW-1:0]             hd_mat,
  output logic [7:0]                hd_exp,      // header exponent, 0 for a zero block
  output logic                      out_valid,
  input  logic                      out_ready,
  output logic [79:0]               out_data,    // up to 10 bytes, zero above out_bytes
  output logic [3:0]                out_bytes,
  output logic                      out_last     // last piece of the run
);
  localparam int FW  = kvm_pkg::FIX_W;
  localparam int RW  = kvm_pkg::ROT_W;
  localparam int EW  = kvm_pkg::EXP_W;
  localparam int XW  = kvm_pkg::XW;
  localparam int PW  = kvm_pkg::PH_W;
  localparam int VW  = RW + 1;
  localparam int ZW  = 24;   // |t| <= 127 * 511 * 128 < 2**23
  localparam int TW  = 53;   // 128 squares of z
  localparam int LAT = 102;
  localparam int CT  = MW + 4 + 1;

  logic       we_mat, we_scalar, we_gain, we_freq;
  logic [3:0] we_step, we_scale, we_dmean, we_emean;
  kvm_tables u_map (.we(bt_we), .kind(bt_kind), .word(bt_word), .we_mat, .we_scalar, .we_step,
                    .we_scale, .we_dmean, .we_emean, .we_gain, .we_freq);
  function automatic logic [1:0] index4(input logic [3:0] onehot);
    index4 = {onehot[3] | onehot[2], onehot[3] | onehot[1]};
  endfunction

  // Run and block sequencing
  logic                      run, a_v, a_rot, a_last, accept, en, last_beat, tok_last;
  logic [MW-1:0]             base, idx, a_mat;
  logic [MW:0]               len;
  logic [15:0]               blocks;
  logic                      rot;
  logic [19:0]               pos, a_pos;
  logic [3:0]                a_beat;
  logic [kvm_pkg::RAW_W-1:0] a;
  assign en        = !out_valid || out_ready;
  assign last_beat = a_beat == 4'd15;
  assign cmd_ready = !run;
  assign in_ready  = run && (!a_v || (last_beat && en));
  assign accept    = in_valid && in_ready;
  assign tok_last  = {1'b0, idx} + 1'b1 == len;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      run    <= 1'b0;
      a_v    <= 1'b0;
      a_beat <= 4'd0;
    end else begin
      if (cmd_valid && cmd_ready)           run <= 1'b1;
      else if (accept && blocks == 16'd1)   run <= 1'b0;
      if (accept)                           a_v <= 1'b1;
      else if (en && last_beat)             a_v <= 1'b0;
      if (accept)                           a_beat <= 4'd0;
      else if (en && a_v)                   a_beat <= a_beat + 4'd1;
    end
  always_ff @(posedge clk)
    if (cmd_valid && cmd_ready) begin
      base   <= cmd_base;
      idx    <= cmd_first;
      len    <= cmd_len;
      blocks <= cmd_blocks;
      rot    <= cmd_rot;
      pos    <= cmd_pos;
    end else if (accept) begin
      a      <= in_data;
      a_mat  <= base + idx;
      a_rot  <= rot;
      a_pos  <= pos;
      a_last <= blocks == 16'd1;
      idx    <= tok_last ? '0 : idx + 1'b1;
      pos    <= pos + 20'(tok_last);
      blocks <= blocks - 16'd1;
    end

  // Control travels with the beats; entry s belongs to stage s: {last, matrix, beat}
  logic [LAT:0]          vld, at15;
  logic [LAT:1]          vld_q;
  logic [(LAT+1)*CT-1:0] ctl;
  logic [LAT*CT-1:0]     ctl_q;
  assign vld = {vld_q, a_v};
  assign ctl = {ctl_q, a_last, a_mat, a_beat};
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld_q <= '0;
    else if (en) vld_q <= vld[LAT-1:0];
  always_ff @(posedge clk) if (en) ctl_q <= ctl[LAT*CT-1:0];
  for (genvar s = 0; s <= LAT; s++) begin : g_at15
    assign at15[s] = vld[s] && ctl[s*CT+:4] == 4'd15;
  end

  logic [NMAT*64-1:0] width;
  logic [NMAT*24-1:0] scalars;  // {mean exponent, header exponent offset}
  always_ff @(posedge clk)
    if (we_scalar) begin
      width[bt_mat*64+:64]   <= bt_data[63:0];
      scalars[bt_mat*24+:24] <= bt_data[96+:24];
    end

  // s 1-2: block exponent, and the 8 values of this beat in the order pair 4t, 4t+1, ...
  logic [2047:0]  lanes;
  logic [8*8-1:0] m1, m1_c;
  logic [7:0]     m2, m2_c;
  logic [127:0]   r1, r2;
  logic [3:0]     rot_q;     // rot at stages 1..4
  for (genvar p = 0; p < 64; p++) begin : g_pair
    localparam int A64 = (p < 32) ? p : p + 32;
    assign lanes[p*32+:16]    = cfg_head64 ? a[A64*16+:16] : a[p*16+:16];
    assign lanes[p*32+16+:16] = cfg_head64 ? a[(A64+32)*16+:16] : a[(p+64)*16+:16];
  end
  for (genvar g = 0; g < 8; g++) begin : g_max
    logic [127:0] e16;
    for (genvar i = 0; i < 16; i++) begin : g_e
      assign e16[i*8+:8] = a[(g*16+i)*16+7+:8];
    end
    kvm_max4 #(.M(16)) u_max (.x(e16), .y(m1_c[g*8+:8]));
  end
  kvm_max4 #(.M(8)) u_max2 (.x(m1), .y(m2_c));
  always_ff @(posedge clk)
    if (en) begin
      r1    <= lanes[a_beat*128+:128];
      m1    <= m1_c;
      r2    <= r1;
      m2    <= m2_c;
      rot_q <= {rot_q[2:0], a_rot};
    end
  assign nonfinite = en && vld[2] && ctl[2*CT+:4] == 4'd0 && m2 == 8'd255;
  logic [7:0] emax;
  assign emax = (m2 == 8'd255) ? 8'd254 : m2;

  // s 3-4: common exponent, two's complement
  logic [8*FW-1:0] v4;
  for (genvar i = 0; i < 8; i++) begin : g_align
    logic [15:0]   r;
    logic [7:0]    ex, by;
    logic [7:0]    sig;
    logic [FW-2:0] mag;
    logic          s3;
    assign r   = r2[i*16+:16];
    assign ex  = (r[14:7] == 8'd255) ? 8'd254 : r[14:7];
    assign sig = (r[14:7] == 8'd0) ? 8'd0 : (r[14:7] == 8'd255) ? 8'd255 : {1'b1, r[6:0]};
    assign by  = emax - ex;
    always_ff @(posedge clk)
      if (en) begin
        mag <= (by > 8'd31) ? '0 : {sig, 9'b0} >> by[4:0];
        s3  <= r[15];
        v4[i*FW+:FW] <= s3 ? -{1'b0, mag} : {1'b0, mag};
      end
  end

  // Rotation angle = position * frequency; s 1 read, s 2 pick, s 3-4 multiply
  logic [511:0]   freq1;
  logic [127:0]   freq2;
  logic [19:0]    pos1, pos2;
  logic [4*PW-1:0] ph4;
  kvm_ram #(.DEPTH(4), .W(512)) u_freq (
    .clk, .we(we_freq), .waddr(bt_word[1:0]), .wdata(bt_data), .re(en), .raddr(a_beat[3:2]), .rdata(freq1));
  always_ff @(posedge clk)
    if (en) begin
      freq2 <= freq1[ctl[CT+:2]*128+:128];
      pos1  <= a_pos;
      pos2  <= pos1;
    end
  for (genvar k = 0; k < 4; k++) begin : g_angle
    logic [31:0] f, lo, hi, sum;
    assign f   = freq2[k*32+:32];
    assign sum = lo + hi;
    always_ff @(posedge clk)
      if (en) begin
        lo <= 32'(f * {22'b0, pos2[9:0]});
        hi <= {22'(f[21:0] * {12'b0, pos2[19:10]}), 10'b0};
        ph4[k*PW+:PW] <= -sum[31-:PW];
      end
  end

  // s 4-11: undo RoPE
  logic [8*RW-1:0] v11;
  for (genvar k = 0; k < 4; k++) begin : g_rot
    kvm_cordic u_c (
      .clk, .en, .rot(rot_q[3]), .xi(v4[2*k*FW+:FW]), .yi(v4[(2*k+1)*FW+:FW]), .ph(ph4[k*PW+:PW]),
      .xo(v11[2*k*RW+:RW]), .yo(v11[(2*k+1)*RW+:RW]));
  end

  // s 9-13: subtract the mean on the larger of the two exponents
  logic [7*8-1:0]       edly;                    // emax at stages 3..9
  logic signed [EW-1:0] ev10, me10, top10, top11, top12, top13, top14;
  logic [4:0]           rs11, rm11;
  logic [511:0]         mean9;
  logic [127:0]         mean10, mean11;
  logic [8*VW-1:0]      v13;
  kvm_ram #(.DEPTH(NMAT * 4), .W(512)) u_mean (
    .clk, .we(|we_emean), .waddr({bt_mat, index4(we_emean)}), .wdata(bt_data),
    .re(en), .raddr({ctl[8*CT+4+:MW], ctl[8*CT+2+:2]}), .rdata(mean9));
  function automatic logic [4:0] clamp31(input logic signed [EW-1:0] v);
    clamp31 = (v > 31) ? 5'd31 : v[4:0];
  endfunction
  assign top10 = (ev10 > me10) ? ev10 : me10;
  always_ff @(posedge clk)
    if (en) begin
      edly   <= {edly[6*8-1:0], emax};
      ev10   <= $signed({4'b0, edly[6*8+:8]}) - 12'sd143;
      me10   <= $signed(scalars[ctl[9*CT+4+:MW]*24+12+:12]) - 12'sd4;
      top11  <= top10;
      rs11   <= clamp31(top10 - ev10);
      rm11   <= clamp31(top10 - me10);
      top12  <= top11;
      top13  <= top12;
      top14  <= top13;
      mean10 <= mean9[ctl[9*CT+:2]*128+:128];
      mean11 <= mean10;
    end
  logic [VW-1:0] or13, any14;
  logic [8*VW-1:0] mag13;
  for (genvar i = 0; i < 8; i++) begin : g_mean
    logic signed [RW-1:0] v, m, v12, m12;
    logic [VW-1:0]        s;
    assign v = v11[i*RW+:RW];
    assign m = -{mean11[i*16+:16], 4'b0};
    assign s = v13[i*VW+:VW];
    assign mag13[i*VW+:VW] = s ^ {VW{s[VW-1]}};
    always_ff @(posedge clk)
      if (en) begin
        v12 <= v >>> rs11;
        m12 <= m >>> rm11;
        v13[i*VW+:VW] <= VW'(v12) + VW'(m12);
      end
  end
  always_comb begin
    or13 = '0;
    for (int i = 0; i < 8; i++) or13 = or13 | mag13[i*VW+:VW];
  end

  // s 14-31: the block's peak, then normalise
  logic [4:0]           p_c, p30;
  logic signed [EW-1:0] top30, exp30;
  logic                 dead30;
  logic [8*VW-1:0]      v30;
  logic [8*XW-1:0]      x31, x31_c;
  always_comb begin
    p_c = 5'd0;
    for (int b = 0; b < VW; b++) if (any14[b]) p_c = 5'(b);
  end
  always_ff @(posedge clk)
    if (en) begin
      any14 <= or13 | (ctl[13*CT+:4] == 4'd0 ? '0 : any14);
      if (at15[14]) begin
        p30    <= p_c;
        top30  <= top14;
        dead30 <= any14 == '0;
      end
      x31 <= x31_c;
    end
  assign exp30 = top30 + EW'({1'b0, p30}) - EW'(XW - 2);
  kvm_delay #(.D(17), .W(8 * VW)) u_vbuf (.clk, .rst_n, .en, .d(v13), .q(v30));
  for (genvar i = 0; i < 8; i++) begin : g_norm
    kvm_round #(.W(VW), .OW(XW)) u_round (.v(v30[i*VW+:VW]), .p(p30), .y(x31_c[i*XW+:XW]));
  end

  // s 47: the whole block, held for 16 cycles while the matrix produces its groups
  logic [120*XW-1:0] fill;
  logic [128*XW-1:0] hold, x47;
  always_ff @(posedge clk)
    if (en) begin
      if (vld[31] && ctl[31*CT+:4] != 4'd15) fill[ctl[31*CT+:4]*(8*XW)+:8*XW] <= x31;
      if (at15[31]) hold <= {x31, fill};
    end
  for (genvar j = 0; j < 128; j++) begin : g_chan
    localparam int O128 = (j < 64) ? 2 * j : 2 * (j - 64) + 1;
    localparam int Q    = j % 64;
    localparam int P64  = (j / 64) * 32 + Q % 32;
    localparam int O64  = 2 * P64 + Q / 32;
    assign x47[j*XW+:XW] = cfg_head64 ? hold[O64*XW+:XW] : hold[O128*XW+:XW];
  end

  logic [8*128*8-1:0] u47;
  for (genvar s = 0; s < 16; s++) begin : g_mem
    logic [511:0] rd;
    kvm_ram #(.DEPTH(NMAT * 16), .W(512)) u_ram (
      .clk, .we(we_mat && bt_word[3:0] == 4'(s)), .waddr({bt_mat, bt_word[7:4]}), .wdata(bt_data),
      .re(en), .raddr({ctl[46*CT+4+:MW], ctl[46*CT+:4]}), .rdata(rd));
    for (genvar j = 0; j < 8; j++) begin : g_j
      for (genvar i = 0; i < 8; i++) begin : g_i
        assign u47[(i*128+s*8+j)*8+:8] = rd[(j*8+i)*8+:8];
      end
    end
  end

  // s 52: components. s 54: times em / 256 * 2**-es.
  logic [511:0]    scale51;
  logic [8*13-1:0] scale52;
  logic [8*ZW-1:0] z54, z97;
  logic [8*25-1:0] hh55, hl55, ll55;  // z = zh * 2**12 + zl: squares in three parts
  kvm_ram #(.DEPTH(NMAT * 4), .W(512)) u_scale (
    .clk, .we(|we_scale), .waddr({bt_mat, index4(we_scale)}), .wdata(bt_data),
    .re(en), .raddr({ctl[50*CT+4+:MW], ctl[50*CT+2+:2]}), .rdata(scale51));
  for (genvar i = 0; i < 8; i++) begin : g_comp
    logic signed [8+XW+6:0]  t52;
    logic signed [ZW-1:0]    t, z;
    logic signed [12:0]      zh, zl;
    logic signed [ZW+8:0]    p53;
    logic signed [8:0]       em;
    logic [4:0]              es53;
    kvm_dot #(.K(128), .AW(8), .BW(XW)) u_dot (.clk, .en, .a(u47[i*1024+:1024]), .b(x47), .y(t52));
    assign t  = t52[ZW-1:0];
    assign em = {1'b0, scale52[i*13+:8]};
    assign z  = z54[i*ZW+:ZW];
    assign zh = {z[23], z[23:12]};
    assign zl = {1'b0, z[11:0]};
    always_ff @(posedge clk)
      if (en) begin
        scale52[i*13+:13] <= scale51[(ctl[51*CT+:2]*8+i)*16+:13];
        p53  <= t * em;
        es53 <= scale52[i*13+8+:5];
        z54[i*ZW+:ZW] <= ZW'((p53 >>> 8) >>> es53);
        hh55[i*25+:25] <= 25'(zh * zh);
        hl55[i*25+:25] <= 25'(zh * zl);
        ll55[i*25+:25] <= 25'(zl * zl);
      end
  end

  // Block rms: sum of squares, then one digit of the square root or of the reciprocal per cycle
  logic signed [27:0]     hh57, hl57, ll57;
  logic [TW-1:0]          sum57;
  logic [TW-1:0]          tot58, tot59;
  logic [4:0]             a_c, a74, a85, a97;
  logic [17:0]            rad;
  logic [8:0]             root, m85, m97;
  logic [9:0]             srem;
  logic [11:0]            strial;
  logic                   sbit;
  logic [9:0]             drem, dtwo;
  logic [10:0]            quo, rcp97;
  logic                   z74, z85, z97_zero;
  logic [TW:0]            tnorm;
  kvm_sum #(.K(8), .W(25)) u_hh (.clk, .en, .x(hh55), .y(hh57));
  kvm_sum #(.K(8), .W(25)) u_hl (.clk, .en, .x(hl55), .y(hl57));
  kvm_sum #(.K(8), .W(25)) u_ll (.clk, .en, .x(ll55), .y(ll57));
  assign sum57 = {1'b0, hh57, 24'b0} + {{TW-41{hl57[27]}}, hl57, 13'b0} + TW'({1'b0, ll57});
  always_comb begin
    a_c = 5'd0;
    for (int k = 0; k < 27; k++)
      if (tot58[2*k] || (2 * k + 1 < TW && tot58[(2*k+1 < TW) ? 2*k+1 : 2*k])) a_c = 5'(k);
  end
  assign tnorm  = {1'b0, tot59} << (6'd52 - {a74, 1'b0});
  assign strial = {srem, rad[17:16]};
  assign sbit   = strial >= {1'b0, root, 2'b01};
  assign dtwo   = {drem[8:0], 1'b0};
  always_ff @(posedge clk)
    if (en) begin
      if (vld[57]) tot58 <= sum57 + (ctl[57*CT+:4] == 4'd0 ? '0 : tot58);
      if (at15[58]) begin
        tot59 <= tot58;
        a74   <= a_c;
        z74   <= tot58 == '0;
      end
      if (at15[59]) begin
        rad  <= tnorm[TW-:18];
        root <= '0;
        srem <= '0;
      end else begin
        rad  <= {rad[15:0], 2'b0};
        root <= {root[7:0], sbit};
        srem <= 10'(sbit ? strial - {1'b0, root, 2'b01} : strial);
      end
      if (at15[69]) begin
        m85  <= root;
        a85  <= a74;
        z85  <= z74;
        drem <= 10'd128;
        quo  <= '0;
      end else begin
        drem <= (dtwo >= {1'b0, m85}) ? dtwo - {1'b0, m85} : dtwo;
        quo  <= {quo[9:0], dtwo >= {1'b0, m85}};
      end
      if (at15[81]) begin
        rcp97    <= quo;
        m97      <= m85;
        a97      <= a85;
        z97_zero <= z85;
      end
    end

  // s 97-101: divide by the rms, multiply by the group's gain, clip to the group's width
  logic [511:0] gain98;
  logic [15:0]  gain99;
  logic [63:0]  w99_all;
  logic [3:0]   w100, w101;
  logic         end100, end101, end102;  // the block's last group of non-zero width
  logic [63:0]  q101;
  kvm_delay #(.D(43), .W(8 * ZW)) u_zbuf (.clk, .rst_n, .en, .d(z54), .q(z97));
  kvm_ram #(.DEPTH(NMAT), .W(512)) u_gain (
    .clk, .we(we_gain), .waddr(bt_mat), .wdata(bt_data), .re(en), .raddr(ctl[97*CT+4+:MW]), .rdata(gain98));
  assign w99_all = width[ctl[99*CT+4+:MW]*64+:64];
  always_ff @(posedge clk)
    if (en) begin
      gain99 <= gain98[ctl[98*CT+:4]*16+:16];
      w100   <= w99_all[ctl[99*CT+:4]*4+:4];
      w101   <= w100;
      end100 <= ctl[99*CT+:4] == 4'd15 || w99_all[(ctl[99*CT+:4]+4'd1)*4+:4] == 4'd0;
      end101 <= end100;
      end102 <= end101;
    end
  logic live100;
  for (genvar i = 0; i < 8; i++) begin : g_quant
    logic signed [ZW+13:0] wide;
    logic signed [15:0]    zn98;
    logic signed [27:0]    pr;
    logic signed [17:0]    zr99;
    logic signed [33:0]    p100;
    logic signed [13:0]    q, half;
    assign wide = {z97[i*ZW+:ZW], 14'b0};
    assign pr   = zn98 * $signed({1'b0, rcp97_q});
    assign q    = p100[33:20];
    assign half = 14'sd1 <<< (w100 - 4'd1);
    always_ff @(posedge clk)
      if (en) begin
        zn98 <= 16'(wide >>> a97);
        zr99 <= pr[27:10];
        p100 <= zr99 * $signed({1'b0, gain99[14:0]});
        q101[i*8+:8] <= (w100 == 4'd0 || !live100) ? 8'd0 :
                        (q >= half) ? 8'(half - 14'sd1) : (q < -half) ? 8'(-half) : q[7:0];
      end
  end

  // Header {exponent, mantissa}; 0 marks an all-zero (or vanishing) block
  logic signed [EW-1:0] exp97, eh98;
  logic                 dead97, dead98;
  logic [10:0]          rcp97_q;
  logic [8:0]           m98;
  logic [15:0]          hd99, hd100, hd101;
  logic                 live99;
  kvm_delay #(.D(67), .W(EW + 1)) u_ebuf (.clk, .rst_n, .en, .d({dead30, exp30}), .q({dead97, exp97}));
  always_ff @(posedge clk)
    if (en) begin
      rcp97_q <= rcp97;
      eh98    <= exp97 + EW'({1'b0, a97}) + $signed(scalars[ctl[97*CT+4+:MW]*24+:12]);
      dead98  <= dead97 || z97_zero;
      m98     <= m97;
      live99  <= !dead98 && eh98 > 0;
      hd99    <= {(eh98 > 255) ? 8'd255 : eh98[7:0], m98[7:0]};
      live100 <= live99;
      hd100   <= live99 ? hd99 : 16'd0;
      hd101   <= hd100;
    end

  assign hd_valid = en && vld[101] && ctl[101*CT+:4] == 4'd0;
  assign hd_mat   = ctl[101*CT+4+:MW];
  assign hd_exp   = hd101[15:8];

  // s 102: the group's bytes, behind the header in the first beat
  logic [63:0] g101;
  always_comb begin
    g101 = '0;
    for (int i = 0; i < 8; i++)
      case (w101)
        4'd1:    g101[i]      = q101[i*8];
        4'd2:    g101[i*2+:2] = q101[i*8+:2];
        4'd3:    g101[i*3+:3] = q101[i*8+:3];
        4'd4:    g101[i*4+:4] = q101[i*8+:4];
        4'd5:    g101[i*5+:5] = q101[i*8+:5];
        4'd6:    g101[i*6+:6] = q101[i*8+:6];
        4'd7:    g101[i*7+:7] = q101[i*8+:7];
        4'd8:    g101[i*8+:8] = q101[i*8+:8];
        default: ;
      endcase
  end
  always_ff @(posedge clk)
    if (en) begin
      out_data  <= (ctl[101*CT+:4] == 4'd0) ? {g101, hd101} : {16'b0, g101};
      out_bytes <= w101 + ((ctl[101*CT+:4] == 4'd0) ? 4'd2 : 4'd0);
    end
  assign out_valid = vld[LAT] && out_bytes != 4'd0;
  assign out_last  = ctl[LAT*CT+CT-1] && end102;
endmodule

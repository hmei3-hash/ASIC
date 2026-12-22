// Query load and output drain. Both need one Walsh-Hadamard transform per vector, so they share
// one array of 64 butterflies that makes one round per cycle, in constant geometry.
module kva_transform
  import kva_pkg::*;
(
  input  logic              clk,
  input  logic              rst_n,
  input  logic [N-1:0]      signs,
  input  logic              start,       // pulse while !busy
  input  logic              drain,       // 0: load a query, 1: drain a row
  input  logic [7:0]        eref,
  output logic              busy,
  // BF16 query in, 32 values per beat, four beats
  input  logic              q_valid,
  output logic              q_ready,
  input  logic [511:0]      q_data,
  // transformed query out, 32 codes per write
  output logic              qc_write,
  output logic [1:0]        qc_beat,
  output logic [32*QW-1:0]  qc_data,
  output logic signed [EW-1:0] qc_exp,   // valid with qc_write
  // accumulator row in, static while busy
  input  logic [N*AW-1:0]   row,
  // BF16 output, 32 values per beat, four beats
  output logic              out_valid,
  input  logic              out_ready,
  output logic [511:0]      out_data
);
  localparam int W = 23;

  typedef enum logic [2:0] {IDLE, FETCH, SCAN, ALIGN, WHT, PEAK, WRITE} state_t;
  state_t       state;
  logic         is_drain;
  logic [2:0]   cnt;
  logic [W-1:0] x [N];
  logic [7:0]   emax;
  logic [4:0]   sh;                      // drain: alignment shift; load: quantizer shift
  logic [AW-2:0] row_or;

  assign busy    = state != IDLE;
  assign q_ready = state == FETCH;

  function automatic logic [4:0] lead(input logic [31:0] v);
    lead = '0;
    for (int i = 0; i < 32; i++) if (v[i]) lead = 5'(i);
  endfunction

  function automatic logic [W-1:0] abs_x(input logic [W-1:0] v);
    abs_x = v[W-1] ? -v : v;
  endfunction

  // Exponent of a BF16 value, with Inf and NaN read as the largest finite magnitude.
  function automatic logic [7:0] exp_of(input logic [15:0] v);
    exp_of = &v[14:7] ? 8'd254 : v[14:7];
  endfunction

  // Largest exponent of the current query beat, as a tree: node i has children 2i and 2i+1.
  /* verilator lint_off UNOPTFLAT */  // the tree is acyclic, element by element
  logic [7:0] tree [1:63];
  /* verilator lint_on UNOPTFLAT */
  for (genvar i = 1; i < 64; i++) begin : g_max
    if (i >= 32) begin : g_leaf
      assign tree[i] = exp_of(q_data[16*(i-32)+:16]);
    end else begin : g_node
      assign tree[i] = tree[2*i] > tree[2*i+1] ? tree[2*i] : tree[2*i+1];
    end
  end

  // OR of all magnitudes has the same leading one as the largest.
  logic [W-1:0]  x_or;
  logic [AW-1:0] acc_or;
  always_comb begin
    x_or   = '0;
    acc_or = '0;
    for (int j = 0; j < N; j++) begin
      x_or   = x_or | abs_x(x[j]);
      acc_or = acc_or | (row[j*AW+AW-1] ? -row[j*AW+:AW] : row[j*AW+:AW]);
    end
  end

  // The 32 lanes of the current beat.
  logic [1:0]    beat;
  logic [W-1:0]  x_beat [32];
  logic [AW-1:0] row_beat [32];
  logic [31:0]   sign_beat;
  assign beat = cnt[1:0];
  for (genvar i = 0; i < 32; i++) begin : g_beat
    logic [W-1:0]  xs [4];
    logic [AW-1:0] rs [4];
    logic [3:0]    ss;
    for (genvar b = 0; b < 4; b++) begin : g_pick
      assign xs[b] = x[b*32+i];
      assign rs[b] = row[(b*32+i)*AW+:AW];
      assign ss[b] = signs[b*32+i];
    end
    assign x_beat[i]    = xs[beat];
    assign row_beat[i]  = rs[beat];
    assign sign_beat[i] = ss[beat];
  end

  // Alignment to fixed point.
  logic [W-1:0] aligned [32];
  for (genvar i = 0; i < 32; i++) begin : g_align
    logic [15:0]   v;
    logic [7:0]    d;
    logic [11:0]   sig;
    logic [11:0]   qmag;
    logic [AW-1:0] a, amag;
    logic          neg;
    always_comb begin
      v    = x_beat[i][15:0];
      d    = emax - exp_of(v);
      sig  = v[14:7] == '0 ? '0 : {1'b0, 1'b1, &v[14:7] ? 7'd127 : v[6:0], 3'b0};
      qmag = d > 8'd15 ? '0 : (sig + ((12'd1 << d[3:0]) >> 1)) >> d[3:0];
      a    = row_beat[i];
      amag = a[AW-1] ? -a : a;
      amag = (amag + ((AW'(1) << sh) >> 1)) >> sh;
      if (amag > AW'(32767)) amag = AW'(32767);
      neg  = is_drain ? a[AW-1] : v[15] ^ sign_beat[i];
      aligned[i] = is_drain ? amag[W-1:0] : W'(qmag);
      if (neg) aligned[i] = -aligned[i];
    end
  end

  // Quantize the transformed query, or convert the transformed output to BF16.
  for (genvar i = 0; i < 32; i++) begin : g_out
    logic [W-1:0] y, a, r;
    logic [4:0]   p;
    logic [W-1:0] norm;
    logic [8:0]   sig;
    logic signed [EW+1:0] e;
    logic         neg;
    always_comb begin
      y = x_beat[i];
      a = abs_x(y);
      r = (a + ((W'(1) << sh) >> 1)) >> sh;
      if (r > W'(127)) r = W'(127);
      qc_data[i*QW+:QW] = y[W-1] ? -r[QW-1:0] : r[QW-1:0];

      p    = lead(32'(a));
      norm = a << (5'(W-1) - p);
      sig  = 9'((10'(norm[W-1-:9]) + 10'd1) >> 1);
      e    = $signed({7'd0, p}) + $signed({7'd0, sh}) + $signed({4'd0, eref}) - 12'sd5
             + $signed({11'd0, sig[8]});
      neg  = y[W-1] ^ sign_beat[i];
      if (a == '0 || e <= 0) out_data[16*i+:16] = '0;
      else if (e >= 255)     out_data[16*i+:16] = {neg, 15'h7F7F};
      else                   out_data[16*i+:16] = {neg, e[7:0], sig[8] ? 7'd0 : sig[6:0]};
    end
  end

  assign qc_write  = state == WRITE && !is_drain;
  assign qc_beat   = beat;
  assign qc_exp    = $signed({2'b0, emax}) - 10'sd137 + $signed({5'd0, sh});
  assign out_valid = state == WRITE && is_drain;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      state <= IDLE;
      cnt   <= '0;
    end else begin
      case (state)
        IDLE:  if (start) begin
                 state <= drain ? SCAN : FETCH;
                 cnt   <= '0;
               end
        FETCH: if (q_valid) begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd3) begin state <= ALIGN; cnt <= '0; end
               end
        SCAN:  begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd1) begin state <= ALIGN; cnt <= '0; end
               end
        ALIGN: begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd3) begin state <= WHT; cnt <= '0; end
               end
        WHT:   begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd6) begin state <= is_drain ? WRITE : PEAK; cnt <= '0; end
               end
        PEAK:  begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd1) begin state <= WRITE; cnt <= '0; end
               end
        WRITE: if (!is_drain || out_ready) begin
                 cnt <= cnt + 3'd1;
                 if (cnt == 3'd3) begin state <= IDLE; cnt <= '0; end
               end
        default: state <= IDLE;
      endcase
    end

  always_ff @(posedge clk)
    case (state)
      IDLE:  if (start) begin
               is_drain <= drain;
               emax     <= '0;
             end
      FETCH: if (q_valid) begin
               if (tree[1] > emax) emax <= tree[1];
             end
      SCAN:  begin
               row_or <= acc_or[AW-2:0];
               sh     <= lead(32'(row_or)) > 5'd14 ? lead(32'(row_or)) - 5'd14 : 5'd0;
             end
      PEAK:  begin
               row_or <= (AW-1)'(x_or);
               sh     <= lead(32'(row_or)) > 5'd6 ? lead(32'(row_or)) - 5'd6 : 5'd0;
             end
      default: ;
    endcase

  // The working vector: raw query, then aligned integers, then the transform in place.
  for (genvar j = 0; j < N; j++) begin : g_x
    logic [W-1:0] round;
    logic         mine;
    if (j % 2 == 0) begin : g_sum
      assign round = x[j/2] + x[j/2+N/2];
    end else begin : g_diff
      assign round = x[j/2] - x[j/2+N/2];
    end
    assign mine = beat == 2'(j / 32);
    always_ff @(posedge clk)
      if (state == WHT)                         x[j] <= round;
      else if (state == ALIGN && mine)          x[j] <= aligned[j%32];
      else if (q_valid && q_ready && mine)      x[j] <= W'(q_data[16*(j%32)+:16]);
  end
endmodule

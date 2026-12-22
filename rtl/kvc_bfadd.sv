// One lane of BF16 a + b (or a - b), latency 3. Four guard bits, truncated alignment,
// then round half up. Inf/NaN read as the largest finite value, subnormals as zero;
// overflow saturates and underflow gives +0, so the output is always finite.
module kvc_bfadd #(
  parameter bit SUB = 1'b0
) (
  input  logic        clk,
  input  logic        en,
  input  logic [15:0] a,
  input  logic [15:0] b,
  output logic [15:0] y
);
  logic [14:0] am, bm;
  logic        swap;
  assign am   = (a[14:7] == 8'hff) ? 15'h7f7f : (a[14:7] == 8'd0) ? 15'd0 : a[14:0];
  assign bm   = (b[14:7] == 8'hff) ? 15'h7f7f : (b[14:7] == 8'd0) ? 15'd0 : b[14:0];
  assign swap = bm > am;

  // Stage 1: order by magnitude
  logic [14:0] hi_c, lo_c;
  logic        s1, sub1;
  logic [7:0]  e1, hi1, lo1, d_c;
  logic [3:0]  d1;
  assign hi_c = swap ? bm : am;
  assign lo_c = swap ? am : bm;
  assign d_c  = hi_c[14:7] - lo_c[14:7];
  always_ff @(posedge clk)
    if (en) begin
      s1   <= swap ? (b[15] ^ SUB) : a[15];
      sub1 <= a[15] ^ b[15] ^ SUB;
      e1   <= hi_c[14:7];
      hi1  <= {hi_c[14:7] != 8'd0, hi_c[6:0]};
      lo1  <= {lo_c[14:7] != 8'd0, lo_c[6:0]};
      d1   <= (d_c > 8'd15) ? 4'd15 : d_c[3:0];
    end

  // Stage 2: align and add
  logic [12:0] hi_x, lo_x, r2;
  logic        s2;
  logic [7:0]  e2;
  assign hi_x = {1'b0, hi1, 4'b0};
  assign lo_x = {1'b0, lo1, 4'b0} >> d1;
  always_ff @(posedge clk)
    if (en) begin
      r2 <= sub1 ? hi_x - lo_x : hi_x + lo_x;
      s2 <= s1;
      e2 <= e1;
    end

  // Stage 3: normalise and round
  logic [3:0]  q;
  logic [12:0] nrm;
  logic [8:0]  sig;
  logic [9:0]  e;
  always_comb begin
    q = 4'd0;
    for (int i = 0; i < 13; i++) if (r2[i]) q = 4'(i);
  end
  assign nrm = r2 << (4'd12 - q);
  assign sig = {1'b0, nrm[12:5]} + {8'b0, nrm[4]};
  assign e   = 10'(e2) + 10'(q) + 10'(sig[8]) - 10'd11;
  always_ff @(posedge clk)
    if (en) begin
      if (r2 == 13'd0 || e[9] || e == 10'd0) y <= 16'd0;
      else if (e >= 10'd255)                 y <= {s2, 15'h7f7f};
      else                                   y <= {s2, e[7:0], sig[6:0]};
    end
endmodule

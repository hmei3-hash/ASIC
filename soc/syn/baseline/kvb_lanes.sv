// Comparison point for kva: what a conventional engine does after the decompressor.
// 4 queries x 128 lanes of BF16 multiply; K products go to an adder tree, V products to
// accumulators. Products are aligned to a shared exponent instead of being normalised one by
// one, with as many bits as kva keeps, which is the cheap way to build such an array. Query load and output are left out,
// which favours this side of the comparison.
module kvb_lanes #(
  parameter int N = 128,
  parameter int QUERIES = 4
) (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic [QUERIES*N*16-1:0] query,     // BF16, static
  input  logic                    is_v,
  input  logic                    clear,
  input  logic [8:0]              eref,      // shared exponent: K, emax(q) + emax(k); V, emax(a) + emax(v)
  input  logic                    in_valid,
  input  logic [N*16-1:0]         in_data,   // BF16
  input  logic [QUERIES*16-1:0]   in_weight, // BF16
  output logic                    out_valid,
  output logic [QUERIES*32-1:0]   out_score, // fixed point at eref
  output logic [N*32-1:0]         rd_data,
  input  logic [1:0]              rd_row
);
  logic [3:0] vld;
  logic v1, v2;
  logic [8:0] e1;
  logic [N*16-1:0] d1;
  logic [QUERIES*16-1:0] w1;
  logic [N*32-1:0] row [QUERIES];
  assign out_valid = vld[3];
  assign rd_data   = row[rd_row];

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) vld <= '0;
    else        vld <= {vld[2] && !v2, vld[1:0], in_valid};

  always_ff @(posedge clk) begin
    if (in_valid) begin d1 <= in_data; w1 <= in_weight; e1 <= eref; v1 <= is_v; end
    if (vld[0]) v2 <= v1;
  end

  for (genvar q = 0; q < QUERIES; q++) begin : g_query
    logic signed [15:0] part [N/8];
    logic signed [12:0] tree_in [N];
    for (genvar j = 0; j < N; j++) begin : g_lane
      logic [15:0] a, b, pm, sh;
      logic [8:0]  e, d;
      logic [11:0] al;
      logic        s;
      logic signed [12:0] t;
      logic signed [27:0] acc;
      always_comb begin
        a  = v1 ? w1[q*16+:16] : query[(q*N+j)*16+:16];
        b  = d1[j*16+:16];
        pm = {a[14:7] != 0, a[6:0]} * {b[14:7] != 0, b[6:0]};
        e  = {1'b0, a[14:7]} + {1'b0, b[14:7]};
        d  = e1 - e;
        s  = a[15] ^ b[15];
        sh = d > 9'd15 ? '0 : pm >> d[3:0];
        al = 12'((13'(sh[15:3]) + 13'd1) >> 1);
      end
      always_ff @(posedge clk) if (vld[0]) t <= s ? -$signed({1'b0, al}) : $signed({1'b0, al});
      assign tree_in[j] = v2 ? '0 : t;
      always_ff @(posedge clk)
        if (clear)                acc <= '0;
        else if (vld[1] && v2)    acc <= acc + 28'(t);
      assign row[q][j*32+:32] = 32'(acc);
    end
    for (genvar g = 0; g < N/8; g++) begin : g_part
      logic signed [13:0] s2 [4];
      logic signed [14:0] s4 [2];
      for (genvar i = 0; i < 4; i++) begin : g_s2
        assign s2[i] = tree_in[g*8+2*i] + tree_in[g*8+2*i+1];
      end
      assign s4[0] = s2[0] + s2[1];
      assign s4[1] = s2[2] + s2[3];
      always_ff @(posedge clk) if (vld[1] && !v2) part[g] <= s4[0] + s4[1];
    end
    logic signed [19:0] sum;
    always_comb begin
      sum = '0;
      for (int g = 0; g < N/8; g++) sum = sum + 20'(part[g]);
    end
    always_ff @(posedge clk) if (vld[2]) out_score[q*32+:32] <= 32'(sum);
  end
endmodule

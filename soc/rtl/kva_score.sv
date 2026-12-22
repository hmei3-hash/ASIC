// Dot product of kvc blocks with four transformed queries, one block per cycle.
// Result per query is float32, truncated. Latency 5 cycles.
module kva_score
  import kva_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic [QUERIES*N*QW-1:0] q_code,   // static while blocks are in flight
  input  logic [QUERIES*EW-1:0]   q_exp,
  input  logic                    in_valid,
  output logic                    in_ready,
  input  logic [15:0]             in_header,
  input  logic [N*4-1:0]          in_codes,  // {sign, index[2:0]} per value
  input  logic [1:0]              in_mode,
  output logic                    out_valid,
  input  logic                    out_ready,
  output logic [QUERIES*32-1:0]   out_score,
  output logic                    busy
);
  localparam int SW = 20;          // full dot product
  localparam int PW = SW + 9;      // times the block mantissa

  logic en;
  logic [4:0] vld;
  assign en        = !out_valid || out_ready;
  assign in_ready  = en;
  assign out_valid = vld[4];
  assign busy      = |vld;

  // Stage 1: codes to signed levels.
  logic signed [LW:0] lv [N];
  logic [15:0] hdr1, hdr2, hdr3;
  logic [7:0]  eh4;
  logic        zero4;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[3:0], in_valid};

  always_ff @(posedge clk)
    if (en && in_valid) hdr1 <= in_header;

  for (genvar j = 0; j < N; j++) begin : g_level
    logic signed [LW:0] mag;
    assign mag = $signed({1'b0, level(in_mode, in_codes[4*j+:3])});
    always_ff @(posedge clk) if (en && in_valid) lv[j] <= in_codes[4*j+3] ? -mag : mag;
  end

  always_ff @(posedge clk)
    if (en) begin
      if (vld[0]) hdr2 <= hdr1;
      if (vld[1]) hdr3 <= hdr2;
      if (vld[2]) begin
        eh4   <= hdr3[15:8];
        zero4 <= hdr3 == '0;
      end
    end

  for (genvar q = 0; q < QUERIES; q++) begin : g_query
    logic signed [EW-1:0] eq;
    assign eq = q_exp[q*EW+:EW];

    // Stage 2: products, summed in groups of eight.
    logic signed [QW+LW+3:0] part [N/8];
    for (genvar g = 0; g < N/8; g++) begin : g_part
      logic signed [QW+LW:0]   p [8];
      logic signed [QW+LW+1:0] s2 [4];
      logic signed [QW+LW+2:0] s4 [2];
      for (genvar i = 0; i < 8; i++) begin : g_mul
        logic signed [QW-1:0] qc;
        assign qc   = q_code[(q*N + g*8 + i)*QW+:QW];
        assign p[i] = qc * lv[g*8+i];
      end
      for (genvar i = 0; i < 4; i++) begin : g_s2
        assign s2[i] = p[2*i] + p[2*i+1];
      end
      assign s4[0] = s2[0] + s2[1];
      assign s4[1] = s2[2] + s2[3];
      always_ff @(posedge clk) if (en && vld[0]) part[g] <= s4[0] + s4[1];
    end

    // Stage 3: the remaining 16 terms.
    logic signed [SW-1:0] dot, sum;
    always_comb begin
      sum = '0;
      for (int g = 0; g < N/8; g++) sum = sum + SW'(part[g]);
    end
    always_ff @(posedge clk) if (en && vld[1]) dot <= sum;

    // Stage 4: block mantissa.
    logic signed [PW-1:0] prod;
    always_ff @(posedge clk)
      if (en && vld[2]) prod <= dot * $signed({1'b0, 1'b1, hdr3[7:0]});

    // Stage 5: float32.
    logic [PW-2:0] mag, norm;
    logic [4:0]    p;
    logic signed [EW+1:0] e;
    logic [31:0]   f;
    always_comb begin
      mag = (PW-1)'(prod[PW-1] ? -prod : prod);
      p = '0;
      for (int i = 0; i < PW-1; i++) if (mag[i]) p = 5'(i);
      norm = mag << (5'(PW-2) - p);
      e = $signed({7'd0, p}) + (EW+2)'(eq) + $signed({4'd0, eh4}) - 12'sd8;
      if (mag == '0 || zero4 || e <= 0) f = '0;
      else if (e >= 255)                f = {prod[PW-1], 31'h7F7FFFFF};
      else                              f = {prod[PW-1], e[7:0], norm[PW-3-:23]};
    end
    always_ff @(posedge clk) if (en && vld[3]) out_score[q*32+:32] <= f;
  end
endmodule

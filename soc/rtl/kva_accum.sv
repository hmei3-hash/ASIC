// Weighted sum of kvc blocks for four queries, one block per cycle. Blocks have 2 or 3 bits
// per value, so at most four distinct products per query; they are formed once and every lane
// selects one. Values stored at 4 bits have to go through the full decompressor.
module kva_accum
  import kva_pkg::*;
(
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic                    clear,     // start a new sum; only while !busy
  input  logic [7:0]              eref,      // no smaller than any header exponent; static
  input  logic                    in_valid,  // always accepted
  input  logic [15:0]             in_header,
  input  logic [N*4-1:0]          in_codes,
  input  logic [1:0]              in_mode,
  input  logic [QUERIES*16-1:0]   in_weight, // unsigned Q0.16
  input  logic [1:0]              rd_row,
  output logic [N*AW-1:0]         rd_data,
  output logic                    busy
);
  logic [1:0]     vld;
  logic [N*4-1:0] codes1, codes2;
  logic [1:0]     mode1;
  logic [4:0]     sh1;
  logic           zero_in;
  logic [7:0]     ediff;
  logic [N*AW-1:0] row [QUERIES];

  assign zero_in = in_header == '0;
  assign ediff   = eref - in_header[15:8];
  assign busy    = |vld;
  assign rd_data = row[rd_row];

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) vld <= '0;
    else        vld <= {vld[0], in_valid && !zero_in};

  always_ff @(posedge clk) begin
    if (in_valid && !zero_in) begin
      codes1 <= in_codes;
      mode1  <= in_mode;
      sh1    <= in_header[15:8] > eref ? 5'd0 : ediff > 8'd31 ? 5'd31 : ediff[4:0];
    end
    if (vld[0]) codes2 <= codes1;
  end

  for (genvar q = 0; q < QUERIES; q++) begin : g_query
    logic [24:0]   u;
    logic [TW-2:0] t [4];
    always_ff @(posedge clk)
      if (in_valid && !zero_in) u <= in_weight[q*16+:16] * {1'b1, in_header[7:0]};

    for (genvar i = 0; i < 4; i++) begin : g_level
      logic [29:0] full;
      logic [TW-1:0] shifted;   // one fraction bit kept for rounding
      assign full    = u * level(mode1, 3'(i));
      assign shifted = TW'((full >> (30-TW)) >> sh1);
      always_ff @(posedge clk) if (vld[0]) t[i] <= (TW-1)'(((TW+1)'(shifted) + (TW+1)'(1)) >> 1);
    end

    for (genvar j = 0; j < N; j++) begin : g_lane
      logic signed [AW-1:0] acc;
      logic [TW-2:0]        sel;
      logic                 neg;
      assign sel = t[codes2[4*j+:2]];
      assign neg = codes2[4*j+3];
      always_ff @(posedge clk)
        if (clear)       acc <= '0;
        else if (vld[1]) acc <= acc + (AW'({1'b0, sel}) ^ {AW{neg}}) + AW'(neg);
      assign row[q][j*AW+:AW] = acc;
    end
  end
endmodule

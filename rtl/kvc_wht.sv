// 128-point Walsh-Hadamard transform, exact, one block per enabled cycle, latency 4.
// Two butterfly levels per clock (one in the last). The transform is its own inverse up to 1/128.
module kvc_wht (
  input  logic               clk,
  input  logic               en,
  input  logic [kvc_pkg::N*kvc_pkg::FIX_W-1:0] x,
  output logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] y
);
  // Every level is carried sign-extended to WHT_W; synthesis trims the redundant upper bits.
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] lvl_in [kvc_pkg::LOGN];
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] lvl_out[kvc_pkg::LOGN];

  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_ext
    assign lvl_in[0][i*kvc_pkg::WHT_W+:kvc_pkg::WHT_W] = {{kvc_pkg::LOGN{x[i*kvc_pkg::FIX_W+kvc_pkg::FIX_W-1]}}, x[i*kvc_pkg::FIX_W+:kvc_pkg::FIX_W]};
  end

  for (genvar s = 0; s < kvc_pkg::LOGN; s++) begin : g_lvl
    localparam int IW = kvc_pkg::FIX_W + s;  // significant width entering this level
    for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_bf
      if (((i >> s) & 1) == 0) begin : g_pair
        localparam int J = i + (1 << s);
        logic signed [IW-1:0] a, b;
        logic signed [IW:0]   sum, dif;
        assign a   = lvl_in[s][i*kvc_pkg::WHT_W+:IW];
        assign b   = lvl_in[s][J*kvc_pkg::WHT_W+:IW];
        assign sum = a + b;
        assign dif = a - b;
        assign lvl_out[s][i*kvc_pkg::WHT_W+:kvc_pkg::WHT_W] = kvc_pkg::WHT_W'(sum);
        assign lvl_out[s][J*kvc_pkg::WHT_W+:kvc_pkg::WHT_W] = kvc_pkg::WHT_W'(dif);
      end
    end
    if (s < kvc_pkg::LOGN - 1) begin : g_link
      if (s % 2 == 1) begin : g_reg
        logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] r;
        always_ff @(posedge clk) if (en) r <= lvl_out[s];
        assign lvl_in[s+1] = r;
      end else begin : g_wire
        assign lvl_in[s+1] = lvl_out[s];
      end
    end
  end

  always_ff @(posedge clk) if (en) y <= lvl_out[kvc_pkg::LOGN-1];
endmodule

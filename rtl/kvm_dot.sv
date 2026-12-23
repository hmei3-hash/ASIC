// Signed dot product of K pairs, latency kvm_pkg::dot_lat(K).
module kvm_dot #(
  parameter int K  = 64,
  parameter int AW = 8,
  parameter int BW = 12
) (
  input  logic                              clk,
  input  logic                              en,
  input  logic [K*AW-1:0]                   a,
  input  logic [K*BW-1:0]                   b,
  output logic signed [AW+BW+$clog2(K)-1:0] y
);
  localparam int PW = AW + BW;
  logic [K*PW-1:0] p;
  for (genvar i = 0; i < K; i++) begin : g_mul
    logic signed [AW-1:0] ai;
    logic signed [BW-1:0] bi;
    logic signed [PW-1:0] pi;
    assign ai = a[i*AW+:AW];
    assign bi = b[i*BW+:BW];
    assign pi = ai * bi;
    always_ff @(posedge clk) if (en) p[i*PW+:PW] <= pi;
  end
  kvm_sum #(.K(K), .W(PW)) u_sum (.clk, .en, .x(p), .y);
endmodule

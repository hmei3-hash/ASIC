// Signed adder tree over K values (a power of two), registered every second level and at the top.
module kvm_sum #(
  parameter int K   = 8,
  parameter int W   = 8,
  parameter bit TOP = 1'b1
) (
  input  logic                          clk,
  input  logic                          en,
  input  logic [K*W-1:0]                x,
  output logic signed [W+$clog2(K)-1:0] y
);
  localparam int L = $clog2(K);
  if (K == 1) begin : g_leaf
    assign y = x;
  end else begin : g_node
    logic signed [W+L-2:0] a, b;
    logic signed [W+L-1:0] s;
    kvm_sum #(.K(K / 2), .W(W), .TOP(1'b0)) u_a (.clk, .en, .x(x[K*W/2-1:0]), .y(a));
    kvm_sum #(.K(K / 2), .W(W), .TOP(1'b0)) u_b (.clk, .en, .x(x[K*W-1:K*W/2]), .y(b));
    assign s = a + b;
    if (L % 2 == 0 || TOP) begin : g_reg
      always_ff @(posedge clk) if (en) y <= s;
    end else begin : g_wire
      assign y = s;
    end
  end
endmodule

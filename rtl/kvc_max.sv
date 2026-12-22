// Largest of M unsigned bytes, as a balanced tree. M is a power of two.
module kvc_max #(
  parameter int M = 8
) (
  input  logic [M*8-1:0] x,
  output logic [7:0]     y
);
  // Heap order: node k has children 2k+1 and 2k+2, the leaves are the last M nodes
  logic [(2*M-1)*8-1:0] t;
  assign t[(M-1)*8+:M*8] = x;
  for (genvar k = 0; k < M - 1; k++) begin : g_node
    logic [7:0] l, r;
    assign l = t[(2*k+1)*8+:8];
    assign r = t[(2*k+2)*8+:8];
    assign t[k*8+:8] = (l > r) ? l : r;
  end
  assign y = t[7:0];
endmodule

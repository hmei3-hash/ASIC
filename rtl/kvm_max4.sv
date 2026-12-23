// Largest of M unsigned bytes. Each node compares four values at once, so 16 values take two
// levels. M is a power of two.
module kvm_max4 #(
  parameter int M = 16
) (
  input  logic [M*8-1:0] x,
  output logic [7:0]     y
);
  if (M == 1) begin : g_leaf
    assign y = x;
  end else begin : g_node
    localparam int S = (M % 4 == 0) ? M / 4 : 1;
    logic [31:0] v;
    logic [3:0]  top;
    for (genvar i = 0; i < 4; i++) begin : g_in
      if (i * S < M) begin : g_sub
        kvm_max4 #(.M(S)) u_m (.x(x[i*S*8+:S*8]), .y(v[i*8+:8]));
      end else begin : g_none
        assign v[i*8+:8] = 8'd0;
      end
    end
    logic g01, g02, g03, g12, g13, g23;
    assign g01 = v[7:0] >= v[15:8];
    assign g02 = v[7:0] >= v[23:16];
    assign g03 = v[7:0] >= v[31:24];
    assign g12 = v[15:8] >= v[23:16];
    assign g13 = v[15:8] >= v[31:24];
    assign g23 = v[23:16] >= v[31:24];
    assign top = {!g03 && !g13 && !g23, !g02 && !g12 && g23, !g01 && g12 && g13, g01 && g02 && g03};
    assign y   = ({8{top[0]}} & v[7:0]) | ({8{top[1]}} & v[15:8]) | ({8{top[2]}} & v[23:16]) | ({8{top[3]}} & v[31:24]);
  end
endmodule

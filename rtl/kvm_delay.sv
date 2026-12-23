// Delays a W-bit value by D enabled cycles with a circular buffer. The memory must return the
// old contents when an address is read and written in the same cycle.
module kvm_delay #(
  parameter int D = 17,   // at least 3
  parameter int W = 8
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         en,
  input  logic [W-1:0] d,
  output logic [W-1:0] q
);
  localparam int M = D - 1;
  logic [$clog2(M)-1:0] ptr;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  ptr <= '0;
    else if (en) ptr <= (ptr == ($clog2(M))'(M - 1)) ? '0 : ptr + 1'b1;
  kvm_ram #(.DEPTH(M), .W(W)) u_ram (.clk, .we(en), .waddr(ptr), .wdata(d), .re(en), .raddr(ptr), .rdata(q));
endmodule

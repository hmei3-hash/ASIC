// v * 2**(OW-2-p), rounded half up and saturated symmetrically to OW bits, where p is the
// position of the block's leading one. Combinational.
module kvm_round #(
  parameter int W  = 28,
  parameter int OW = 18
) (
  input  logic signed [W-1:0] v,
  input  logic [4:0]          p,
  output logic [OW-1:0]       y
);
  // With the leading one moved to bit W-2, bit W-OW-1 is the rounding bit
  logic signed [W-1:0]  n;
  logic signed [OW:0]   r;
  logic signed [OW:0]   lim;
  assign n   = v <<< (5'(W - 2) - p);
  assign r   = (OW+1)'($signed(n[W-1-:OW])) + (OW+1)'({1'b0, n[W-OW-1]});
  assign lim = (OW+1)'((1 << (OW - 1)) - 1);
  assign y   = (r > lim) ? lim[OW-1:0] : (r < -lim) ? -lim[OW-1:0] : r[OW-1:0];
endmodule

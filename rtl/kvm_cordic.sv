// Rotates one channel pair by ph turns / 2**PH_W with shifts and adds. The result is scaled
// by the CORDIC gain (1.647), which the stored tables compensate. rot = 0 passes the pair
// through unchanged. Latency ROT_LAT.
module kvm_cordic (
  input  logic                             clk,
  input  logic                             en,
  input  logic                             rot,
  input  logic signed [kvm_pkg::FIX_W-1:0] xi,
  input  logic signed [kvm_pkg::FIX_W-1:0] yi,
  input  logic signed [kvm_pkg::PH_W-1:0]  ph,
  output logic signed [kvm_pkg::ROT_W-1:0] xo,
  output logic signed [kvm_pkg::ROT_W-1:0] yo
);
  localparam int H  = kvm_pkg::STAGES / 2;
  localparam int W  = kvm_pkg::ROT_W;
  localparam int PW = kvm_pkg::PH_W;

  // Entry s holds the pair before iterations 2s and 2s+1, the directions both will take
  // (1: clockwise), and the angle left before iteration 2s+1. Directions are worked out one
  // clock ahead so that they come from registers.
  logic [(H+1)*W-1:0]  x, y;
  logic [(H+1)*PW-1:0] z;
  logic [H:0]          r, d0, d1;

  // Bring the angle into a quarter turn either way, then find the first two directions
  logic                 far;
  logic signed [W-1:0]  xe, ye;
  logic signed [PW-1:0] zs, za;
  assign far = ph[PW-1] ^ ph[PW-2];
  assign xe  = W'(xi);
  assign ye  = W'(yi);
  assign zs  = {ph[PW-1] ^ far, ph[PW-2:0]};
  assign za  = zs[PW-1] ? zs + kvm_pkg::atan(0) : zs - kvm_pkg::atan(0);
  always_ff @(posedge clk)
    if (en) begin
      x[W-1:0]  <= (rot && far) ? -xe : xe;
      y[W-1:0]  <= (rot && far) ? -ye : ye;
      z[PW-1:0] <= za;
      d0[0]     <= zs[PW-1];
      d1[0]     <= za[PW-1];
      r[0]      <= rot;
    end

  for (genvar s = 0; s < H; s++) begin : g_st
    localparam int I = 2 * s;
    logic signed [W-1:0]  x0, y0, x1, y1, x2, y2;
    logic signed [PW-1:0] z1, z2, up, down;
    assign x0   = x[s*W+:W];
    assign y0   = y[s*W+:W];
    assign x1   = d0[s] ? x0 + (y0 >>> I) : x0 - (y0 >>> I);
    assign y1   = d0[s] ? y0 - (x0 >>> I) : y0 + (x0 >>> I);
    assign x2   = d1[s] ? x1 + (y1 >>> (I + 1)) : x1 - (y1 >>> (I + 1));
    assign y2   = d1[s] ? y1 - (x1 >>> (I + 1)) : y1 + (x1 >>> (I + 1));
    assign z1   = z[s*PW+:PW];
    assign z2   = d1[s] ? z1 + kvm_pkg::atan(I + 1) : z1 - kvm_pkg::atan(I + 1);
    // z2 plus or minus the next angle, each as one addition to z1
    assign up   = z1 + (d1[s] ? kvm_pkg::atan(I + 2) + kvm_pkg::atan(I + 1) : kvm_pkg::atan(I + 2) - kvm_pkg::atan(I + 1));
    assign down = z1 - (d1[s] ? kvm_pkg::atan(I + 2) - kvm_pkg::atan(I + 1) : kvm_pkg::atan(I + 2) + kvm_pkg::atan(I + 1));
    always_ff @(posedge clk)
      if (en) begin
        x[(s+1)*W+:W]   <= r[s] ? x2 : x0;
        y[(s+1)*W+:W]   <= r[s] ? y2 : y0;
        z[(s+1)*PW+:PW] <= z2[PW-1] ? up : down;
        d0[s+1]         <= z2[PW-1];
        d1[s+1]         <= z2[PW-1] ? up[PW-1] : down[PW-1];
        r[s+1]          <= r[s];
      end
  end
  assign xo = x[H*W+:W];
  assign yo = y[H*W+:W];
endmodule

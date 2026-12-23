// 64 CORDIC lanes over a whole block. Values are in channel order at both ports.
module kvm_rotate (
  input  logic                                    clk,
  input  logic                                    en,
  input  logic                                    rot,
  input  logic                                    head64,
  input  logic                                    undo,
  input  logic [kvm_pkg::N*kvm_pkg::FIX_W-1:0]    x,
  input  logic [64*kvm_pkg::PH_W-1:0]             ph,
  output logic [kvm_pkg::N*kvm_pkg::ROT_W-1:0]    y
);
  localparam int FW = kvm_pkg::FIX_W;
  localparam int RW = kvm_pkg::ROT_W;
  logic [128*RW-1:0] o;  // lane outputs: pair p at 2p, 2p+1
  for (genvar p = 0; p < 64; p++) begin : g_lane
    localparam int A64 = (p < 32) ? p : p + 32;
    logic [FW-1:0]            a, b;
    logic [kvm_pkg::PH_W-1:0] h;
    assign a = head64 ? x[A64*FW+:FW] : x[p*FW+:FW];
    assign b = head64 ? x[(A64+32)*FW+:FW] : x[(p+64)*FW+:FW];
    assign h = undo ? -ph[p*kvm_pkg::PH_W+:kvm_pkg::PH_W] : ph[p*kvm_pkg::PH_W+:kvm_pkg::PH_W];
    kvm_cordic u_c (.clk, .en, .rot, .xi(a), .yi(b), .ph(h), .xo(o[2*p*RW+:RW]), .yo(o[(2*p+1)*RW+:RW]));
  end
  for (genvar j = 0; j < 128; j++) begin : g_out
    localparam int O128 = (j < 64) ? 2 * j : 2 * (j - 64) + 1;
    localparam int Q    = j % 64;
    localparam int P64  = (j / 64) * 32 + Q % 32;
    localparam int O64  = 2 * P64 + Q / 32;
    assign y[j*RW+:RW] = head64 ? o[O64*RW+:RW] : o[O128*RW+:RW];
  end
endmodule

// 32 x 512 one-write one-read memory with a registered, enabled read. Replace with a macro.
module kvc_ram (
  input  logic         clk,
  input  logic         we,
  input  logic [4:0]   waddr,
  input  logic [511:0] wdata,
  input  logic         re,
  input  logic [4:0]   raddr,
  output logic [511:0] rdata
);
  logic [511:0] mem[32];
  always_ff @(posedge clk) begin
    if (we) mem[waddr] <= wdata;
    if (re) rdata <= mem[raddr];
  end
endmodule

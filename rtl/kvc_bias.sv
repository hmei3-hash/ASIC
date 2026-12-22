// Subtracts (SUB) or adds a stored per-channel mean, one block of 128 BF16 values per cycle.
// The table holds 32 blocks of means and is loaded through a 512-bit port. An entry must not
// be written while blocks that use it are in flight. Latency 4.
module kvc_bias #(
  parameter bit SUB   = 1'b0,
  parameter int TAG_W = 1
) (
  input  logic              clk,
  input  logic              rst_n,
  input  logic              tbl_we,
  input  logic [6:0]        tbl_addr,  // {entry, quarter}; quarter 0 holds values 0..31
  input  logic [kvc_pkg::MEM_W-1:0]  tbl_data,
  input  logic              in_valid,
  output logic              in_ready,
  input  logic [kvc_pkg::RAW_W-1:0]  in_data,
  input  logic              in_bias_en,
  input  logic [4:0]        in_bias_idx,
  input  logic [TAG_W-1:0]  in_tag,
  output logic              out_valid,
  input  logic              out_ready,
  output logic [kvc_pkg::RAW_W-1:0]  out_data,
  output logic [TAG_W-1:0]  out_tag,
  output logic              out_nonfinite  // the input block held Inf/NaN
);
  localparam int LAT = 4;

  logic en;
  assign en       = !out_valid || out_ready;
  assign in_ready = en;

  logic [LAT-1:0]       vld, nonfin;
  logic [LAT*TAG_W-1:0] tag;
  logic [kvc_pkg::N-1:0]         is_nonfin;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[LAT-2:0], in_valid};
  always_ff @(posedge clk)
    if (en) begin
      nonfin <= {nonfin[LAT-2:0], |is_nonfin};
      tag    <= {tag[(LAT-1)*TAG_W-1:0], in_tag};
    end
  assign out_valid     = vld[LAT-1];
  assign out_nonfinite = nonfin[LAT-1];
  assign out_tag       = tag[LAT*TAG_W-1-:TAG_W];

  // Stage 1: table read. Four 32 x 512 one-read one-write memories.
  logic [kvc_pkg::RAW_W-1:0] x1, rd1;
  logic             use1;
  always_ff @(posedge clk)
    if (en) begin
      x1   <= in_data;
      use1 <= in_bias_en;
    end
  for (genvar q = 0; q < 4; q++) begin : g_tbl
    kvc_ram u_ram (
      .clk, .we(tbl_we && tbl_addr[1:0] == 2'(q)), .waddr(tbl_addr[6:2]), .wdata(tbl_data),
      .re(en), .raddr(in_bias_idx), .rdata(rd1[q*kvc_pkg::MEM_W+:kvc_pkg::MEM_W]));
  end

  // Stages 2-4: add
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_lane
    assign is_nonfin[i] = (in_data[i*16+7+:8] == 8'hff);
    kvc_bfadd #(.SUB(SUB)) u_add (
      .clk, .en, .a(x1[i*16+:16]), .b(use1 ? rd1[i*16+:16] : 16'd0), .y(out_data[i*16+:16]));
  end
endmodule

// Two-entry FIFO. Cuts the ready path at full throughput.
module kvc_fifo2 #(
  parameter int W = 8
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         in_valid,
  output logic         in_ready,
  input  logic [W-1:0] in_data,
  output logic         out_valid,
  input  logic         out_ready,
  output logic [W-1:0] out_data
);
  logic [W-1:0] mem0, mem1;
  logic [1:0]   cnt;
  logic         wp, rp, push, pop;
  assign in_ready  = (cnt != 2'd2);
  assign out_valid = (cnt != 2'd0);
  assign out_data  = rp ? mem1 : mem0;
  assign push      = in_valid && in_ready;
  assign pop       = out_valid && out_ready;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      cnt <= 2'd0;
      wp  <= 1'b0;
      rp  <= 1'b0;
    end else begin
      cnt <= cnt + 2'(push) - 2'(pop);
      if (push) wp <= ~wp;
      if (pop)  rp <= ~rp;
    end
  always_ff @(posedge clk) begin
    if (push && !wp) mem0 <= in_data;
    if (push && wp)  mem1 <= in_data;
  end
endmodule

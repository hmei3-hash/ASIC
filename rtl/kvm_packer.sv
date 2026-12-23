// Joins pieces of 1 to 10 bytes into 512-bit memory words, first byte lowest. A run starts
// `offset` bytes into its first word, behind that word's present contents (head), so a run
// can append to a partly filled word. in_last ends the run: its final word is zero-padded.
module kvm_packer (
  input  logic                      clk,
  input  logic                      rst_n,
  input  logic                      cmd_valid,
  output logic                      cmd_ready,
  input  logic [5:0]                cmd_offset,
  input  logic [kvm_pkg::MEM_W-1:0] cmd_head,   // bytes from cmd_offset up are ignored
  input  logic                      in_valid,
  output logic                      in_ready,
  input  logic [79:0]               in_data,    // zero above in_bytes
  input  logic [3:0]                in_bytes,
  input  logic                      in_last,
  output logic                      out_valid,
  input  logic                      out_ready,
  output logic [kvm_pkg::MEM_W-1:0] out_data,
  output logic                      out_last
);
  localparam int BW = 592;  // 64 + 10 bytes
  logic [BW-1:0] buf_q, buf_pop;
  logic [6:0]    cnt, cnt_pop;
  logic          active, ending, push, pop;
  logic [kvm_pkg::MEM_W-1:0] head_mask;

  assign out_valid = (cnt >= 7'd64) || ending;
  assign out_last  = ending && cnt <= 7'd64;
  assign out_data  = buf_q[kvm_pkg::MEM_W-1:0];
  assign pop       = out_valid && out_ready;
  assign cnt_pop   = !pop ? cnt : out_last ? 7'd0 : cnt - 7'd64;
  assign buf_pop   = pop ? BW'(buf_q[BW-1:kvm_pkg::MEM_W]) : buf_q;
  assign in_ready  = active && !ending && cnt_pop < 7'd64;
  assign push      = in_valid && in_ready;
  assign head_mask = ~({kvm_pkg::MEM_W{1'b1}} << {cmd_offset, 3'b0});
  assign cmd_ready = !active || (pop && out_last);

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      cnt    <= 7'd0;
      active <= 1'b0;
      ending <= 1'b0;
      buf_q  <= '0;
    end else if (cmd_valid && cmd_ready) begin
      cnt    <= {1'b0, cmd_offset};
      active <= 1'b1;
      ending <= 1'b0;
      buf_q  <= {80'b0, cmd_head & head_mask};
    end else begin
      cnt   <= cnt_pop + (push ? {3'b0, in_bytes} : 7'd0);
      buf_q <= buf_pop | (push ? BW'(in_data) << {cnt_pop[5:0], 3'b0} : '0);
      if (push) ending <= in_last;
      if (pop && out_last) begin
        active <= 1'b0;
        ending <= 1'b0;
      end
    end
endmodule

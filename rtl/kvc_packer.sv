// Packs 272/400/528-bit blocks back to back into 512-bit memory words, LSB first.
// Each burst starts with a command giving the offset of its first block within the first
// word, in 16-bit granules, and that word's present contents, so a burst can append to a
// partly filled word. in_last ends the burst: the final word is zero-padded and flagged.
// 32 blocks of any mode fill whole words exactly, so aligned runs of 32k carry no padding.
module kvc_packer (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             cmd_valid,
  output logic             cmd_ready,
  input  logic [4:0]       cmd_offset,
  input  logic [kvc_pkg::MEM_W-1:0] cmd_head,  // only granules below cmd_offset are used
  input  logic             in_valid,
  output logic             in_ready,
  input  logic [kvc_pkg::BLK_W-1:0] in_data,   // bits above the block size must be zero
  input  logic [1:0]       in_mode,
  input  logic             in_last,
  output logic             out_valid,
  input  logic             out_ready,
  output logic [kvc_pkg::MEM_W-1:0] out_data,
  output logic             out_last
);
  logic [1023:0] buf_q, buf_pop;
  logic [6:0]    cnt, cnt_pop;  // 16-bit granules held, 0..64
  logic          active;        // a burst is open
  logic          ending;        // its last block is in the buffer
  logic          start, push, pop;
  logic [kvc_pkg::MEM_W-1:0] head_mask;

  assign out_valid = (cnt >= 7'd32) || ending;
  assign out_last  = ending && (cnt <= 7'd32);
  assign out_data  = buf_q[kvc_pkg::MEM_W-1:0];
  assign pop       = out_valid && out_ready;
  assign cnt_pop   = !pop ? cnt : out_last ? 7'd0 : cnt - 7'd32;
  assign buf_pop   = !pop ? buf_q : (buf_q >> kvc_pkg::MEM_W);
  assign in_ready  = active && !ending && (cnt_pop < 7'd32);
  assign cmd_ready = !active || (pop && out_last);
  assign start     = cmd_valid && cmd_ready;
  assign head_mask = ~({kvc_pkg::MEM_W{1'b1}} << {cmd_offset, 4'b0});
  assign push      = in_valid && in_ready;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      cnt    <= 7'd0;
      active <= 1'b0;
      ending <= 1'b0;
      buf_q  <= '0;
    end else if (start) begin
      cnt    <= {2'b0, cmd_offset};
      active <= 1'b1;
      ending <= 1'b0;
      buf_q  <= {512'b0, cmd_head & head_mask};
    end else begin
      cnt   <= cnt_pop + (push ? {1'b0, kvc_pkg::granules(in_mode)} : 7'd0);
      buf_q <= buf_pop | (push ? ({496'b0, in_data} << {cnt_pop[4:0], 4'b0}) : '0);
      if (push) ending <= in_last;
      if (pop && out_last) begin
        active <= 1'b0;
        ending <= 1'b0;
      end
    end
endmodule

// Extracts a run of blocks from 512-bit memory words.
// A command names the run: first block's offset within the first word, in 16-bit
// granules, the mode and the number of blocks (1..1023). The requester supplies exactly
// the words that hold the run. Block b of a buffer starts at granule b * {17,25,33}, so
// any block can be read without touching its neighbours.
module kvc_unpacker (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             cmd_valid,
  output logic             cmd_ready,
  input  logic [1:0]       cmd_mode,
  input  logic [4:0]       cmd_offset,
  input  logic [9:0]       cmd_blocks,
  input  logic             in_valid,
  output logic             in_ready,
  input  logic [kvc_pkg::MEM_W-1:0] in_data,
  output logic             out_valid,
  input  logic             out_ready,
  output logic [kvc_pkg::BLK_W-1:0] out_data,
  output logic [1:0]       out_mode,
  output logic             out_last
);
  logic          busy, first;
  logic [1:0]    mode;
  logic [4:0]    offset;
  logic [9:0]    blocks;       // still to emit
  logic [10:0]   words;        // still to receive
  logic [1023:0] buf_q, buf_pop;
  logic [6:0]    cnt, cnt_pop; // granules held, 0..64
  logic [5:0]    g;
  logic          start, push, pop;
  logic [15:0]   cmd_gran;

  assign g         = kvc_pkg::granules(mode);
  assign cmd_ready = !busy;
  assign start     = cmd_valid && cmd_ready;
  assign cmd_gran  = 16'(cmd_blocks) * 16'(kvc_pkg::granules(cmd_mode)) + 16'(cmd_offset) + 16'd31;

  assign out_valid = busy && (cnt >= {1'b0, g});
  assign out_last  = (blocks == 10'd1);
  assign out_mode  = mode;
  always_comb begin
    out_data = buf_q[kvc_pkg::BLK_W-1:0];
    if (mode == kvc_pkg::MODE2) out_data[kvc_pkg::BLK_W-1:272] = '0;
    if (mode == kvc_pkg::MODE3) out_data[kvc_pkg::BLK_W-1:400] = '0;
  end

  assign pop      = out_valid && out_ready;
  assign cnt_pop  = pop ? cnt - {1'b0, g} : cnt;
  assign buf_pop  = pop ? (buf_q >> {g, 4'b0}) : buf_q;
  assign in_ready = busy && (words != 11'd0) && (cnt_pop <= 7'd32);
  assign push     = in_valid && in_ready;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      busy  <= 1'b0;
      cnt   <= 7'd0;
      buf_q <= '0;
    end else if (start) begin
      busy  <= (cmd_blocks != 10'd0);
      cnt   <= 7'd0;
      buf_q <= '0;
    end else begin
      if (pop && out_last) busy <= 1'b0;
      if (push && first) begin
        cnt   <= 7'd32 - {2'b0, offset};
        buf_q <= {512'b0, in_data} >> {offset, 4'b0};
      end else if (push) begin
        cnt   <= cnt_pop + 7'd32;
        buf_q <= buf_pop | ({512'b0, in_data} << {cnt_pop[5:0], 4'b0});
      end else begin
        cnt   <= cnt_pop;
        buf_q <= buf_pop;
      end
    end

  always_ff @(posedge clk)
    if (start) begin
      mode   <= cmd_mode;
      offset <= cmd_offset;
      blocks <= cmd_blocks;
      words  <= cmd_gran[15:5];
      first  <= 1'b1;
    end else begin
      if (push) begin
        first <= 1'b0;
        words <= words - 11'd1;
      end
      if (pop) blocks <= blocks - 10'd1;
    end
endmodule

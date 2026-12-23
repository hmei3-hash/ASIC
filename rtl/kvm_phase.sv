// Rotation phase of each of the 64 channel pairs, for consecutive tokens. A start position is
// multiplied by the 64 frequencies one bit per cycle, then one addition per token follows.
// The next run's start can be prepared while the current run is still in use.
module kvm_phase (
  input  logic                         clk,
  input  logic                         rst_n,
  input  logic                         tbl_we,
  input  logic [1:0]                   tbl_addr,
  input  logic [kvm_pkg::MEM_W-1:0]    tbl_data,   // 16 frequencies, Q0.32 turns per token
  input  logic                         pos_valid,
  output logic                         pos_ready,
  input  logic [19:0]                  pos,
  output logic                         start_ready,  // the next run's first phase is available
  input  logic                         use_en,       // a rotated block takes ph this cycle
  input  logic                         use_first,    // it is the first block of its run
  input  logic                         use_tok_last, // it is the last block of its token
  output logic [64*kvm_pkg::PH_W-1:0]  ph
);
  logic [64*32-1:0] freq, nxt, cur;
  logic [19:0]      bits;
  logic [4:0]       left;
  logic             busy;

  always_ff @(posedge clk) if (tbl_we) freq[tbl_addr*kvm_pkg::MEM_W+:kvm_pkg::MEM_W] <= tbl_data;

  assign pos_ready   = !busy;
  assign start_ready = busy && left == 5'd0;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      busy <= 1'b0;
      left <= 5'd0;
    end else if (!busy) begin
      busy <= pos_valid;
      left <= 5'd20;
    end else if (left != 5'd0) begin
      left <= left - 5'd1;
    end else if (use_en && use_first) begin
      busy <= 1'b0;
    end
  always_ff @(posedge clk) bits <= busy ? {bits[18:0], 1'b0} : pos;

  for (genvar p = 0; p < 64; p++) begin : g_ph
    logic [31:0] now;
    assign now = use_first ? nxt[p*32+:32] : cur[p*32+:32];
    assign ph[p*kvm_pkg::PH_W+:kvm_pkg::PH_W] = now[31-:kvm_pkg::PH_W];
    always_ff @(posedge clk) begin
      if (!busy)             nxt[p*32+:32] <= 32'd0;
      else if (left != 5'd0) nxt[p*32+:32] <= {nxt[p*32+:31], 1'b0} + (bits[19] ? freq[p*32+:32] : 32'd0);
      if (use_en)            cur[p*32+:32] <= use_tok_last ? now + freq[p*32+:32] : now;
    end
  end
endmodule

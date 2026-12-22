// kvc_top with the default signs and quantiser tables tied off.
module kvc_top_fixed (
  input  logic             clk,
  input  logic             rst_n,

  // Per-channel means, written to both paths; see kvc_bias
  input  logic             bt_we,
  input  logic [6:0]       bt_addr,
  input  logic [kvc_pkg::MEM_W-1:0] bt_data,

  // Write path. One command per burst; tie wc_valid high and wc_offset low if every
  // burst starts on a word boundary.
  input  logic             wc_valid,
  output logic             wc_ready,
  input  logic [4:0]       wc_offset,
  input  logic [kvc_pkg::MEM_W-1:0] wc_head,
  input  logic             wr_valid,
  output logic             wr_ready,
  input  logic [kvc_pkg::RAW_W-1:0] wr_data,
  input  logic [1:0]       wr_mode,
  input  logic             wr_last,
  input  logic             wr_bias_en,    // subtract bias table entry wr_bias_idx
  input  logic [4:0]       wr_bias_idx,
  output logic             wr_nonfinite,  // one-cycle pulse per block that held Inf/NaN
  output logic             mw_valid,
  input  logic             mw_ready,
  output logic [kvc_pkg::MEM_W-1:0] mw_data,
  output logic             mw_last,

  // Read path
  input  logic             rc_valid,
  output logic             rc_ready,
  input  logic [1:0]       rc_mode,
  input  logic [4:0]       rc_offset,
  input  logic [9:0]       rc_blocks,
  input  logic             rc_bias_en,    // add back entries base+first, ..., base+len-1, base, ...
  input  logic [4:0]       rc_bias_base,
  input  logic [4:0]       rc_bias_first,
  input  logic [5:0]       rc_bias_len,   // blocks per token vector, 1..32
  input  logic             mr_valid,
  output logic             mr_ready,
  input  logic [kvc_pkg::MEM_W-1:0] mr_data,
  output logic             rd_valid,
  input  logic             rd_ready,
  output logic [kvc_pkg::RAW_W-1:0] rd_data,
  output logic             rd_last
);
  kvc_top u_kvc (
    .cfg_signs(kvc_pkg::SIGNS),
    .cfg_thr2(kvc_pkg::THR2), .cfg_thr3(kvc_pkg::THR3), .cfg_thr4(kvc_pkg::THR4),
    .cfg_lvl2(kvc_pkg::LVL2), .cfg_lvl3(kvc_pkg::LVL3), .cfg_lvl4(kvc_pkg::LVL4),
    .*);
endmodule

// Turns one block per cycle, as delivered by kvc_code_reader, back into 128 BF16 values.
module kvc_decoder #(
  parameter int TAG_W = 1  // sideband that travels with the block
) (
  input  logic             clk,
  input  logic             rst_n,
  // Configuration is static while blocks are in flight
  input  logic [kvc_pkg::N-1:0]     cfg_signs,
  input  logic [kvc_pkg::LVL_W-1:0] cfg_lvl2, cfg_lvl3, cfg_lvl4,
  input  logic             in_valid,
  output logic             in_ready,
  input  logic [15:0]      in_header,
  input  logic [kvc_pkg::N*4-1:0]   in_codes,
  input  logic [1:0]       in_mode,
  input  logic [TAG_W-1:0] in_tag,
  output logic             out_valid,
  input  logic             out_ready,
  output logic [kvc_pkg::RAW_W-1:0] out_data,
  output logic [TAG_W-1:0] out_tag
);
  localparam int LAT = 9;

  logic en;
  assign en       = !out_valid || out_ready;
  assign in_ready = en;

  logic [LAT-1:0]       vld;
  logic [LAT*TAG_W-1:0] tag;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[LAT-2:0], in_valid};
  always_ff @(posedge clk) if (en) tag <= {tag[(LAT-1)*TAG_W-1:0], in_tag};
  assign out_valid = vld[LAT-1];
  assign out_tag   = tag[LAT*TAG_W-1-:TAG_W];

  // Stage 1: levels = table * scale. These 8 products are the only decoder multipliers.
  logic [kvc_pkg::LVL_W-1:0] lvl_sel;
  logic [8*11-1:0]  lvl1;
  logic [kvc_pkg::N*4-1:0]   code1;  // {sign, 3-bit index}
  logic [8*8-1:0]   eh_dly; // header exponent after stages 1..8
  always_comb
    case (in_mode)
      kvc_pkg::MODE2:   lvl_sel = cfg_lvl2;
      kvc_pkg::MODE3:   lvl_sel = cfg_lvl3;
      default: lvl_sel = cfg_lvl4;
    endcase
  for (genvar l = 0; l < 8; l++) begin : g_lvl
    logic [18:0] pr;
    assign pr = lvl_sel[l*10+:10] * {1'b1, in_header[7:0]} + 19'd128;
    always_ff @(posedge clk) if (en) lvl1[l*11+:11] <= pr[18:8];
  end
  always_ff @(posedge clk) if (en) code1 <= in_codes;
  always_ff @(posedge clk) if (en) eh_dly <= {eh_dly[55:0], in_header[15:8]};

  // Stage 2: look up; stages 3-6: inverse transform (its 1/128 is already in the header)
  logic [kvc_pkg::N*kvc_pkg::FIX_W-1:0] co2;
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] z6;
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_deq
    logic [11:0] mag;
    assign mag = {1'b0, lvl1[code1[i*4+:3]*11+:11]};
    always_ff @(posedge clk) if (en) co2[i*kvc_pkg::FIX_W+:kvc_pkg::FIX_W] <= code1[i*4+3] ? -mag : mag;
  end
  kvc_wht u_wht (.clk, .en, .x(co2), .y(z6));

  // Stages 7-9: back to BF16. Values too small become zero, too large the largest finite value.
  logic [7:0] eh8;
  assign eh8 = eh_dly[63:56];
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_float
    logic [kvc_pkg::WHT_W-1:0] v, neg;
    logic             s7, s8;
    logic [17:0]      a7, nrm;
    logic [4:0]       q_c, q8;
    logic [8:0]       n8;     // 1.7 significand and round bit
    logic             nz8;
    logic [8:0]       sig;    // rounded; bit 8 is the carry out
    logic [9:0]       e;
    assign v   = z6[i*kvc_pkg::WHT_W+:kvc_pkg::WHT_W];
    assign neg = -v;
    always_comb begin
      q_c = 5'd0;
      for (int b = 0; b < 18; b++) if (a7[b]) q_c = 5'(b);
    end
    assign nrm = a7 << (5'd17 - q_c);
    assign sig = {1'b0, n8[8:1]} + {8'b0, n8[0]};
    assign e   = 10'(eh8) + 10'(q8) + 10'(sig[8]) - 10'd8;
    always_ff @(posedge clk)
      if (en) begin
        s7  <= v[kvc_pkg::WHT_W-1] ^ cfg_signs[i];
        a7  <= v[kvc_pkg::WHT_W-1] ? neg[17:0] : v[17:0];
        s8  <= s7;
        q8  <= q_c;
        n8  <= nrm[17:9];
        nz8 <= (a7 != 18'd0);
        if (!nz8 || eh8 == 8'd0 || e[9] || e == 10'd0) out_data[i*16+:16] <= 16'd0;
        else if (e >= 10'd255)                         out_data[i*16+:16] <= {s8, 15'h7f7f};
        else                                           out_data[i*16+:16] <= {s8, e[7:0], sig[6:0]};
      end
  end
endmodule

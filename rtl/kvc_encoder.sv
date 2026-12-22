// Compresses one block of 128 BF16 values per cycle into a header and 128 codes.
//   header = {exponent[7:0], mantissa[7:0]} of the mean transformed magnitude / 128
//   code   = {sign, magnitude index}, code 0 directly above the header, unused MSBs zero
// The whole pipeline advances on one enable, so it stalls only when the output is blocked.
module kvc_encoder #(
  parameter int TAG_W = 1  // sideband that travels with the block
) (
  input  logic             clk,
  input  logic             rst_n,
  // Configuration is static while blocks are in flight
  input  logic [kvc_pkg::N-1:0]     cfg_signs,
  input  logic [kvc_pkg::THR_W-1:0] cfg_thr2, cfg_thr3, cfg_thr4,
  input  logic             in_valid,
  output logic             in_ready,
  input  logic [kvc_pkg::RAW_W-1:0] in_data,
  input  logic [1:0]       in_mode,
  input  logic [TAG_W-1:0] in_tag,
  output logic             out_valid,
  input  logic             out_ready,
  output logic [kvc_pkg::BLK_W-1:0] out_data,
  output logic [1:0]       out_mode,
  output logic [TAG_W-1:0] out_tag
);
  localparam int LAT = 15;
  localparam int MAG_W = kvc_pkg::WHT_W - 1;

  logic en;
  assign en       = !out_valid || out_ready;
  assign in_ready = en;

  // Sideband, index k = after stage k+1
  logic [LAT-1:0]       vld;
  logic [2*LAT-1:0]     mode;
  logic [LAT*TAG_W-1:0] tag;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)  vld <= '0;
    else if (en) vld <= {vld[LAT-2:0], in_valid};
  always_ff @(posedge clk)
    if (en) begin
      tag  <= {tag[(LAT-1)*TAG_W-1:0], in_tag};
      mode <= {mode[2*LAT-3:0], in_mode};
    end
  assign out_valid = vld[LAT-1];
  assign out_tag   = tag[LAT*TAG_W-1-:TAG_W];
  assign out_mode  = mode[2*LAT-1-:2];

  // Stages 1-3: unpack (Inf/NaN become the largest finite value), find the largest exponent
  logic [kvc_pkg::N*17-1:0] f1, f2, f3;  // {sign, exponent, significand}
  logic [16*8-1:0] gmax_c, gmax;
  logic [7:0]      emax_c, emax3;

  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_unpack
    logic [7:0] e;
    logic [6:0] m;
    logic       nonfin;
    assign e = in_data[i*16+7+:8];
    assign m = in_data[i*16+:7];
    assign nonfin = (e == 8'hff);
    always_ff @(posedge clk)
      if (en)
        f1[i*17+:17] <= {in_data[i*16+15] ^ cfg_signs[i],
                         nonfin ? 8'd254 : e,
                         (e == 8'd0) ? 8'd0 : nonfin ? 8'hff : {1'b1, m}};
  end
  for (genvar g = 0; g < 16; g++) begin : g_gmax
    always_comb begin
      gmax_c[g*8+:8] = 8'd0;
      for (int k = 0; k < 8; k++)
        if (f1[(g*8+k)*17+8+:8] > gmax_c[g*8+:8]) gmax_c[g*8+:8] = f1[(g*8+k)*17+8+:8];
    end
  end
  always_comb begin
    emax_c = 8'd0;
    for (int g = 0; g < 16; g++) if (gmax[g*8+:8] > emax_c) emax_c = gmax[g*8+:8];
  end
  always_ff @(posedge clk)
    if (en) begin
      gmax  <= gmax_c;
      emax3 <= emax_c;
      f2    <= f1;
      f3    <= f2;
    end

  // Stage 4: align to the block exponent, round half up, apply the sign
  logic [kvc_pkg::N*kvc_pkg::FIX_W-1:0] fix4;
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_align
    logic [7:0]  d;
    logic [3:0]  sh;
    logic [11:0] ext, mag;  // one fraction bit below the kept LSB
    assign d   = emax3 - f3[i*17+8+:8];
    assign sh  = (d > 8'd15) ? 4'd15 : d[3:0];
    assign ext = {f3[i*17+:8], 4'b0} >> sh;
    assign mag = {1'b0, ext[11:1]} + {11'b0, ext[0]};
    always_ff @(posedge clk) if (en) fix4[i*kvc_pkg::FIX_W+:kvc_pkg::FIX_W] <= f3[i*17+16] ? -mag : mag;
  end

  // Stages 5-8: transform
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] y8;
  kvc_wht u_wht (.clk, .en, .x(fix4), .y(y8));

  // Stage 9: magnitude. Then hold it while the thresholds are computed (stages 10-13).
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] sm9, sm10, sm11, sm12, sm13;  // {sign, magnitude}
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_abs
    logic [kvc_pkg::WHT_W-1:0] v, neg;
    assign v   = y8[i*kvc_pkg::WHT_W+:kvc_pkg::WHT_W];
    assign neg = -v;
    always_ff @(posedge clk)
      if (en) sm9[i*kvc_pkg::WHT_W+:kvc_pkg::WHT_W] <= {v[kvc_pkg::WHT_W-1], v[kvc_pkg::WHT_W-1] ? neg[MAG_W-1:0] : v[MAG_W-1:0]};
  end
  always_ff @(posedge clk) if (en) {sm13, sm12, sm11, sm10} <= {sm12, sm11, sm10, sm9};

  // Stages 10-11: sum of magnitudes. Parseval bounds it below 2**22.
  logic [16*21-1:0] part_c, part10;
  logic [21:0]      total_c, total11;
  for (genvar g = 0; g < 16; g++) begin : g_part
    always_comb begin
      part_c[g*21+:21] = '0;
      for (int k = 0; k < 8; k++)
        part_c[g*21+:21] = part_c[g*21+:21] + 21'(sm9[(g*8+k)*kvc_pkg::WHT_W+:MAG_W]);
    end
  end
  always_comb begin
    total_c = '0;
    for (int g = 0; g < 16; g++) total_c = total_c + 22'(part10[g*21+:21]);
  end
  always_ff @(posedge clk)
    if (en) begin
      part10  <= part_c;
      total11 <= total_c;
    end

  // Block exponent, delayed from stage 3 to stage 11
  logic [8*8-1:0] emax_dly;
  logic [7:0]     emax11;
  always_ff @(posedge clk) if (en) emax_dly <= {emax_dly[55:0], emax3};
  assign emax11 = emax_dly[63:56];

  // Stage 12: scale as a small float
  logic [4:0]  p_c, p12, p13;
  logic [21:0] norm;
  logic [8:0]  m12;
  logic [9:0]  eh_c;
  logic        live_c;
  logic [15:0] hdr12, hdr13, hdr14;
  logic        live12, live13, live14;
  always_comb begin
    p_c = 5'd0;
    for (int b = 0; b < 22; b++) if (total11[b]) p_c = 5'(b);
  end
  assign norm   = total11 << (5'd21 - p_c);
  assign eh_c   = 10'(emax11) + 10'(p_c) - 10'd24;
  assign live_c = (total11 != 22'd0) && !eh_c[9] && (eh_c != 10'd0);

  // Stage 13: thresholds = table * scale. These 7 products are the only encoder multipliers.
  logic [kvc_pkg::THR_W-1:0] thr_sel;
  logic [7*19-1:0]  prod13, thr14;
  logic [kvc_pkg::N*kvc_pkg::WHT_W-1:0] sm14;
  always_comb
    case (mode[2*11+:2])
      kvc_pkg::MODE2:   thr_sel = cfg_thr2;
      kvc_pkg::MODE3:   thr_sel = cfg_thr3;
      default: thr_sel = cfg_thr4;
    endcase
  always_ff @(posedge clk)
    if (en) begin
      p12    <= p_c;
      m12    <= norm[21:13];
      hdr12  <= {eh_c[7:0], norm[20:13]};
      live12 <= live_c;
      p13    <= p12;
      hdr13  <= hdr12;
      live13 <= live12;
      hdr14  <= hdr13;
      live14 <= live13;
      sm14   <= sm13;
      for (int t = 0; t < 7; t++) begin
        prod13[t*19+:19] <= thr_sel[t*10+:10] * m12;
        thr14[t*19+:19]  <= prod13[t*19+:19] >> (5'd23 - p13);  // stage 14: align
      end
    end

  // Stage 15: compare and pack
  logic [1:0]       mode14;
  logic [kvc_pkg::N*2-1:0]   c2;
  logic [kvc_pkg::N*3-1:0]   c3;
  logic [kvc_pkg::N*4-1:0]   c4;
  assign mode14 = mode[2*13+:2];
  for (genvar i = 0; i < kvc_pkg::N; i++) begin : g_quant
    logic [6:0] gt;
    logic [2:0] idx;
    logic       s;
    for (genvar t = 0; t < 7; t++) begin : g_cmp
      assign gt[t] = {1'b0, sm14[i*kvc_pkg::WHT_W+:MAG_W]} > thr14[t*19+:19];
    end
    // Thresholds are increasing, so gt is a thermometer code
    assign idx[2] = gt[3];
    assign idx[1] = gt[3] ? gt[5] : gt[1];
    assign idx[0] = gt[3] ? (gt[5] ? gt[6] : gt[4]) : (gt[1] ? gt[2] : gt[0]);
    assign s      = sm14[i*kvc_pkg::WHT_W+kvc_pkg::WHT_W-1];
    assign c2[i*2+:2] = {s, gt[0]};
    assign c3[i*3+:3] = {s, gt[1], gt[1] ? gt[2] : gt[0]};
    assign c4[i*4+:4] = {s, idx};
  end
  always_ff @(posedge clk)
    if (en) begin
      if (!live14) out_data <= '0;
      else
        case (mode14)
          kvc_pkg::MODE2:   out_data <= {256'b0, c2, hdr14};
          kvc_pkg::MODE3:   out_data <= {128'b0, c3, hdr14};
          default: out_data <= {c4, hdr14};
        endcase
    end
endmodule

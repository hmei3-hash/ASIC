// Weighted sum of V blocks in the 4.1x learned-basis format, four queries, 64 components per cycle.
// See soc/model/kva_vsum_model.py for the format and the bit-exact definition.
//
// A code c stands for the odd number 2c+1, whose magnitude has at most 8 bits. Each query forms the
// 16 multiples of its weight once; a lane selects one for each half of the magnitude, so there is
// no multiplier per lane.
module kva_vsum #(
  parameter int N       = 128,
  parameter int QUERIES = 4,
  parameter int UW      = 14,   // weight times block scale, unsigned
  parameter int AW      = 38,   // accumulator, signed; no overflow in 2**15 blocks
  parameter int OW      = 18,   // result mantissa, signed
  localparam int LANES  = N/2,  // components per beat, in and out
  localparam int RW     = $clog2(QUERIES)
) (
  input  logic                    clk,
  input  logic                    rst_n,
  input  logic [7:0]              eref,      // no smaller than any header exponent; static
  input  logic                    clear,     // start a new sum; only while !busy
  input  logic                    in_valid,  // always accepted
  input  logic                    in_half,   // which 64 components; a half without any may be left out
  input  logic [15:0]             in_header, // {eh, m}; 0 is a zero block
  input  logic [LANES-1:0]        in_live,   // component has a code
  input  logic [LANES*8-1:0]      in_codes,  // signed; ignored where !in_live
  input  logic [QUERIES*16-1:0]   in_weight, // unsigned Q0.16
  output logic                    busy,      // beats still in flight
  input  logic                    rd_valid,  // read one row; only while !busy
  output logic                    rd_ready,
  input  logic [RW-1:0]           rd_row,
  input  logic [2:0]              headroom,  // mantissa bits to leave free at the top; static
  output logic                    out_valid, // two beats, component 0 first
  input  logic                    out_ready,
  output logic [LANES*OW-1:0]     out_data,
  output logic signed [11:0]      out_exp    // component j is mantissa * 2**out_exp * step[j]
);
  localparam int SW = $clog2(AW);

  // ---- Accumulate ----
  logic [2:0]     vld;
  logic           take;
  logic           half1, half2, half3;
  logic [LANES-1:0]   live1, live2, live3;
  logic [LANES-1:0]   neg1, neg2, neg3;
  logic [LANES*7-1:0] mag1, mag2, mag3;
  logic [4:0]     sh1;
  logic [7:0]     ediff;

  assign take  = in_valid && in_header != '0;
  assign ediff = eref - in_header[15:8];
  assign busy  = |vld;

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) vld <= '0;
    else        vld <= {vld[1:0], take};

  always_ff @(posedge clk) begin
    if (take) begin
      sh1   <= ediff > 8'd31 ? 5'd31 : ediff[4:0];
      half1 <= in_half;
      live1 <= in_live;
    end
    if (vld[0]) begin half2 <= half1; live2 <= live1; neg2 <= neg1; mag2 <= mag1; end
    if (vld[1]) begin half3 <= half2; live3 <= live2; neg3 <= neg2; mag3 <= mag2; end
  end
  for (genvar j = 0; j < LANES; j++) begin : g_code
    always_ff @(posedge clk)
      if (take) begin
        neg1[j]      <= in_codes[8*j+7];
        mag1[7*j+:7] <= in_codes[8*j+:7] ^ {7{in_codes[8*j+7]}};
      end
  end

  logic [N*AW-1:0] row [QUERIES];
  for (genvar q = 0; q < QUERIES; q++) begin : g_query
    logic [24:0]     full;
    logic [UW:0]     shifted;    // one fraction bit kept for rounding
    logic [UW-1:0]   u;
    logic [UW+3:0]   mult [16];

    always_ff @(posedge clk) if (take) full <= in_weight[16*q+:16] * {1'b1, in_header[7:0]};
    assign shifted = (UW+1)'((full >> (24-UW)) >> sh1);
    // 65535 * 511 is far enough below 2**25 for the rounding not to overflow.
    always_ff @(posedge clk) if (vld[0]) u <= shifted[UW:1] + UW'(shifted[0]);

    for (genvar i = 0; i < 16; i++) begin : g_multiple
      always_ff @(posedge clk) if (vld[1]) mult[i] <= (UW+4)'(u * 4'(i));
    end

    for (genvar j = 0; j < LANES; j++) begin : g_lane
      logic signed [AW-1:0] acc [2];
      logic signed [AW-1:0] sum;
      logic [UW+3:0]        lo, hi;
      logic [UW+7:0]        prod;
      assign lo   = mult[{mag3[7*j+:3], 1'b1}];
      assign hi   = mult[mag3[7*j+3+:4]];
      assign prod = (UW+8)'(lo) + {hi, 4'b0};
      assign sum  = acc[half3] + (AW'(prod) ^ {AW{neg3[j]}}) + AW'(neg3[j]);
      for (genvar h = 0; h < 2; h++) begin : g_half
        always_ff @(posedge clk)
          if (clear)                                      acc[h] <= '0;
          else if (vld[2] && live3[j] && half3 == 1'(h)) acc[h] <= sum;
        assign row[q][AW*(h*LANES+j)+:AW] = acc[h];
      end
    end
  end

  // ---- Read out: hold a row, find one shift for all of it, then round 64 lanes per beat ----
  typedef enum logic [1:0] {IDLE, NORM, SHIFT, SEND} state_t;
  state_t          state;
  logic [N*AW-1:0] held;
  logic [AW-1:0]   any, top;
  logic [SW-1:0]   sh;
  logic            beat;

  assign rd_ready = state == IDLE;

  always_comb begin
    any = '0;
    for (int j = 0; j < N; j++) any |= held[AW*j+:AW] ^ {AW{held[AW*j+AW-1]}};
  end

  // Position of the leading one, counted from 1.
  function automatic logic [SW-1:0] length(input logic [AW-1:0] v);
    length = '0;
    for (int i = 0; i < AW; i++) if (v[i]) length = SW'(i + 1);
  endfunction

  logic signed [SW:0] excess;
  assign excess = (SW+1)'(length(top)) + (SW+1)'(headroom) - (SW+1)'(OW - 1);

  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n) begin
      state     <= IDLE;
      out_valid <= 1'b0;
      beat      <= 1'b0;
    end else begin
      if (out_ready) out_valid <= 1'b0;
      case (state)
        IDLE:  if (rd_valid) state <= NORM;
        NORM:  state <= SHIFT;
        SHIFT: begin state <= SEND; beat <= 1'b0; end
        SEND:  if (!out_valid || out_ready) begin
          out_valid <= 1'b1;
          beat      <= !beat;
          if (beat) state <= IDLE;
        end
      endcase
    end

  logic step;
  assign step = state == SEND && (!out_valid || out_ready);
  always_ff @(posedge clk) begin
    if (state == IDLE && rd_valid) held <= row[rd_row];
    else if (step)                 held <= held >> (LANES*AW);
    if (state == NORM)  top <= any;
    if (state == SHIFT) sh  <= excess < 0 ? '0 : excess[SW-1:0];
    if (step) out_exp <= 12'(sh) + 12'(eref) + 12'(9 - UW);
  end
  for (genvar j = 0; j < LANES; j++) begin : g_out
    logic signed [AW:0]   one_more;  // one fraction bit kept for rounding
    logic signed [OW+1:0] moved;
    logic signed [OW:0]   sum;
    assign one_more = {held[AW*j+:AW], 1'b0};
    assign moved    = (OW+2)'(one_more >>> sh);
    assign sum      = (OW+1)'(moved >>> 1) + (OW+1)'(moved[0]);
    always_ff @(posedge clk)
      if (step) out_data[OW*j+:OW] <= sum[OW:OW-1] == 2'b01 ? {1'b0, {(OW-1){1'b1}}} : sum[OW-1:0];
  end
endmodule

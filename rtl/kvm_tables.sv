// Address map of the 512-bit table load port, shared by the encoder and the decoder.
//   kind 0: matrix. word = {group[3:0], slice[3:0]}; a slice holds, for 8 channels
//           (8*slice ...), the 8 components of the group: byte channel*8 + component
//   kind 1: parameters. word 0 scalars, 1-4 decoder steps, 5-8 encoder scales,
//           9-12 decoder means, 13-16 encoder means, 17 quantiser gains.
//           All 16 bits per entry; encoder means in RoPE pair order, the rest in natural order.
//           Scalars: [63:0] group widths (4 bits each, never increasing), [68:64] ds, [80:69] de, [92:81] dec_me,
//           [107:96] ee, [119:108] enc_me,
//           [122:120] free for the attention engine, ignored here; names as in model/kvm_model.py. Scales: {es, em}.
//   kind 2: rotation frequencies, words 0-3
// This module only splits the write strobe.
module kvm_tables (
  input  logic       we,
  input  logic [1:0] kind,
  input  logic [7:0] word,
  output logic       we_mat,
  output logic       we_scalar,
  output logic [3:0] we_step,
  output logic [3:0] we_scale,
  output logic [3:0] we_dmean,
  output logic [3:0] we_emean,
  output logic       we_gain,
  output logic       we_freq
);
  logic par;
  assign par       = we && kind == 2'd1;
  assign we_mat    = we && kind == 2'd0;
  assign we_freq   = we && kind == 2'd2;
  assign we_scalar = par && word == 8'd0;
  assign we_gain   = par && word == 8'd17;
  for (genvar q = 0; q < 4; q++) begin : g_q
    assign we_step[q]  = par && word == 8'(1 + q);
    assign we_scale[q] = par && word == 8'(5 + q);
    assign we_dmean[q] = par && word == 8'(9 + q);
    assign we_emean[q] = par && word == 8'(13 + q);
  end
endmodule

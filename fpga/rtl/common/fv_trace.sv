`timescale 1ns/1ps
// ============================================================================
// fv_trace -- keeps the first DEPTH records of a stream and a signature of all
//
// The signature lets the host check runs of any length against the software
// model without reading them back; the stored records show where a run went
// wrong. For each record, w = XOR over its 32-bit words i of
// rotl64(word_i, 11 i mod 64), then sig = (sig << 1) ^ (sig[63] ? POLY : 0) ^ w.
// host/fvhost/signature.py computes the same.
// Read: rec selects the record, word its 32-bit word; data 2 cycles later.
// ============================================================================
module fv_trace #(
    parameter int W = 64,                           // record width, a multiple of 32
    parameter int DEPTH = 1024
) (
    input  logic                       clk,
    input  logic                       clear,
    input  logic                       valid,
    input  logic [W-1:0]               data,
    output logic [31:0]                count,       // all records, also those not stored
    output logic [63:0]                sig,
    input  logic [$clog2(DEPTH)-1:0]   rec,
    input  logic [$clog2(W/32+1)-1:0]  word,
    output logic [31:0]                rdata
);
    localparam logic [63:0] POLY = 64'h42F0E1EBA9EA3693;
    localparam int NW = W / 32;

    logic         v_q, v_qq;
    logic [W-1:0] d_q, mem_q;
    logic [63:0]  fold, fold_q;
    logic [31:0]  wr_cnt;

    always_comb begin
        fold = '0;
        for (int i = 0; i < NW; i++)
            fold = fold ^ (({32'd0, d_q[i*32 +: 32]} << ((11*i) % 64)) |
                           ({32'd0, d_q[i*32 +: 32]} >> (64 - (11*i) % 64)));
    end
    always_ff @(posedge clk) begin
        d_q    <= data;
        fold_q <= fold;
        if (clear) begin
            v_q    <= 1'b0;
            v_qq   <= 1'b0;
            sig    <= '0;
            count  <= '0;
            wr_cnt <= '0;
        end else begin
            v_q  <= valid;
            v_qq <= v_q;
            if (v_q)  wr_cnt <= wr_cnt + 32'd1;
            if (v_qq) begin
                sig   <= {sig[62:0], 1'b0} ^ (sig[63] ? POLY : 64'd0) ^ fold_q;
                count <= count + 32'd1;
            end
        end
    end

    fv_ram_sdp #(.W(W), .DEPTH(DEPTH)) u_mem (
        .clk(clk), .we(v_q & ~clear & (wr_cnt < 32'(DEPTH))), .waddr(wr_cnt[$clog2(DEPTH)-1:0]), .wdata(d_q),
        .re(1'b1), .raddr(rec), .rdata(mem_q));
    always_ff @(posedge clk) begin
        rdata <= '0;
        for (int i = 0; i < NW; i++) if (32'(word) == i) rdata <= mem_q[i*32 +: 32];
    end
endmodule

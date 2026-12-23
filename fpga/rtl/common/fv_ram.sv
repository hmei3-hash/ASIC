`timescale 1ns/1ps
// One write port, one read port, one clock, 1-cycle read. STYLE: "block" (BRAM) or "ultra" (URAM).
// A read and a write of the same address in one cycle returns the OLD word in simulation; do not
// rely on it (UltraRAM and block RAM differ), keep the two apart in time.
// UltraScale+ UltraRAM has no initial contents: the host must load it after every AFI load.
module fv_ram_sdp #(
    parameter int W = 32,
    parameter int DEPTH = 1024,
    /* verilator lint_off UNUSEDPARAM */
    parameter     STYLE = "block"
    /* verilator lint_on UNUSEDPARAM */
) (
    input  logic                     clk,
    input  logic                     we,
    input  logic [$clog2(DEPTH)-1:0] waddr,
    input  logic [W-1:0]             wdata,
    input  logic                     re,
    input  logic [$clog2(DEPTH)-1:0] raddr,
    output logic [W-1:0]             rdata
);
    (* ram_style = STYLE *) logic [W-1:0] mem [DEPTH];
    always_ff @(posedge clk) begin
        if (we) mem[waddr] <= wdata;
        if (re) rdata <= mem[raddr];
    end
endmodule

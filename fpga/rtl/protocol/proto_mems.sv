`timescale 1ns/1ps
// Replaces instructmem.sv, clock_gate.sv and trace_mem.sv of the chip, same ports and same timing.
// The chip stores its program in latches behind gated clocks and its recording in an IHP SRAM
// macro; an FPGA has neither. All other files of the chip are used unchanged.
module instructmem #(parameter int AW = 5, parameter int IW = 16) (
    input  logic          clk,
    input  logic          rst,
    input  logic          we,
    input  logic [AW-1:0] waddr,
    input  logic [IW-1:0] wdata,
    input  logic [AW-1:0] raddr,
    output logic [IW-1:0] rdata
);
    logic [IW-1:0] mem [2**AW];
    for (genvar i = 0; i < 2**AW; i++) begin : word
        always_ff @(posedge clk)
            if (rst) mem[i] <= '0;
            else if (we && waddr == AW'(i)) mem[i] <= wdata;
    end
    assign rdata = mem[raddr];
endmodule

module trace_mem (
    input  logic        clk,
    input  logic        en,
    input  logic        we,
    input  logic [7:0]  addr,
    input  logic [15:0] wdata,
    output logic [15:0] rdata
);
    (* ram_style = "block" *) logic [15:0] mem [256];
    always_ff @(posedge clk)
        if (en) begin
            if (we) mem[addr] <= wdata;
            else    rdata     <= mem[addr];
        end
endmodule

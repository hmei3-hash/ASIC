`timescale 1ns/1ps
// ============================================================================
// Smoke test: proves the shared framework on hardware before any project uses it
//
// For i = 0 .. LEN-1: y = A x[i] + B (mod 2**32), y goes to URAM word i and to the
// trace. x is in block RAM. An error is raised when LEN is 0 or above DEPTH.
//   0x1000 RW A    0x1004 RW B    0x1008 RW LEN    0x100C RW [0] stall every 4th word
//   0x1010 R trace count   0x1014 R signature low   0x1018 R signature high
//   0x101C RW a write adds to the register, so an access that runs twice shows
//   0x2000.. RW x (block RAM)   0x4000.. RW y (UltraRAM)   0x8000.. R trace {y, i}, first 512
// Events: 0 words done, 1 stall cycles, 2 odd results, 3 always 3 (checks increments > 1)
// ============================================================================
module smoke_top #(
    parameter logic [31:0] BUILD_ID  = 32'h0,
    parameter int          MEAS_LOG2 = 16
) (
    input  logic        clk_main,
    input  logic        rst_main_n,
    input  logic [31:0] s_awaddr,
    input  logic        s_awvalid,
    output logic        s_awready,
    input  logic [31:0] s_wdata,
    input  logic        s_wvalid,
    output logic        s_wready,
    output logic [1:0]  s_bresp,
    output logic        s_bvalid,
    input  logic        s_bready,
    input  logic [31:0] s_araddr,
    input  logic        s_arvalid,
    output logic        s_arready,
    output logic [31:0] s_rdata,
    output logic [1:0]  s_rresp,
    output logic        s_rvalid,
    input  logic        s_rready,
    input  logic        clk_dut,
    input  logic        rst_dut_n
);
    localparam int DEPTH = 1024;
    localparam int AW    = 10;

    logic        dut_rst, dut_start, dut_run, dut_done, dut_error, p_req, p_we, p_ack;
    logic [31:0] p_addr, p_wdata, p_rdata;
    logic [15:0] ev_inc;

    fv_core #(.PROJECT_ID(32'h534D4F4B), .BUILD_ID(BUILD_ID), .NEV(4), .EVW(4), .MEAS_LOG2(MEAS_LOG2)) u_core (.*);

    // ---- registers and host access
    logic [31:0] a, b, len, acc, tr_count, tr_data, x_q, y_q;
    logic [63:0] sig;
    logic        stall_en;
    logic [3:0]  rd;                                       // read pipeline, data after 3 cycles
    logic        host_wr;
    assign host_wr = p_req & p_we;
    always_ff @(posedge clk_dut) begin
        if (dut_rst) begin
            a <= '0; b <= '0; len <= '0; acc <= '0; stall_en <= 1'b0;
        end else if (host_wr && p_addr[15:12] == 4'h1) begin
            case (p_addr[4:2])
                3'd0: a        <= p_wdata;
                3'd1: b        <= p_wdata;
                3'd2: len      <= p_wdata;
                3'd3: stall_en <= p_wdata[0];
                3'd7: acc      <= acc + p_wdata;
                default: ;
            endcase
        end
        rd <= {rd[2:0], p_req};
        p_rdata <= 32'hDEADBEEF;
        case (p_addr[15:12])
            4'h1: case (p_addr[4:2])
                3'd0: p_rdata <= a;
                3'd1: p_rdata <= b;
                3'd2: p_rdata <= len;
                3'd3: p_rdata <= {31'd0, stall_en};
                3'd4: p_rdata <= tr_count;
                3'd5: p_rdata <= sig[31:0];
                3'd6: p_rdata <= sig[63:32];
                default: p_rdata <= acc;
            endcase
            4'h2:       p_rdata <= x_q;
            4'h4:       p_rdata <= y_q;
            4'h8, 4'h9: p_rdata <= tr_data;
            default: ;
        endcase
    end
    assign p_ack = rd[3];

    // ---- engine: read x, multiply, add, store
    logic          active, go, bad, stall;
    logic [31:0]   idx;
    logic [1:0]    phase;
    logic          v1, v2, v3;
    logic [AW-1:0] i1, i2, i3;
    logic [31:0]   prod, y;
    logic [31:0]   written;
    assign bad   = (len == '0) || (len > 32'(DEPTH));
    assign stall = stall_en & (phase == 2'd3);
    assign go    = active & dut_run & ~stall;
    always_ff @(posedge clk_dut) begin
        if (dut_rst | ~dut_run) begin
            active <= 1'b0; idx <= '0; phase <= '0; v1 <= 1'b0; v2 <= 1'b0; v3 <= 1'b0; written <= '0;
        end else begin
            if (dut_start) active <= ~bad;
            if (active) phase <= phase + 2'd1;
            if (go) begin
                idx <= idx + 32'd1;
                if (idx == len - 32'd1) active <= 1'b0;
            end
            v1 <= go; v2 <= v1; v3 <= v2;
            if (v3) written <= written + 32'd1;
        end
        i1 <= idx[AW-1:0]; i2 <= i1; i3 <= i2;
        prod <= a * x_q;
        y    <= prod + b;
    end
    assign dut_error = bad;
    assign dut_done  = dut_run & (dut_start ? bad : (written == len));
    assign ev_inc    = {4'd3, 3'd0, v3 & y[0], 3'd0, active & stall, 3'd0, v3};

    fv_ram_sdp #(.W(32), .DEPTH(DEPTH), .STYLE("block")) u_x (
        .clk(clk_dut), .we(host_wr && p_addr[15:12] == 4'h2), .waddr(p_addr[AW+1:2]), .wdata(p_wdata),
        .re(1'b1), .raddr(dut_run ? idx[AW-1:0] : p_addr[AW+1:2]), .rdata(x_q));
    fv_ram_sdp #(.W(32), .DEPTH(DEPTH), .STYLE("ultra")) u_y (
        .clk(clk_dut), .we(v3 | (host_wr && p_addr[15:12] == 4'h4)), .waddr(v3 ? i3 : p_addr[AW+1:2]), .wdata(v3 ? y : p_wdata),
        .re(1'b1), .raddr(p_addr[AW+1:2]), .rdata(y_q));
    fv_trace #(.W(64), .DEPTH(512)) u_trace (
        .clk(clk_dut), .clear(dut_start | dut_rst), .valid(v3), .data({y, 22'd0, i3}),
        .count(tr_count), .sig(sig), .rec(p_addr[11:3]), .word({1'b0, p_addr[2]}), .rdata(tr_data));
endmodule

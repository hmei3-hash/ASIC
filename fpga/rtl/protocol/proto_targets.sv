`timescale 1ns/1ps
// UNFINISHED: lint only, never simulated. See fpga/HANDOFF.md.
// Devices for the chip to talk to, written from the specifications and synthesizable. They sample the
// lines with the clock of the chip. Bus outputs are open drain: 0 pulls the line low, 1 lets go.

// JTAG TAP (IEEE 1149.1) with a 4-bit instruction register: 1 IDCODE, everything else BYPASS.
module jtag_target #(parameter logic [31:0] IDCODE = 32'h1A2B3C4D) (
    input  logic clk, rst, en,
    input  logic tck, tms, tdi,
    output logic tdo
);
    typedef enum logic [3:0] {TLR, RTI, SELDR, CAPDR, SHDR, EX1DR, PAUDR, EX2DR, UPDDR,
                              SELIR, CAPIR, SHIR, EX1IR, PAUIR, EX2IR, UPDIR} tap_t;
    tap_t        st, nx;
    logic        tck_q;
    logic [3:0]  ir, irs;
    logic [31:0] dr;
    always_comb case (st)
        TLR:     nx = tms ? TLR   : RTI;
        RTI:     nx = tms ? SELDR : RTI;
        SELDR:   nx = tms ? SELIR : CAPDR;
        CAPDR:   nx = tms ? EX1DR : SHDR;
        SHDR:    nx = tms ? EX1DR : SHDR;
        EX1DR:   nx = tms ? UPDDR : PAUDR;
        PAUDR:   nx = tms ? EX2DR : PAUDR;
        EX2DR:   nx = tms ? UPDDR : SHDR;
        UPDDR:   nx = tms ? SELDR : RTI;
        SELIR:   nx = tms ? TLR   : CAPIR;
        CAPIR:   nx = tms ? EX1IR : SHIR;
        SHIR:    nx = tms ? EX1IR : SHIR;
        EX1IR:   nx = tms ? UPDIR : PAUIR;
        PAUIR:   nx = tms ? EX2IR : PAUIR;
        EX2IR:   nx = tms ? UPDIR : SHIR;
        default: nx = tms ? SELDR : RTI;
    endcase
    always_ff @(posedge clk) begin
        tck_q <= tck;
        if (rst | ~en) begin
            st  <= TLR;
            ir  <= 4'h1;
            tdo <= 1'b1;
        end else if (tck & ~tck_q) begin
            st <= nx;
            case (st)
                CAPDR: dr  <= (ir == 4'h1) ? IDCODE : 32'd0;
                SHDR:  dr  <= (ir == 4'h1) ? {tdi, dr[31:1]} : {31'd0, tdi};
                CAPIR: irs <= 4'b0001;
                SHIR:  irs <= {tdi, irs[3:1]};
                UPDIR: ir  <= irs;
                default: ;
            endcase
            if (nx == TLR) ir <= 4'h1;
        end else if (~tck & tck_q)
            tdo <= (st == SHDR) ? dr[0] : (st == SHIR) ? irs[0] : 1'b1;
    end
endmodule

// SWD debug port target: line reset, request parity, ACK OK, turnaround, DPIDR (0) and one
// read/write register (1, CTRL/STAT). A request with an error gets no answer.
module swd_target #(parameter logic [31:0] DPIDR = 32'h1BA02477) (
    input  logic       clk, rst, en,
    input  logic       swclk, swdio,
    output logic       pull_n,
    output logic [7:0] bad_requests,
    output logic [7:0] bad_writes
);
    logic        ck_q, in_req, alive, prev, oe, out;
    logic [6:0]  ones, k;                         // k: rising edges since the start bit
    logic [7:0]  req;
    logic [31:0] ctrl, sh;
    logic        par;
    assign pull_n = ~(oe & ~out);
    always_ff @(posedge clk) begin
        ck_q <= swclk;
        if (rst | ~en) begin
            in_req <= 1'b0; alive <= 1'b0; prev <= 1'b1; oe <= 1'b0; out <= 1'b1; ones <= '0; k <= '0;
            ctrl <= '0; bad_requests <= '0; bad_writes <= '0; par <= 1'b0;
        end else if (swclk & ~ck_q) begin
            prev <= swdio;
            if (!in_req) begin
                if (swdio) begin if (ones != '1) ones <= ones + 7'd1; end
                else begin
                    if (ones >= 7'd50) alive <= 1'b1;
                    ones <= '0;
                end
                if (swdio & ~prev & alive) begin in_req <= 1'b1; k <= 7'd1; end
            end else begin
                k <= k + 7'd1;                    // this is edge k + 1
                if (k < 7'd8) req <= {swdio, req[7:1]};
                if (k == 7'd7) begin              // {park, stop, parity, A3, A2, RnW, APnDP, (start)}
                    if (!swdio || req[7] || req[6] != ^req[5:2]) begin
                        bad_requests <= bad_requests + 8'd1;
                        in_req <= 1'b0;
                    end
                    par <= 1'b0;
                    sh  <= (req[5:4] == 2'd0 && !req[2]) ? DPIDR : (req[5:4] == 2'd1 && !req[2]) ? ctrl : 32'd0;
                end else if (k == 7'd8) begin oe <= 1'b1; out <= 1'b1; end          // ACK 1, 0, 0
                else if (k == 7'd9 || k == 7'd10) out <= 1'b0;
                else if (req[2]) begin            // req has moved on by one bit now. Read: 32 bits, parity, turnaround
                    if (k >= 7'd11 && k <= 7'd42) begin
                        out <= sh[0]; par <= par ^ sh[0]; sh <= {1'b0, sh[31:1]};
                    end
                    if (k == 7'd43) out <= par;
                    if (k == 7'd44) oe <= 1'b0;
                    if (k == 7'd45) in_req <= 1'b0;
                end else begin                    // write: turnaround, 32 bits, parity
                    if (k == 7'd11) oe <= 1'b0;
                    if (k >= 7'd13 && k <= 7'd44) begin sh <= {swdio, sh[31:1]}; par <= par ^ swdio; end
                    if (k == 7'd45) begin
                        if (swdio != par) bad_writes <= bad_writes + 8'd1;
                        else if (req[4:3] == 2'd1 && !req[1]) ctrl <= sh;
                        in_req <= 1'b0;
                    end
                end
            end
        end
    end
endmodule

// I2C target at address 0x50 with 16 bytes of memory. A write starts at byte 0, so does a read.
// It holds SCL low for `stretch` clocks after each byte, and reports what breaks the protocol:
// SDA changes while SCL is high inside a byte, or a STOP that does not follow a full byte.
module i2c_target (
    input  logic        clk, rst, en,
    input  logic        scl, sda,
    input  logic [15:0] stretch,
    output logic        scl_n, sda_n,
    output logic [15:0] starts, stops,
    output logic [7:0]  illegal
);
    logic        scl_q, sda_q, busy, mine, rd, ack;
    logic [3:0]  n, ptr;                          // n: rising edges in this byte, 9 with the acknowledge
    logic        first;
    logic [7:0]  sh, mem [16];
    logic [15:0] hold;
    assign scl_n = (hold == '0);
    always_ff @(posedge clk) begin
        scl_q <= scl;
        sda_q <= sda;
        if (hold != '0) hold <= hold - 16'd1;
        if (rst | ~en) begin
            busy <= 1'b0; sda_n <= 1'b1; starts <= '0; stops <= '0; illegal <= '0; hold <= '0; n <= '0;
        end else if (scl & scl_q & sda_q & ~sda) begin                 // START
            if (busy && n != 4'd1) illegal <= illegal + 8'd1;          // a repeated START comes at the first bit
            busy <= 1'b1; n <= '0; first <= 1'b1; mine <= 1'b1; rd <= 1'b0; ptr <= '0; starts <= starts + 16'd1;
        end else if (scl & scl_q & ~sda_q & sda) begin                 // STOP
            if (!busy || n > 4'd1) illegal <= illegal + 8'd1;
            busy <= 1'b0; sda_n <= 1'b1; stops <= stops + 16'd1;
        end else if (busy & scl & ~scl_q) begin                        // bit
            n <= n + 4'd1;
            if (n < 4'd8) sh <= {sh[6:0], sda};
            else ack <= ~sda;
        end else if (busy & ~scl & scl_q) begin                        // time to change SDA
            if (n == 4'd8) begin
                hold <= stretch;
                if (first) begin
                    mine  <= (sh[7:1] == 7'h50);
                    rd    <= sh[0];
                    sda_n <= (sh[7:1] != 7'h50);
                end else if (!rd) begin
                    sda_n <= ~mine;
                    if (mine) begin mem[ptr] <= sh; ptr <= ptr + 4'd1; end
                end else sda_n <= 1'b1;                                // the controller acknowledges
            end else if (n == 4'd9) begin
                n     <= '0;
                first <= 1'b0;
                sda_n <= 1'b1;
                if (rd && mine && (first || ack)) begin
                    sda_n <= mem[ptr][7]; sh <= mem[ptr]; ptr <= ptr + 4'd1;
                end else if (rd) mine <= 1'b0;
            end else if (n != '0 && rd && mine && !first) begin
                sda_n <= sh[7];          // sh moved at the rising edge, so this is the next bit
            end
        end
    end
endmodule

`timescale 1ns/1ps
// UNFINISHED: lint only, never simulated. See fpga/HANDOFF.md.
// SPI master for the host port of the chip: mode 0, MSB first, one transfer of `len` bytes.
// tx_byte must follow idx combinationally. byte_stb marks the last rising SCK edge of byte idx,
// the moment the chip takes a written byte; rx_byte is what came back during it.
module proto_spi_host (
    input  logic       clk,
    input  logic       rst,
    input  logic       start,          // while not busy
    input  logic [7:0] len,            // 1 or more
    input  logic [3:0] half,           // clocks per half SCK period, 2 or more
    output logic [7:0] idx,
    input  logic [7:0] tx_byte,
    output logic       byte_stb,
    output logic [7:0] rx_byte,
    output logic       busy,           // until the next transfer may start
    output logic       sck,
    output logic       mosi,
    output logic       cs_n,
    input  logic       miso
);
    typedef enum logic [2:0] {IDLE, LEAD, LOW, HIGH, TRAIL, GAP} state_t;
    state_t     st;
    logic [3:0] cnt;
    logic [2:0] nbit;
    logic [6:0] sh;
    assign busy = (st != IDLE);
    assign mosi = tx_byte[3'd7 - nbit] & ~cs_n;

    always_ff @(posedge clk) begin
        byte_stb <= 1'b0;
        if (rst) begin
            st   <= IDLE;
            sck  <= 1'b0;
            cs_n <= 1'b1;
            idx  <= '0;
            nbit <= '0;
        end else begin
            cnt <= cnt - 4'd1;
            case (st)
                IDLE: if (start) begin
                    st <= LEAD; cnt <= 4'd3; cs_n <= 1'b0; idx <= '0; nbit <= '0;
                end
                LEAD: if (cnt == '0) begin st <= LOW; cnt <= half - 4'd1; end
                LOW:  if (cnt == '0) begin
                    st  <= HIGH; cnt <= half - 4'd1; sck <= 1'b1;
                    sh  <= {sh[5:0], miso};
                    if (nbit == 3'd7) begin byte_stb <= 1'b1; rx_byte <= {sh, miso}; end
                end
                HIGH: if (cnt == '0) begin
                    sck  <= 1'b0;
                    nbit <= nbit + 3'd1;
                    st   <= LOW; cnt <= half - 4'd1;
                    if (nbit == 3'd7) begin
                        if (idx == len - 8'd1) begin st <= TRAIL; cnt <= 4'd3; end
                        else idx <= idx + 8'd1;
                    end
                end
                TRAIL: if (cnt == '0) begin st <= GAP; cs_n <= 1'b1; cnt <= 4'd7; end
                default: if (cnt == '0) st <= IDLE;
            endcase
        end
    end
endmodule

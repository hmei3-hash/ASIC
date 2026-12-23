`timescale 1ns/1ps
// ============================================================================
// proto_stream -- traffic generator and checker for long runs
// UNFINISHED: lint only, never simulated. See fpga/HANDOFF.md.
//
// Sends pseudo-random bytes to engine tx_eng over the host port of the chip, reads what engine
// rx_eng received, and compares. Works in bursts of 4 bytes and looks only at the ready pins, as a
// host with DMA would. Two ways to run:
//   lockstep = 0  two engines. The TX engine must show "room for 4" on its ready pin, the RX engine
//                 "4 received" (register 0x0B of the chip: 1 and 2). Reading goes first.
//   lockstep = 1  one engine sends and receives, ready = "4 received". The next burst leaves when
//                 the last one is back. With hdr_en a byte hdr goes in front of each burst (the SPI
//                 program wants the length first).
// Latency of a byte: from the last SCK edge that wrote it to the last SCK edge that read it back.
// ============================================================================
module proto_stream (
    input  logic        clk,
    input  logic        rst,
    input  logic        start,
    input  logic        run,
    input  logic        tx_eng,
    input  logic        rx_eng,
    input  logic        lockstep,
    input  logic        hdr_en,
    input  logic [7:0]  hdr,
    input  logic [7:0]  invert,          // expected byte = sent byte XOR this
    input  logic [31:0] total,           // bytes, a multiple of 4
    input  logic [1:0]  ready,
    // to proto_spi_host
    output logic        spi_start,
    output logic [7:0]  spi_len,
    output logic [7:0]  spi_tx,
    input  logic [7:0]  spi_idx,
    input  logic        spi_busy,
    input  logic        spi_stb,
    input  logic [7:0]  spi_rx,
    // results
    output logic        done,
    output logic [31:0] tx_cnt,
    output logic [31:0] rx_cnt,
    output logic [31:0] byte_errs,
    output logic [31:0] bit_errs,
    output logic [31:0] first_err,       // number of the first wrong byte, all 1 = none
    output logic        lat_stb,
    output logic [31:0] lat
);
    function automatic logic [31:0] next8(input logic [31:0] s);     // 8 steps of x^32+x^22+x^2+x+1
        for (int i = 0; i < 8; i++) s = {s[30:0], s[31] ^ s[21] ^ s[1] ^ s[0]};
        return s;
    endfunction
    function automatic logic [3:0] ones(input logic [7:0] v);
        ones = '0;
        for (int i = 0; i < 8; i++) ones = ones + 4'(v[i]);
    endfunction

    logic        reading, hdr_now, payload, tx_ok, rx_ok;
    logic [31:0] tx_s, rx_s, now;
    logic [31:0] sent_at [32];           // more than both FIFOs and the shift registers hold
    logic [7:0]  diff;
    assign rx_ok   = ready[rx_eng] && rx_cnt != total;
    assign tx_ok   = tx_cnt != total && (lockstep ? tx_cnt == rx_cnt : ready[tx_eng]);
    assign hdr_now = ~reading & hdr_en & (spi_idx == 8'd1);
    assign payload = spi_stb && spi_idx != '0 && !hdr_now;
    assign diff    = spi_rx ^ rx_s[7:0] ^ invert;
    assign done    = run && rx_cnt == total && !spi_busy && !spi_start;
    always_comb begin
        if (spi_idx == '0) spi_tx = reading ? {1'b0, rx_eng, 6'h01} : {1'b0, tx_eng, 6'h00};
        else if (reading)  spi_tx = 8'h00;
        else               spi_tx = hdr_now ? hdr : tx_s[7:0];
    end

    always_ff @(posedge clk) begin
        spi_start <= 1'b0;
        lat_stb   <= 1'b0;
        now       <= now + 32'd1;
        if (rst | start) begin
            tx_cnt <= '0; rx_cnt <= '0; byte_errs <= '0; bit_errs <= '0; first_err <= '1;
            tx_s <= 32'h1; rx_s <= 32'h1; now <= '0; reading <= 1'b0; spi_len <= 8'd5;
        end else if (run) begin
            if (!spi_busy && !spi_start && (rx_ok || tx_ok)) begin
                spi_start <= 1'b1;
                reading   <= rx_ok;
                spi_len   <= (!rx_ok && hdr_en) ? 8'd6 : 8'd5;
            end
            if (payload && !reading) begin
                sent_at[tx_cnt[4:0]] <= now;
                tx_cnt <= tx_cnt + 32'd1;
                tx_s   <= next8(tx_s);
            end
            if (payload && reading) begin
                lat     <= now - sent_at[rx_cnt[4:0]];
                lat_stb <= 1'b1;
                rx_cnt  <= rx_cnt + 32'd1;
                rx_s    <= next8(rx_s);
                if (diff != '0) begin
                    byte_errs <= byte_errs + 32'd1;
                    bit_errs  <= bit_errs + 32'(ones(diff));
                    if (first_err == '1) first_err <= rx_cnt;
                end
            end
        end
    end
endmodule

// Minimum, maximum, sum and histogram of the latencies. Bin = latency >> shift, the last bin takes
// all above. After a run the host reads the bins and clears them by writing; one sample per 4 clocks.
module proto_hist #(parameter int BINS = 2048) (
    input  logic                    clk,
    input  logic                    clear,
    input  logic [3:0]              shift,
    input  logic                    stb,
    input  logic [31:0]             value,
    output logic [31:0]             min,
    output logic [31:0]             max,
    output logic [47:0]             sum,
    input  logic                    host_we,
    input  logic [$clog2(BINS)-1:0] host_addr,
    input  logic [31:0]             host_wdata,
    output logic [31:0]             host_rdata
);
    localparam int AW = $clog2(BINS);
    logic          s1, s2;
    logic [31:0]   bin_full;
    logic [AW-1:0] bin;
    assign bin_full = value >> shift;
    fv_ram_sdp #(.W(32), .DEPTH(BINS)) u_mem (
        .clk(clk), .we(s2 | host_we), .waddr(s2 ? bin : host_addr), .wdata(s2 ? host_rdata + 32'd1 : host_wdata),
        .re(1'b1), .raddr(s1 ? bin : host_addr), .rdata(host_rdata));
    always_ff @(posedge clk) begin
        s1 <= stb;
        s2 <= s1;
        if (stb) bin <= (bin_full >= 32'(BINS - 1)) ? AW'(BINS - 1) : bin_full[AW-1:0];
        if (clear) begin
            min <= '1; max <= '0; sum <= '0;
        end else if (stb) begin
            if (value < min) min <= value;
            if (value > max) max <= value;
            sum <= sum + 48'(value);
        end
    end
endmodule

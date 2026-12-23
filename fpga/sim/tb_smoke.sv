`timescale 1ns/1ps
// Self-checking testbench without any library, for the free Vivado simulator (local/xsim.sh).
// It covers bus, clock crossing, run control and both memories once; tests/ goes much deeper.
module tb_smoke;
    logic        clk_main = 0, clk_dut = 0, rst_n = 0;
    logic [31:0] awaddr = 0, wdata = 0, araddr = 0, rdata;
    logic        awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
    logic        awready, wready, bvalid, arready, rvalid;
    logic [1:0]  bresp, rresp;
    int          errors = 0;

    always #2.0 clk_main = ~clk_main;
    always #1.7 clk_dut  = ~clk_dut;

    smoke_top #(.MEAS_LOG2(10)) dut (
        .clk_main(clk_main), .rst_main_n(rst_n), .clk_dut(clk_dut), .rst_dut_n(rst_n),
        .s_awaddr(awaddr), .s_awvalid(awvalid), .s_awready(awready), .s_wdata(wdata), .s_wvalid(wvalid),
        .s_wready(wready), .s_bresp(bresp), .s_bvalid(bvalid), .s_bready(bready), .s_araddr(araddr),
        .s_arvalid(arvalid), .s_arready(arready), .s_rdata(rdata), .s_rresp(rresp), .s_rvalid(rvalid),
        .s_rready(rready));

    task automatic wr(input logic [31:0] a, input logic [31:0] d);
        @(negedge clk_main);
        awaddr = a; wdata = d; awvalid = 1; wvalid = 1; bready = 1;   // both are ready between accesses
        @(negedge clk_main);
        awvalid = 0; wvalid = 0;
        while (!bvalid) @(negedge clk_main);
        @(negedge clk_main);
        bready = 0;
    endtask
    task automatic rd(input logic [31:0] a, output logic [31:0] d);
        @(negedge clk_main);
        araddr = a; arvalid = 1; rready = 1;
        @(negedge clk_main);
        arvalid = 0;
        while (!rvalid) @(negedge clk_main);
        d = rdata;
        @(negedge clk_main);
        rready = 0;
    endtask
    task automatic check(input logic [31:0] a, input logic [31:0] want);
        logic [31:0] got;
        rd(a, got);
        if (got !== want) begin
            errors++;
            $display("FAIL %h: got %h, want %h", a, got, want);
        end
    endtask

    localparam int N = 200;
    logic [31:0] st;
    initial begin
        repeat (20) @(negedge clk_main);
        rst_n = 1;
        repeat (20) @(negedge clk_main);
        check(32'h000, 32'h46563031);
        check(32'h004, 32'h534D4F4B);
        wr(32'h10C, 0);
        for (int i = 0; i < N; i++) wr(32'h2000 + 4*i, i * 32'h01234567);
        wr(32'h1000, 32'd77);
        wr(32'h1004, 32'hFFFF_0001);
        wr(32'h1008, N);
        wr(32'h108, 32'd10000);
        wr(32'h100, 1);
        st = 1;
        while (st[0]) rd(32'h104, st);
        if (st !== 32'd2) begin errors++; $display("FAIL status %h", st); end
        for (int i = 0; i < N; i++) check(32'h4000 + 4*i, i * 32'h01234567 * 32'd77 + 32'hFFFF_0001);
        check(32'h110, N + 5);
        check(32'h200, N);
        check(32'h1010, N);
        check(32'h01C, 0);
        if (errors == 0) $display("tb_smoke: PASS"); else $display("tb_smoke: %0d errors", errors);
        $finish;
    end
    initial begin
        #1000000;
        $display("tb_smoke: FAIL, no end");
        $finish;
    end
endmodule

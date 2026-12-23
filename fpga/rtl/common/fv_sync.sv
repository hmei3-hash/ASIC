`timescale 1ns/1ps
// Two-flop synchronizer for one level signal. The timing constraints find it by module name.
module fv_sync (
    input  logic clk,
    input  logic d,
    output logic q
);
    (* ASYNC_REG = "TRUE" *) logic s0, s1;
    always_ff @(posedge clk) begin
        s0 <= d;
        s1 <= s0;
    end
    assign q = s1;
endmodule

// Active-low reset: asserts at once, releases synchronously to clk.
module fv_rst_sync (
    input  logic clk,
    input  logic arst_n,
    output logic rst_n
);
    (* ASYNC_REG = "TRUE" *) logic r0, r1;
    always_ff @(posedge clk or negedge arst_n) begin
        if (!arst_n) begin
            r0 <= 1'b0;
            r1 <= 1'b0;
        end else begin
            r0 <= 1'b1;
            r1 <= r0;
        end
    end
    assign rst_n = r1;
endmodule

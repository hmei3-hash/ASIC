`timescale 1ns/1ps
// ============================================================================
// AXI-Lite slave (clk_main) in front of a register bus that lives in clk_dut.
//
// Addresses below 0x100 are answered in clk_main, so the host can identify the
// design and measure clk_dut even when clk_dut is stopped. All others cross to
// clk_dut with a four-phase handshake: req and ack are levels, the payload is
// stable while its level is high, so only req and ack need synchronizers.
//
// The AWS shell gives up on an access after 8 us and then blocks the bus, so
// this bridge must always answer first: after TIMEOUT clk_main cycles a read
// returns 0xDEADC10C, a write is dropped, and `timeouts` counts up. A write that
// timed out may still have taken effect.
// One transaction at a time. wstrb is ignored: every access is 32 bits.
// ============================================================================
module fv_axil_bridge #(
    parameter int TIMEOUT = 1000          // clk_main cycles; 4 us at 250 MHz
) (
    input  logic        clk,
    input  logic        rst_n,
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
    // registers in clk_main, address bits [7:2]; data is valid in the cycle of the address
    output logic        loc_we,
    output logic [5:0]  loc_addr,
    output logic [31:0] loc_wdata,
    input  logic [31:0] loc_rdata,
    // handshake to clk_dut
    output logic        x_req,
    output logic        x_we,
    output logic [31:0] x_addr,
    output logic [31:0] x_wdata,
    input  logic        x_ack,            // from clk_dut, synchronized here
    input  logic [31:0] x_rdata,          // stable while x_ack is high
    input  logic        timeouts_clr,
    output logic [15:0] timeouts
);
    typedef enum logic [2:0] {S_IDLE, S_LOCAL, S_CLEAR, S_WAIT, S_RESP} state_t;
    state_t      st;
    logic        aw_v, w_v, ar_v, we, ack_s;
    logic [31:0] aw_q, w_q, ar_q, addr, wdata;
    logic [15:0] tmr;

    fv_sync u_ack (.clk(clk), .d(x_ack), .q(ack_s));

    assign s_awready = ~aw_v;
    assign s_wready  = ~w_v;
    assign s_arready = ~ar_v;
    assign s_bresp   = 2'b00;
    assign s_rresp   = 2'b00;
    assign loc_addr  = addr[7:2];
    assign loc_wdata = wdata;
    assign loc_we    = (st == S_LOCAL) & we;
    assign x_we      = we;
    assign x_addr    = addr;
    assign x_wdata   = wdata;

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            st       <= S_IDLE;
            aw_v     <= 1'b0;
            w_v      <= 1'b0;
            ar_v     <= 1'b0;
            we       <= 1'b0;
            x_req    <= 1'b0;
            s_bvalid <= 1'b0;
            s_rvalid <= 1'b0;
            timeouts <= '0;
            tmr      <= '0;
        end else begin
            if (s_awvalid & s_awready) begin aw_v <= 1'b1; aw_q <= s_awaddr; end
            if (s_wvalid  & s_wready)  begin w_v  <= 1'b1; w_q  <= s_wdata;  end
            if (s_arvalid & s_arready) begin ar_v <= 1'b1; ar_q <= s_araddr; end
            if (timeouts_clr) timeouts <= '0;
            tmr <= tmr + 16'd1;
            case (st)
                S_IDLE: begin
                    tmr <= '0;
                    if (aw_v & w_v) begin
                        we    <= 1'b1;
                        addr  <= aw_q;
                        wdata <= w_q;
                        st    <= (aw_q[31:8] == '0) ? S_LOCAL : S_CLEAR;
                    end else if (ar_v) begin
                        we    <= 1'b0;
                        addr  <= ar_q;
                        st    <= (ar_q[31:8] == '0) ? S_LOCAL : S_CLEAR;
                    end
                end
                S_LOCAL: begin
                    s_rdata <= loc_rdata;
                    st      <= S_RESP;
                    if (we) s_bvalid <= 1'b1; else s_rvalid <= 1'b1;
                end
                S_CLEAR:                               // the ack of the access before must be gone
                    if (!ack_s) begin
                        x_req <= 1'b1;
                        st    <= S_WAIT;
                    end
                S_WAIT:
                    if (ack_s) begin
                        x_req   <= 1'b0;
                        s_rdata <= x_rdata;
                        st      <= S_RESP;
                        if (we) s_bvalid <= 1'b1; else s_rvalid <= 1'b1;
                    end
                default:                               // S_RESP
                    if ((s_bvalid & s_bready) | (s_rvalid & s_rready)) begin
                        s_bvalid <= 1'b0;
                        s_rvalid <= 1'b0;
                        if (we) begin aw_v <= 1'b0; w_v <= 1'b0; end
                        else    ar_v <= 1'b0;
                        st <= S_IDLE;
                    end
            endcase
            if ((st == S_CLEAR || (st == S_WAIT && !ack_s)) && tmr >= 16'(TIMEOUT)) begin
                x_req    <= 1'b0;
                s_rdata  <= 32'hDEADC10C;
                timeouts <= timeouts + 16'd1;
                st       <= S_RESP;
                if (we) s_bvalid <= 1'b1; else s_rvalid <= 1'b1;
            end
        end
    end
endmodule

// clk_dut side: turns the handshake into one-cycle requests on a register bus.
// bus_req is one cycle long; the target answers with a one-cycle bus_ack, in the same cycle or up
// to WAIT_MAX cycles later. With no answer the access ends with 0xDEADBACC.
module fv_bus_master #(
    parameter int WAIT_MAX = 64
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        x_req,            // from clk_main, synchronized here
    input  logic        x_we,
    input  logic [31:0] x_addr,
    input  logic [31:0] x_wdata,
    output logic        x_ack,
    output logic [31:0] x_rdata,
    output logic        bus_req,
    output logic        bus_we,
    output logic [31:0] bus_addr,
    output logic [31:0] bus_wdata,
    input  logic        bus_ack,
    input  logic [31:0] bus_rdata
);
    logic       req_s, busy;
    logic [7:0] cnt;

    fv_sync u_req (.clk(clk), .d(x_req), .q(req_s));

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            bus_req <= 1'b0;
            busy    <= 1'b0;
            x_ack   <= 1'b0;
            cnt     <= '0;
        end else begin
            bus_req <= 1'b0;
            if (!busy) begin
                if (!req_s) x_ack <= 1'b0;
                else if (!x_ack) begin
                    bus_req   <= 1'b1;
                    busy      <= 1'b1;
                    cnt       <= '0;
                    bus_we    <= x_we;
                    bus_addr  <= x_addr;
                    bus_wdata <= x_wdata;
                end
            end else begin
                cnt <= cnt + 8'd1;
                if (bus_ack || cnt == 8'(WAIT_MAX)) begin
                    x_rdata <= bus_ack ? bus_rdata : 32'hDEADBACC;
                    x_ack   <= 1'b1;
                    busy    <= 1'b0;
                end
            end
        end
    end
endmodule

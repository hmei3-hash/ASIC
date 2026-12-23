`timescale 1ns/1ps
// ============================================================================
// fv_core -- control, status and counters shared by all FPGA validation designs
//
// Register map (byte addresses, 32-bit accesses). docs/interface.md is the contract.
//  clk_main, works while clk_dut is stopped
//   0x000 R  MAGIC 0x46563031 "FV01"      0x004 R  PROJECT_ID     0x008 R  BUILD_ID
//   0x00C RW SCRATCH
//   0x010 W  start clock measurement      R  bit 0 busy
//   0x014 R  clk_dut cycles in the window 0x018 R  window length in clk_main cycles
//   0x01C RW bus accesses that timed out, a write clears it
//  clk_dut
//   0x100 W  [0] start  [1] stop  [2] clear counters       (pulses)
//   0x104 R  [0] running [1] done [2] error [3] watchdog expired [4] stopped by the host
//   0x108 RW watchdog limit in cycles, 0 = none
//   0x10C RW [0] hold the DUT in reset (1 after power-up)
//   0x110 R  run cycles, low word (latches the high word)   0x114 R  high word
//   0x118 R  number of event counters
//   0x200 + 8 i  R  event counter i, low word (latches the high word), then high word
//  0x1000 and up: the project's own registers and memories, on the p_* bus
//
// A run: `start` raises dut_run and pulses dut_start in the first running cycle.
// The run ends with dut_done, the watchdog or `stop`. Cycles = clocks with
// dut_run = 1, the one with dut_done included. Event counters add ev_inc only
// while dut_run = 1, so they are frozen when the host reads them.
// ============================================================================
module fv_core #(
    parameter logic [31:0] PROJECT_ID = 32'h0,
    parameter logic [31:0] BUILD_ID   = 32'h0,
    parameter int          NEV        = 4,         // event counters, 1..32
    parameter int          EVW        = 4,         // width of one increment
    parameter int          MEAS_LOG2  = 16,        // clock measurement window: 2**n clk_main cycles
    parameter int          TIMEOUT    = 1000
) (
    input  logic               clk_main,
    input  logic               rst_main_n,         // synchronous to clk_main
    input  logic [31:0]        s_awaddr,
    input  logic               s_awvalid,
    output logic               s_awready,
    input  logic [31:0]        s_wdata,
    input  logic               s_wvalid,
    output logic               s_wready,
    output logic [1:0]         s_bresp,
    output logic               s_bvalid,
    input  logic               s_bready,
    input  logic [31:0]        s_araddr,
    input  logic               s_arvalid,
    output logic               s_arready,
    output logic [31:0]        s_rdata,
    output logic [1:0]         s_rresp,
    output logic               s_rvalid,
    input  logic               s_rready,

    input  logic               clk_dut,
    input  logic               rst_dut_n,          // synchronous to clk_dut
    output logic               dut_rst,            // synchronous, active high
    output logic               dut_start,
    output logic               dut_run,
    input  logic               dut_done,
    input  logic               dut_error,          // sampled with dut_done
    input  logic [NEV*EVW-1:0] ev_inc,
    output logic               p_req,              // one-cycle request
    output logic               p_we,
    output logic [31:0]        p_addr,
    output logic [31:0]        p_wdata,
    input  logic               p_ack,              // one cycle, at most 60 cycles after p_req
    input  logic [31:0]        p_rdata
);
    // ---------------------------------------------------------------- clk_main
    logic        loc_we, x_req, x_we, x_ack;
    logic [5:0]  loc_addr;
    logic [31:0] loc_wdata, loc_rdata, x_addr, x_wdata, x_rdata, scratch;
    logic [15:0] timeouts;

    fv_axil_bridge #(.TIMEOUT(TIMEOUT)) u_axil (
        .clk(clk_main), .rst_n(rst_main_n),
        .s_awaddr(s_awaddr), .s_awvalid(s_awvalid), .s_awready(s_awready),
        .s_wdata(s_wdata), .s_wvalid(s_wvalid), .s_wready(s_wready),
        .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
        .s_araddr(s_araddr), .s_arvalid(s_arvalid), .s_arready(s_arready),
        .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rvalid(s_rvalid), .s_rready(s_rready),
        .loc_we(loc_we), .loc_addr(loc_addr), .loc_wdata(loc_wdata), .loc_rdata(loc_rdata),
        .x_req(x_req), .x_we(x_we), .x_addr(x_addr), .x_wdata(x_wdata),
        .x_ack(x_ack), .x_rdata(x_rdata),
        .timeouts_clr(loc_we && loc_addr == 6'h07), .timeouts(timeouts));

    // Clock measurement. The window level crosses to clk_dut, which counts while it is high; the
    // result is read long after the window has closed. Error: about 1 clk_dut cycle per window.
    logic                 win;
    logic [MEAS_LOG2:0]   win_cnt;
    logic [31:0]          meas_cnt;                // clk_dut, stable while win = 0
    logic [6:0]           settle;
    always_ff @(posedge clk_main) begin
        if (!rst_main_n) begin
            scratch <= '0;
            win     <= 1'b0;
            win_cnt <= '0;
            settle  <= '0;
        end else begin
            if (loc_we && loc_addr == 6'h03) scratch <= loc_wdata;
            if (win) begin
                win_cnt <= win_cnt + 1'b1;
                if (win_cnt == (MEAS_LOG2+1)'((1 << MEAS_LOG2) - 1)) begin
                    win    <= 1'b0;
                    settle <= '1;
                end
            end else if (settle != '0) settle <= settle - 7'd1;
            else if (loc_we && loc_addr == 6'h04) begin
                win     <= 1'b1;
                win_cnt <= '0;
            end
        end
    end
    always_comb begin
        case (loc_addr)
            6'h00:   loc_rdata = 32'h46563031;
            6'h01:   loc_rdata = PROJECT_ID;
            6'h02:   loc_rdata = BUILD_ID;
            6'h03:   loc_rdata = scratch;
            6'h04:   loc_rdata = {31'd0, win | (settle != '0)};
            6'h05:   loc_rdata = meas_cnt;
            6'h06:   loc_rdata = 32'd1 << MEAS_LOG2;
            6'h07:   loc_rdata = {16'd0, timeouts};
            default: loc_rdata = 32'hDEADBEEF;
        endcase
    end

    // ---------------------------------------------------------------- clk_dut
    logic win_s, win_q;
    fv_sync u_win (.clk(clk_dut), .d(win), .q(win_s));
    always_ff @(posedge clk_dut) begin
        win_q <= win_s;
        if (win_s) meas_cnt <= win_q ? meas_cnt + 32'd1 : 32'd1;
    end

    logic        bus_req, bus_we, bus_ack;
    logic [31:0] bus_addr, bus_wdata, bus_rdata;
    fv_bus_master u_bus (
        .clk(clk_dut), .rst_n(rst_dut_n),
        .x_req(x_req), .x_we(x_we), .x_addr(x_addr), .x_wdata(x_wdata), .x_ack(x_ack), .x_rdata(x_rdata),
        .bus_req(bus_req), .bus_we(bus_we), .bus_addr(bus_addr), .bus_wdata(bus_wdata),
        .bus_ack(bus_ack), .bus_rdata(bus_rdata));

    logic is_proj;
    assign is_proj = (bus_addr[31:12] != '0);
    assign p_req   = bus_req & is_proj;
    assign p_we    = bus_we;
    assign p_addr  = bus_addr;
    assign p_wdata = bus_wdata;

    logic        fw_wr, start_q, done, error, expired, stopped, hold;
    logic [31:0] limit;
    logic [47:0] cycles;
    assign fw_wr     = bus_req & bus_we & ~is_proj;
    assign dut_rst   = hold | ~rst_dut_n;
    assign dut_start = start_q;

    always_ff @(posedge clk_dut) begin
        if (!rst_dut_n) begin
            start_q <= 1'b0;
            dut_run <= 1'b0;
            done    <= 1'b0;
            error   <= 1'b0;
            expired <= 1'b0;
            stopped <= 1'b0;
            hold    <= 1'b1;
            limit   <= '0;
            cycles  <= '0;
        end else begin
            start_q <= 1'b0;
            if (dut_run) begin
                cycles <= cycles + 48'd1;
                if (dut_done) begin
                    dut_run <= 1'b0;
                    done    <= 1'b1;
                    error   <= dut_error;
                end else if (limit != '0 && cycles[31:0] == limit - 32'd1) begin
                    dut_run <= 1'b0;
                    expired <= 1'b1;
                end
            end
            if (fw_wr) begin
                case (bus_addr[11:2])
                    10'h040: begin
                        if (bus_wdata[1] & dut_run) begin
                            dut_run <= 1'b0;
                            stopped <= 1'b1;
                        end
                        if (bus_wdata[2] & ~dut_run) cycles <= '0;
                        if (bus_wdata[0] & ~dut_run) begin
                            start_q <= 1'b1;
                            dut_run <= 1'b1;
                            done    <= 1'b0;
                            error   <= 1'b0;
                            expired <= 1'b0;
                            stopped <= 1'b0;
                            cycles  <= '0;
                        end
                    end
                    10'h042: limit <= bus_wdata;
                    10'h043: hold  <= bus_wdata[0];
                    default: ;
                endcase
            end
        end
    end

    // Event counters: 48 bits, one register stage in front so that ev_inc may arrive late.
    logic               run_q, clr;
    logic [NEV*EVW-1:0] ev_q;
    logic [47:0]        ev_cnt [NEV];
    assign clr = fw_wr && bus_addr[11:2] == 10'h040 && !dut_run && (bus_wdata[2] | bus_wdata[0]);
    always_ff @(posedge clk_dut) begin
        run_q <= dut_run & rst_dut_n;
        ev_q  <= ev_inc;
    end
    for (genvar i = 0; i < NEV; i++) begin : g_ev
        always_ff @(posedge clk_dut) begin
            if (!rst_dut_n | clr) ev_cnt[i] <= '0;
            else if (run_q)       ev_cnt[i] <= ev_cnt[i] + 48'(ev_q[i*EVW +: EVW]);
        end
    end

    // Framework reads: one register stage.
    logic        fw_ack;
    logic [31:0] fw_rdata, high;
    logic [47:0] ev_sel;
    always_comb begin
        ev_sel = '0;
        for (int i = 0; i < NEV; i++) if (bus_addr[7:3] == 5'(i)) ev_sel = ev_cnt[i];
    end
    always_ff @(posedge clk_dut) begin
        fw_ack   <= bus_req & ~is_proj & rst_dut_n;
        fw_rdata <= 32'hDEADBEEF;
        if (bus_addr[11:8] == 4'h1) begin
            case (bus_addr[7:2])
                6'h01:   fw_rdata <= {27'd0, stopped, expired, error, done, dut_run};
                6'h02:   fw_rdata <= limit;
                6'h03:   fw_rdata <= {31'd0, hold};
                6'h04:   fw_rdata <= cycles[31:0];
                6'h05:   fw_rdata <= high;
                6'h06:   fw_rdata <= 32'(NEV);
                default: ;
            endcase
            if (bus_req & ~bus_we && bus_addr[7:2] == 6'h04) high <= {16'd0, cycles[47:32]};
        end else if (bus_addr[11:8] == 4'h2 && 32'(bus_addr[7:3]) < NEV) begin
            fw_rdata <= bus_addr[2] ? high : ev_sel[31:0];
            if (bus_req & ~bus_we & ~bus_addr[2]) high <= {16'd0, ev_sel[47:32]};
        end
    end
    assign bus_ack   = fw_ack | p_ack;
    assign bus_rdata = p_ack ? p_rdata : fw_rdata;
endmodule

// Two-clock simulation server for any design with the standard port list (see docs/interface.md).
//
// Reads commands on stdin, so the Python tests drive the simulated design exactly as they drive
// the FPGA. One command per line, numbers in hex except the clock period:
//   R addr         read, prints the data
//   W addr data    write, prints nothing
//   C ps           clk_dut period in ps, 0 stops the clock
//   Z              pulse both resets
//   I n            let n clk_main cycles pass
//   S              prints "ok" when everything before it is done
//   T              prints elapsed clk_main cycles
// Handshake timing on AXI-Lite and jitter on clk_dut are random (seed in argv[1]). The server checks
// that the slave holds valid and data until ready, and exits with an error if not.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <random>
#include "Vtop.h"
#include "verilated.h"

static Vtop* top;
static uint64_t t_main, t_dut, main_cycles;
static const uint64_t MAIN_PS = 4000;  // clk_main_a0 is 250 MHz on F2
static uint64_t dut_ps = 8000;
static std::mt19937_64 rng;

static uint64_t rnd(uint64_t n) { return rng() % n; }

static void die(const char* what) {
    fprintf(stderr, "sim: %s at clk_main cycle %llu\n", what, (unsigned long long)main_cycles);
    exit(2);
}

// Runs to just after the next rising edge of clk_main, with clk_dut edges in between.
static void tick() {
    for (int rises = 0; !rises;) {
        bool do_main = !dut_ps || t_main <= t_dut;
        if (do_main) {
            top->clk_main ^= 1;
            t_main += MAIN_PS / 2;
            rises = top->clk_main;
        } else {
            top->clk_dut ^= 1;
            uint64_t half = dut_ps / 2;
            t_dut += half - half / 20 + rnd(half / 10 + 1);
        }
        top->eval();
    }
    main_cycles++;
}

static uint32_t read32(uint32_t addr) {
    for (int i = rnd(3); i > 0; i--) tick();
    top->s_araddr = addr;
    top->s_arvalid = 1;
    top->eval();
    for (int i = 0; !top->s_arready; i++) { if (i > 5000) die("AR hang"); tick(); }
    tick();
    top->s_arvalid = 0;
    top->s_araddr = rng();
    top->eval();
    for (int i = 0; !top->s_rvalid; i++) { if (i > 5000) die("R hang"); tick(); }
    uint32_t d = top->s_rdata;
    for (int i = rnd(4); i > 0; i--) {
        tick();
        if (!top->s_rvalid || top->s_rdata != d) die("R not held");
    }
    top->s_rready = 1;
    top->eval();
    tick();
    top->s_rready = 0;
    top->eval();
    if (top->s_rvalid) die("extra R");
    return d;
}

static void write32(uint32_t addr, uint32_t data) {
    int aw_at = rnd(4), w_at = rnd(4), aw = 0, w = 0;
    for (int i = 0; !(aw && w); i++) {
        if (i > 5000) die("AW/W hang");
        bool av = !aw && i >= aw_at, wv = !w && i >= w_at;
        top->s_awvalid = av;
        top->s_awaddr = av ? addr : (uint32_t)rng();
        top->s_wvalid = wv;
        top->s_wdata = wv ? data : (uint32_t)rng();
        top->eval();
        bool ag = av && top->s_awready, wg = wv && top->s_wready;
        tick();
        aw |= ag;
        w |= wg;
    }
    top->s_awvalid = top->s_wvalid = 0;
    top->eval();
    for (int i = 0; !top->s_bvalid; i++) { if (i > 5000) die("B hang"); tick(); }
    for (int i = rnd(4); i > 0; i--) { tick(); if (!top->s_bvalid) die("B not held"); }
    top->s_bready = 1;
    top->eval();
    tick();
    top->s_bready = 0;
    top->eval();
    if (top->s_bvalid) die("extra B");
}

static void reset() {
    top->rst_main_n = 0;
    top->rst_dut_n = 0;
    top->eval();
    for (int i = 0; i < 64; i++) tick();
    top->rst_main_n = 1;
    top->rst_dut_n = 1;
    top->eval();
    for (int i = 0; i < 16; i++) tick();
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    rng.seed(argc > 1 ? strtoull(argv[1], nullptr, 0) : 1);
    Verilated::randReset(2);  // start registers at random values, so that a missing reset shows
    Verilated::randSeed(argc > 1 ? atoi(argv[1]) + 1 : 1);
    top = new Vtop;
    top->clk_main = top->clk_dut = 0;
    top->s_awvalid = top->s_wvalid = top->s_arvalid = top->s_bready = top->s_rready = 0;
    top->eval();
    reset();
    char line[128];
    while (fgets(line, sizeof line, stdin)) {
        unsigned a = 0, d = 0;
        unsigned long long n = 0;
        switch (line[0]) {
            case 'R': sscanf(line + 1, "%x", &a); printf("%08x\n", read32(a)); fflush(stdout); break;
            case 'W': sscanf(line + 1, "%x %x", &a, &d); write32(a, d); break;
            case 'C': sscanf(line + 1, "%llu", &n); dut_ps = n; t_dut = t_main + rnd(4000); break;
            case 'Z': reset(); break;
            case 'I': sscanf(line + 1, "%llx", &n); while (n--) tick(); break;
            case 'S': puts("ok"); fflush(stdout); break;
            case 'T': printf("%llu\n", (unsigned long long)main_cycles); fflush(stdout); break;
            default: break;
        }
    }
    top->final();
    delete top;
    return 0;
}

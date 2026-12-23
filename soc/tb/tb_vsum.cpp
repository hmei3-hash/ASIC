// Drives kva_vsum from a vector file (see gen_vsum.py) and compares every output bit.
//   tb_vsum FILE STALL_PERCENT
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

#include "Vkva_vsum.h"
#include "verilated.h"

using Words = std::vector<uint32_t>;

static Words parse(const std::string& h, int bits) {
  Words w((bits + 31) / 32, 0);
  for (size_t i = 0; i < h.size(); i++)
    w.at(i / 8) |= uint32_t(std::stoul(h.substr(h.size() - 1 - i, 1), nullptr, 16)) << (i % 8 * 4);
  return w;
}

int main(int argc, char** argv) {
  if (argc < 3) return 2;
  std::ifstream f(argv[1]);
  int stall = std::atoi(argv[2]);
  std::mt19937 rng(1);
  auto go = [&] { return int(rng() % 100) >= stall; };
  Vkva_vsum t;
  long cycle = 0, in = 0, beats = 0;
  int bad = 0;
  auto tick = [&] { t.clk = 1; t.eval(); t.clk = 0; t.eval(); cycle++; };
  auto settle = [&] {
    t.eval();
    for (int i = 0; t.busy; i++) {
      if (i > 20) { std::printf("busy does not fall\n"); std::exit(1); }
      tick();
    }
  };

  t.rst_n = 0; t.clk = 0; t.eval(); tick(); t.rst_n = 1;
  for (std::string line; std::getline(f, line);) {
    std::istringstream s(line);
    std::string k, a, b, c, d, e;
    s >> k >> a >> b;
    if (k == "S") {
      settle();
      t.eref = std::stoul(a, nullptr, 16);
      t.clear = b == "1";
      tick();
      t.clear = 0;
    } else if (k == "B") {
      s >> c >> d >> e;
      while (!go()) tick();
      Words codes = parse(d, 512);
      for (int i = 0; i < 16; i++) t.in_codes[i] = codes[i];
      t.in_half = a == "1";
      t.in_header = std::stoul(b, nullptr, 16);
      t.in_live = std::stoull(c, nullptr, 16);
      t.in_weight = std::stoull(e, nullptr, 16);
      t.in_valid = 1;
      tick();
      t.in_valid = 0;
      in++;
    } else if (k == "R") {
      settle();
      t.headroom = std::stoul(b);
      s >> b;
      t.rd_row = std::stoul(a);
      t.rd_valid = 1;
      t.eval();
      for (int i = 0; !t.rd_ready; i++) {
        if (i > 20) { std::printf("read-out does not finish\n"); return 1; }
        tick();
      }
      tick();
      t.rd_valid = 0;
      t.rd_row = rng() & 3;  // only sampled with rd_valid
      for (int n = 0, wait = 0; n < 2; wait++) {
        if (wait > 5000) { std::printf("no output\n"); return 1; }
        t.out_ready = go();
        t.eval();
        if (t.out_valid && t.out_ready) {
          s >> c;
          Words want = parse(c, 1152);
          bool same = (t.out_exp & 4095) == int(std::stoul(b, nullptr, 16));
          for (int i = 0; i < 36; i++) same &= t.out_data[i] == want[i];
          if (!same && bad++ < 5) std::printf("mismatch, beat %d, cycle %ld\n", n, cycle);
          n++;
          beats++;
        }
        tick();
      }
      t.out_ready = 0;
      t.eval();
      if (t.out_valid) { std::printf("extra beat\n"); bad++; }
    } else {
      return 2;
    }
  }
  std::printf("%s: %ld input beats, %ld output beats, %ld cycles, %d mismatches\n", bad || !beats ? "FAIL" : "ok",
              in, beats, cycle, bad);
  return bad || !beats;
}

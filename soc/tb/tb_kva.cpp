// Drives kva_top from a vector file (see gen_vectors.py) and compares every output bit.
//   tb_kva FILE STALL_PERCENT
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <fstream>
#include <iostream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

#include "Vkva_top.h"
#include "verilated.h"

using Words = std::vector<uint32_t>;

static Words parse(const std::string& h, int bits) {
  Words w((bits + 31) / 32, 0);
  for (size_t i = 0; i < h.size(); i++) {
    int pos = h.size() - 1 - i;
    uint32_t d = std::stoul(std::string(1, h[pos]), nullptr, 16);
    w.at(i / 8) |= d << (i % 8 * 4);
  }
  return w;
}

template <class T> static void put(T& port, const Words& w) {
  for (size_t i = 0; i < w.size(); i++) port[i] = w[i];
}
template <class T> static Words get(const T& port, int n) {
  Words w(n);
  for (int i = 0; i < n; i++) w[i] = port[i];
  return w;
}

struct Block { uint32_t header, mode; Words codes; uint64_t weight; };
struct Cmd { int op = 0, query = 0, blocks = 0, eref = 0, clear = 0; Words signs; };

int main(int argc, char** argv) {
  if (argc < 3) return 2;
  std::ifstream f(argv[1]);
  int stall = std::atoi(argv[2]);
  std::mt19937 rng(1);
  auto go = [&] { return int(rng() % 100) >= stall; };

  std::deque<Cmd> cmds;
  std::deque<Words> q, want_score, want_out;
  std::deque<Block> blk;
  Words signs(4, 0);
  for (std::string line; std::getline(f, line);) {
    std::istringstream s(line);
    std::string k, a, b, c, d;
    s >> k;
    Cmd m;
    m.signs = signs;
    if (k == "S") { s >> a; signs = parse(a, 128); }
    else if (k == "L") { s >> m.query; cmds.push_back(m); while (s >> a) q.push_back(parse(a, 512)); }
    else if (k == "K") { s >> std::hex >> m.blocks; m.op = 1; cmds.push_back(m); }
    else if (k == "B") { s >> a >> b >> c; blk.push_back({parse(a, 16)[0], parse(b, 3)[0], parse(c, 512), 0}); }
    else if (k == "E") { s >> a; want_score.push_back(parse(a, 128)); }
    else if (k == "A") { s >> std::hex >> m.blocks >> m.eref >> m.clear; m.op = 2; cmds.push_back(m); }
    else if (k == "W") {
      s >> a >> b >> c >> d;
      blk.push_back({parse(a, 16)[0], parse(b, 3)[0], parse(c, 512), std::stoull(d, nullptr, 16)});
    }
    else if (k == "D") { s >> m.query >> std::hex >> m.eref; m.op = 3; cmds.push_back(m); while (s >> a) want_out.push_back(parse(a, 512)); }
    else { std::cerr << "bad line\n"; return 2; }
  }
  size_t scores = want_score.size(), outs = want_out.size(), blocks = blk.size();

  Vkva_top t;
  long cycle = 0, idle = 0;
  int hold = 0;  // now and then the score port stays blocked for a long time
  int bad = 0;
  t.rst_n = 0; t.clk = 0; t.eval(); t.clk = 1; t.eval(); t.clk = 0; t.rst_n = 1; t.eval();
  bool vq = false, vb = false, vw = false, vc = false;
  while (!cmds.empty() || !t.cmd_ready || !want_score.empty() || !want_out.empty()) {
    // Once valid is raised it stays until the transfer.
    vc = vc || (!cmds.empty() && go());
    vq = vq || (!q.empty() && go());
    vb = vb || (!blk.empty() && go());
    vw = vw || (!blk.empty() && go());
    t.cmd_valid = vc; t.q_valid = vq; t.blk_valid = vb; t.w_valid = vw;
    if (vc) {
      const Cmd& c = cmds.front();
      // Signs are static while a command runs.
      if (t.cmd_ready) put(t.signs, c.signs);
      t.cmd_op = c.op; t.cmd_query = c.query; t.cmd_blocks = c.blocks; t.cmd_eref = c.eref; t.cmd_clear = c.clear;
    }
    if (vq) put(t.q_data, q.front());
    if (vb) { t.blk_header = blk.front().header; t.blk_mode = blk.front().mode & 3; put(t.blk_codes, blk.front().codes); }
    if (!blk.empty()) t.w_data = blk.front().weight;
    if (hold) hold--;
    else if (stall && rng() % 100 == 0) hold = 60;
    t.score_ready = !hold && go(); t.out_ready = go();
    t.eval();
    bool moved = false;
    bool fc = vc && t.cmd_ready, fq = vq && t.q_ready, fb = vb && t.blk_ready, fw = vw && t.w_ready;
    if (t.score_valid && t.score_ready) {
      moved = true;
      if (want_score.empty() || get(t.score_data, 4) != want_score.front()) {
        if (bad++ < 5) std::printf("score mismatch, %zu left, cycle %ld\n", want_score.size(), cycle);
      }
      if (!want_score.empty()) want_score.pop_front();
    }
    if (t.out_valid && t.out_ready) {
      moved = true;
      if (want_out.empty() || get(t.out_data, 16) != want_out.front()) {
        if (bad++ < 5) std::printf("output mismatch, %zu left, cycle %ld\n", want_out.size(), cycle);
      }
      if (!want_out.empty()) want_out.pop_front();
    }
    t.clk = 1; t.eval(); t.clk = 0; t.eval();
    if (fc) { cmds.pop_front(); vc = false; }
    if (fq) { q.pop_front(); vq = false; }
    if (fb) { blk.pop_front(); vb = false; vw = false; }
    (void)fw;
    idle = moved || fc || fq || fb ? 0 : idle + 1;
    cycle++;
    if (idle > 2000) { std::printf("deadlock at cycle %ld\n", cycle); return 1; }
  }
  if (!q.empty() || !blk.empty()) { std::printf("input left over\n"); return 1; }
  std::printf("%s: %zu blocks, %zu score beats, %zu output beats, %ld cycles, %d mismatches\n",
              bad ? "FAIL" : "ok", blocks, scores, outs, cycle, bad);
  return bad != 0;
}

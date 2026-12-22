// Drives tb_kva_kvc with the vectors of gen_attention.py.   tb_kva_kvc FILE STALL_PERCENT
#include <cstdio>
#include <deque>
#include <fstream>
#include <random>
#include <sstream>
#include <string>
#include <vector>

#include "Vtb_kva_kvc.h"
#include "verilated.h"

using Words = std::vector<uint32_t>;
static Words parse(const std::string& h) {
  Words w((h.size() + 7) / 8, 0);
  for (size_t i = 0; i < h.size(); i++)
    w[i / 8] |= uint32_t(std::stoul(h.substr(h.size() - 1 - i, 1), nullptr, 16)) << (i % 8 * 4);
  return w;
}
template <class T> static void put(T& p, const Words& w) { for (size_t i = 0; i < w.size(); i++) p[i] = w[i]; }
template <class T> static bool same(const T& p, const Words& w) {
  for (size_t i = 0; i < w.size(); i++) if (p[i] != w[i]) return false;
  return true;
}
struct Cmd { int op = 0, query = 0, blocks = 0, eref = 0; };
struct Read { int mode, offset, blocks; };

int main(int argc, char** argv) {
  if (argc < 3) return 2;
  std::ifstream f(argv[1]);
  int stall = std::stoi(argv[2]);
  std::mt19937 rng(7);
  auto go = [&] { return int(rng() % 100) >= stall; };
  std::deque<Cmd> cmds;
  std::deque<Read> reads;
  std::deque<Words> mem, q, want_score, want_out;
  std::deque<uint64_t> weights;
  Vtb_kva_kvc t;
  long blocks = 0;
  for (std::string line, k, a; std::getline(f, line);) {
    std::istringstream s(line);
    Cmd c;
    s >> k;
    if (k == "S") { s >> a; put(t.signs, parse(a)); }
    else if (k == "L") { s >> c.query; cmds.push_back(c); while (s >> a) q.push_back(parse(a)); }
    else if (k == "K" || k == "A") {
      Read r;
      s >> std::hex >> c.blocks >> std::dec >> r.mode >> r.offset;
      if (k == "A") s >> std::hex >> c.eref;
      c.op = k == "K" ? 1 : 2;
      r.blocks = c.blocks;
      blocks += c.blocks;
      cmds.push_back(c); reads.push_back(r);
      while (s >> a) mem.push_back(parse(a));
    }
    else if (k == "E") { s >> a; want_score.push_back(parse(a)); }
    else if (k == "W") { s >> a; weights.push_back(std::stoull(a, nullptr, 16)); }
    else if (k == "D") { s >> c.query >> std::hex >> c.eref; c.op = 3; cmds.push_back(c); while (s >> a) want_out.push_back(parse(a)); }
  }
  size_t outs = want_out.size();
  t.rst_n = 0; t.clk = 0; t.eval(); t.clk = 1; t.eval(); t.clk = 0; t.rst_n = 1; t.eval();
  long cycle = 0, bad = 0, limit = 200000;
  bool vc = false, vr = false, vm = false, vq = false, vw = false;
  while (!want_out.empty() || !want_score.empty()) {
    vc = vc || (!cmds.empty() && go()); vr = vr || (!reads.empty() && go()); vm = vm || (!mem.empty() && go());
    vq = vq || (!q.empty() && go()); vw = vw || (!weights.empty() && go());
    t.cmd_valid = vc; t.rd_valid = vr; t.mem_valid = vm; t.q_valid = vq; t.w_valid = vw;
    if (vc) { auto& c = cmds.front(); t.cmd_op = c.op; t.cmd_query = c.query; t.cmd_blocks = c.blocks; t.cmd_eref = c.eref; t.cmd_clear = 1; }
    if (vr) { auto& r = reads.front(); t.rd_mode = r.mode; t.rd_offset = r.offset; t.rd_blocks = r.blocks; }
    if (vm) put(t.mem_data, mem.front());
    if (vq) put(t.q_data, q.front());
    if (vw) t.w_data = weights.front();
    t.score_ready = go(); t.out_ready = go();
    t.eval();
    bool fc = vc && t.cmd_ready, fr = vr && t.rd_ready, fm = vm && t.mem_ready, fq = vq && t.q_ready, fw = vw && t.w_ready;
    if (t.score_valid && t.score_ready) {
      bad += want_score.empty() || !same(t.score_data, want_score.front());
      if (!want_score.empty()) want_score.pop_front();
    }
    if (t.out_valid && t.out_ready) {
      bad += want_out.empty() || !same(t.out_data, want_out.front());
      if (!want_out.empty()) want_out.pop_front();
    }
    t.clk = 1; t.eval(); t.clk = 0; t.eval();
    if (fc) { cmds.pop_front(); vc = false; }
    if (fr) { reads.pop_front(); vr = false; }
    if (fm) { mem.pop_front(); vm = false; }
    if (fq) { q.pop_front(); vq = false; }
    if (fw) { weights.pop_front(); vw = false; }
    if (++cycle > limit) { std::printf("FAIL: deadlock\n"); return 1; }
  }
  std::printf("%s: %ld blocks from packed memory, %zu output beats, %ld cycles, %ld mismatches\n", bad ? "FAIL" : "ok", blocks, outs, cycle, bad);
  return bad != 0;
}

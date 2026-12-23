// Self-checking test of kvt_top against vectors from gen_tile.py. K runs and V sums are read at the
// same time through one shared memory port. With WRITES 1 the unit first compresses the raw blocks:
// a run is read back from the words that the unit itself wrote, as soon as they are complete, while
// later runs are still being written, and vc_eref comes from the wh port.
// usage: tb_tile VECTORS SEED STALL_PERCENT MEMORY_BYTES_PER_CYCLE WRITES
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <random>
#include <vector>

#include "Vkvt_top.h"
#include "verilated.h"

using std::vector;
struct KRun { uint32_t h[4]; vector<uint8_t> mem; vector<uint16_t> raw, dec; uint32_t off; };          // mat, blocks, pos, bytes
struct VRun { uint32_t h[6]; vector<uint8_t> mem; vector<uint16_t> raw, w, want; uint32_t off; };  // mat, blocks, bytes, eref, wexp, eref - largest exponent

static FILE* file;
template <class T> static void get(T* p, size_t n) {
  if (fread(p, sizeof(T), n, file) != n) { fprintf(stderr, "short vector file\n"); exit(2); }
}
template <class T> static void get(vector<T>& v, size_t n) { v.resize(n); get(v.data(), n); }

int main(int argc, char** argv) {
  if (argc != 6 || !(file = fopen(argv[1], "rb"))) { fprintf(stderr, "bad arguments\n"); return 2; }
  std::mt19937 rng(atoi(argv[2]));
  const unsigned stall = atoi(argv[3]);
  const double rate = atof(argv[4]) / 64;
  const bool writing = atoi(argv[5]);
  auto go = [&] { return rng() % 100 >= stall; };
  uint32_t hdr[4];
  get(hdr, 4);
  struct Load { uint32_t kind, mat, word; uint8_t data[64]; };
  vector<Load> loads;
  get(loads, hdr[1]);
  vector<KRun> ks(hdr[2]);
  vector<VRun> vs(hdr[3]);
  size_t blocks = 0;
  for (auto& r : ks) { get(r.h, 4); get(r.mem, r.h[3]); get(r.raw, r.h[1] * 128); get(r.dec, r.h[1] * 128); r.off = rng() % 64; blocks += r.h[1]; }
  for (auto& r : vs) { get(r.h, 6); get(r.mem, r.h[2]); get(r.raw, r.h[1] * 128); get(r.w, r.h[1] * 4); get(r.want, 512); r.off = rng() % 64; }
  fclose(file);

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vkvt_top>(ctx.get());
  Vkvt_top& d = *dut;
  auto tick = [&] { d.clk = 0; d.eval(); d.clk = 1; d.eval(); };
  d.rst_n = 0;
  for (int i = 0; i < 4; i++) tick();
  d.rst_n = 1;
  d.cfg_head64 = hdr[0];
  d.bt_we = 1;
  for (auto& l : loads) {
    d.bt_kind = l.kind; d.bt_mat = l.mat; d.bt_word = l.word;
    memcpy(d.bt_data.data(), l.data, 64);
    tick();
  }
  d.bt_we = 0;

  int errors = 0;
  auto fail = [&](const char* what, size_t a, size_t b) { if (errors++ < 10) printf("MISMATCH %s: run %zu, item %zu\n", what, a, b); };
  // Runs are written in the order K0, V0, K1, V1, ...
  struct Run { uint32_t mat, n, pos, off; bool k; vector<uint16_t>* raw; vector<uint8_t>* mem; };
  vector<Run> all;
  for (size_t i = 0; i < std::max(ks.size(), vs.size()); i++) {
    if (i < ks.size()) all.push_back({ks[i].h[0], ks[i].h[1], ks[i].h[2], ks[i].off, true, &ks[i].raw, &ks[i].mem});
    if (i < vs.size()) all.push_back({vs[i].h[0], vs[i].h[1], 0, vs[i].off, false, &vs[i].raw, &vs[i].mem});
  }
  vector<vector<uint8_t>> stored(all.size());
  vector<uint32_t> top(all.size(), 0);
  auto word = [&](const vector<uint8_t>& mem, uint32_t off, size_t i, void* out) {
    uint8_t w[64];
    for (size_t k = 0; k < 64; k++) {
      size_t at = i * 64 + k;
      w[k] = at >= off && at - off < mem.size() ? mem[at - off] : rng();   // junk around the run
    }
    memcpy(out, w, 64);
    return (i + 1) * 64 >= off + mem.size();
  };

  size_t kc = 0, kr = 0, ki = 0, kb = 0, kd = 0;        // K: command, memory run and word, output run and block
  size_t vc = 0, vr = 0, vi = 0, ar = 0, ai = 0, vb = 0, vq = 0;
  size_t wc = 0, wr = 0, wi = 0, wo = 0, wh = 0, whi = 0;   // writes: command, raw run and block, runs stored, headers
  // How many K and V runs may be read
  auto k_there = [&] { return writing ? (wo + 1) / 2 : ks.size(); };
  auto v_there = [&] { return writing ? wo / 2 : vs.size(); };
  uint64_t cyc = 0, idle = 0, busy_words = 0, ac_blocks = 0, end_k = 0, end_v = 0;
  double credit = 0;
  bool turn = false;
  while (kb < ks.size() || vb < vs.size() || (writing && wo < all.size())) {
    d.clk = 0;
    if (!d.rc_valid && kc < k_there() && go()) {
      const KRun& r = ks[kc];
      d.rc_valid = 1; d.rc_offset = r.off; d.rc_base = r.h[0]; d.rc_first = 0; d.rc_len = 1;
      d.rc_blocks = r.h[1]; d.rc_rot = 1; d.rc_pos = r.h[2];
    }
    if (!d.vc_valid && vc < v_there() && go()) {
      const VRun& r = vs[vc];
      d.vc_valid = 1; d.vc_offset = r.off; d.vc_mat = r.h[0]; d.vc_blocks = r.h[1]; d.vc_eref = writing ? top[2 * vc + 1] + r.h[5] : r.h[3]; d.vc_wexp = r.h[4];
    }
    // One word per cycle at most, from the shared port, to whichever stream has room
    credit = std::min(credit + rate, 4.0);
    for (int n = 0; n < 2 && credit >= 1; n++) {
      turn = !turn;
      if (turn ? (!d.mr_valid && kr < k_there() && go()) : (!d.vr_valid && vr < v_there() && go())) {
        if (turn) { d.mr_valid = 1; d.mr_last = word(ks[kr].mem, ks[kr].off, ki, d.mr_data.data()); }
        else { d.vr_valid = 1; d.vr_last = word(vs[vr].mem, vs[vr].off, vi, d.vr_data.data()); }
        credit -= 1;
        busy_words++;
        if (rate <= 1) break;
      }
    }
    if (!d.aw_valid && ar < vs.size() && go()) { d.aw_valid = 1; memcpy(&d.aw_data, &vs[ar].w[ai * 4], 8); }
    if (writing && !d.wc_valid && wc < all.size() && go()) {
      const Run& r = all[wc];
      d.wc_valid = 1; d.wc_offset = r.off; d.wc_base = r.mat; d.wc_first = 0; d.wc_len = 1;
      d.wc_blocks = r.n; d.wc_rot = r.k; d.wc_pos = r.pos;
      for (int i = 0; i < 16; i++) d.wc_head[i] = rng();
    }
    if (writing && !d.wr_valid && wr < all.size() && go()) { d.wr_valid = 1; memcpy(d.wr_data.data(), &(*all[wr].raw)[wi * 128], 256); }
    d.rd_ready = go(); d.mw_ready = go();
    d.eval();

    bool f_rc = d.rc_valid && d.rc_ready, f_vc = d.vc_valid && d.vc_ready, f_mr = d.mr_valid && d.mr_ready;
    bool f_vr = d.vr_valid && d.vr_ready, f_aw = d.aw_valid && d.aw_ready, f_rd = d.rd_valid && d.rd_ready;
    bool f_wc = d.wc_valid && d.wc_ready, f_wr = d.wr_valid && d.wr_ready, f_mw = d.mw_valid && d.mw_ready;
    if (f_rd && d.rd_sum) {
      if (vb >= vs.size()) fail("extra sum", vb, vq);
      else {
        if (memcmp(d.rd_data.data(), &vs[vb].want[vq * 128], 256)) fail("sum", vb, vq);
        if (d.rd_last != (vq == 3)) fail("last flag of a sum", vb, vq);
        if (++vq == 4) { vq = 0; vb++; end_v = cyc; }
      }
    } else if (f_rd) {
      if (kb >= ks.size()) fail("extra K block", kb, kd);
      else {
        if (memcmp(d.rd_data.data(), &ks[kb].dec[kd * 128], 256)) fail("K block", kb, kd);
        if (d.rd_last != (kd + 1 == ks[kb].h[1])) fail("last flag of K", kb, kd);
        if (++kd == ks[kb].h[1]) { kd = 0; kb++; end_k = cyc; }
      }
    }
    if (f_mr) { if (d.mr_last) { ki = 0; kr++; } else ki++; }
    if (f_vr) { if (d.vr_last) { vi = 0; vr++; } else vi++; }
    if (f_aw && ++ai == vs[ar].h[1]) { ai = 0; ar++; }
    if (f_rc) kc++;
    if (f_vc) vc++;
    if (f_wc) wc++;
    if (f_wr && ++wi == all[wr].n) { wi = 0; wr++; }
    if (d.wh_valid) {
      if (wh >= all.size()) { fail("extra header", wh, 0); break; }
      top[wh] = std::max<uint32_t>(top[wh], d.wh_exp);
      if (d.wh_mat != all[wh].mat) fail("matrix of a header", wh, whi);
      if (++whi == all[wh].n) { whi = 0; wh++; }
    }
    if (f_mw) {
      const uint8_t* p = reinterpret_cast<const uint8_t*>(d.mw_data.data());
      stored[wo].insert(stored[wo].end(), p, p + 64);
      if (d.mw_last) {                                   // from here on the run is what the unit wrote
        const Run& r = all[wo];
        vector<uint8_t> got(stored[wo].begin() + r.off, stored[wo].end());
        if (got.size() < r.mem->size()) { fail("length of a written run", wo, 0); break; }
        got.resize(r.mem->size());
        if (got != *r.mem) fail("written run", wo, 0);
        if (!r.k && top[wo] + vs[wo / 2].h[5] != vs[wo / 2].h[3]) fail("largest exponent", wo, 0);
        *r.mem = got;
        wo++;
      }
    }
    idle = (f_rd || f_mr || f_vr || f_aw || f_wr || f_mw) ? 0 : idle + 1;
    if (idle > 20000) { printf("HANG: %zu K runs, %zu V runs done\n", kb, vb); errors++; break; }
    d.clk = 1;
    d.eval();
    if (f_rc) d.rc_valid = 0;
    if (f_vc) d.vc_valid = 0;
    if (f_mr) d.mr_valid = 0;
    if (f_vr) d.vr_valid = 0;
    if (f_aw) d.aw_valid = 0;
    if (f_wc) d.wc_valid = 0;
    if (f_wr) d.wr_valid = 0;
    cyc++;
  }
  printf("%s: stall %u%%, %.0f B/cycle%s: %zu K blocks, %zu V blocks, %zu sums; %.2f cycles per K+V pair, memory port %.0f%% busy\n",
         errors ? "FAIL" : "ok", stall, rate * 64, writing ? ", written first" : "", blocks, blocks, vb * 4,
         double(std::max(end_k, end_v)) / blocks, 100.0 * busy_words / cyc / std::max(rate, 1e-9));
  return errors != 0;
}

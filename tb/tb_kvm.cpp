// Self-checking test of kvm_top against vectors from the reference model (tb/gen_kvm.py).
//   write path: every memory word and last flag, behind a random offset and head; Inf/NaN pulses
//   wh port   : matrix and header exponent of every block written
//   rd path   : whole runs, then random stretches of blocks inside runs, decoded
//   cq path   : the same kind of reads on the code port, at the same time
//   ac path   : component sums, mixed into the inverse transform with the rd traffic
// usage: tb_kvm VECTORS SEED STALL_PERCENT READS
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <random>
#include <vector>

#include "Vkvm_top.h"
#include "verilated.h"

#ifndef G
#define G 8
#endif
using std::vector;

struct Run {
  uint32_t rot, base, first, len, pos, n, bytes;
  vector<uint32_t> mat, size, nonfinite, at;  // at: byte position of each block
  vector<uint16_t> raw, header, dec;
  vector<uint8_t> mem;
  vector<int8_t> codes;
};
struct Sum { uint32_t mat, half; int32_t exp; int32_t amp[128]; uint16_t want[128]; };
struct Write { uint32_t off; vector<uint8_t> head, mem; };
struct Read { uint32_t run, first, n, shift; };  // shift: bytes the run is moved up in memory

static FILE* file;
template <class T> static void get(vector<T>& v, size_t n) {
  v.resize(n);
  if (fread(v.data(), sizeof(T), n, file) != n) { fprintf(stderr, "short vector file\n"); exit(2); }
}
template <class T> static void get(T& v) {
  if (fread(&v, sizeof(T), 1, file) != 1) { fprintf(stderr, "short vector file\n"); exit(2); }
}

int main(int argc, char** argv) {
  if (argc != 5) { fprintf(stderr, "usage: %s VECTORS SEED STALL_PERCENT READS\n", argv[0]); return 2; }
  if (!(file = fopen(argv[1], "rb"))) { perror(argv[1]); return 2; }
  struct { uint32_t head64, writes, runs, sums; } hdr;
  get(hdr);
  struct Load { uint32_t kind, mat, word; uint8_t data[64]; };
  vector<Load> loads;
  get(loads, hdr.writes);
  vector<Run> runs(hdr.runs);
  for (auto& r : runs) {
    uint32_t h[7];
    get(h);
    r.rot = h[0]; r.base = h[1]; r.first = h[2]; r.len = h[3]; r.pos = h[4]; r.n = h[5]; r.bytes = h[6];
    get(r.mat, r.n); get(r.size, r.n); get(r.nonfinite, r.n);
    get(r.raw, r.n * 128); get(r.mem, r.bytes);
    get(r.header, r.n); get(r.codes, r.n * 128); get(r.dec, r.n * 128);
    uint32_t at = 0;
    for (auto s : r.size) { r.at.push_back(at); at += s; }
    r.at.push_back(at);
  }
  vector<Sum> sums;
  get(sums, hdr.sums);
  fclose(file);
  // Group widths, from the scalar words, tell which beats and groups the code port must show
  uint8_t width[8][16] = {};
  for (auto& l : loads)
    if (l.kind == 1 && l.word == 0)
      for (int g = 0; g < 16; g++) width[l.mat][g] = l.data[g / 2] >> (4 * (g % 2)) & 15;
  auto beats = [&](uint32_t m) { int b = 1; while (b * G < 16 && width[m][b * G]) b++; return b; };

  std::mt19937 rng(atoi(argv[2]));
  const unsigned stall = atoi(argv[3]);
  auto go = [&] { return rng() % 100 >= stall; };
  auto plan = [&] {
    vector<Read> v;
    for (uint32_t i = 0; i < runs.size(); i++) v.push_back({i, 0, runs[i].n, uint32_t(rng() % 64)});
    for (int i = 0; i < atoi(argv[4]); i++) {
      uint32_t b = rng() % runs.size(), s = rng() % runs[b].n;
      v.push_back({b, s, 1 + uint32_t(rng() % (runs[b].n - s)), uint32_t(rng() % 64)});
    }
    return v;
  };
  const vector<Read> reads = plan(), creads = plan();
  vector<Write> writes;
  for (auto& r : runs) {
    Write w;
    w.off = rng() % 3 ? rng() % 64 : 0;
    w.head.resize(64);
    for (auto& c : w.head) c = rng();
    w.mem.assign((w.off + r.bytes + 63) / 64 * 64, 0);
    memcpy(w.mem.data(), w.head.data(), w.off);
    memcpy(w.mem.data() + w.off, r.mem.data(), r.bytes);
    writes.push_back(w);
  }

  auto ctx = std::make_unique<VerilatedContext>();
  auto dut = std::make_unique<Vkvm_top>(ctx.get());
  Vkvm_top& d = *dut;
  auto tick = [&] { d.clk = 0; d.eval(); d.clk = 1; d.eval(); };
  d.rst_n = 0;
  for (int i = 0; i < 4; i++) tick();
  d.rst_n = 1;
  d.cfg_head64 = hdr.head64;
  d.bt_we = 1;
  for (auto& l : loads) {
    d.bt_kind = l.kind; d.bt_mat = l.mat; d.bt_word = l.word;
    memcpy(d.bt_data.data(), l.data, 64);
    tick();
  }
  d.bt_we = 0;

  int errors = 0;
  auto fail = [&](const char* what, size_t a, size_t b) {
    if (errors++ < 10) printf("MISMATCH %s: run/read %zu, item %zu\n", what, a, b);
  };
  // One memory word of a read; bytes outside the read are junk the unit must ignore
  auto word = [&](const Read& q, size_t i, void* out) {
    const Run& r = runs[q.run];
    size_t lo = r.at[q.first] + q.shift, hi = r.at[q.first + q.n] + q.shift, base = lo / 64 * 64 + i * 64;
    uint8_t w[64];
    for (size_t k = 0; k < 64; k++) w[k] = (base + k >= lo && base + k < hi) ? r.mem[base + k - q.shift] : rng();
    memcpy(out, w, 64);
    return base + 64 >= hi;
  };

  size_t wc = 0, wb = 0, wi = 0, mb = 0, mi = 0;                      // write path
  size_t rc = 0, rb = 0, ri = 0, db = 0, di = 0;                      // rd path
  size_t vc = 0, vb = 0, vi = 0, cb = 0, ci = 0, cbeat = 0;           // cq path
  size_t sb = 0, sbeat = 0, sd = 0;                                   // ac path
  size_t hb = 0, hi = 0, blocks_h = 0;                                // wh port
  size_t nf_want = 0, nf_got = 0, blocks_in = 0, blocks_out = 0, blocks_c = 0;
  uint64_t cyc = 0, idle = 0, wr0 = 0, wr1 = 0, rd0 = 0, rd1 = 0, mw0 = 0, mr0 = 0;
  while (mb < runs.size() || db < reads.size() || cb < creads.size() || sd < sums.size()) {
    d.clk = 0;
    // valid stays up until accepted, as the protocol requires
    if (!d.wc_valid && wc < runs.size() && go()) {
      const Run& r = runs[wc];
      d.wc_valid = 1; d.wc_offset = writes[wc].off; d.wc_base = r.base; d.wc_first = r.first; d.wc_len = r.len;
      d.wc_blocks = r.n; d.wc_rot = r.rot; d.wc_pos = r.pos;
      memcpy(d.wc_head.data(), writes[wc].head.data(), 64);
    }
    if (!d.wr_valid && wb < runs.size() && go()) {
      d.wr_valid = 1;
      memcpy(d.wr_data.data(), &runs[wb].raw[wi * 128], 256);
    }
    if (!d.rc_valid && rc < reads.size() && go()) {
      const Read& q = reads[rc];
      const Run& r = runs[q.run];
      d.rc_valid = 1; d.rc_offset = (r.at[q.first] + q.shift) % 64; d.rc_base = r.base; d.rc_len = r.len;
      d.rc_first = (r.first + q.first) % r.len; d.rc_blocks = q.n; d.rc_rot = r.rot;
      d.rc_pos = r.pos + (r.first + q.first) / r.len;
    }
    if (!d.vc_valid && vc < creads.size() && go()) {
      const Read& q = creads[vc];
      const Run& r = runs[q.run];
      d.vc_valid = 1; d.vc_offset = (r.at[q.first] + q.shift) % 64; d.vc_base = r.base; d.vc_len = r.len;
      d.vc_first = (r.first + q.first) % r.len; d.vc_blocks = q.n;
    }
    if (!d.mr_valid && rb < reads.size() && go()) { d.mr_valid = 1; d.mr_last = word(reads[rb], ri, d.mr_data.data()); }
    if (!d.vr_valid && vb < creads.size() && go()) { d.vr_valid = 1; d.vr_last = word(creads[vb], vi, d.vr_data.data()); }
    if (!d.ac_valid && sb < sums.size() && rng() % 4 == 0) {
      const Sum& s = sums[sb];
      bool last = (sbeat + 1) * G >= 8 * s.half;
      d.ac_valid = 1; d.ac_mat = s.mat; d.ac_beat = sbeat; d.ac_blk_last = last; d.ac_last = sb & 1;
      d.ac_exp = (last ? s.exp : int32_t(rng())) & 0xFFF;
      uint32_t w[G * 8 * 18 / 32] = {};
      for (int i = 0; i < G * 8; i++)
        for (int b = 0; b < 18; b++)
          if (s.amp[sbeat * G * 8 + i] >> b & 1) w[(i * 18 + b) / 32] |= 1u << ((i * 18 + b) % 32);
      memcpy(d.ac_amp.data(), w, sizeof w);
    }
    d.mw_ready = go(); d.rd_ready = go(); d.cq_ready = go();
    d.eval();

    bool f_wc = d.wc_valid && d.wc_ready, f_wr = d.wr_valid && d.wr_ready, f_rc = d.rc_valid && d.rc_ready;
    bool f_mr = d.mr_valid && d.mr_ready, f_vc = d.vc_valid && d.vc_ready, f_vr = d.vr_valid && d.vr_ready;
    bool f_ac = d.ac_valid && d.ac_ready, f_mw = d.mw_valid && d.mw_ready, f_rd = d.rd_valid && d.rd_ready;
    bool f_cq = d.cq_valid && d.cq_ready, l_mr = d.mr_last, l_vr = d.vr_last;
    nf_got += d.wr_nonfinite;
    if (d.wh_valid) {
      if (hb >= runs.size()) fail("extra header pulse", hb, hi);
      else {
        const Run& r = runs[hb];
        if (d.wh_mat != r.mat[hi] || d.wh_exp != r.header[hi] >> 8) fail("header pulse", hb, hi);
        blocks_h++;
        if (++hi == r.n) { hi = 0; hb++; }
      }
    }
    if (f_wr) {
      nf_want += runs[wb].nonfinite[wi];
      if (!blocks_in++) wr0 = cyc;
      wr1 = cyc;
      if (++wi == runs[wb].n) { wi = 0; wb++; }
    }
    if (f_mw) {
      if (!mw0) mw0 = cyc;
      if (mb >= runs.size()) fail("extra memory word", mb, mi);
      else {
        const Write& w = writes[mb];
        if (memcmp(d.mw_data.data(), &w.mem[mi * 64], 64)) fail("memory word", mb, mi);
        bool last = (mi + 1) * 64 == w.mem.size();
        if (d.mw_last != last) fail("mw_last", mb, mi);
        if (last) { mi = 0; mb++; } else mi++;
      }
    }
    if (f_rd && d.rd_sum) {
      if (sd >= sums.size()) fail("extra sum", sd, 0);
      else {
        if (memcmp(d.rd_data.data(), sums[sd].want, 256)) fail("inverse of a sum", sd, 0);
        if (d.rd_last != (sd & 1)) fail("rd_last of a sum", sd, 0);
        sd++;
      }
    } else if (f_rd) {
      if (!blocks_out++) rd0 = cyc;
      rd1 = cyc;
      if (db >= reads.size()) fail("extra decoded block", db, di);
      else {
        const Read& q = reads[db];
        if (memcmp(d.rd_data.data(), &runs[q.run].dec[(q.first + di) * 128], 256)) fail("decoded block", db, di);
        if (d.rd_last != (di == q.n - 1)) fail("rd_last", db, di);
        if (++di == q.n) { di = 0; db++; }
      }
    }
    if (f_cq) {
      if (cb >= creads.size()) fail("extra code beat", cb, ci);
      else {
        const Read& q = creads[cb];
        const Run& r = runs[q.run];
        size_t k = q.first + ci;
        uint32_t m = r.mat[k], mask = 0;
        for (int g = 0; g < G; g++) mask |= uint32_t(width[m][cbeat * G + g] != 0) << g;
        bool last = int(cbeat) + 1 == beats(m), tok = (r.first + k + 1) % r.len == 0;
        if (d.cq_header != r.header[k] || memcmp(d.cq_codes.data(), &r.codes[k * 128 + cbeat * G * 8], G * 8)) fail("codes", cb, ci);
        if (d.cq_mask != mask || d.cq_mat != m || d.cq_beat != cbeat || d.cq_blk_last != last || d.cq_tok_last != tok ||
            d.cq_run_last != (ci == q.n - 1)) fail("code flags", cb, ci);
        if (!last) cbeat++;
        else { cbeat = 0; blocks_c++; if (++ci == q.n) { ci = 0; cb++; } }
      }
    }
    if (f_mr) { if (!mr0) mr0 = cyc; if (l_mr) { ri = 0; rb++; } else ri++; }
    if (f_vr) { if (l_vr) { vi = 0; vb++; } else vi++; }
    if (f_wc) wc++;
    if (f_rc) rc++;
    if (f_vc) vc++;
    if (f_ac) { if (d.ac_blk_last) { sb++; sbeat = 0; } else sbeat++; }
    idle = (f_wr || f_mw || f_rd || f_cq || f_mr || f_vr || f_ac) ? 0 : idle + 1;
    if (idle > 20000) { printf("HANG: writes %zu, reads %zu, code reads %zu, sums %zu done\n", mb, db, cb, sd); errors++; break; }
    d.clk = 1;
    d.eval();
    if (f_wc) d.wc_valid = 0;
    if (f_wr) d.wr_valid = 0;
    if (f_rc) d.rc_valid = 0;
    if (f_vc) d.vc_valid = 0;
    if (f_mr) d.mr_valid = 0;
    if (f_vr) d.vr_valid = 0;
    if (f_ac) d.ac_valid = 0;
    cyc++;
  }
  if (blocks_h != blocks_in) { printf("MISMATCH header pulses: %zu, expected %zu\n", blocks_h, blocks_in); errors++; }
  if (nf_got != nf_want) { printf("MISMATCH non-finite pulses: %zu, expected %zu\n", nf_got, nf_want); errors++; }
  printf("%s G=%d stall %u%%: %zu written, %zu decoded, %zu as codes, %zu sums; %.2f cycles/block in, %.2f out; latency %lu/%lu: %s\n",
         argv[1], G, stall, blocks_in, blocks_out, blocks_c, sd, double(wr1 - wr0) / std::max<size_t>(blocks_in - 1, 1),
         double(rd1 - rd0) / std::max<size_t>(blocks_out - 1, 1), (unsigned long)(mw0 - wr0), (unsigned long)(rd0 - mr0),
         errors ? "FAIL" : "PASS");
  return errors != 0;
}

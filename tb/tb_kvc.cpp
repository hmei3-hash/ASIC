// Self-checking test of kvc_top_fixed against vectors from the reference model.
//   write path: every memory word, last flag and non-finite pulse is compared
//   read path : whole bursts, then random runs of blocks inside a burst
// Both paths run at once. usage: tb_kvc VECTORS SEED STALL_PERCENT READS
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <random>
#include <vector>

#include "Vkvc_top_fixed.h"
#include "verilated.h"

struct Burst {
  uint32_t mode, n, words, bias_en, base, first, len;
  std::vector<uint16_t> raw, dec;
  std::vector<uint8_t> nonfinite, mem;
  uint32_t gran() const { return 1 + 8 * mode; }
};
// What the write path must emit: the burst shifted up by off granules, behind the head.
struct Write { uint32_t off, words; std::vector<uint8_t> head, mem; };
struct Read { uint32_t burst, first, n; };

static void must(size_t got, size_t want) {
  if (got != want) { fprintf(stderr, "short vector file\n"); exit(2); }
}

int main(int argc, char** argv) {
  if (argc != 5) { fprintf(stderr, "usage: %s VECTORS SEED STALL_PERCENT READS\n", argv[0]); return 2; }
  FILE* f = fopen(argv[1], "rb");
  if (!f) { perror(argv[1]); return 2; }
  uint32_t count;
  must(fread(&count, 4, 1, f), 1);
  std::vector<uint8_t> table(32 * 256);
  must(fread(table.data(), 1, table.size(), f), table.size());
  std::vector<Burst> bursts(count);
  for (auto& b : bursts) {
    must(fread(&b.mode, 4, 7, f), 7);
    b.raw.resize(b.n * 128); b.dec.resize(b.n * 128); b.nonfinite.resize(b.n); b.mem.resize(b.words * 64);
    must(fread(b.raw.data(), 2, b.raw.size(), f), b.raw.size());
    must(fread(b.nonfinite.data(), 1, b.n, f), b.n);
    must(fread(b.mem.data(), 1, b.mem.size(), f), b.mem.size());
    must(fread(b.dec.data(), 2, b.dec.size(), f), b.dec.size());
  }
  fclose(f);

  std::mt19937 rng(atoi(argv[2]));
  const unsigned stall = atoi(argv[3]);
  auto go = [&] { return rng() % 100 >= stall; };
  std::vector<Read> reads;
  for (uint32_t i = 0; i < count; i++) reads.push_back({i, 0, bursts[i].n});
  for (int i = 0; i < atoi(argv[4]); i++) {
    uint32_t b = rng() % count, s = rng() % bursts[b].n;
    reads.push_back({b, s, 1 + uint32_t(rng() % (bursts[b].n - s))});
  }

  std::vector<Write> writes(count);
  for (uint32_t i = 0; i < count; i++) {
    Write& w = writes[i];
    const Burst& b = bursts[i];
    w.off = rng() % 3 ? rng() % 32 : 0;
    w.words = (w.off + b.n * b.gran() + 31) / 32;
    w.head.resize(64);
    for (auto& c : w.head) c = rng();
    w.mem.assign(w.words * 64, 0);
    memcpy(w.mem.data(), w.head.data(), w.off * 2);
    memcpy(w.mem.data() + w.off * 2, b.mem.data(), b.n * b.gran() * 2);
  }

  VerilatedContext ctx;
  Vkvc_top_fixed d(&ctx);
  d.rst_n = 0;
  for (int i = 0; i < 4; i++) { d.clk = 0; d.eval(); d.clk = 1; d.eval(); }
  d.rst_n = 1;
  d.bt_we = 1;
  for (int i = 0; i < 128; i++) {
    d.bt_addr = i;
    memcpy(d.bt_data.data(), &table[i * 64], 64);
    d.clk = 0; d.eval(); d.clk = 1; d.eval();
  }
  d.bt_we = 0;

  int errors = 0;
  auto fail = [&](const char* what, size_t a, size_t b) {
    if (errors++ < 10) printf("MISMATCH %s: burst/read %zu, item %zu\n", what, a, b);
  };

  size_t ab = 0, wb = 0, wi = 0, mb = 0, mi = 0;               // write command / stimulus / memory check
  size_t cb = 0, rb = 0, ri = 0, db = 0, di = 0;       // command / memory data / output check
  std::deque<bool> nf;
  uint64_t cyc = 0, blocks_in = 0, blocks_out = 0, wr_first = 0, wr_last = 0, rd_first = 0, rd_last = 0;
  uint64_t enc_lat = 0, dec_lat = 0, idle = 0;
  auto word0 = [&](const Read& r) { return r.first * bursts[r.burst].gran() / 32; };
  auto wordn = [&](const Read& r) { return ((r.first + r.n) * bursts[r.burst].gran() + 31) / 32 - word0(r); };

  while (mb < count || db < reads.size()) {
    d.clk = 0;
    // valid stays up until accepted, as the protocol requires
    if (!d.wr_valid && wb < count && go()) {
      const Burst& b = bursts[wb];
      d.wr_valid = 1; d.wr_mode = b.mode & 3; d.wr_last = wi == b.n - 1;
      d.wr_bias_en = b.bias_en; d.wr_bias_idx = (b.base + (b.first + wi) % b.len) % 32;
      memcpy(d.wr_data.data(), &b.raw[wi * 128], 256);
    }
    if (!d.wc_valid && ab < count && go()) {
      d.wc_valid = 1; d.wc_offset = writes[ab].off;
      memcpy(d.wc_head.data(), writes[ab].head.data(), 64);
    }
    if (!d.rc_valid && cb < reads.size() && go()) {
      const Read& r = reads[cb];
      d.rc_valid = 1; d.rc_mode = bursts[r.burst].mode & 3; d.rc_blocks = r.n;
      d.rc_offset = r.first * bursts[r.burst].gran() % 32;
      d.rc_bias_en = bursts[r.burst].bias_en; d.rc_bias_base = bursts[r.burst].base;
      d.rc_bias_first = (bursts[r.burst].first + r.first) % bursts[r.burst].len;
      d.rc_bias_len = bursts[r.burst].len;
    }
    if (!d.mr_valid && rb < reads.size() && go()) {
      const Read& r = reads[rb];
      d.mr_valid = 1;
      memcpy(d.mr_data.data(), &bursts[r.burst].mem[(word0(r) + ri) * 64], 64);
    }
    d.mw_ready = go(); d.rd_ready = go();
    d.eval();

    bool wc = d.wc_valid && d.wc_ready, wr = d.wr_valid && d.wr_ready, rc = d.rc_valid && d.rc_ready, mr = d.mr_valid && d.mr_ready;
    bool mw = d.mw_valid && d.mw_ready, rd = d.rd_valid && d.rd_ready;
    if (wr) {
      nf.push_back(bursts[wb].nonfinite[wi]);
      if (!blocks_in++) wr_first = cyc;
      wr_last = cyc;
      if (++wi == bursts[wb].n) { wi = 0; wb++; }
    }
    if (d.wr_nonfinite) {
      while (!nf.empty() && !nf.front()) nf.pop_front();
      if (nf.empty()) fail("unexpected non-finite pulse", mb, mi); else nf.pop_front();
    }
    if (mw) {
      if (!enc_lat) enc_lat = cyc - wr_first;
      if (mb >= count) fail("extra memory word", mb, mi);
      else {
        const Write& b = writes[mb];
        if (memcmp(d.mw_data.data(), &b.mem[mi * 64], 64)) fail("memory word", mb, mi);
        if (d.mw_last != (mi == b.words - 1)) fail("mw_last", mb, mi);
        if (++mi == b.words) { mi = 0; mb++; }
      }
    }
    if (mr) {
      if (!rd_first) rd_first = cyc;
      if (++ri == wordn(reads[rb])) { ri = 0; rb++; }
    }
    if (rd) {
      if (!dec_lat) dec_lat = cyc - rd_first;
      rd_last = cyc; blocks_out++;
      if (db >= reads.size()) fail("extra output block", db, di);
      else {
        const Read& r = reads[db];
        if (memcmp(d.rd_data.data(), &bursts[r.burst].dec[(r.first + di) * 128], 256)) fail("decoded block", db, di);
        if (d.rd_last != (di == r.n - 1)) fail("rd_last", db, di);
        if (++di == r.n) { di = 0; db++; }
      }
    }
    if (wc) ab++;
    if (rc) cb++;
    idle = (wc || wr || mw || mr || rd || rc) ? 0 : idle + 1;
    if (idle > 2000) { printf("HANG at cycle %lu\n", (unsigned long)cyc); errors++; break; }

    d.clk = 1; d.eval(); cyc++;
    if (wc) d.wc_valid = 0;
    if (wr) d.wr_valid = 0;
    if (rc) d.rc_valid = 0;
    if (mr) d.mr_valid = 0;
  }
  for (bool x : nf) if (x) fail("missing non-finite pulse", 0, 0);

  printf("%s  seed %s stall %u%%: %lu blocks written, %lu read; %.3f / %.3f blocks per cycle; "
         "first-word latency write %lu, read %lu cycles; %d errors\n",
         errors ? "FAIL" : "PASS", argv[2], stall, (unsigned long)blocks_in, (unsigned long)blocks_out,
         double(blocks_in) / (wr_last - wr_first + 1), double(blocks_out) / (rd_last - rd_first + 1),
         (unsigned long)enc_lat, (unsigned long)dec_lat, errors);
  return errors != 0;
}

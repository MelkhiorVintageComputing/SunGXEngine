// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M8: throughput.  Clocks per bus word for the operations that dominate:
// a full-screen fill (the console's clear), a full-screen BLIT (a scroll)
// and a read-modify-write fill (XOR).  Each test checks the result against
// the model, how many words moved, and a ceiling on clocks per word.

#include <cstdio>

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

constexpr int kW = 1152, kH = 900;

// What the engine should reach.  Wishbone with no wait states: a clock per
// word, plus an idle bus clock per run (a chunk's write, or its read) and
// three clocks per row.  LiteDRAM (the DDR3 model): writes overlap the next
// chunk's computation, but a chunk that reads waits for its data, so it pays
// a read latency (about 15 clocks) a chunk; refresh, row changes and
// read/write turnarounds come on top.
double ceiling(Env& env, bool reads) {
  if (!env.litedram()) return 1.0 + 1.0 / CHUNK + 3.5 / (kW / (MEM_DW / 8)) + 0.01;
  // Measured (doc/PLAN.md M9): writes 1.13-1.25; with reads 1.41-1.68 at
  // 32-word chunks and 2.2-2.5 at 8, about 11 clocks a chunk of latency.
  return reads ? 1.35 + 11.0 / CHUNK : 1.25 + 1.5 / CHUNK;
}

// Clocks from issue to idle, per bus word moved.
double per_word(Env& env, u64 t0) {
  CHECK(env.drv().wait_idle(20'000'000));
  const double clocks = double(env.sim().time_ps() - t0) / double(10 * NS);
  return clocks / double(env.fb().accesses());
}

void report(Env& env, const char* what, double cpw, bool reads) {
  char b[96];
  snprintf(b, sizeof(b), "%s: %.3f clocks per bus word, ceiling %.3f (%zu reads, %zu writes)",
           what, cpw, ceiling(env, reads), env.fb().reads(), env.fb().writes());
  note(b);
}

}  // namespace

TEST(perf_fill) {
  gx_setup(env, 50);
  GxDriver& d = env.drv();
  d.wait_idle();
  env.fb().clear_log();
  const u64 t0 = env.sim().time_ps();
  d.fill_rect(0, 0, kW - 1, kH - 1, 0x42);
  const double cpw = per_word(env, t0);
  report(env, "full-screen fill", cpw, false);
  CHECK_EQ(env.fb().reads(), size_t(0));
  CHECK_EQ(env.fb().writes(), size_t(kW) * kH / size_t(MEM_DW / 8));
  CHECK(cpw < ceiling(env, false));
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(perf_blit) {
  gx_setup(env, 51);
  GxDriver& d = env.drv();
  d.wait_idle();
  env.fb().clear_log();
  const u64 t0 = env.sim().time_ps();
  d.blit(0, 16, 0, 0, kW, kH - 16);   // scroll up a text line
  const double cpw = per_word(env, t0);
  report(env, "full-screen BLIT", cpw, true);
  CHECK_EQ(env.fb().writes(), size_t(kW) * (kH - 16) / size_t(MEM_DW / 8));
  // a source word per destination word, and at most one more per chunk
  CHECK(env.fb().reads() <= env.fb().writes() + env.fb().writes() / (CHUNK - 1) + kH);
  CHECK(cpw < ceiling(env, true));   // per word moved, reads and writes counted
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(perf_xor_fill) {
  gx_setup(env, 52);
  GxDriver& d = env.drv();
  d.wait_idle();
  d.fbc_w(GX_FBC_RASTEROP, 0xA9806666u);   // XOR: reads the destination
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  env.fb().clear_log();
  const u64 t0 = env.sim().time_ps();
  d.fbc_w(GX_FBC_IRECTABSY, 0);
  d.fbc_w(GX_FBC_IRECTABSX, 0);
  d.fbc_w(GX_FBC_IRECTABSY, kH - 1);
  d.fbc_w(GX_FBC_IRECTABSX, kW - 1);
  d.issue_draw();
  const double cpw = per_word(env, t0);
  report(env, "full-screen XOR fill", cpw, true);
  CHECK_EQ(env.fb().reads(), env.fb().writes());
  CHECK(cpw < ceiling(env, true));
  CHECK_EQ(gx_compare(env), std::string());
}

// PLANEMASK leaves some planes as they were: every word becomes a read and a
// write (the VRAM's write-per-bit, which the GX had for free).  Twice the bus
// words of a plain fill, each at the same rate.
TEST(perf_planemask_fill) {
  gx_setup(env, 53);
  GxDriver& d = env.drv();
  d.wait_idle();
  d.fbc_w(GX_FBC_PLANEMASK, 0x0f);
  d.fbc_w(GX_FBC_RASTEROP, 0xE980FF00u);   // as fill_rect, but PLANE = MASK
  d.fbc_w(GX_FBC_FCOLOR, 0x5a);
  env.fb().clear_log();
  const u64 t0 = env.sim().time_ps();
  d.fbc_w(GX_FBC_IRECTABSY, 0);
  d.fbc_w(GX_FBC_IRECTABSX, 0);
  d.fbc_w(GX_FBC_IRECTABSY, kH - 1);
  d.fbc_w(GX_FBC_IRECTABSX, kW - 1);
  d.issue_draw();
  const double cpw = per_word(env, t0);
  report(env, "full-screen fill, PLANEMASK 0x0f", cpw, true);
  CHECK_EQ(env.fb().reads(), env.fb().writes());
  CHECK_EQ(env.fb().writes(), size_t(kW) * kH / size_t(MEM_DW / 8));
  CHECK(cpw < ceiling(env, true));
  CHECK_EQ(gx_compare(env), std::string());
}

// Text: 8x16 COLOR1 glyphs, a FONT word a row, as a console draws them
// (gx-spec 10.1).  The host writes as fast as the bus model allows, so the
// time is the engine's: clocks per FONT word, all overheads included.  The
// command queue fills and the host waits, which also checks that a full
// queue loses nothing.
TEST(perf_font) {
  gx_setup(env, 54);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCC0u);   // SRC, transparent background
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  d.fbc_w(GX_FBC_MISC, 2u << 17);          // COLOR1
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
  d.wait_idle();
  env.fb().clear_log();
  const int chars = 80, rows = 16;
  const u64 t0 = env.sim().time_ps();
  for (int c = 0; c < chars; c++) {
    d.fbc_w(GX_FBC_X0, 8 + 8 * c);
    d.fbc_w(GX_FBC_X1, 8 + 8 * c + 7);
    d.fbc_w(GX_FBC_Y0, 100);
    for (int r = 0; r < rows; r++) d.fbc_w(GX_FBC_FONT, (0x3c66u << 16 | 0x7e81u) ^ (uint32_t(c * r) << 24));
  }
  CHECK(d.wait_idle(20'000'000));
  const double clocks = double(env.sim().time_ps() - t0) / double(10 * NS);
  const double per = clocks / double(chars * rows);
  char b[128];
  snprintf(b, sizeof(b), "8x16 text: %.1f clocks per FONT word (%zu reads, %zu writes)", per,
           env.fb().reads(), env.fb().writes());
  note(b);
  // one bus word written a row, or two where the glyph straddles words; the
  // transparent background needs no read (byte enables)
  CHECK_EQ(env.fb().reads(), size_t(0));
  CHECK(env.fb().writes() >= size_t(chars * rows));
  CHECK(per < 12.0);   // 68020 or SBus: 15 clocks or more a write (doc/PLAN.md M8)
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

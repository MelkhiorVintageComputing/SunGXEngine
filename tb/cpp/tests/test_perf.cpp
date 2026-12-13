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

// What the engine should reach: a clock per word, plus an idle bus clock per
// run (a chunk's write, or its read) and three clocks per row.
constexpr double kCeiling = 1.0 + 1.0 / CHUNK + 3.5 / (kW / (MEM_DW / 8)) + 0.01;

// Clocks from issue to idle, per bus word moved.
double per_word(Env& env, u64 t0) {
  CHECK(env.drv().wait_idle(20'000'000));
  const double clocks = double(env.sim().time_ps() - t0) / double(10 * NS);
  return clocks / double(env.fb().accesses());
}

void report(Env& env, const char* what, double cpw) {
  char b[96];
  snprintf(b, sizeof(b), "%s: %.3f clocks per bus word, ceiling %.3f (%zu reads, %zu writes)",
           what, cpw, kCeiling, env.fb().reads(), env.fb().writes());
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
  report(env, "full-screen fill", cpw);
  CHECK_EQ(env.fb().reads(), size_t(0));
  CHECK_EQ(env.fb().writes(), size_t(kW) * kH / size_t(MEM_DW / 8));
  CHECK(cpw < kCeiling);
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
  report(env, "full-screen BLIT", cpw);
  CHECK_EQ(env.fb().writes(), size_t(kW) * (kH - 16) / size_t(MEM_DW / 8));
  // a source word per destination word, and at most one more per chunk
  CHECK(env.fb().reads() <= env.fb().writes() + env.fb().writes() / (CHUNK - 1) + kH);
  CHECK(cpw < kCeiling);   // per word moved, reads and writes counted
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
  report(env, "full-screen XOR fill", cpw);
  CHECK_EQ(env.fb().reads(), env.fb().writes());
  CHECK(cpw < kCeiling);
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

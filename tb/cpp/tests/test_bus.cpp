// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The FBC slave's waits (doc/interface.md 3): FONT behind a long command,
// ended by RTY (RTY_CLKS) or abandoned by the host and retried, as a bridge
// with its own timeout does (SBusFPGA reruns after ~50 SBus clocks).

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

// A full-screen fill: long enough to fill the queue behind it.
void big_fill(GxDriver& d) {
  d.fbc_w(GX_FBC_RASTEROP, 0xA980FF00u);
  d.fbc_w(GX_FBC_FCOLOR, 0x24);
  d.fbc_w(GX_FBC_IRECTABSY, 0);
  d.fbc_w(GX_FBC_IRECTABSX, 0);
  d.fbc_w(GX_FBC_IRECTABSY, 899);
  d.fbc_w(GX_FBC_IRECTABSX, 1151);
  d.issue_draw();
}

}  // namespace

TEST(bus_font_write_rty) {
  if (env.rty_clks() == 0) {
    note("RTY_CLKS = 0: not checked");
    return;
  }
  gx_setup(env, 70);
  GxDriver& d = env.drv();
  env.fbc_host().timeout_ps = 50 * MS;
  big_fill(d);
  d.fbc_w(GX_FBC_MISC, 0x00140000u);
  d.fbc_w(GX_FBC_RASTEROP, 0xA980FC30u);
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
  d.fbc_w(GX_FBC_X0, 100);
  d.fbc_w(GX_FBC_X1, 111);
  d.fbc_w(GX_FBC_Y0, 100);
  Rng rng(71);
  for (int r = 0; r < 60; r++) d.fbc_w(GX_FBC_FONT, rng.u32());
  CHECK_DRV(d.ok());
  CHECK(env.fbc_host().retries() > 0);
  note(std::to_string(env.fbc_host().retries()) + " retries");
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(bus_font_read_abort) {
  gx_setup(env, 72);
  GxDriver& d = env.drv();
  env.fbc_host().timeout_ps = 50 * MS;
  env.fbc_host().abort_after = 20;
  big_fill(d);
  d.fbc_w(GX_FBC_MISC, 0x00120000u);
  d.fbc_w(GX_FBC_AUTOINCX, 4);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  d.fbc_w(GX_FBC_X0, 37);
  d.fbc_w(GX_FBC_X1, 40);
  d.fbc_w(GX_FBC_Y0, 12);
  for (int i = 0; i < 40; i++) d.fbc_r(GX_FBC_FONT);   // the mirror checks each
  // and FONT writes behind another fill, abandoned and retried too
  big_fill(d);
  d.fbc_w(GX_FBC_MISC, 0x00120000u);
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  d.fbc_w(GX_FBC_X0, 300);
  d.fbc_w(GX_FBC_X1, 303);
  d.fbc_w(GX_FBC_Y0, 400);
  Rng rng(73);
  for (int i = 0; i < 40; i++) d.fbc_w(GX_FBC_FONT, rng.u32());
  CHECK_DRV(d.ok());
  CHECK(env.fbc_host().aborts() + env.fbc_host().retries() > 0);
  note(std::to_string(env.fbc_host().aborts()) + " aborts, " +
       std::to_string(env.fbc_host().retries()) + " retries");
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

namespace rtb {

// SBusFPGA's bridge gives up on the edge where its timer runs out, even if
// our ACK arrives on that same edge.  The FONT access must then not take
// effect, since it will be retried.  Sweep the timeout so that the ACK lands
// on the abort edge many times.
TEST(bus_abort_races_ack) {
  gx_setup(env, 74);
  GxDriver& d = env.drv();
  WbHost& h = env.fbc_host();
  h.timeout_ps = 50 * MS;
  h.abort_races_ack = true;
  Rng rng(75);
  for (int n = 3; n <= 9; n++) {
    h.abort_after = n;
    big_fill(d);
    // FONT writes: COLOR1 text
    d.fbc_w(GX_FBC_MISC, 0x00140000u);
    d.fbc_w(GX_FBC_RASTEROP, 0xA980FC30u);
    d.fbc_w(GX_FBC_AUTOINCX, 0);
    d.fbc_w(GX_FBC_AUTOINCY, 1);
    d.fbc_w(GX_FBC_X0, uint32_t(40 * n));
    d.fbc_w(GX_FBC_X1, uint32_t(40 * n + 11));
    d.fbc_w(GX_FBC_Y0, 50);
    for (int r = 0; r < 30; r++) d.fbc_w(GX_FBC_FONT, rng.u32());
    // FONT reads: COLOR8 readback
    d.fbc_w(GX_FBC_MISC, 0x00120000u);
    d.fbc_w(GX_FBC_AUTOINCX, 4);
    d.fbc_w(GX_FBC_AUTOINCY, 0);
    d.fbc_w(GX_FBC_X0, uint32_t(40 * n));
    d.fbc_w(GX_FBC_X1, uint32_t(40 * n + 3));
    d.fbc_w(GX_FBC_Y0, 60);
    for (int r = 0; r < 10; r++) d.fbc_r(GX_FBC_FONT);
    CHECK_DRV(d.ok());
  }
  note(std::to_string(h.races()) + " ACKs met an abort, " + std::to_string(h.aborts()) +
       " aborts");
  CHECK(h.races() > 0);
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

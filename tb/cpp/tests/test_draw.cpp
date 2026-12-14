// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M2: rectangles (DRAW), compared pixel for pixel with the reference model.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

TEST(draw_fill_simple) {
  gx_setup(env);
  env.drv().fill_rect(10, 10, 100, 40, 0x33);
  env.drv().fill_rect(0, 0, 0, 0, 0xff);
  env.drv().fill_rect(1151, 899, 1151, 899, 0x01);
  env.drv().fill_rect(37, 5, 37, 300, 0x80);
  CHECK_DRV(env.drv().ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(draw_fill_clipped) {
  gx_setup(env, 2);
  env.drv().fbc_w(GX_FBC_CLIPMINX, 50);
  env.drv().fbc_w(GX_FBC_CLIPMINY, 60);
  env.drv().fbc_w(GX_FBC_CLIPMAXX, 70);
  env.drv().fbc_w(GX_FBC_CLIPMAXY, 80);
  env.drv().fill_rect(40, 40, 90, 90, 0x11);   // intersects: DRAW_SOFTWARE? no, intersect is HW
  env.drv().fill_rect(55, 65, 65, 75, 0x22);
  env.drv().fill_rect(100, 100, 200, 200, 0x44);   // hidden
  CHECK_DRV(env.drv().ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// Random rectangles under random attributes: ROPs, colours, plane and pixel
// masks, patterns and their alignment, NONOVERLAP, RASTEROFF, relative ports.
TEST(draw_random_attrs) {
  gx_setup(env, 3);
  Rng rng(17);
  GxDriver& d = env.drv();
  for (int i = 0; i < 120; i++) {
    if (rng.range(0, 1)) d.fbc_w(GX_FBC_RASTEROP, rng.u32() & ~0x00ff0000u & ~(3u << 22));
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_FCOLOR, rng.u32());
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_BCOLOR, rng.u32());
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_PLANEMASK, rng.u32());
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_PIXELMASK, rng.u32());
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_PATTALIGN, rng.u32() & 0x000f000f);
    if (rng.range(0, 3) == 0)
      for (uint32_t p = 0; p < 8; p++) d.fbc_w(GX_FBC_PATTERN0 + 4 * p, rng.u32());
    if (rng.range(0, 5) == 0) d.fbc_w(GX_FBC_RASTEROFFX, rng.range(0, 64));
    if (rng.range(0, 5) == 0) d.fbc_w(GX_FBC_RASTEROFFY, rng.range(0, 64));
    if (rng.range(0, 7) == 0) d.fbc_w(GX_FBC_MISC, rng.range(1, 2) << 13);   // BWRITE0
    const uint32_t w = rng.range(0, 3) ? rng.range(0, 80) : rng.range(0, 1200);
    const uint32_t h = rng.range(0, 3) ? rng.range(0, 30) : rng.range(0, 300);
    const uint32_t x = rng.range(0, 1200), y = rng.range(0, 950);
    if (rng.range(0, 1)) {
      d.fbc_w(GX_FBC_IRECTABSY, y);
      d.fbc_w(GX_FBC_IRECTABSX, x);
      d.fbc_w(GX_FBC_IRECTRELY, h);
      d.fbc_w(GX_FBC_IRECTRELX, w);
    } else {
      // a quad given as four corners, in a random rotation
      const uint32_t cx[4] = {x, x + w, x + w, x}, cy[4] = {y, y, y + h, y + h};
      const uint32_t r = rng.range(0, 3);
      for (uint32_t k = 0; k < 4; k++) {
        d.fbc_w(GX_FBC_IQUADABSY, cy[(k + r) & 3]);
        d.fbc_w(GX_FBC_IQUADABSX, cx[(k + r) & 3]);
      }
    }
    d.issue_draw();
    CHECK_DRV(d.ok());
  }
  note(std::to_string(env.ref().draws) + " drawn");
  CHECK(env.ref().draws > 60);
  CHECK_EQ(gx_compare(env), std::string());
}

// Back to back: the queue fills, FULL is retried, attribute snapshots follow
// their commands.
TEST(draw_queue_pressure) {
  gx_setup(env, 4);
  env.fb().set_wait_states(3);
  GxDriver& d = env.drv();
  int full = 0;
  for (int i = 0; i < 64; i++) {
    d.fbc_w(GX_FBC_FCOLOR, uint32_t(i * 7));
    d.fbc_w(GX_FBC_RASTEROP, 0xA980FF00u ^ uint32_t(i & 1) * 0x5a00u);
    d.fbc_w(GX_FBC_IRECTABSY, uint32_t(i * 9));
    d.fbc_w(GX_FBC_IRECTABSX, uint32_t(i * 13));
    d.fbc_w(GX_FBC_IRECTABSY, uint32_t(i * 9 + 20));
    d.fbc_w(GX_FBC_IRECTABSX, uint32_t(i * 13 + 150));
    const uint32_t s = d.fbc_r(GX_FBC_STATUS);
    if (s & GX_FBC_STATUS_FULL_FIELD) full++;
    d.issue_draw();
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  note("STATUS showed FULL " + std::to_string(full) + " times");
}

TEST(draw_resolutions) {
  if (!env.has_sys()) return;
  for (uint32_t res = 0; res < 4; res++) {
    env.drv().fhc_w(0x0200 | (res << 11));
    gx_setup(env, res + 20, 1600, 1280);
    env.drv().fill_rect(5, 3, 1599, 6, 0x7e);
    env.drv().fill_rect(900, 0, 1003, 2000, 0x18);
    CHECK_DRV(env.drv().ok());
    CHECK_EQ(gx_compare(env), std::string());
  }
}

TEST(draw_pick) {
  gx_setup(env, 5);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_MISC, 2u << 15);   // PICK
  d.fill_rect(10, 10, 20, 20, 0x55);
  d.wait_idle();   // the engine finds the hit as it walks the object
  CHECK(d.fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_ACC_PICK_FIELD);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// Not axis aligned: DRAW_SOFTWARE until the rasteriser exists (HAS_POLY).
TEST(draw_quad_sw) {
  gx_setup(env, 6);
  GxDriver& d = env.drv();
  const uint32_t q[4][2] = {{10, 10}, {50, 12}, {48, 60}, {8, 55}};
  for (auto& v : q) {
    d.fbc_w(GX_FBC_IQUADABSY, v[1]);
    d.fbc_w(GX_FBC_IQUADABSX, v[0]);
  }
  const uint32_t s = d.issue_draw();
  if (!env.has_poly()) CHECK(s & 0x80000000u);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

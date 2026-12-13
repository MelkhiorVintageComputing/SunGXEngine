// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M3: screen to screen copies, every overlap direction.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

TEST(blit_simple) {
  gx_setup(env, 30);
  env.drv().blit(0, 0, 200, 100, 64, 32);
  env.drv().blit(3, 7, 501, 302, 77, 13);
  env.drv().blit(100, 100, 100, 100, 50, 50);
  CHECK_DRV(env.drv().ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(blit_overlap_all_directions) {
  gx_setup(env, 31);
  const int d[8][2] = {{1, 0}, {-1, 0}, {0, 1}, {0, -1}, {5, 3}, {-7, 2}, {9, -4}, {-3, -11}};
  for (auto& v : d) {
    env.drv().blit(300, 300, 300 + v[0], 300 + v[1], 90, 40);
    CHECK_DRV(env.drv().ok());
    CHECK_EQ(gx_compare(env), std::string());
  }
}

TEST(blit_random) {
  gx_setup(env, 32);
  Rng rng(33);
  GxDriver& d = env.drv();
  for (int i = 0; i < 80; i++) {
    const int w = int(rng.range(1, rng.range(0, 3) ? 70 : 600));
    const int h = int(rng.range(1, rng.range(0, 3) ? 20 : 200));
    const int sx = int(rng.range(0, 1180)) - 10, sy = int(rng.range(0, 920)) - 10;
    int dx, dy;
    if (rng.range(0, 1)) {
      dx = sx + int(rng.range(0, 40)) - 20;
      dy = sy + int(rng.range(0, 10)) - 5;
    } else {
      dx = int(rng.range(0, 1180)) - 10;
      dy = int(rng.range(0, 920)) - 10;
    }
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_PLANEMASK, rng.u32());
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_PIXELMASK, rng.u32());
    if (rng.range(0, 3) == 0) {
      d.fbc_w(GX_FBC_CLIPMINX, rng.range(0, 300));
      d.fbc_w(GX_FBC_CLIPMINY, rng.range(0, 300));
      d.fbc_w(GX_FBC_CLIPMAXX, rng.range(500, 1300));
      d.fbc_w(GX_FBC_CLIPMAXY, rng.range(500, 1000));
    }
    // blit() sets RASTEROP; vary it afterwards through a second issue
    d.blit(sx, sy, dx, dy, w, h);
    if (rng.range(0, 2) == 0) {
      d.fbc_w(GX_FBC_RASTEROP, 0xA9800000u | (rng.u32() & 0xffff));
      d.fbc_w(GX_FBC_FCOLOR, rng.u32());
      d.fbc_w(GX_FBC_BCOLOR, rng.u32());
      if (rng.range(0, 1)) d.fbc_w(GX_FBC_MISC, 1u << 20);   // EXCLUDE
      d.issue_blit();
    }
    CHECK_DRV(d.ok());
  }
  note(std::to_string(env.ref().blits) + " drawn");
  CHECK(env.ref().blits > 20);
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(blit_slow_memory) {
  gx_setup(env, 34);
  env.fb().set_random_waits(4, 99);
  Rng rng(35);
  for (int i = 0; i < 20; i++)
    env.drv().blit(int(rng.range(0, 1000)), int(rng.range(0, 800)), int(rng.range(0, 1000)),
                   int(rng.range(0, 800)), int(rng.range(1, 150)), int(rng.range(1, 60)));
  CHECK_DRV(env.drv().ok());
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

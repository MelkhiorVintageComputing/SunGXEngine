// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M4: FONT writes (COLOR1 glyphs, COLOR8 pixels) and COLOR8 reads.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

void glyph_setup(GxDriver& d, uint32_t x, uint32_t y, uint32_t w, bool color1) {
  d.fbc_w(GX_FBC_MISC, (color1 ? 2u : 1u) << 17);
  d.fbc_w(GX_FBC_X0, x);
  d.fbc_w(GX_FBC_X1, x + w - 1);
  d.fbc_w(GX_FBC_Y0, y);
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
}

}  // namespace

TEST(font_color1_glyph) {
  gx_setup(env, 40);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCC0u);   // f/b: SRC with a transparent 0
  d.fbc_w(GX_FBC_FCOLOR, 0xe0);
  d.fbc_w(GX_FBC_BCOLOR, 0x0f);
  glyph_setup(d, 101, 50, 12, true);
  for (uint32_t r = 0; r < 22; r++) d.fbc_w(GX_FBC_FONT, 0x96a5f00fu ^ (r * 0x11111111u));
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// busy_o (and STATUS.BUSY) cover a FONT word from the moment its write is
// acknowledged: a FONT write's push follows its ACK by a clock, and a host
// that waits for idle before touching VRAM must not slip into that clock.
TEST(font_busy_after_ack) {
  gx_setup(env, 41);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  glyph_setup(d, 100, 100, 32, true);
  int idle_early = 0;
  for (uint32_t r = 0; r < 16; r++) {
    d.fbc_w(GX_FBC_FONT, 0xf0f0f0f0u ^ r);
    if (!env.busy()) idle_early++;   // the clock after the ACK
    CHECK(d.wait_idle());
  }
  CHECK_EQ(idle_early, 0);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(font_color8_write) {
  gx_setup(env, 41);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  glyph_setup(d, 203, 70, 4, false);
  d.fbc_w(GX_FBC_AUTOINCX, 4);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  for (uint32_t i = 0; i < 40; i++) d.fbc_w(GX_FBC_FONT, 0x01020304u * (i + 1));
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(font_color8_read) {
  gx_setup(env, 42);
  GxDriver& d = env.drv();
  glyph_setup(d, 1140, 10, 4, false);
  d.fbc_w(GX_FBC_AUTOINCX, 4);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  for (int i = 0; i < 5; i++) d.fbc_r(GX_FBC_FONT);   // runs off the right edge
  d.fbc_w(GX_FBC_X0, 7);
  d.fbc_w(GX_FBC_Y0, 899);
  for (int i = 0; i < 3; i++) d.fbc_r(GX_FBC_FONT);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// Reads that start left of the screen or straddle a bus word: every X0 from
// -4 to 2 * 16 (a word is up to 16 pixels), so every offset in a word and
// every part of the read off screen.  The mirror compares each read.
TEST(font_color8_read_edges) {
  gx_setup(env, 45);
  GxDriver& d = env.drv();
  glyph_setup(d, 0, 20, 4, false);
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  // the pixels of row 20 differ from one another
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  for (int x = 0; x < 64; x += 4) {
    d.fbc_w(GX_FBC_X0, x);
    d.fbc_w(GX_FBC_FONT, 0x10111213u + 0x04040404u * x);
  }
  for (int x = -4; x <= 32; x++) {
    d.fbc_w(GX_FBC_X0, uint32_t(x));
    d.fbc_w(GX_FBC_Y0, 20);
    d.fbc_r(GX_FBC_FONT);
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(font_random) {
  gx_setup(env, 43);
  Rng rng(44);
  GxDriver& d = env.drv();
  for (int g = 0; g < 60; g++) {
    const bool c1 = rng.range(0, 3) != 0;
    if (rng.range(0, 1)) d.fbc_w(GX_FBC_RASTEROP, 0xA9800000u | (rng.u32() & 0xffff));
    d.fbc_w(GX_FBC_FCOLOR, rng.u32());
    d.fbc_w(GX_FBC_BCOLOR, rng.u32());
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_PIXELMASK, rng.u32());
    if (rng.range(0, 4) == 0) {
      d.fbc_w(GX_FBC_CLIPMINX, rng.range(0, 600));
      d.fbc_w(GX_FBC_CLIPMAXX, rng.range(300, 1300));
    }
    const uint32_t w = c1 ? rng.range(1, 32) : rng.range(1, 4);
    glyph_setup(d, rng.range(0, 1180) - 10, rng.range(0, 920) - 10, w, c1);
    if (rng.range(0, 3) == 0) d.fbc_w(GX_FBC_AUTOINCX, rng.range(0, 40));
    const uint32_t rows = rng.range(1, 24);
    for (uint32_t r = 0; r < rows; r++) {
      if (!c1 && rng.range(0, 3) == 0) d.fbc_r(GX_FBC_FONT);
      else d.fbc_w(GX_FBC_FONT, rng.u32());
    }
    CHECK_DRV(d.ok());
  }
  note(std::to_string(env.ref().fonts) + " drawn");
  CHECK(env.ref().fonts > 200);
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

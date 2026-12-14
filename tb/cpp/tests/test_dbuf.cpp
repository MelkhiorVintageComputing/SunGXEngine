// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M10: double buffering (MISC BWRITE0/1, BREAD, BDISP, gx-spec 3.12; the
// DBUF build splits the VRAM into two buffers) and PICK (3.11: ACC_PICK when
// part of the object falls inside the clip window), against the reference
// model.

#include <algorithm>

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

constexpr uint32_t kPick = GX_FBC_STATUS_ACC_PICK_FIELD;
constexpr uint32_t kEn = 1, kDis = 2;   // BWRITE fields
constexpr uint32_t kNonOverlap = 0xAA80FF00u;   // NONOVERLAP fill in FCOLOR

// MISC: buffer fields only (0 leaves a field as it is).  A single-chip GX
// (FBC_REV >= 5) has dbuf.c's layout and shows the buffer CONFIG bit 9 names;
// without the system blocks that bit is the integrator's, and stays.
void bufs(Env& env, uint32_t w0, uint32_t w1, uint32_t rd, uint32_t disp) {
  GxDriver& d = env.drv();
  d.wait_idle();
  if (!env.single_chip()) {
    d.fbc_w(GX_FBC_MISC, w0 << 13 | w1 << 11 | rd << 9 | disp << 7);
    return;
  }
  d.fbc_w(GX_FBC_MISC, rd << 12 | w0 << 10 | w1 << 8);
  if (disp && env.has_sys()) {
    const uint32_t c = d.fhc_r();
    d.fhc_w(disp == 2 ? c | 0x200u : c & ~0x200u);
  }
}

// Whether bufs() can choose the displayed buffer in this build.
bool can_disp(Env& env) { return !env.single_chip() || env.has_sys(); }

bool picked(GxDriver& d) {
  d.wait_idle();
  const bool hit = d.fbc_r(GX_FBC_STATUS) & kPick;
  d.fbc_w(GX_FBC_STATUS, 0x80000000u | kPick);   // ACC_CLEAR
  return hit;
}

uint32_t tri(GxDriver& d, int x0, int y0, int x1, int y1, int x2, int y2) {
  d.fbc_w(GX_FBC_ITRIABSY, uint32_t(y0));
  d.fbc_w(GX_FBC_ITRIABSX, uint32_t(x0));
  d.fbc_w(GX_FBC_ITRIABSY, uint32_t(y1));
  d.fbc_w(GX_FBC_ITRIABSX, uint32_t(x1));
  d.fbc_w(GX_FBC_ITRIABSY, uint32_t(y2));
  d.fbc_w(GX_FBC_ITRIABSX, uint32_t(x2));
  return d.issue_draw();
}

uint32_t rect(GxDriver& d, int x0, int y0, int x1, int y1) {
  d.fbc_w(GX_FBC_IRECTABSY, uint32_t(y0));
  d.fbc_w(GX_FBC_IRECTABSX, uint32_t(x0));
  d.fbc_w(GX_FBC_IRECTABSY, uint32_t(y1));
  d.fbc_w(GX_FBC_IRECTABSX, uint32_t(x1));
  return d.issue_draw();
}

}  // namespace

// ---- PICK ---------------------------------------------------------------------

// A hit only if some pixel the object would draw lies inside the clip window:
// not for a bounding box that merely overlaps it, nor for an object that draws
// nothing; whatever the plane mask.  Nothing is drawn.
TEST(draw_pick_exact) {
  gx_setup(env, 60);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_CLIPMINX, 100);
  d.fbc_w(GX_FBC_CLIPMINY, 100);
  d.fbc_w(GX_FBC_CLIPMAXX, 199);
  d.fbc_w(GX_FBC_CLIPMAXY, 199);
  d.fbc_w(GX_FBC_MISC, 2u << 15);   // PICK
  CHECK(!picked(d));

  d.fill_rect(120, 120, 130, 130, 0x11);
  CHECK(picked(d));
  d.fill_rect(150, 190, 400, 300, 0x12);   // crosses the window's bottom edge
  CHECK(picked(d));
  d.fill_rect(300, 120, 310, 130, 0x13);   // hidden
  CHECK(!picked(d));

  // NONOVERLAP: a rectangle one row high has no rows
  d.fbc_w(GX_FBC_RASTEROP, kNonOverlap);
  rect(d, 120, 150, 180, 150);
  CHECK(!picked(d));
  rect(d, 120, 150, 180, 151);
  CHECK(picked(d));

  // The plane mask protects everything: still a hit
  d.fbc_w(GX_FBC_RASTEROP, 0xE980FF00u);   // PLANE = MASK
  d.fbc_w(GX_FBC_PLANEMASK, 0);
  rect(d, 110, 110, 111, 111);
  CHECK(picked(d));
  d.fbc_w(GX_FBC_PLANEMASK, 0xff);

  // Triangles whose bounding box overlaps the window: x + y < 150 never
  // reaches it, x + y < 250 does
  d.fbc_w(GX_FBC_RASTEROP, kNonOverlap);
  int refused = 0;
  uint32_t s = tri(d, 0, 0, 150, 0, 0, 150);
  refused += s >> 31;
  CHECK(!picked(d));
  s = tri(d, 0, 0, 250, 0, 0, 250);
  refused += s >> 31;
  CHECK_EQ(picked(d), env.has_poly());
  CHECK_EQ(refused, env.has_poly() ? 0 : 2);

  // BLIT (the driver's has BLIT_SRC_CHK = INCLUDE, so the source is inside):
  // the destination, clipped
  d.blit(110, 110, 150, 150, 20, 20);
  CHECK(picked(d));
  d.blit(110, 110, 195, 50, 20, 40);   // rows 50..89: hidden
  CHECK(!picked(d));
  d.blit(110, 110, 195, 70, 20, 40);   // (195..199, 100..109) inside
  CHECK(picked(d));

  // FONT: the span
  d.fbc_w(GX_FBC_MISC, 0x00040000u);   // COLOR1
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
  d.fbc_w(GX_FBC_X0, 190);
  d.fbc_w(GX_FBC_X1, 220);
  d.fbc_w(GX_FBC_Y0, 199);
  d.fbc_w(GX_FBC_FONT, 0xffffffffu);
  CHECK(picked(d));
  d.fbc_w(GX_FBC_FONT, 0xffffffffu);   // row 200
  CHECK(!picked(d));

  CHECK_DRV(d.ok());
  CHECK_EQ(env.ref().draws + env.ref().blits + env.ref().fonts, 0);
  CHECK_EQ(gx_compare(env), std::string());
}

// ---- double buffering -----------------------------------------------------------

// Each buffer gets what BWRITE0/1 enable; reads (BLIT source, read-modify-
// write, FONT read) come from BREAD's; planes the plane mask protects keep
// each buffer's own bits; BDISP reaches bdisp_o.  Without DBUF there is only
// buffer 0: BWRITE1 and BREAD change nothing.
TEST(draw_dbuf_buffers) {
  gx_setup(env, 61);
  GxDriver& d = env.drv();
  RefGx& m = env.ref();
  note(env.dbuf() ? std::to_string(m.lines()) + " lines a buffer" : "one buffer");

  bufs(env, kEn, kDis, 1, 1);
  d.fill_rect(10, 10, 300, 100, 0x31);       // buffer 0
  bufs(env, kDis, kEn, 0, 0);
  d.fill_rect(200, 50, 500, 200, 0x52);      // buffer 1 (or nothing)
  bufs(env, kEn, kEn, 0, 0);
  d.fill_rect(400, 150, 700, 300, 0x73);     // both
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  // What each buffer holds, from the model, as a check on the model
  const size_t half = m.buf_size(), pitch = size_t(m.pitch());
  if (env.dbuf()) {
    CHECK_EQ(int(m.vram()[30 * pitch + 30]), 0x31);
    CHECK_EQ(int(m.vram()[half + 60 * pitch + 450]), 0x52);
    CHECK_EQ(int(m.vram()[half + 290 * pitch + 690]), 0x73);
    CHECK_EQ(int(m.vram()[290 * pitch + 690]), 0x73);
  } else {
    CHECK_EQ(m.buf_size(), m.vram().size());
    CHECK_EQ(int(m.vram()[290 * pitch + 690]), 0x73);
  }

  // Copy out of buffer 1 into buffer 0
  bufs(env, kEn, kDis, 2, 0);
  d.blit(180, 40, 20, 250, 340, 180);
  // XOR from buffer 1's pixels into both, low planes only
  bufs(env, kEn, kEn, 2, 0);
  d.wait_idle();
  d.fbc_w(GX_FBC_RASTEROP, 0xE9805555u);   // PLANE = MASK, ~d
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  d.fbc_w(GX_FBC_BCOLOR, 0x00);
  d.fbc_w(GX_FBC_PLANEMASK, 0x0f);
  rect(d, 150, 20, 650, 260);
  d.wait_idle();
  d.fbc_w(GX_FBC_PLANEMASK, 0xff);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());

  // FONT: a COLOR8 read from buffer 1 (the mirror compares it), COLOR1 text
  // into both
  d.fbc_w(GX_FBC_MISC, 0x00020000u);   // COLOR8
  d.fbc_w(GX_FBC_AUTOINCX, 4);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  d.fbc_w(GX_FBC_X0, 196);
  d.fbc_w(GX_FBC_X1, 199);
  d.fbc_w(GX_FBC_Y0, 60);
  for (int i = 0; i < 4; i++) d.fbc_r(GX_FBC_FONT);
  d.wait_idle();
  d.fbc_w(GX_FBC_MISC, 0x00040000u);   // COLOR1
  d.fbc_w(GX_FBC_RASTEROP, 0xA980FC30u);
  d.fbc_w(GX_FBC_FCOLOR, 0x0f);
  d.fbc_w(GX_FBC_BCOLOR, 0xf0);
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
  d.fbc_w(GX_FBC_X0, 230);
  d.fbc_w(GX_FBC_X1, 240);
  d.fbc_w(GX_FBC_Y0, 120);
  for (int i = 0; i < 16; i++) d.fbc_w(GX_FBC_FONT, 0x5a5a5a5au << (i & 7));
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());

  // BDISP
  if (!can_disp(env)) return;
  bufs(env, 0, 0, 0, 2);
  CHECK_EQ(env.bdisp(), env.dbuf() ? 1 : 0);
  bufs(env, 0, 0, 0, 1);
  CHECK_EQ(env.bdisp(), 0);
  bufs(env, 0, 0, 0, 2);
  bufs(env, 0, 0, 0, 0);   // 0: unchanged
  CHECK_EQ(env.bdisp(), env.dbuf() ? 1 : 0);
}

// Random fills, quads, BLITs and FONT under random buffer selections.
TEST(draw_dbuf_random) {
  gx_setup(env, 62);
  Rng rng(63);
  GxDriver& d = env.drv();
  const int lines = std::min(env.ref().lines(), 900);   // inside gx_setup's clip window
  for (int i = 0; i < 150; i++) {
    bufs(env, rng.range(0, 2), rng.range(0, 2), rng.range(0, 2), rng.range(0, 2));
    d.wait_idle();
    d.fbc_w(GX_FBC_RASTEROP, (rng.u32() & ~0x00ff0000u & ~(3u << 22) & ~(3u << 24)) |
                                 (rng.range(1, 2) << 24));
    d.fbc_w(GX_FBC_FCOLOR, rng.u32());
    d.fbc_w(GX_FBC_BCOLOR, rng.u32());
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_PLANEMASK, rng.u32());
    const int x = int(rng.range(0, 1100)), y = int(rng.range(0, uint32_t(lines - 1)));
    const int w = int(rng.range(0, 200)), h = int(rng.range(0, 120));
    switch (rng.range(0, 3)) {
      case 0: rect(d, x, y, x + w, y + h); break;
      case 1: tri(d, x, y, x + w, y + int(rng.range(0, 60)), x + int(rng.range(0, 80)), y + h); break;
      case 2: {
        const int sx = int(rng.range(0, 1000)), sy = int(rng.range(0, uint32_t(lines - 1)));
        d.fbc_w(GX_FBC_MISC, 0x00220000u);   // INCLUDE, COLOR8
        d.fbc_w(GX_FBC_X0, uint32_t(sx));
        d.fbc_w(GX_FBC_Y0, uint32_t(sy));
        d.fbc_w(GX_FBC_X1, uint32_t(sx + w));
        d.fbc_w(GX_FBC_Y1, uint32_t(sy + h));
        d.fbc_w(GX_FBC_X2, uint32_t(x));
        d.fbc_w(GX_FBC_Y2, uint32_t(y));
        d.fbc_w(GX_FBC_X3, uint32_t(x + w));
        d.fbc_w(GX_FBC_Y3, uint32_t(y + h));
        d.issue_blit();
        break;
      }
      default: {
        d.fbc_w(GX_FBC_MISC, 0x00040000u);   // COLOR1
        d.fbc_w(GX_FBC_AUTOINCX, 0);
        d.fbc_w(GX_FBC_AUTOINCY, 1);
        d.fbc_w(GX_FBC_X0, uint32_t(x));
        d.fbc_w(GX_FBC_X1, uint32_t(x + 31));
        d.fbc_w(GX_FBC_Y0, uint32_t(y));
        for (int r = 0; r < 12; r++) d.fbc_w(GX_FBC_FONT, rng.u32());
        d.fbc_w(GX_FBC_MISC, 0x00020000u);   // COLOR8
        break;
      }
    }
    CHECK_DRV(d.ok());
  }
  const RefGx& m = env.ref();
  note(std::to_string(m.draws) + " drawn, " + std::to_string(m.blits) + " blits, " +
       std::to_string(m.fonts) + " FONT words");
  CHECK(m.draws > (env.has_poly() ? 40 : 20));
  CHECK(m.blits > 15);
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

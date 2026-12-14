// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M6: the rasteriser.  Points, lines, triangles and quads that are not
// rectangles, OVERLAP and NONOVERLAP (gx-spec 3.4, 3.5), compared pixel for
// pixel with the reference model.  With HAS_POLY = 0 the same objects must be
// refused (DRAW_SOFTWARE) and draw nothing.

#include <algorithm>

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

// PLANE, PIXEL, PATT ONES; ATTR SUPP; POLYG (25:24) 1 or 2
constexpr uint32_t kOverlap = 0xA9800000u;      // POLYG OVERLAP
constexpr uint32_t kNonOverlap = 0xAA800000u;   // POLYG NONOVERLAP

struct P {
  int x, y;
};

// Sun's recipes (gx-spec 10.6, 10.7): IPOINT(p0) then ILINE / ITRI / IQUAD.
uint32_t poly(GxDriver& d, uint32_t port, const P* v, int n) {
  d.fbc_w(GX_FBC_IPOINTABSY, uint32_t(v[0].y));
  d.fbc_w(GX_FBC_IPOINTABSX, uint32_t(v[0].x));
  for (int i = 1; i < n; i++) {
    d.fbc_w(port + 4, uint32_t(v[i].y));
    d.fbc_w(port, uint32_t(v[i].x));
  }
  return d.issue_draw();
}

uint32_t quad(GxDriver& d, P a, P b, P c, P e) {
  const P v[4] = {a, b, c, e};
  return poly(d, GX_FBC_IQUADABSX, v, 4);
}

bool refused(uint32_t s) { return s & 0x80000000u; }

}  // namespace

// Every octant and the slopes where ties decide (1/2, 2, 1), points, both
// POLYG modes.
TEST(draw_poly_lines) {
  gx_setup(env, 30);
  GxDriver& d = env.drv();
  const P c{300, 300};
  const P ends[] = {{400, 300}, {400, 350}, {400, 400}, {350, 400}, {300, 400}, {250, 400},
                    {200, 400}, {200, 350}, {200, 300}, {200, 250}, {200, 200}, {250, 200},
                    {300, 200}, {350, 200}, {400, 200}, {400, 250}, {307, 303}, {303, 307},
                    {301, 300}, {300, 301}, {399, 337}, {211, 271}, {300, 300}};
  int i = 0, sw = 0;
  for (uint32_t rop : {kOverlap, kNonOverlap}) {
    d.fbc_w(GX_FBC_RASTEROP, rop);
    for (const P& e : ends) {
      d.fbc_w(GX_FBC_FCOLOR, uint32_t(0x10 + i++));
      const P v[2] = {rop == kOverlap ? c : P{c.x + 300, c.y}, rop == kOverlap ? e : P{e.x + 300, e.y}};
      sw += refused(poly(d, GX_FBC_ILINEABSX, v, 2));
    }
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  note(std::to_string(env.ref().draws) + " drawn, " + std::to_string(sw) + " refused");
  if (env.has_poly()) CHECK_EQ(sw, 0);
}

// Triangles, the hourglass (gx-spec 3.4: drawn by the hardware), quads with
// edges crossing, NONOVERLAP neighbours that must not share a pixel.
TEST(draw_poly_shapes) {
  gx_setup(env, 31);
  GxDriver& d = env.drv();
  int sw = 0;
  for (uint32_t rop : {kOverlap, kNonOverlap}) {
    const int o = rop == kOverlap ? 0 : 450;
    d.fbc_w(GX_FBC_RASTEROP, rop);
    d.fbc_w(GX_FBC_FCOLOR, 0x21);
    const P t[3] = {{10 + o, 10}, {200 + o, 40}, {90 + o, 170}};
    sw += refused(poly(d, GX_FBC_ITRIABSX, t, 3));
    d.fbc_w(GX_FBC_FCOLOR, 0x42);
    sw += refused(quad(d, {220 + o, 10}, {320 + o, 10}, {220 + o, 110}, {320 + o, 110}));   // hourglass
    d.fbc_w(GX_FBC_FCOLOR, 0x63);
    sw += refused(quad(d, {10 + o, 200}, {150 + o, 215}, {160 + o, 330}, {5 + o, 300}));
    // two triangles sharing an edge, in XOR: NONOVERLAP leaves no double pixel
    d.fbc_w(GX_FBC_RASTEROP, (rop & ~0xffffu) | 0x6666u);
    d.fbc_w(GX_FBC_FCOLOR, 0xff);
    const P a[3] = {{200 + o, 200}, {400 + o, 230}, {250 + o, 400}};
    const P b[3] = {{400 + o, 230}, {250 + o, 400}, {420 + o, 380}};
    sw += refused(poly(d, GX_FBC_ITRIABSX, a, 3));
    sw += refused(poly(d, GX_FBC_ITRIABSX, b, 3));
    // a thin sliver, and a quad whose two vertices coincide (a triangle)
    sw += refused(quad(d, {30 + o, 500}, {400 + o, 503}, {401 + o, 504}, {31 + o, 501}));
    sw += refused(quad(d, {50 + o, 600}, {300 + o, 620}, {300 + o, 620}, {120 + o, 800}));
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  note(std::to_string(env.ref().draws) + " drawn, " + std::to_string(sw) + " refused");
  if (env.has_poly()) CHECK_EQ(sw, 0);
  else CHECK_EQ(sw, 14);
}

// Axis-aligned edges that do not make a rectangle: an L-shaped walk is not
// its bounding box.
TEST(draw_poly_aligned_not_rect) {
  gx_setup(env, 32);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, kOverlap);
  d.fbc_w(GX_FBC_FCOLOR, 0x5a);
  const uint32_t s1 = quad(d, {100, 100}, {200, 100}, {200, 200}, {200, 100});
  const uint32_t s2 = quad(d, {300, 300}, {300, 400}, {300, 300}, {400, 300});
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  CHECK_EQ(refused(s1) || refused(s2), !env.has_poly());
}

// More than two edges on a scan line: DRAW_SOFTWARE whatever HAS_POLY says.
TEST(draw_poly_four_edges_sw) {
  gx_setup(env, 33);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_RASTEROP, kOverlap);
  const uint32_t s = quad(d, {100, 100}, {200, 250}, {300, 100}, {200, 200});   // a V: four edges at y = 150
  CHECK(refused(s));
  CHECK(s & GX_FBC_STATUS_DRAW_SOFTWARE_FIELD);
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// Vertices far outside the clip window and the screen, up to the
// coordinate limit: the walk starts off screen and is clipped.
TEST(draw_poly_far) {
  gx_setup(env, 34);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_CLIPMINX, 100);
  d.fbc_w(GX_FBC_CLIPMINY, 50);
  d.fbc_w(GX_FBC_CLIPMAXX, 900);
  d.fbc_w(GX_FBC_CLIPMAXY, 700);
  int sw = 0;
  d.fbc_w(GX_FBC_RASTEROP, kNonOverlap | 0x6666u);
  d.fbc_w(GX_FBC_FCOLOR, 0x0f);
  const P t[3] = {{-16000, -16384}, {16383, -9000}, {300, 16383}};
  sw += refused(poly(d, GX_FBC_ITRIABSX, t, 3));
  d.fbc_w(GX_FBC_RASTEROP, kOverlap | 0x6666u);
  d.fbc_w(GX_FBC_FCOLOR, 0xf0);
  const P l[2] = {{-16384, 16383}, {16383, -16384}};
  sw += refused(poly(d, GX_FBC_ILINEABSX, l, 2));
  const P l2[2] = {{-5000, 400}, {16000, 401}};
  sw += refused(poly(d, GX_FBC_ILINEABSX, l2, 2));
  sw += refused(quad(d, {500, -3000}, {600, -3000}, {16000, 690}, {-16000, 700}));
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  note(std::to_string(env.ref().draws) + " drawn, " + std::to_string(sw) + " refused");
  if (env.has_poly()) CHECK_EQ(sw, 0);
}

// Random points, lines, triangles and quads through every indexed port,
// absolute and relative, under random attributes and clip windows.
TEST(draw_poly_random) {
  gx_setup(env, 35);
  Rng rng(61);
  GxDriver& d = env.drv();
  int sw = 0, tried = 0;
  uint32_t wx0 = 0, wy0 = 0, wx1 = 1151, wy1 = 899;   // the clip window
  for (int i = 0; i < 400; i++) {
    if (rng.range(0, 1)) {
      uint32_t rop = rng.u32() & ~0x00c20000u;   // ATTR ignore, boolean
      if (rng.range(0, 1)) rop = (rop & ~0x0f000000u) | (2u << 26);   // solid source
      d.fbc_w(GX_FBC_RASTEROP, rop);
    }
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_FCOLOR, rng.u32());
    if (rng.range(0, 2) == 0) d.fbc_w(GX_FBC_BCOLOR, rng.u32());
    if (rng.range(0, 5) == 0) d.fbc_w(GX_FBC_PLANEMASK, rng.u32());
    if (rng.range(0, 5) == 0) d.fbc_w(GX_FBC_PATTALIGN, rng.u32() & 0x000f000f);
    if (rng.range(0, 5) == 0)
      for (uint32_t p = 0; p < 8; p++) d.fbc_w(GX_FBC_PATTERN0 + 4 * p, rng.u32());
    if (rng.range(0, 9) == 0) {
      // a clip window inside the screen, or the screen itself
      const bool full = rng.range(0, 1);
      wx0 = full ? 0 : rng.range(0, 400);
      wy0 = full ? 0 : rng.range(0, 300);
      wx1 = full ? 1151 : wx0 + rng.range(100, 750);
      wy1 = full ? 899 : wy0 + rng.range(100, 600);
      d.fbc_w(GX_FBC_CLIPMINX, wx0);
      d.fbc_w(GX_FBC_CLIPMINY, wy0);
      d.fbc_w(GX_FBC_CLIPMAXX, wx1);
      d.fbc_w(GX_FBC_CLIPMAXY, wy1);
    }
    // vertices: mostly small objects on screen, sometimes huge or far off
    const int scale = rng.range(0, 3) ? 120 : (rng.range(0, 3) ? 1200 : 16000);
    const int cx = int(rng.range(wx0, wx1)), cy = int(rng.range(wy0, wy1));
    auto vtx = [&]() {
      int x = cx + int(rng.range(0, 2 * scale)) - scale;
      int y = cy + int(rng.range(0, 2 * scale)) - scale;
      return P{std::max(-16384, std::min(16383, x)), std::max(-16384, std::min(16383, y))};
    };
    const uint32_t kind = rng.range(0, 3);   // point, line, triangle, quad
    const uint32_t port = GX_FBC_IPOINTABSX + 0x40 * kind;
    const bool rel = rng.range(0, 3) == 0;
    P prev = vtx();
    d.fbc_w(GX_FBC_IPOINTABSY, uint32_t(prev.y));
    d.fbc_w(GX_FBC_IPOINTABSX, uint32_t(prev.x));
    for (uint32_t k = 0; k < kind; k++) {
      const P v = vtx();
      if (rel) {
        d.fbc_w(port + 0x14, uint32_t(v.y - prev.y));
        d.fbc_w(port + 0x10, uint32_t(v.x - prev.x));
      } else {
        d.fbc_w(port + 4, uint32_t(v.y));
        d.fbc_w(port, uint32_t(v.x));
      }
      prev = v;
    }
    tried++;
    {
      const uint32_t st = d.issue_draw();
      sw += refused(st) ? 1 : 0;
    }
    CHECK_DRV(d.ok());
  }
  note(std::to_string(env.ref().draws) + " drawn of " + std::to_string(tried) + ", " +
       std::to_string(sw) + " refused");
  CHECK(env.ref().draws > (env.has_poly() ? 250 : 60));
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

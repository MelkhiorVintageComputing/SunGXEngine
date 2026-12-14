// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The programming recipes of gx-spec 10 and 11, as drivers write them,
// against the reference model; and the memory traffic rules of
// doc/interface.md 4.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

void text_setup(GxDriver& d, uint32_t rop, uint8_t fg, uint8_t bg) {
  d.wait_idle();
  d.fbc_w(GX_FBC_MISC, 0x00140000u);   // EXCLUDE, COLOR1
  d.fbc_w(GX_FBC_RASTEROP, rop);
  d.fbc_w(GX_FBC_FCOLOR, fg);
  d.fbc_w(GX_FBC_BCOLOR, bg);
  d.fbc_w(GX_FBC_AUTOINCX, 0);
  d.fbc_w(GX_FBC_AUTOINCY, 1);
}

}  // namespace

// ---- memory traffic -------------------------------------------------------------

// A solid fill never reads: every access is a write, and every byte written
// lies inside the rectangle (doc/interface.md 4).
TEST(mem_fill_never_reads) {
  gx_setup(env, 50);
  env.fb().clear_log();
  env.drv().fill_rect(13, 7, 700, 40, 0x3c);
  env.drv().fill_rect(1, 100, 2, 300, 0x3d);
  CHECK_DRV(env.drv().wait_idle());
  CHECK_EQ(env.fb().reads(), size_t(0));
  const int pitch = env.ref().pitch();
  for (const auto& a : env.fb().log()) {
    for (int i = 0; i < env.fb().dw_bytes(); i++) {
      if (!(a.sel & (1u << i))) continue;
      const uint32_t off = a.adr + uint32_t(i) - env.cfg().fb_base;
      const int x = int(off % uint32_t(pitch)), y = int(off / uint32_t(pitch));
      const bool in1 = x >= 13 && x <= 700 && y >= 7 && y <= 40;
      const bool in2 = x >= 1 && x <= 2 && y >= 100 && y <= 300;
      CHECK_MSG(in1 || in2, "write outside the rectangles at (" + std::to_string(x) + "," +
                                std::to_string(y) + ")");
    }
  }
  CHECK_EQ(gx_compare(env), std::string());
}

// With a plane mask, the engine must read (read-modify-write), and still
// writes only inside the rectangle.
TEST(mem_planemask_rmw) {
  gx_setup(env, 51);
  env.drv().fbc_w(GX_FBC_PLANEMASK, 0x0f);
  env.fb().clear_log();
  env.drv().fbc_w(GX_FBC_RASTEROP, 0xE980FF00u);   // PLANE = MASK
  env.drv().fbc_w(GX_FBC_FCOLOR, 0xa5);
  env.drv().fbc_w(GX_FBC_IRECTABSY, 3);
  env.drv().fbc_w(GX_FBC_IRECTABSX, 5);
  env.drv().fbc_w(GX_FBC_IRECTABSY, 9);
  env.drv().fbc_w(GX_FBC_IRECTABSX, 300);
  env.drv().issue_draw();
  CHECK_DRV(env.drv().wait_idle());
  CHECK(env.fb().reads() > 0);
  CHECK_EQ(gx_compare(env), std::string());
}

// Rows of a wide fill go out as bursts (Wishbone) or runs of commands (LiteDRAM).
TEST(mem_fill_bursts) {
  gx_setup(env, 52);
  env.fb().clear_log();
  env.drv().fill_rect(0, 0, 1151, 3, 0x11);
  CHECK_DRV(env.drv().wait_idle());
  if (env.litedram()) {
    // a command per word; cmd.last ends each run (a chunk)
    const size_t runs = env.ldr()->last_flags();
    note(std::to_string(env.ldr()->commands()) + " commands in " + std::to_string(runs) + " runs");
    CHECK_EQ(env.ldr()->commands(), env.fb().writes());
    CHECK(runs * 2 < env.fb().writes());
  } else {
    size_t burst = 0;
    for (const auto& a : env.fb().log())
      if (a.cti == WbFbMem::kCtiIncr) burst++;
    note(std::to_string(burst) + " of " + std::to_string(env.fb().writes()) + " beats in bursts");
    CHECK(burst * 2 > env.fb().writes());
  }
  CHECK_EQ(gx_compare(env), std::string());
}

// ---- gx-spec 10 ---------------------------------------------------------------------

// 10.2: Linux's NONOVERLAP fill, far edges excluded.
TEST(recipe_fill_nonoverlap) {
  gx_setup(env, 53);
  GxDriver& d = env.drv();
  d.wait_idle();
  d.fbc_w(GX_FBC_RASTEROP, 0xEA80FF00u);
  d.fbc_w(GX_FBC_FCOLOR, 0x5e);
  d.fbc_w(GX_FBC_IRECTABSY, 40);
  d.fbc_w(GX_FBC_IRECTABSX, 30);
  d.fbc_w(GX_FBC_IRECTABSY, 40 + 17);
  d.fbc_w(GX_FBC_IRECTABSX, 30 + 100);
  d.issue_draw();
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  const auto& v = env.fb().image();
  const int p = env.ref().pitch();
  CHECK_EQ(int(v[size_t(56 * p + 129)]), 0x5e);
  CHECK_NE(int(v[size_t(57 * p + 129)]), 0x5e);
}

// 10.2: Sun pixrect: masks left at IGNORE, the clip window is the rectangle.
TEST(recipe_fill_pixrect) {
  gx_setup(env, 54);
  GxDriver& d = env.drv();
  d.wait_idle();
  d.fbc_w(GX_FBC_RASTEROP, 0xF2806666u);   // pixrect's reset value
  d.fbc_w(GX_FBC_RASTEROP, 0x0980CC00u);
  d.fbc_w(GX_FBC_PLANEMASK, 0x7f);
  d.fbc_w(GX_FBC_PIXELMASK, 0xfff0ffffu);
  d.fbc_w(GX_FBC_FCOLOR, 0x91);
  d.fbc_w(GX_FBC_CLIPMINX, 200);
  d.fbc_w(GX_FBC_CLIPMINY, 100);
  d.fbc_w(GX_FBC_CLIPMAXX, 263);
  d.fbc_w(GX_FBC_CLIPMAXY, 140);
  d.fbc_w(GX_FBC_IRECTABSY, 100);
  d.fbc_w(GX_FBC_IRECTABSX, 200);
  d.fbc_w(GX_FBC_IRECTABSY, 140);
  d.fbc_w(GX_FBC_IRECTABSX, 263);
  d.issue_draw();
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// sundiag's cg6 polygon test (cg6_polygons.c): a grid of hourglasses
// (0,0) (100,0) (0,100) (100,100), drawn by cg6_polygon_2's register sequence
// (RASTEROFF = the offset, IPOINT then IQUAD x3, NONOVERLAP), must equal
// pixrect's software fill (pr_polygon2.c) bit for bit.  For this quad that is,
// on rows 0..99, the pixels from min(y, 100 - y) to max(y, 100 - y) - 1
// (checked against pr_polygon2.c compiled as it stands: errata 10).
TEST(recipe_sundiag_hourglass) {
  gx_setup(env, 55);
  GxDriver& d = env.drv();
  const int w = 1152, h = 900, pitch = env.ref().pitch();
  d.fill_rect(0, 0, w, h, 0x00);
  int sw = 0, n = 0;
  for (int dy = 10, down = 0; down < h / 125; down++, dy += 125)
    for (int dx = 10, across = 0; across < w / 125; across++, dx += 125, n++) {
      d.fbc_w(GX_FBC_RASTEROFFX, uint32_t(dx));
      d.fbc_w(GX_FBC_RASTEROFFY, uint32_t(dy));
      d.fbc_w(GX_FBC_FCOLOR, uint32_t(0x40 + n));
      d.wait_idle();
      d.fbc_w(GX_FBC_STATUS, 0);
      d.fbc_w(GX_FBC_RASTEROP, 0x0A80CC00u);   // PATT ONES, NONOVERLAP, PIX_SRC
      d.fbc_w(GX_FBC_PLANEMASK, 0xff);
      d.fbc_w(GX_FBC_CLIPCHECK, 0);
      d.fbc_w(GX_FBC_CLIPMINX, 0);
      d.fbc_w(GX_FBC_CLIPMINY, 0);
      d.fbc_w(GX_FBC_CLIPMAXX, uint32_t(w - 1));
      d.fbc_w(GX_FBC_CLIPMAXY, uint32_t(h - 1));
      d.fbc_w(GX_FBC_IPOINTABSY, 0);
      d.fbc_w(GX_FBC_IPOINTABSX, 0);
      d.fbc_w(GX_FBC_IQUADABSY, 0);
      d.fbc_w(GX_FBC_IQUADABSX, 100);
      d.fbc_w(GX_FBC_IQUADABSY, 100);
      d.fbc_w(GX_FBC_IQUADABSX, 0);
      d.fbc_w(GX_FBC_IQUADABSY, 100);
      d.fbc_w(GX_FBC_IQUADABSX, 100);
      sw += d.issue_draw() >> 31;
    }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
  if (!env.has_poly()) {
    CHECK_EQ(sw, n);
    return;
  }
  CHECK_EQ(sw, 0);
  // pixrect's result, independent of the model
  Bytes want(size_t(pitch) * size_t(h), 0x00);
  int set = 0;
  for (int i = 0; i < n; i++) {
    const int ox = 10 + 125 * (i % (w / 125)), oy = 10 + 125 * (i / (w / 125));
    for (int y = 0; y < 100; y++)
      for (int x = std::min(y, 100 - y); x < std::max(y, 100 - y); x++, set++)
        want[size_t(oy + y) * size_t(pitch) + size_t(ox + x)] = uint8_t(0x40 + i);
  }
  CHECK_EQ(set, 63 * 5000);
  const Bytes& img = env.fb().image();
  int diff = 0;
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) diff += img[size_t(y) * size_t(pitch) + size_t(x)] != want[size_t(y) * size_t(pitch) + size_t(x)];
  CHECK_EQ(diff, 0);
  note(std::to_string(n) + " hourglasses, " + std::to_string(set) + " pixels");
}

// 10.4: opaque and transparent text, 32-bit and pixrect's 16-bit rows.
TEST(recipe_text) {
  gx_setup(env, 55);
  GxDriver& d = env.drv();
  Rng rng(56);
  for (int g = 0; g < 40; g++) {
    text_setup(d, g & 1 ? 0xA980EE22u : 0xA980FC30u, uint8_t(rng.u32()), uint8_t(rng.u32()));
    const int x = int(rng.range(0, 1140)), y = int(rng.range(0, 880));
    const int w = (g & 2) ? 12 : 16;
    d.fbc_w(GX_FBC_X0, uint32_t(x));
    d.fbc_w(GX_FBC_X1, uint32_t(x + w - 1));
    d.fbc_w(GX_FBC_Y0, uint32_t(y));
    for (int r = 0; r < 22; r++) d.fbc_w(GX_FBC_FONT, (rng.u32() & 0xffff) << 16);
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// 10.4: a bitmap wider than 32, AUTOINCX = 32, the clip window trimming the
// last word.
TEST(recipe_wide_bitmap) {
  gx_setup(env, 57);
  GxDriver& d = env.drv();
  Rng rng(58);
  text_setup(d, 0xA980FC30u, 0xf0, 0x0f);
  const int x = 333, y = 222, w = 75, h = 10;
  d.fbc_w(GX_FBC_CLIPMAXX, uint32_t(x + w - 1));
  d.fbc_w(GX_FBC_AUTOINCX, 32);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  for (int r = 0; r < h; r++) {
    d.fbc_w(GX_FBC_X0, uint32_t(x));
    d.fbc_w(GX_FBC_X1, uint32_t(x + 31));
    d.fbc_w(GX_FBC_Y0, uint32_t(y + r));
    for (int k = 0; k < (w + 31) / 32; k++) d.fbc_w(GX_FBC_FONT, rng.u32());
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// 10.4: Sun's stencil, PIXELMASK (aligned to x mod 32) between FONT writes,
// without waiting for idle (gx-spec 11).
TEST(recipe_stencil) {
  gx_setup(env, 59);
  GxDriver& d = env.drv();
  Rng rng(60);
  text_setup(d, 0xB980FC30u, 0x77, 0x22);   // PIXEL = MASK
  const int x = 517, y = 300;
  d.fbc_w(GX_FBC_X0, uint32_t(x));
  d.fbc_w(GX_FBC_X1, uint32_t(x + 31));
  d.fbc_w(GX_FBC_Y0, uint32_t(y));
  for (int r = 0; r < 30; r++) {
    const uint32_t m = rng.u32();
    d.fbc_w(GX_FBC_PIXELMASK, (m >> (x & 31)) | (m << (32 - (x & 31))));
    d.fbc_w(GX_FBC_FONT, rng.u32());
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// 10.5: 8-bit upload, then readback of what was written.
TEST(recipe_upload_readback) {
  gx_setup(env, 61);
  GxDriver& d = env.drv();
  Rng rng(62);
  const int x = 401, y = 77, w = 23, h = 9;
  std::vector<uint32_t> words;
  d.wait_idle();
  d.fbc_w(GX_FBC_MISC, 0x00120000u);
  d.fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  d.fbc_w(GX_FBC_FCOLOR, 0xff);
  d.fbc_w(GX_FBC_BCOLOR, 0x00);
  d.fbc_w(GX_FBC_AUTOINCX, 4);
  d.fbc_w(GX_FBC_AUTOINCY, 0);
  for (int r = 0; r < h; r++) {
    d.fbc_w(GX_FBC_X0, uint32_t(x));
    d.fbc_w(GX_FBC_X1, uint32_t(x + 3));
    d.fbc_w(GX_FBC_Y0, uint32_t(y + r));
    for (int k = 0; k < (w + 3) / 4; k++) {
      words.push_back(rng.u32());
      d.fbc_w(GX_FBC_FONT, words.back());
    }
  }
  size_t i = 0;
  for (int r = 0; r < h; r++) {
    d.fbc_w(GX_FBC_X0, uint32_t(x));
    d.fbc_w(GX_FBC_X1, uint32_t(x + 3));
    d.fbc_w(GX_FBC_Y0, uint32_t(y + r));
    for (int k = 0; k < (w + 3) / 4; k++) CHECK_EQ(d.fbc_r(GX_FBC_FONT), words[i++]);
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// 10.8: pattern fill, opaque and transparent, with alignment.
TEST(recipe_pattern_fill) {
  gx_setup(env, 63);
  GxDriver& d = env.drv();
  Rng rng(64);
  for (int i = 0; i < 12; i++) {
    d.wait_idle();
    for (uint32_t p = 0; p < 8; p++) d.fbc_w(GX_FBC_PATTERN0 + 4 * p, rng.u32());
    d.fbc_w(GX_FBC_PATTALIGN, rng.u32() & 0x000f000f);
    d.fbc_w(GX_FBC_RASTEROP, i & 1 ? 0xAD80FC30u : 0xAD80EE22u);   // PATT = MASK
    d.fbc_w(GX_FBC_FCOLOR, rng.u32());
    d.fbc_w(GX_FBC_BCOLOR, rng.u32());
    const uint32_t x = rng.range(0, 1000), y = rng.range(0, 800);
    d.fbc_w(GX_FBC_IRECTABSY, y);
    d.fbc_w(GX_FBC_IRECTABSX, x);
    d.fbc_w(GX_FBC_IRECTABSY, y + rng.range(0, 90));
    d.fbc_w(GX_FBC_IRECTABSX, x + rng.range(0, 140));
    d.issue_draw();
  }
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

// 10.9: vertical blank by polling MISC.
TEST(recipe_vblank_poll) {
  GxDriver& d = env.drv();
  if (env.has_sys()) {
    d.thc_w(GX_THC_HCHD, 0x00010008);
    d.thc_w(GX_THC_HCVS, 0x00010002);
    d.thc_w(GX_THC_HCVD, 0x00030008);
  }
  d.fbc_w(GX_FBC_MISC, 0x00080000u);
  CHECK(!(d.fbc_r(GX_FBC_MISC) & 0x00080000u));
  bool seen = false;
  for (int i = 0; i < 400 && !seen; i++) {
    if (!env.has_sys() && i == 50) {
      env.dut()->dut_ext_vblank_i = 1;
      env.tick();
      env.dut()->dut_ext_vblank_i = 0;
    }
    seen = d.fbc_r(GX_FBC_MISC) & 0x00080000u;
  }
  CHECK(seen);
  CHECK_DRV(d.ok());
}

// ---- gx-spec 11: context switching -----------------------------------------------

// Save a context the way Sun's drivers do, scramble everything, restore it in
// their order (STATUS last), and read it all back.
TEST(recipe_context_switch) {
  gx_setup(env, 65);
  GxDriver& d = env.drv();
  Rng rng(66);
  // a context worth saving
  const uint32_t fbc_regs[] = {
      GX_FBC_CLIPCHECK, GX_FBC_X0, GX_FBC_Y0, GX_FBC_X1, GX_FBC_Y1, GX_FBC_X2, GX_FBC_Y2,
      GX_FBC_X3, GX_FBC_Y3, GX_FBC_RASTEROFFX, GX_FBC_RASTEROFFY, GX_FBC_AUTOINCX,
      GX_FBC_AUTOINCY, GX_FBC_CLIPMINX, GX_FBC_CLIPMINY, GX_FBC_CLIPMAXX, GX_FBC_CLIPMAXY,
      GX_FBC_FCOLOR, GX_FBC_BCOLOR, GX_FBC_RASTEROP, GX_FBC_PLANEMASK, GX_FBC_PIXELMASK,
      GX_FBC_PATTALIGN, GX_FBC_PATTERN0, GX_FBC_PATTERN0 + 4, GX_FBC_PATTERN0 + 8,
      GX_FBC_PATTERN0 + 12, GX_FBC_PATTERN0 + 16, GX_FBC_PATTERN0 + 20, GX_FBC_PATTERN0 + 24,
      GX_FBC_PATTERN0 + 28};
  for (uint32_t r : fbc_regs) d.fbc_w(r, rng.u32() & (r == GX_FBC_PATTALIGN ? 0x000f000fu : ~0u));
  d.fbc_w(GX_FBC_MISC, 0x00140000u);
  d.fbc_w(GX_FBC_STATUS, GX_FBC_STATUS_ACC_PICK_FIELD);
  for (int b = 0; b < 2; b++) {
    d.tec_w(GX_TEC_VDC_MATRIX, b ? 0xA000u : 0x8000u);
    for (uint32_t i = 0; i < 64; i++) d.tec_w(GX_TEC_DATA0 + 4 * i, rng.u32());
  }
  d.tec_w(GX_TEC_MV_MATRIX, rng.u32());
  d.tec_w(GX_TEC_CLIPCHECK, rng.u32());
  d.tec_w(GX_TEC_VDC_MATRIX, rng.u32());

  // save
  d.wait_idle();
  std::vector<uint32_t> fbc_save, tec_save[2];
  const uint32_t status = d.fbc_r(GX_FBC_STATUS);
  const uint32_t misc = d.fbc_r(GX_FBC_MISC);
  for (uint32_t r : fbc_regs) fbc_save.push_back(d.fbc_r(r));
  const uint32_t mv = d.tec_r(GX_TEC_MV_MATRIX), clip = d.tec_r(GX_TEC_CLIPCHECK),
                 vdc = d.tec_r(GX_TEC_VDC_MATRIX);
  for (int b = 0; b < 2; b++) {
    d.tec_w(GX_TEC_VDC_MATRIX, b ? 0xA000u : 0x8000u);
    for (uint32_t i = 0; i < 64; i++) tec_save[b].push_back(d.tec_r(GX_TEC_DATA0 + 4 * i));
  }

  // another context runs
  for (uint32_t r : fbc_regs) d.fbc_w(r, rng.u32() & (r == GX_FBC_PATTALIGN ? 0x000f000fu : ~0u));
  d.fbc_w(GX_FBC_MISC, 0x00220000u);
  d.fbc_w(GX_FBC_STATUS, 0x80000000u | GX_FBC_STATUS_ACC_PICK_FIELD);
  for (int b = 0; b < 2; b++) {
    d.tec_w(GX_TEC_VDC_MATRIX, b ? 0xA000u : 0x8000u);
    for (uint32_t i = 0; i < 64; i++) d.tec_w(GX_TEC_DATA0 + 4 * i, rng.u32());
  }

  // restore: TEC data, TEC MV/CLIP/VDC, FBC registers, MISC, STATUS last
  d.wait_idle();
  for (int b = 0; b < 2; b++) {
    d.tec_w(GX_TEC_VDC_MATRIX, b ? 0xA000u : 0x8000u);
    for (uint32_t i = 0; i < 64; i++) d.tec_w(GX_TEC_DATA0 + 4 * i, tec_save[b][i]);
  }
  d.tec_w(GX_TEC_MV_MATRIX, mv);
  d.tec_w(GX_TEC_CLIPCHECK, clip);
  d.tec_w(GX_TEC_VDC_MATRIX, vdc);
  for (size_t i = 0; i < fbc_save.size(); i++) d.fbc_w(fbc_regs[i], fbc_save[i]);
  d.fbc_w(GX_FBC_MISC, misc | GX_FBC_MISC_INDEX_MOD_FIELD);
  d.fbc_w(GX_FBC_STATUS, status & ~0x80000000u);

  // compare
  for (size_t i = 0; i < fbc_save.size(); i++) CHECK_EQ(d.fbc_r(fbc_regs[i]), fbc_save[i]);
  CHECK_EQ(d.fbc_r(GX_FBC_MISC), misc);
  CHECK_EQ(d.fbc_r(GX_FBC_STATUS) & ~0x30000000u, status & ~0x30000000u);
  CHECK_EQ(d.tec_r(GX_TEC_MV_MATRIX), mv);
  CHECK_EQ(d.tec_r(GX_TEC_CLIPCHECK), clip);
  for (int b = 0; b < 2; b++) {
    d.tec_w(GX_TEC_VDC_MATRIX, b ? 0xA000u : 0x8000u);
    for (uint32_t i = 0; i < 64; i++) CHECK_EQ(d.tec_r(GX_TEC_DATA0 + 4 * i), tec_save[b][i]);
  }
  CHECK_DRV(d.ok());
}

}  // namespace rtb

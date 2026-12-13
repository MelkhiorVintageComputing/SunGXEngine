// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M1: register behaviour, checked access by access against the reference
// model (the driver's mirror compares every read).

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

// Reset values: the model starts from QEMU's (doc/interface.md).
TEST(reg_reset_values) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  const uint32_t regs[] = {GX_FBC_CONFIG, GX_FBC_MISC, GX_FBC_CLIPCHECK, GX_FBC_STATUS,
                           GX_FBC_RASTEROP, GX_FBC_PLANEMASK, GX_FBC_PIXELMASK,
                           GX_FBC_PATTALIGN, GX_FBC_X0, GX_FBC_Y3, GX_FBC_CLIPMAXX};
  for (uint32_t r : regs) env.drv().fbc_r(r);
  CHECK_DRV(env.drv().ok());
}

// Every FBC register, written with random values and read back; reads of
// the issue registers are left out (they draw).
TEST(reg_random_rw) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  Rng rng(7);
  std::vector<uint32_t> offs;
  for (uint32_t o = 0; o < 0x200; o += 4) {
    if (o == GX_FBC_DRAWSTATUS || o == GX_FBC_BLITSTATUS || o == GX_FBC_FONT) continue;
    offs.push_back(o);
  }
  for (int i = 0; i < 600; i++) {
    const uint32_t o = offs[rng.range(0, uint32_t(offs.size() - 1))];
    uint32_t v = rng.u32();
    if (o == GX_FBC_STATUS) v &= ~0x80000000u;
    if (rng.range(0, 1)) env.drv().fbc_w(o, v);
    else env.drv().fbc_r(o);
    CHECK_DRV(env.drv().ok());
  }
}

// MISC and RASTEROP: a 0 in a 2-bit field leaves it alone (gx-spec 3.1).
TEST(reg_misc_merge) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  env.drv().fbc_w(GX_FBC_MISC, 0x00040000u);    // DATA = COLOR1 only
  const uint32_t m = env.drv().fbc_r(GX_FBC_MISC);
  CHECK_EQ((m >> 17) & 3u, 2u);
  CHECK_EQ((m >> 20) & 3u, 1u);                 // EXCLUDE kept
  env.drv().fbc_w(GX_FBC_MISC, 0x00000040u | (2u << 4));   // INDEX_MOD, INDEX 2
  CHECK_EQ((env.drv().fbc_r(GX_FBC_MISC) >> 4) & 3u, 2u);
  env.drv().fbc_w(GX_FBC_RASTEROP, 0x0000ccccu);
  CHECK_EQ(env.drv().fbc_r(GX_FBC_RASTEROP), 0xa900ccccu);
  CHECK_DRV(env.drv().ok());
}

// Vertex ports: absolute, relative, the index ring (Table 3-1).
TEST(reg_vertex_ports) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  Rng rng(3);
  env.drv().fbc_w(GX_FBC_RASTEROFFX, 100);
  env.drv().fbc_w(GX_FBC_RASTEROFFY, uint32_t(-50));
  for (int i = 0; i < 400; i++) {
    const uint32_t obj = rng.range(0, 4);
    const uint32_t rel = rng.range(0, 1);
    const uint32_t c = rng.range(0, 2);
    const uint32_t off = 0x800 + obj * 0x40 + rel * 0x10 + c * 4;
    env.drv().fbc_w(off, rng.range(0, 1) ? rng.range(0, 1200) : rng.u32());
    if (rng.range(0, 3) == 0)
      env.drv().fbc_r(GX_FBC_X0 + 0x10 * rng.range(0, 3) + 4 * rng.range(0, 1));
    if (rng.range(0, 7) == 0) env.drv().fbc_r(GX_FBC_MISC);
    if (rng.range(0, 7) == 0) env.drv().fbc_r(GX_FBC_STATUS);
    CHECK_DRV(env.drv().ok());
  }
}

TEST(reg_status_acc) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  env.drv().fbc_w(GX_FBC_STATUS, GX_FBC_STATUS_ACC_PICK_FIELD | GX_FBC_STATUS_ACC_OVERFLOW_FIELD);
  CHECK(env.drv().fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_ACC_PICK_FIELD);
  env.drv().fbc_w(GX_FBC_STATUS, 0x80000000u | GX_FBC_STATUS_ACC_PICK_FIELD);
  const uint32_t s = env.drv().fbc_r(GX_FBC_STATUS);
  CHECK(!(s & GX_FBC_STATUS_ACC_PICK_FIELD));
  CHECK(s & GX_FBC_STATUS_ACC_OVERFLOW_FIELD);
  CHECK_DRV(env.drv().ok());
}

// The TEC data window and its INTERNAL1 bank (context save/restore).
TEST(reg_tec_context) {
  env.ref().config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  env.drv().set_mirror(&env.ref());
  for (int bank = 0; bank < 2; bank++) {
    env.drv().tec_w(GX_TEC_VDC_MATRIX, bank ? (5u << 13) : 0u);
    for (uint32_t i = 0; i < 64; i++) env.drv().tec_w(GX_TEC_DATA0 + 4 * i, i * 0x01010101u + uint32_t(bank));
  }
  for (int bank = 0; bank < 2; bank++) {
    env.drv().tec_w(GX_TEC_VDC_MATRIX, bank ? (5u << 13) : 0u);
    for (uint32_t i = 0; i < 64; i++) env.drv().tec_r(GX_TEC_DATA0 + 4 * i);
  }
  env.drv().tec_w(GX_TEC_MV_MATRIX, 0x1234);
  env.drv().tec_w(GX_TEC_CLIPCHECK, 0x5678);
  for (uint32_t i = 0; i < 4; i++) env.drv().tec_w(GX_TEC_COMMAND0 + 4 * i, 0xabc0u + i);
  env.drv().tec_r(GX_TEC_MV_MATRIX);
  env.drv().tec_r(GX_TEC_CLIPCHECK);
  for (uint32_t i = 0; i < 4; i++) env.drv().tec_r(GX_TEC_COMMAND0 + 4 * i);
  CHECK_DRV(env.drv().ok());
}

// The classifier on random quads, blits and clip windows: DRAWSTATUS and
// BLITSTATUS read with everything hidden or refused, so nothing is drawn
// unless the model draws too.
TEST(reg_classify_random) {
  gx_setup(env, 11);
  Rng rng(5);
  for (int i = 0; i < 300; i++) {
    auto coord = [&]() -> uint32_t {
      switch (rng.range(0, 3)) {
        case 0: return rng.range(0, 1300);
        case 1: return uint32_t(int32_t(rng.range(0, 40000)) - 20000);
        case 2: return rng.u32();
        default: return rng.range(0, 40);
      }
    };
    for (int v = 0; v < 4; v++) {
      env.drv().fbc_w(GX_FBC_X0 + 0x10 * uint32_t(v), coord());
      env.drv().fbc_w(GX_FBC_Y0 + 0x10 * uint32_t(v), coord());
    }
    if (rng.range(0, 3) == 0) {
      env.drv().fbc_w(GX_FBC_CLIPMINX, rng.range(0, 600));
      env.drv().fbc_w(GX_FBC_CLIPMINY, rng.range(0, 600));
      env.drv().fbc_w(GX_FBC_CLIPMAXX, rng.range(0, 1300));
      env.drv().fbc_w(GX_FBC_CLIPMAXY, rng.range(0, 1000));
    }
    if (rng.range(0, 5) == 0) env.drv().fbc_w(GX_FBC_MISC, rng.range(1, 2) << 20);
    if (rng.range(0, 9) == 0) env.drv().fbc_w(GX_FBC_CLIPCHECK, rng.range(0, 1) ? 0x10u : 0u);
    env.drv().fbc_r(GX_FBC_STATUS);
    if (rng.range(0, 1)) env.drv().issue_draw();
    else env.drv().issue_blit();
    CHECK_DRV(env.drv().ok());
  }
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(reg_dac_palette) {
  if (!env.has_sys()) return;
  GxDriver& d = env.drv();
  d.dac_w(0x0, 0x10);
  for (int i = 0; i < 12; i++) d.dac_w(0x4, uint8_t(0x30 + i));
  d.dac_w(0x0, 0x10);
  for (int i = 0; i < 12; i++) CHECK_EQ(int(d.dac_r(0x4)), 0x30 + i);
  d.dac_w(0x0, 0x06);
  d.dac_w(0x8, 0x43);
  d.dac_w(0x0, 0x06);
  CHECK_EQ(int(d.dac_r(0x8)), 0x43);
  CHECK_DRV(d.ok());
}

TEST(reg_thc_vblank_irq) {
  if (!env.has_sys()) return;
  GxDriver& d = env.drv();
  // a tiny screen so frames come fast (UNIT_CLKS = 1 in the bench)
  d.thc_w(GX_THC_HCHD, 0x00010008);
  d.thc_w(GX_THC_HCVS, 0x00010002);
  d.thc_w(GX_THC_HCVD, 0x00030008);
  d.thc_w(GX_THC_HCMISC, 0x04a0);   // VIDEO, SYNCEN, INTEN
  bool seen = false;
  for (int i = 0; i < 2000 && !seen; i++) {
    env.tick();
    seen = env.irq();
  }
  CHECK(seen);
  CHECK(d.thc_r(GX_THC_HCMISC) & 0x10u);
  CHECK(d.fbc_r(GX_FBC_MISC) & GX_FBC_MISC_VBLANK_OCCURRED_FIELD);
  d.thc_w(GX_THC_HCMISC, 0x04b0);   // W1C INT
  env.tick();
  CHECK(!env.irq());
  CHECK_DRV(d.ok());
}

// FCOLOR, BCOLOR, PLANEMASK and PATTALIGN define fewer than 32 bits; the
// rest is stored and read back as written (errata #11: SunView reads them
// back).  Drawing uses the defined bits only.
TEST(reg_attr_full_word) {
  gx_setup(env, 40);
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_FCOLOR, 0xa5a5a55au);
  d.fbc_w(GX_FBC_BCOLOR, 0xffffff00u);
  d.fbc_w(GX_FBC_PLANEMASK, 0x123456ffu);
  d.fbc_w(GX_FBC_PATTALIGN, 0x00100010u);   // pixrect's "16": aligns as 0
  CHECK_EQ(d.fbc_r(GX_FBC_FCOLOR), 0xa5a5a55au);
  CHECK_EQ(d.fbc_r(GX_FBC_BCOLOR), 0xffffff00u);
  CHECK_EQ(d.fbc_r(GX_FBC_PLANEMASK), 0x123456ffu);
  CHECK_EQ(d.fbc_r(GX_FBC_PATTALIGN), 0x00100010u);
  d.fbc_w(GX_FBC_RASTEROP, 0xEC80CCCCu);   // pattern MASK, plane MASK: source
  for (uint32_t p = 0; p < 8; p++) d.fbc_w(GX_FBC_PATTERN0 + 4 * p, 0x8001c003u * (p + 1));
  d.fbc_w(GX_FBC_IRECTABSY, 20);
  d.fbc_w(GX_FBC_IRECTABSX, 30);
  d.fbc_w(GX_FBC_IRECTABSY, 60);
  d.fbc_w(GX_FBC_IRECTABSX, 90);
  d.issue_draw();
  CHECK_DRV(d.ok());
  CHECK_EQ(gx_compare(env), std::string());
}

TEST(reg_prom_init) {
  if (!env.has_sys()) return;
  env.drv().prom_init();
  CHECK_DRV(env.drv().ok());
  CHECK_EQ((env.drv().fhc_r() >> 11) & 3u, 1u);
  CHECK_EQ(env.drv().thc_r(GX_THC_CURSOR_XY), 0xffe0ffe0u);
}

}  // namespace rtb

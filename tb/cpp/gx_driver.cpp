// SPDX-License-Identifier: CERN-OHL-S-2.0

#include "gx_driver.h"

#include <cstdio>

#include "ref_gx.h"

namespace rtb {

namespace {

constexpr uint32_t kTiming = GX_FBC_STATUS_BUSY_FIELD | GX_FBC_STATUS_FULL_FIELD;

// Status bits that depend on timing: BUSY and FULL, and, while the engine is
// busy, ACC_PICK (the engine finds a DRAW or BLIT's hit when it walks the
// object; the model knows at once).
uint32_t timing(uint32_t dut) {
  return kTiming | (dut & GX_FBC_STATUS_BUSY_FIELD ? GX_FBC_STATUS_ACC_PICK_FIELD : 0u);
}

bool is_status(uint32_t off) {
  return off == GX_FBC_STATUS || off == GX_FBC_DRAWSTATUS || off == GX_FBC_BLITSTATUS;
}

}  // namespace

void GxDriver::fbc_w(uint32_t off, uint32_t v) {
  fbc_.write32(off, v);
  if (fbc_.last_timeout()) {
    char m[80];
    snprintf(m, sizeof(m), "FBC write 0x%04x timed out", off);
    fail(m);
  }
  if (mirror_) mirror_->write(off, v);
}

uint32_t GxDriver::fbc_r(uint32_t off) {
  uint32_t v = fbc_.read32(off);
  if (fbc_.last_timeout()) {
    char m[80];
    snprintf(m, sizeof(m), "FBC read 0x%04x timed out", off);
    fail(m);
  }
  if (mirror_) {
    uint32_t e = mirror_->read(off);
    uint32_t mask = is_status(off) ? ~timing(v) : ~0u;
    // A single-chip GX's TEC LINECOUNT and VDS are the THC's (errata #27),
    // which the model does not hold: the tests check them themselves.
    if (mirror_->single_chip && (off == 0x1000 + GX_TEC_LINECOUNT || off == 0x1000 + GX_TEC_VDS))
      mask = 0;
    // A refusal for FULL alone is retried by the caller; the model is never
    // full, and has issued the command already.
    bool full_refusal = (off == GX_FBC_DRAWSTATUS || off == GX_FBC_BLITSTATUS) &&
                        (v & 0x80000000u) && (v & GX_FBC_STATUS_FULL_FIELD);
    if (!full_refusal && (v & mask) != (e & mask)) {
      char m[120];
      snprintf(m, sizeof(m), "FBC read 0x%04x: DUT 0x%08x, model 0x%08x", off, v, e);
      fail(m);
    }
  }
  return v;
}

void GxDriver::sys_w(uint32_t card, uint32_t v, uint8_t sel) {
  sys_.write32(card - 0x200000, v, sel);
  if (sys_.last_timeout()) fail("system slave write timed out");
}

uint32_t GxDriver::sys_r(uint32_t card) {
  uint32_t v = sys_.read32(card - 0x200000);
  if (sys_.last_timeout()) fail("system slave read timed out");
  return v;
}

bool GxDriver::wait_idle(uint64_t timeout_cycles) {
  for (uint64_t i = 0; i < timeout_cycles; i++) {
    uint32_t s = fbc_.read32(GX_FBC_STATUS);
    if (fbc_.last_timeout()) {
      fail("STATUS read timed out");
      return false;
    }
    if (!(s & GX_FBC_STATUS_BUSY_FIELD)) return true;
  }
  fail("wait_idle timed out");
  return false;
}

uint32_t GxDriver::issue_draw() {
  uint32_t v;
  // The mirror issues once: compare on the accepted read only.
  RefGx* m = mirror_;
  for (;;) {
    mirror_ = nullptr;
    v = fbc_.read32(GX_FBC_DRAWSTATUS);
    mirror_ = m;
    if (fbc_.last_timeout()) {
      fail("DRAWSTATUS read timed out");
      return v;
    }
    if (!(v & 0x80000000u) || !(v & GX_FBC_STATUS_FULL_FIELD)) break;
  }
  if (m) {
    uint32_t e = m->read(GX_FBC_DRAWSTATUS);
    if ((v & ~timing(v)) != (e & ~timing(v))) {
      char s[120];
      snprintf(s, sizeof(s), "DRAWSTATUS: DUT 0x%08x, model 0x%08x", v, e);
      fail(s);
    }
  }
  return v;
}

uint32_t GxDriver::issue_blit() {
  uint32_t v;
  RefGx* m = mirror_;
  for (;;) {
    mirror_ = nullptr;
    v = fbc_.read32(GX_FBC_BLITSTATUS);
    mirror_ = m;
    if (fbc_.last_timeout()) {
      fail("BLITSTATUS read timed out");
      return v;
    }
    if (!(v & 0x80000000u) || !(v & GX_FBC_STATUS_FULL_FIELD)) break;
  }
  if (m) {
    uint32_t e = m->read(GX_FBC_BLITSTATUS);
    if ((v & ~timing(v)) != (e & ~timing(v))) {
      char s[120];
      snprintf(s, sizeof(s), "BLITSTATUS: DUT 0x%08x, model 0x%08x", v, e);
      fail(s);
    }
  }
  return v;
}

uint32_t GxDriver::fill_rect(int x0, int y0, int x1, int y1, uint8_t colour) {
  wait_idle();
  fbc_w(GX_FBC_RASTEROP, 0xA980FF00u);   // PLANE/PIXEL/PATT ONES, OVERLAP, f ? SET : CLR
  fbc_w(GX_FBC_FCOLOR, colour);
  fbc_w(GX_FBC_IRECTABSY, uint32_t(y0));
  fbc_w(GX_FBC_IRECTABSX, uint32_t(x0));
  fbc_w(GX_FBC_IRECTABSY, uint32_t(y1));
  fbc_w(GX_FBC_IRECTABSX, uint32_t(x1));
  return issue_draw();
}

uint32_t GxDriver::blit(int sx, int sy, int dx, int dy, int w, int h) {
  wait_idle();
  fbc_w(GX_FBC_RASTEROP, 0xA980CCCCu);
  fbc_w(GX_FBC_FCOLOR, 0xff);
  fbc_w(GX_FBC_BCOLOR, 0x00);
  fbc_w(GX_FBC_MISC, 0x00200000u | 0x00020000u);   // INCLUDE, COLOR8
  fbc_w(GX_FBC_X0, uint32_t(sx));
  fbc_w(GX_FBC_Y0, uint32_t(sy));
  fbc_w(GX_FBC_X1, uint32_t(sx + w - 1));
  fbc_w(GX_FBC_Y1, uint32_t(sy + h - 1));
  fbc_w(GX_FBC_X2, uint32_t(dx));
  fbc_w(GX_FBC_Y2, uint32_t(dy));
  fbc_w(GX_FBC_X3, uint32_t(dx + w - 1));
  fbc_w(GX_FBC_Y3, uint32_t(dy + h - 1));
  return issue_blit();
}

void GxDriver::defaults(int width, int height) {
  wait_idle();
  fbc_w(GX_FBC_MISC, 0x0022B280u & 0x0037FF80u);   // gx-spec 9.1 step 6
  fbc_w(GX_FBC_CLIPCHECK, 0);
  fbc_w(GX_FBC_RASTEROFFX, 0);
  fbc_w(GX_FBC_RASTEROFFY, 0);
  fbc_w(GX_FBC_CLIPMINX, 0);
  fbc_w(GX_FBC_CLIPMINY, 0);
  fbc_w(GX_FBC_CLIPMAXX, uint32_t(width - 1));
  fbc_w(GX_FBC_CLIPMAXY, uint32_t(height - 1));
  fbc_w(GX_FBC_PLANEMASK, 0xff);
  fbc_w(GX_FBC_PIXELMASK, 0xffffffffu);
  fbc_w(GX_FBC_STATUS, 0);
  tec_w(GX_TEC_CLIPCHECK, 0);
}

void GxDriver::prom_init() {
  // DAC (gx-spec 9.1 step 1)
  dac_w(0x0, 4); dac_w(0x8, 0xff);
  dac_w(0x0, 5); dac_w(0x8, 0x00);
  dac_w(0x0, 6); dac_w(0x8, 0x73);
  dac_w(0x0, 7); dac_w(0x8, 0x00);
  dac_w(0x0, 0);
  for (int i = 0; i < 256; i++) {
    uint8_t c = i == 0 ? 0xff : 0x00;
    dac_w(0x4, c); dac_w(0x4, c); dac_w(0x4, c);
  }
  // THC, 1152x900 (step 2)
  thc_w(GX_THC_HCMISC, 0x1000 | 0x9f);
  thc_w(GX_THC_HCMISC, 0x9f);
  thc_w(GX_THC_HCHS, 0x00010009);
  thc_w(GX_THC_HCHSDVS, 0x00570000);
  thc_w(GX_THC_HCHD, 0x0015005d);
  thc_w(GX_THC_HCVS, 0x00010005);
  thc_w(GX_THC_HCVD, 0x002403a8);
  thc_w(GX_THC_HCREFRESH, 0x16b);
  thc_w(GX_THC_HCMISC, 0x1000 | 0x9f);
  thc_w(GX_THC_HCMISC, 0x49f);
  // FHC: RES 1152, CPU 68020, test window 11/11 (step 3)
  fhc_w(0x0bbb);
  // TEC (step 4), cursor (step 5)
  tec_w(GX_TEC_MV_MATRIX, 0);
  tec_w(GX_TEC_CLIPCHECK, 0);
  tec_w(GX_TEC_VDC_MATRIX, 0);
  thc_w(GX_THC_CURSOR_XY, 0xffe0ffe0u);
  defaults(1152, 900);
}

}  // namespace rtb

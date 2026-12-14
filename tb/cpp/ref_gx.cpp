// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Reference model: see ref_gx.h.  Section numbers are gx-spec's.

#include "ref_gx.h"

#include <algorithm>

#include "gx_regs.h"

namespace rtb {

namespace {

int64_t floor_div(int64_t a, int64_t b) {   // b > 0
  return a >= 0 ? a / b : -((-a + b - 1) / b);
}
int64_t ceil_div(int64_t a, int64_t b) { return -floor_div(-a, b); }

uint32_t field(uint32_t v, int shift, int width) {
  return (v >> shift) & ((1u << width) - 1);
}

uint32_t merge2(uint32_t cur, uint32_t nv) { return nv ? nv : cur; }

int32_t sat16(int32_t v) { return std::max(-32768, std::min(32767, v)); }

}  // namespace

RefGx::RefGx(int vram_log2) : vram_(size_t(1) << vram_log2, 0) {
  tec.autoload = [this](uint32_t off, uint32_t v, uint32_t code) { indexed(off, v, int(code)); };
  reset();
}

void RefGx::reset() {
  blit_chk_ = 1; data_ = 1; draw_ = 1; bw0_ = 1; bw1_ = 0; bread_ = 0; bdisp_ = 0;
  vblank_occ_ = false;
  flip_pend_ = false;
  dbwin_ = 0;
  index_ = 0;
  clipcheck_ = 0;
  acc_ovf_ = acc_pick_ = false;
  for (int i = 0; i < 4; i++) x_[i] = y_[i] = 0;
  rastoffx_ = rastoffy_ = autoincx_ = autoincy_ = 0;
  clipminx_ = clipminy_ = clipmaxx_ = clipmaxy_ = 0;
  fcolor_ = bcolor_ = planemask_ = pixelmask_ = 0;
  rasterop_ = (2u << 30) | (2u << 28) | (2u << 26) | (1u << 24);
  alignx_ = aligny_ = 0;
  pattalign_ = 0;
  for (auto& p : pattern_) p = 0;
  tec.reset();
  tec_mv_ = tec_clip_ = tec_vdc_ = 0;
  for (auto& c : tec_cmd_) c = 0;
  for (auto& b : tec_data_)
    for (auto& d : b) d = 0;
}

int RefGx::pitch() const {
  static const int p[4] = {1024, 1152, 1280, 1600};
  // single-chip: 12:10 = 001 is 1920, 101 2048 (and, by our choice, 011 and
  // 111 the same: bit 10 set, bit 12 picks)
  if (single_chip && (config & 0x400u)) return config & 0x1000u ? 2048 : 1920;
  return p[field(config, GX_FHC_CONFIG_RES_SHIFT, 2)];
}

// ---- classification (3.3, 3.4, 3.6) -----------------------------------------

int RefGx::relation(int64_t x0, int64_t y0, int64_t x1, int64_t y1) const {
  if (x1 < clipminx_ || x0 > clipmaxx_ || y1 < clipminy_ || y0 > clipmaxy_) return 4;
  if (x0 >= clipminx_ && x1 <= clipmaxx_ && y0 >= clipminy_ && y1 <= clipmaxy_) return 1;
  return 2;
}

bool RefGx::coords_ok() const {
  for (int i = 0; i < 4; i++)
    if (x_[i] < -16384 || x_[i] > 16383 || y_[i] < -16384 || y_[i] > 16383) return false;
  return true;
}

// No scan line crosses more than two edges: count the edges spanning the line
// just below each vertex.
bool RefGx::two_edges() const {
  for (int i = 0; i < 4; i++) {
    int n = 0;
    for (int j = 0; j < 4; j++) {
      int64_t a = y_[j], b = y_[(j + 1) & 3];
      if (std::min(a, b) <= y_[i] && std::max(a, b) > y_[i]) n++;
    }
    if (n > 2) return false;
  }
  return true;
}

// A rectangle: what HAS_POLY = 0 draws.  The edges alternate horizontal and
// vertical, or all four vertices are on one horizontal or vertical line.
// (Axis-aligned edges alone are not enough: a walk that doubles back is an
// L, not its bounding box.)
bool RefGx::aligned() const {
  auto h = [this](int j) { return y_[j] == y_[(j + 1) & 3]; };
  auto v = [this](int j) { return x_[j] == x_[(j + 1) & 3]; };
  if ((h(0) && v(1) && h(2) && v(3)) || (v(0) && h(1) && v(2) && h(3))) return true;
  return (x_[0] == x_[1] && x_[1] == x_[2] && x_[2] == x_[3]) ||
         (y_[0] == y_[1] && y_[1] == y_[2] && y_[2] == y_[3]);
}

bool RefGx::unimpl() const {
  return data_ == 3 || (rasterop_ & GX_FBC_RASTEROP_RAST_FIELD);
}

uint32_t RefGx::common() const {
  uint32_t v = 0;
  if (acc_ovf_) v |= GX_FBC_STATUS_ACC_OVERFLOW_FIELD;
  if (acc_pick_) v |= GX_FBC_STATUS_ACC_PICK_FIELD;
  if (field(rasterop_, GX_FBC_RASTEROP_ATTR_SHIFT, 2) == 1) v |= GX_FBC_STATUS_UNSUPPORTED_ATTR_FIELD;
  if (data_ == 3) v |= GX_FBC_STATUS_HRMONO_FIELD;
  // TEC CLIPCHECK.EXCEPTION (sticky until software clears it)
  if (tec_xform && tec.exception()) v |= GX_FBC_STATUS_TEC_EXCEPTION_FIELD;
  v |= clipcheck_ ? GX_FBC_STATUS_TEC_INTERSECT_FIELD : GX_FBC_STATUS_TEC_VISIBLE_FIELD;
  return v;
}

uint32_t RefGx::draw_class() const {
  int64_t x0 = std::min({x_[0], x_[1], x_[2], x_[3]});
  int64_t x1 = std::max({x_[0], x_[1], x_[2], x_[3]});
  int64_t y0 = std::min({y_[0], y_[1], y_[2], y_[3]});
  int64_t y1 = std::max({y_[0], y_[1], y_[2], y_[3]});
  int rel = relation(x0, y0, x1, y1);
  bool hw = rel == 4 || (coords_ok() && two_edges() && !unimpl() && (has_poly || aligned()));
  return uint32_t(rel) | (hw ? GX_FBC_STATUS_DRAW_HARDWARE_FIELD : GX_FBC_STATUS_DRAW_SOFTWARE_FIELD);
}

uint32_t RefGx::blit_class() const {
  bool include = blit_chk_ == 2;
  int src = relation(x_[0], y_[0], x_[1], y_[1]);
  int dst = relation(x_[2], y_[2], x_[3], y_[3]);
  bool hw = dst == 4 || (include && src == 4) ||
            (coords_ok() && !unimpl() && !(include && src == 2) &&
             int64_t(x_[1]) - x_[0] == int64_t(x_[3]) - x_[2] &&
             int64_t(y_[1]) - y_[0] == int64_t(y_[3]) - y_[2]);
  return uint32_t(src) << 11 | uint32_t(dst) << 8 |
         (hw ? GX_FBC_STATUS_BLIT_HARDWARE_FIELD : GX_FBC_STATUS_BLIT_SOFTWARE_FIELD);
}

uint32_t RefGx::status() const { return common() | draw_class() | blit_class(); }

// ---- drawing -------------------------------------------------------------------

RefGx::Rect RefGx::screen_clip() const {
  return Rect{std::max<int64_t>(clipminx_, 0), std::max<int64_t>(clipminy_, 0),
              std::min<int64_t>(clipmaxx_, pitch() - 1),
              std::min<int64_t>(clipmaxy_, lines() - 1)};
}

// One pixel through the raster op (3.9): per plane, the ROP nibble chosen by
// (FCOLOR[p], BCOLOR[p]), truth table indexed by 2s + d.
void RefGx::pixel(int x, int y, uint8_t src) {
  uint32_t pixmask;
  switch (field(rasterop_, GX_FBC_RASTEROP_PIXEL_SHIFT, 2)) {
    case 1: pixmask = 0; break;
    case 3: pixmask = pixelmask_; break;
    default: pixmask = 0xffffffffu; break;
  }
  if (!(pixmask & (0x80000000u >> (x & 31)))) return;
  uint32_t planes;
  switch (field(rasterop_, GX_FBC_RASTEROP_PLANE_SHIFT, 2)) {
    case 1: planes = 0; break;
    case 3: planes = planemask_; break;
    default: planes = 0xff; break;
  }
  const size_t i = size_t(y) * size_t(pitch()) + size_t(x);
  const uint8_t d = vram_[rd_base() + i];
  uint8_t out = 0;
  for (int p = 0; p < 8; p++) {
    int f = (fcolor_ >> p) & 1, b = (bcolor_ >> p) & 1;
    int s = (src >> p) & 1, dp = (d >> p) & 1;
    int nib = (rasterop_ >> (4 * (2 * f + b))) & 15;
    out |= uint8_t(((nib >> (2 * s + dp)) & 1) << p);
  }
  // protected planes keep each buffer's own bits
  if (wr0()) vram_[i] = uint8_t((out & planes) | (vram_[i] & ~planes));
  if (wr1()) vram_[buf_size() + i] = uint8_t((out & planes) | (vram_[buf_size() + i] & ~planes));
}

// The span of the current quad on row y (3.5).  OVERLAP: the union of the
// balanced lines along the edges and what lies between them; ties round right
// and down.  NONOVERLAP: pixels from the left ideal edge, rounded up, to the
// right one, rounded up, minus one; rows from the top to the bottom, minus one.
bool RefGx::span(int y, bool overlap, int64_t* l, int64_t* r) const {
  *l = INT64_MAX;
  *r = INT64_MIN;
  for (int i = 0; i < 4; i++) {
    int64_t xa = x_[i], ya = y_[i], xb = x_[(i + 1) & 3], yb = y_[(i + 1) & 3];
    if (ya > yb) {
      std::swap(xa, xb);
      std::swap(ya, yb);
    }
    if (y < ya || y > yb) continue;
    int64_t lo, hi;
    if (overlap) {
      int64_t dx = xb - xa, dy = yb - ya, k = y - ya;
      if (dy == 0) {
        lo = std::min(xa, xb);
        hi = std::max(xa, xb);
      } else if (std::abs(dx) <= dy) {
        lo = hi = xa + floor_div(2 * k * dx + dy, 2 * dy);
      } else {
        int64_t adx = std::abs(dx);
        // Columns |u| = 0..adx whose y rounds to row k:
        // (2k-1) adx <= 2 dy |u| < (2k+1) adx
        int64_t u0 = std::max<int64_t>(ceil_div((2 * k - 1) * adx, 2 * dy), 0);
        int64_t u1 = std::min<int64_t>(ceil_div((2 * k + 1) * adx, 2 * dy) - 1, adx);
        lo = dx > 0 ? xa + u0 : xa - u1;
        hi = dx > 0 ? xa + u1 : xa - u0;
      }
    } else {
      if (y == yb) continue;   // half-open in y; horizontal edges add nothing
      lo = xa + ceil_div((y - ya) * (xb - xa), yb - ya);
      hi = lo - 1;
    }
    *l = std::min(*l, lo);
    *r = std::max(*r, hi);
  }
  return *l <= *r;
}

void RefGx::draw() {
  bool overlap = field(rasterop_, GX_FBC_RASTEROP_POLYG_SHIFT, 2) != 2;
  uint32_t patt = field(rasterop_, GX_FBC_RASTEROP_PATT_SHIFT, 2);
  Rect c = screen_clip();
  int64_t y0 = std::min({y_[0], y_[1], y_[2], y_[3]});
  int64_t y1 = std::max({y_[0], y_[1], y_[2], y_[3]});
  const bool pick = draw_ == 2;
  if (!pick && !wr0() && !wr1()) return;
  for (int64_t y = std::max(y0, c.y0); y <= std::min(y1, c.y1); y++) {
    int64_t l, r;
    if (!span(int(y), overlap, &l, &r)) continue;
    l = std::max(l, c.x0);
    r = std::min(r, c.x1);
    // 3.11: in PICK mode, a hit if any pixel lies inside the clip window
    if (pick) {
      if (l <= r) {
        acc_pick_ = true;
        return;
      }
      continue;
    }
    // Pattern row and column: the hardware adds PATTALIGN (3.9, conflict #3).
    uint32_t row = uint32_t(y + aligny_) & 15;
    uint32_t bits = (pattern_[row >> 1] >> ((row & 1) ? 0 : 16)) & 0xffff;
    for (int64_t x = l; x <= r; x++) {
      int s;
      if (patt == 1) s = 0;
      else if (patt == 3) s = (bits >> (15 - (uint32_t(x + alignx_) & 15))) & 1;
      else s = 1;
      pixel(int(x), int(y), s ? 0xff : 0x00);
    }
  }
}

void RefGx::blit() {
  int64_t ddx = int64_t(x_[0]) - x_[2], ddy = int64_t(y_[0]) - y_[2];
  Rect c = screen_clip();
  // Destination, clipped, and where its source is on screen.
  int64_t x0 = std::max({c.x0, int64_t(x_[2]), -ddx});
  int64_t x1 = std::min({c.x1, int64_t(x_[3]), int64_t(pitch()) - 1 - ddx});
  int64_t y0 = std::max({c.y0, int64_t(y_[2]), -ddy});
  int64_t y1 = std::min({c.y1, int64_t(y_[3]), int64_t(lines()) - 1 - ddy});
  if (x0 > x1 || y0 > y1) return;
  if (draw_ == 2) {
    acc_pick_ = true;
    return;
  }
  if (!wr0() && !wr1()) return;
  // Copy through a snapshot of the read buffer: overlap in any direction is
  // the hardware's problem, not the result's (3.6).
  std::vector<uint8_t> src(vram_.begin() + std::ptrdiff_t(rd_base()),
                           vram_.begin() + std::ptrdiff_t(rd_base() + buf_size()));
  for (int64_t y = y0; y <= y1; y++)
    for (int64_t x = x0; x <= x1; x++)
      pixel(int(x), int(y), src[size_t(y + ddy) * size_t(pitch()) + size_t(x + ddx)]);
}

void RefGx::font_advance() {
  x_[0] = int32_t(uint32_t(x_[0]) + uint32_t(autoincx_));
  x_[1] = int32_t(uint32_t(x_[1]) + uint32_t(autoincx_));
  y_[0] = int32_t(uint32_t(y_[0]) + uint32_t(autoincy_));
}

// 3.7: one row segment X0..X1 at Y0; COLOR1 bit 31 is X0, COLOR8 bits 31:24.
// Wider spans repeat the word.
void RefGx::font_write(uint32_t v) {
  if (unimpl()) {
    font_advance();
    return;
  }
  Rect c = screen_clip();
  int64_t x0 = std::max<int64_t>(c.x0, sat16(x_[0]));
  int64_t x1 = std::min<int64_t>(c.x1, sat16(x_[1]));
  int64_t y = sat16(y_[0]);
  if (draw_ == 2) {
    if (!(x_[1] < clipminx_ || x_[0] > clipmaxx_ || y_[0] < clipminy_ ||
          y_[0] > clipmaxy_ || x_[0] > x_[1]))
      acc_pick_ = true;
  } else if (y >= c.y0 && y <= c.y1 && (wr0() || wr1())) {
    for (int64_t x = x0; x <= x1; x++) {
      uint32_t n = uint32_t(x - sat16(x_[0]));
      uint8_t s = data_ == 1 ? uint8_t(v >> (24 - 8 * (n & 3)))
                             : ((v >> (31 - (n & 31))) & 1 ? 0xff : 0x00);
      pixel(int(x), int(y), s);
    }
    fonts++;
  }
  font_advance();
}

uint32_t RefGx::font_read() {
  if (data_ != 1) return 0;
  uint32_t v = 0;
  int64_t y = sat16(y_[0]);
  if (y >= 0 && y < lines()) {
    for (int i = 0; i < 4; i++) {
      int64_t x = int64_t(sat16(x_[0])) + i;
      if (x >= 0 && x < pitch())
        v |= uint32_t(vram_[rd_base() + size_t(y) * size_t(pitch()) + size_t(x)]) << (24 - 8 * i);
    }
  }
  font_advance();
  return v;
}

// Indexed vertex ports (3.2, Table 3-1)
void RefGx::indexed(uint32_t off, uint32_t v, int code) {
  static const int loads[5] = {4, 3, 2, 1, 2};
  uint32_t obj = (off - 0x800) >> 6;
  bool rel = off & 0x10;
  uint32_t coord = (off >> 2) & 3;
  if (obj > 4 || (off & 0x20) || coord == 3) return;
  uint32_t i = index_;
  // the vertices' clip codes: a Z write sets its own (host: inside), an
  // autoloaded X or Y its axis'
  if (coord == 2 || code >= 0) {
    const uint32_t c = code < 0 ? 0 : uint32_t(code);
    for (int n = 0; n < loads[obj]; n++) {
      const int sh = 8 * int(coord) + 2 * int((i + n) & 3);
      clipcheck_ = (clipcheck_ & ~(3u << sh)) | c << sh;
    }
  }
  if (coord == 2) return;
  int32_t* vtx = coord == 0 ? x_ : y_;
  int32_t base = rel ? vtx[(i - 1) & 3] : (coord == 0 ? rastoffx_ : rastoffy_);
  int32_t nv = int32_t(uint32_t(v) + uint32_t(base));
  for (int n = 0; n < loads[obj]; n++) vtx[(i + n) & 3] = nv;
  if (coord == 0 || obj == 4) index_ = (i + 1) & 3;
}

// ---- register access -------------------------------------------------------------

void RefGx::write(uint32_t off, uint32_t v) {
  if (off >= 0x1000 && tec_xform) {
    tec.write(off - 0x1000, v);
    return;
  }
  if (off >= 0x1000) {
    off -= 0x1000;
    if (off == 0x000) tec_mv_ = v;
    else if (off == 0x004) tec_clip_ = v;
    else if (off == 0x008) tec_vdc_ = v;
    else if (off >= 0x010 && off < 0x020) tec_cmd_[(off >> 2) & 3] = v;
    else if (off >= 0x100 && off < 0x200)
      tec_data_[field(tec_vdc_, 13, 3) == 5][(off >> 2) & 63] = v;
    return;
  }
  if (off >= 0x800) {
    indexed(off, v);
    return;
  }
  switch (off) {
    case GX_FBC_MISC:
      blit_chk_ = merge2(blit_chk_, field(v, 20, 2));
      data_ = merge2(data_, field(v, 17, 2));
      draw_ = merge2(draw_, field(v, 15, 2));
      if (single_chip) {
        bread_ = merge2(bread_, field(v, 12, 2));
        bw0_ = merge2(bw0_, field(v, 10, 2));
        bw1_ = merge2(bw1_, field(v, 8, 2));
        dbwin_ = field(v, 22, 2);
        if (v & (1u << 25)) flip_pend_ = true;
      } else {
        bw0_ = merge2(bw0_, field(v, 13, 2));
        bw1_ = merge2(bw1_, field(v, 11, 2));
        bread_ = merge2(bread_, field(v, 9, 2));
        bdisp_ = merge2(bdisp_, field(v, 7, 2));
      }
      if (v & GX_FBC_MISC_VBLANK_OCCURRED_FIELD) vblank_occ_ = false;
      if (v & GX_FBC_MISC_INDEX_MOD_FIELD) index_ = field(v, 4, 2);
      break;
    case GX_FBC_CLIPCHECK: clipcheck_ = v & 0xffffff; break;
    case GX_FBC_STATUS:
      if (v & GX_FBC_STATUS_ACC_CLEAR_FIELD) {
        if (v & GX_FBC_STATUS_ACC_OVERFLOW_FIELD) acc_ovf_ = false;
        if (v & GX_FBC_STATUS_ACC_PICK_FIELD) acc_pick_ = false;
      } else {
        acc_ovf_ = v & GX_FBC_STATUS_ACC_OVERFLOW_FIELD;
        acc_pick_ = v & GX_FBC_STATUS_ACC_PICK_FIELD;
      }
      break;
    case GX_FBC_FONT: font_write(v); break;
    case GX_FBC_RASTEROFFX: rastoffx_ = int32_t(v); break;
    case GX_FBC_RASTEROFFY: rastoffy_ = int32_t(v); break;
    case GX_FBC_AUTOINCX: autoincx_ = int32_t(v); break;
    case GX_FBC_AUTOINCY: autoincy_ = int32_t(v); break;
    case GX_FBC_CLIPMINX: clipminx_ = int32_t(v); break;
    case GX_FBC_CLIPMINY: clipminy_ = int32_t(v); break;
    case GX_FBC_CLIPMAXX: clipmaxx_ = int32_t(v); break;
    case GX_FBC_CLIPMAXY: clipmaxy_ = int32_t(v); break;
    // errata #11: the whole word is kept, the colour is bits 7:0
    case GX_FBC_FCOLOR: fcolor_ = v; break;
    case GX_FBC_BCOLOR: bcolor_ = v; break;
    case GX_FBC_RASTEROP: {
      uint32_t r = 0;
      for (int s = 22; s <= 30; s += 2) r |= merge2(field(rasterop_, s, 2), field(v, s, 2)) << s;
      rasterop_ = r | (v & 0x3ffff);
      break;
    }
    case GX_FBC_PLANEMASK: planemask_ = v; break;
    case GX_FBC_PIXELMASK: pixelmask_ = v; break;
    case GX_FBC_PATTALIGN:
      pattalign_ = v;
      alignx_ = field(v, 16, 4);
      aligny_ = field(v, 0, 4);
      break;
    default:
      if (off >= 0x080 && off < 0x0c0 && !(off & 8)) {
        (off & 4 ? y_ : x_)[(off >> 4) & 3] = int32_t(v);
      } else if (off >= 0x120 && off < 0x140) {
        pattern_[(off >> 2) & 7] = v;
      }
      break;
  }
}

uint32_t RefGx::read(uint32_t off) {
  if (off >= 0x1000 && tec_xform) return tec.read(off - 0x1000);
  if (off >= 0x1000) {
    off -= 0x1000;
    if (off == 0x000) return tec_mv_;
    if (off == 0x004) return tec_clip_;
    if (off == 0x008) return tec_vdc_;
    if (off >= 0x010 && off < 0x020) return tec_cmd_[(off >> 2) & 3];
    if (off >= 0x100 && off < 0x200) return tec_data_[field(tec_vdc_, 13, 3) == 5][(off >> 2) & 63];
    return 0;
  }
  switch (off) {
    case GX_FBC_CONFIG: return config;
    case GX_FBC_MISC:
      if (single_chip)
        return uint32_t(flip_pend_) << 24 | dbwin_ << 22 | blit_chk_ << 20 |
               uint32_t(vblank_occ_) << 19 | data_ << 17 | draw_ << 15 | bread_ << 12 |
               bw0_ << 10 | bw1_ << 8 | index_ << 4;
      return blit_chk_ << 20 | uint32_t(vblank_occ_) << 19 | data_ << 17 | draw_ << 15 |
             bw0_ << 13 | bw1_ << 11 | bread_ << 9 | bdisp_ << 7 | index_ << 4;
    case GX_FBC_CLIPCHECK: return clipcheck_;
    case GX_FBC_STATUS: return status();
    case GX_FBC_DRAWSTATUS: {
      uint32_t v = status();
      bool exc = v & (GX_FBC_STATUS_DRAW_SOFTWARE_FIELD | GX_FBC_STATUS_TEC_EXCEPTION_FIELD |
                      GX_FBC_STATUS_UNSUPPORTED_ATTR_FIELD | GX_FBC_STATUS_ACC_OVERFLOW_FIELD |
                      GX_FBC_STATUS_TEC_INTERSECT_FIELD);
      if (exc) return v | 0x80000000u;
      if (!(v & GX_FBC_STATUS_DRAW_HIDDEN_FIELD)) {
        draw();
        if (draw_ != 2) draws++;
      }
      return v;
    }
    case GX_FBC_BLITSTATUS: {
      uint32_t v = status();
      bool exc = v & (GX_FBC_STATUS_BLIT_SOFTWARE_FIELD | GX_FBC_STATUS_UNSUPPORTED_ATTR_FIELD |
                      GX_FBC_STATUS_ACC_OVERFLOW_FIELD | GX_FBC_STATUS_HRMONO_FIELD);
      if (exc) return v | 0x80000000u;
      bool skip = (v & GX_FBC_STATUS_BLIT_DST_HID_FIELD) ||
                  (blit_chk_ == 2 && (v & GX_FBC_STATUS_BLIT_SRC_HID_FIELD));
      if (!skip) {
        blit();
        if (draw_ != 2) blits++;
      }
      return v;
    }
    case GX_FBC_FONT: return font_read();
    case GX_FBC_RASTEROFFX: return uint32_t(rastoffx_);
    case GX_FBC_RASTEROFFY: return uint32_t(rastoffy_);
    case GX_FBC_AUTOINCX: return uint32_t(autoincx_);
    case GX_FBC_AUTOINCY: return uint32_t(autoincy_);
    case GX_FBC_CLIPMINX: return uint32_t(clipminx_);
    case GX_FBC_CLIPMINY: return uint32_t(clipminy_);
    case GX_FBC_CLIPMAXX: return uint32_t(clipmaxx_);
    case GX_FBC_CLIPMAXY: return uint32_t(clipmaxy_);
    case GX_FBC_FCOLOR: return fcolor_;
    case GX_FBC_BCOLOR: return bcolor_;
    case GX_FBC_RASTEROP: return rasterop_;
    case GX_FBC_PLANEMASK: return planemask_;
    case GX_FBC_PIXELMASK: return pixelmask_;
    case GX_FBC_PATTALIGN: return pattalign_;
    default:
      if (off >= 0x080 && off < 0x0c0 && !(off & 8))
        return uint32_t((off & 4 ? y_ : x_)[(off >> 4) & 3]);
      if (off >= 0x120 && off < 0x140) return pattern_[(off >> 2) & 7];
      return 0;
  }
}

}  // namespace rtb

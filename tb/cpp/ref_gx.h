// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Reference model of the FBC and its VRAM, written from gx-spec, never from
// the RTL or QEMU's cg6.c.  It executes commands at once (never BUSY or FULL).
//
// The choices the spec leaves open are the same as doc/interface.md states:
// classification as in QEMU's cg6 (TEC summary from CLIPCHECK, BLIT size
// check), drawing clipped to the screen, and with has_poly = false, only
// rectangles drawn by "hardware" (aligned()).

#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

#include "ref_tec.h"

namespace rtb {

class RefGx {
 public:
  explicit RefGx(int vram_log2);

  void reset();

  // FBC page: off < 0x1000; TEC page: 0x1000 + off.  Reads have the side
  // effects the hardware's have (DRAWSTATUS, BLITSTATUS, FONT).
  void write(uint32_t off, uint32_t v);
  uint32_t read(uint32_t off);

  uint32_t status() const;   // STATUS without BUSY and FULL

  // FHC.CONFIG, as the system slave (or the integrator) holds it
  uint32_t config = 0x60100800;
  bool has_poly = false;
  // Double buffering (gx-spec 3.12, MISC 14:7 as in the 1988 manual): the
  // VRAM is two buffers, buffer 1 in its upper half.  Reads come from BREAD's
  // buffer; each buffer that BWRITE0/1 enables gets the result, its planes
  // that the plane mask protects kept (the mask is the VRAM's write mask).
  bool dbuf = false;
  // The TEC transform pipeline (HAS_TEC_XFORM, ref_tec.h); without it the TEC
  // registers only store what is written (DATA as two 32-bit words).
  bool tec_xform = false;
  RefTec tec;
  // A single-chip GX (FHC REV >= 5, gx-spec 12.1): CONFIG 12:10 is the width
  // (1920 and 2048 too) and bit 9 the displayed buffer; MISC has dbuf.c's
  // buffer fields (13:12 read, 11:10 and 9:8 write, 23:22 the double-buffered
  // window) and a flip request (25) that is pending (24) until a vertical
  // blank toggles CONFIG bit 9.
  bool single_chip = false;
  void vblank() {
    vblank_occ_ = true;
    if (flip_pend_) config ^= 0x200u;
    flip_pend_ = false;
  }
  int bdisp() const {   // the buffer to display
    return dbuf && (single_chip ? (config & 0x200u) != 0 : bdisp_ == 2);
  }

  std::vector<uint8_t>& vram() { return vram_; }
  const std::vector<uint8_t>& vram() const { return vram_; }
  int pitch() const;
  size_t buf_size() const { return vram_.size() >> (dbuf ? 1 : 0); }
  int lines() const { return int(buf_size()) / pitch(); }

  // How many commands were drawn (accepted, not hidden), for tests.
  int draws = 0, blits = 0, fonts = 0;

 private:
  struct Rect { int64_t x0, y0, x1, y1; };
  int relation(int64_t x0, int64_t y0, int64_t x1, int64_t y1) const;  // 1 vis, 2 int, 4 hid
  bool coords_ok() const;
  bool two_edges() const;
  bool aligned() const;
  bool unimpl() const;
  uint32_t draw_class() const;
  uint32_t blit_class() const;
  uint32_t common() const;
  Rect screen_clip() const;
  void pixel(int x, int y, uint8_t src);
  void draw();
  void blit();
  size_t rd_base() const { return dbuf && bread_ == 2 ? buf_size() : 0; }
  bool wr0() const { return bw0_ != 2; }
  bool wr1() const { return dbuf && bw1_ == 1; }
  void font_write(uint32_t v);
  uint32_t font_read();
  void font_advance();
  // code: the clip code an autoload brings (FBC CLIPCHECK), -1 for the host
  void indexed(uint32_t off, uint32_t v, int code = -1);
  bool span(int y, bool overlap, int64_t* l, int64_t* r) const;

  std::vector<uint8_t> vram_;
  // registers
  uint32_t blit_chk_, data_, draw_, bw0_, bw1_, bread_, bdisp_;
  bool vblank_occ_;
  bool flip_pend_ = false;
  uint32_t dbwin_ = 0;
  uint32_t index_;
  uint32_t clipcheck_;
  bool acc_ovf_, acc_pick_;
  int32_t x_[4], y_[4];
  int32_t rastoffx_, rastoffy_, autoincx_, autoincy_;
  int32_t clipminx_, clipminy_, clipmaxx_, clipmaxy_;
  uint32_t fcolor_, bcolor_, planemask_, pixelmask_, rasterop_;
  uint32_t alignx_, aligny_, pattalign_;
  uint32_t pattern_[8];
  uint32_t tec_mv_, tec_clip_, tec_vdc_, tec_cmd_[4];
  uint32_t tec_data_[2][64];
};

}  // namespace rtb

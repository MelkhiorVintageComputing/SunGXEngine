// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Reference model of the TEC transform pipeline (HAS_TEC_XFORM), written from
// the TEC manual (1988, ch. 3-5) and the choices doc/interface.md 6 states
// where the manual is silent or missing (its section 3.4, the divide).  Never
// derived from the RTL.
//
// Numbers: 36 bits, sign (35), exponent (34:27, bias 127, 0 = zero), fraction
// (26:0) after a hidden 1.  Every operation is the exact result rounded to a
// 28-bit significand, to nearest with ties away from zero.  Beyond the
// largest magnitude it saturates and sets EXCEPTION; below the smallest it is
// zero.  Conversions to INT and 16.16 round the significand to 24 bits, as
// FLOAT reads do, and truncate that toward zero; a quad's autoloaded corners
// truncate the 28-bit value (errata #26).

#pragma once

#include <cstdint>
#include <functional>

namespace rtb {

class RefTec {
 public:
  RefTec() { reset(); }
  void reset();

  // off is the offset in the TEC page (0x000-0xfff)
  void write(uint32_t off, uint32_t v);
  uint32_t read(uint32_t off);

  bool exception() const { return clip_ >> 31; }

  // Autoload: an FBC indexed port (absolute), the value, and the clip code of
  // the coordinate (FBC CLIPCHECK: 0 in, 1 LT, 2 GT, 3 both).
  std::function<void(uint32_t off, uint32_t v, uint32_t code)> autoload;

  // The arithmetic, public for tests.  Values are 36-bit internal numbers.
  uint64_t mul(uint64_t a, uint64_t b);
  uint64_t add(uint64_t a, uint64_t b);
  uint64_t div(uint64_t a, uint64_t b);
  uint64_t from_host(int type, uint32_t v, uint64_t old);   // type: VDC.TYPE
  uint32_t to_host(int type, uint64_t a, bool full = false);   // full: 28 bits
  static uint64_t neg(uint64_t a);
  static bool less(uint64_t a, uint64_t b);

  uint64_t data(int i) const { return d_[i & 63]; }

 private:
  uint64_t pack(bool s, int64_t k, unsigned __int128 m);   // (-1)^s m 2^k, rounded
  void point(int type, uint32_t obj, uint32_t v);
  void command(int stride, uint32_t v);
  uint32_t clip_ro() const;

  uint32_t mv_, clip_, vdc_, cmd_;
  uint64_t d_[64];
};

}  // namespace rtb

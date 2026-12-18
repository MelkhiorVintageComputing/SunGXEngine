// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Reference model of the TEC transform pipeline: see ref_tec.h.  Section
// numbers are the TEC manual's.

#include "ref_tec.h"

namespace rtb {

namespace {

constexpr uint64_t kOne = uint64_t(127) << 27;
constexpr uint64_t kFrac = (uint64_t(1) << 27) - 1;

struct Num {
  bool s;
  int e;        // biased; 0: zero
  uint64_t m;   // 28 bits with the hidden 1; 0 for zero
};

Num unpack(uint64_t a) {
  Num n;
  n.e = int((a >> 27) & 0xff);
  n.s = n.e && ((a >> 35) & 1);
  n.m = n.e ? ((uint64_t(1) << 27) | (a & kFrac)) : 0;
  return n;
}

int msb(unsigned __int128 m) {
  int p = 0;
  while (m >>= 1) p++;
  return p;
}

}  // namespace

void RefTec::reset() {
  mv_ = clip_ = vdc_ = cmd_ = 0;
  for (auto& d : d_) d = 0;
}

// ---- arithmetic -------------------------------------------------------------------

// (-1)^s * m * 2^k, rounded to 28 bits (nearest, ties away from zero)
uint64_t RefTec::pack(bool s, int64_t k, unsigned __int128 m) {
  if (m == 0) return 0;
  int p = msb(m);
  int64_t e = p + k + 127;   // the value is 1.x * 2^(p + k)
  uint64_t sig;
  if (p >= 27) {
    sig = uint64_t(m >> (p - 27));
    if (p >= 28) sig += uint64_t(m >> (p - 28)) & 1;
  } else {
    sig = uint64_t(m) << (27 - p);
  }
  if (sig >> 28) {
    sig >>= 1;
    e++;
  }
  if (e > 254) {
    clip_ |= 1u << 31;
    return uint64_t(s) << 35 | uint64_t(254) << 27 | kFrac;
  }
  if (e < 1) return 0;
  return uint64_t(s) << 35 | uint64_t(e) << 27 | (sig & kFrac);
}

uint64_t RefTec::mul(uint64_t a, uint64_t b) {
  Num x = unpack(a), y = unpack(b);
  if (!x.e || !y.e) return 0;
  return pack(x.s != y.s, int64_t(x.e - 154) + (y.e - 154), x.m * y.m);
}

uint64_t RefTec::add(uint64_t a, uint64_t b) {
  Num x = unpack(a), y = unpack(b);
  int64_t kx = x.e - 154, ky = y.e - 154;
  if (!x.e) kx = ky;
  if (!y.e) ky = kx;
  if (kx < ky) {
    std::swap(x, y);
    std::swap(kx, ky);
  }
  // x has the larger scale: line both up at the smaller one.  More than 90
  // bits apart, y only matters as "a little": any bit far below the result.
  int64_t d = kx - ky;
  unsigned __int128 mx, my;
  int64_t k;
  if (d > 90) {
    mx = (unsigned __int128)x.m << 90;
    my = y.m ? 1 : 0;
    k = kx - 90;
  } else {
    mx = (unsigned __int128)x.m << d;
    my = y.m;
    k = ky;
  }
  if (x.s == y.s) return pack(x.s, k, mx + my);
  if (mx >= my) return pack(x.s, k, mx - my);
  return pack(y.s, k, my - mx);
}

uint64_t RefTec::div(uint64_t a, uint64_t b) {
  Num x = unpack(a), y = unpack(b);
  if (!y.e) {
    clip_ |= 1u << 31;
    return x.e ? (uint64_t(x.s) << 35 | uint64_t(254) << 27 | kFrac) : 0;
  }
  if (!x.e) return 0;
  // the guard bit of a truncated quotient is the exact one's
  return pack(x.s != y.s, int64_t(x.e) - y.e - 30, (x.m << 30) / y.m);
}

uint64_t RefTec::neg(uint64_t a) {
  return unpack(a).e ? a ^ (uint64_t(1) << 35) : 0;
}

bool RefTec::less(uint64_t a, uint64_t b) {
  auto key = [](uint64_t v) {
    Num n = unpack(v);
    int64_t mag = n.e ? int64_t(v & ((uint64_t(1) << 35) - 1)) : 0;
    return n.s ? -mag : mag;
  };
  return key(a) < key(b);
}

// 3.1: the host's view of a data register, by VDC.TYPE
uint64_t RefTec::from_host(int type, uint32_t v, uint64_t old) {
  switch (type) {
    case 0:
    case 1: {
      int32_t i = int32_t(v);
      uint64_t m = i < 0 ? uint64_t(-int64_t(i)) : uint64_t(i);
      return pack(i < 0, type == 1 ? -16 : 0, m);
    }
    case 2: {
      uint32_t e = (v >> 23) & 0xff;
      bool s = v >> 31;
      if (e == 0) return 0;   // and denormals
      if (e == 255) {
        clip_ |= 1u << 31;
        return uint64_t(s) << 35 | uint64_t(254) << 27 | kFrac;
      }
      return uint64_t(s) << 35 | uint64_t(e) << 27 | uint64_t(v & 0x7fffff) << 4;
    }
    case 4: return (old & ~uint64_t(0xffffffff)) | v;
    case 5: return (old & 0xffffffff) | uint64_t(v & 0xf) << 32;
    default: return old;   // illegal types
  }
}

uint32_t RefTec::to_host(int type, uint64_t a, bool full) {
  Num n = unpack(a);
  switch (type) {
    case 0:
    case 1: {
      if (!n.e) return 0;
      // the significand rounded to 24 bits as for FLOAT (full: kept), then
      // truncated toward zero (errata #26)
      const uint64_t m = full ? n.m : ((n.m >> 4) + ((n.m >> 3) & 1)) << 4;
      int sh = n.e - 154 + (type == 1 ? 16 : 0);
      uint64_t mag;
      if (sh >= 0) {
        mag = sh <= 8 ? m << sh : uint64_t(1) << 40;
      } else {
        int r = -sh;
        mag = r >= 30 ? 0 : m >> r;
      }
      if (mag > 0x7fffffffu + uint64_t(n.s)) {
        clip_ |= 1u << 31;
        return n.s ? 0x80000000u : 0x7fffffffu;
      }
      return n.s ? uint32_t(-int64_t(mag)) : uint32_t(mag);
    }
    case 2: {
      if (!n.e) return 0;
      uint64_t sig = (n.m >> 4) + ((n.m >> 3) & 1);
      int e = n.e;
      if (sig >> 24) {
        sig >>= 1;
        e++;
      }
      if (e > 254) {
        clip_ |= 1u << 31;
        return uint32_t(n.s) << 31 | 0x7f7fffffu;
      }
      return uint32_t(n.s) << 31 | uint32_t(e) << 23 | uint32_t(sig & 0x7fffff);
    }
    case 4: return uint32_t(a);
    case 5: return uint32_t(a >> 32) & 0xf;
    default: return 0;
  }
}

// ---- the pipeline (3.2-3.5, ch. 4) ----------------------------------------------

void RefTec::point(int type, uint32_t obj, uint32_t v) {
  d_[0] = from_host(type, v, d_[0]);
  const bool zf = mv_ >> 12 & 1, hf = mv_ >> 13 & 1, rel = obj & 0x10;
  obj &= 7;
  const uint64_t in[4] = {d_[0], d_[1], zf ? d_[2] : 0, hf ? d_[3] : kOne};
  const int rows = (mv_ >> 10 & 1) ? 4 : 3, cols = int(mv_ >> 8 & 3) + 1;
  const int base = int(mv_ & 63);
  static const int row_in[2][4] = {{0, 1, 3, 3}, {0, 1, 2, 3}};
  // MV: out[c] = in . column c; relative points take the previous output in
  // place of the translation (last) row
  for (int c = 0; c < cols; c++) {
    uint64_t acc = 0;
    for (int r = 0; r < rows; r++) {
      if (r == rows - 1 && rel) {
        acc = add(acc, d_[4 + c]);
      } else {
        uint64_t p = mul(in[row_in[rows == 4][r]], d_[(base + rows * c + r) & 63]);
        acc = r == 0 ? p : add(acc, p);
      }
    }
    d_[4 + c] = acc;
  }

  // 3.3: the clip check
  const uint64_t w = cols == 4 ? d_[7] : (hf ? d_[3] : kOne);
  const bool wneg = hf && (unpack(d_[3]).s);
  uint32_t code[3] = {0, 0, 0};
  if (clip_ >> 24 & 1) {
    static const int lo_en[3] = {1, 9, 17}, hi_en[3] = {0, 8, 16};
    static const int cur[3] = {2, 10, 18}, acc[3] = {4, 12, 20};
    for (int a = 0; a < 3; a++) {
      clip_ &= ~(3u << cur[a]);
      if (a >= cols) continue;
      const uint64_t p = d_[4 + a], lo = a == 2 ? 0 : neg(w);
      const bool le = clip_ >> lo_en[a] & 1, he = clip_ >> hi_en[a] & 1;
      const bool lt = wneg ? (!less(lo, p) || !le) : (less(p, lo) && le);
      const bool gt = wneg ? (!less(p, w) || !he) : (less(w, p) && he);
      clip_ |= uint32_t(lt) << (cur[a] + 1) | uint32_t(gt) << cur[a];
      // ACC: backside, LT, inside, GT from the top
      clip_ |= 1u << (acc[a] + (lt && gt ? 3 : lt ? 2 : gt ? 0 : 1));
      code[a] = uint32_t(lt) | uint32_t(gt) << 1;
    }
  }

  // the divide (the manual's 3.4 is lost: x/w, y/w and z/w for the VDC) and
  // the VDC matrix
  const bool div_en = mv_ >> 15 & 1, k = vdc_ >> 8 & 1;
  const bool vdc_en = (vdc_ >> 12 & 1) || div_en;
  if (vdc_en) {
    uint64_t q[3] = {d_[4], d_[5], d_[6]};
    if (div_en)
      for (int a = 0; a < (k ? 3 : 2); a++) q[a] = div(q[a], w);
    const int vb = int(vdc_ & 63);
    for (int a = 0; a < (k ? 3 : 2); a++)
      d_[8 + a] = add(mul(q[a], d_[(vb + 2 * a) & 63]), d_[(vb + 2 * a + 1) & 63]);
  }

  // autoload: Z, Y, X to the FBC's absolute port of the same object
  if (mv_ >> 14 & 1) {
    const int n = vdc_en ? (k ? 3 : 2) : (cols >= 3 ? 3 : cols);
    const int src = vdc_en ? 8 : 4;
    const uint32_t port = 0x800 + 0x40 * obj;
    for (int a = n - 1; a >= 0; a--) {
      // a quad's corners from all 28 bits, the other objects' as INT reads
      // (errata #26)
      uint32_t val = to_host(0, d_[src + a], obj == 3);
      if (autoload) autoload(port + 4 * uint32_t(a), val, code[a]);
    }
  }
  mv_ &= ~(3u << 12);
}

// ch. 5: C[1 x n] = A[1 x m] diag(+-1) B[m x n]; A and C at the command's
// stride, B by columns
void RefTec::command(int stride, uint32_t v) {
  cmd_ = v;
  const int m = int(v >> 30) + 1, n = int(v >> 28 & 3) + 1;
  const int a0 = int(v >> 16 & 63), b0 = int(v >> 8 & 63), c0 = int(v & 63);
  for (int j = 0; j < n; j++) {
    uint64_t acc = 0;
    for (int i = 0; i < m; i++) {
      uint64_t a = d_[(a0 + stride * i) & 63];
      if (v >> (27 - i) & 1) a = neg(a);
      uint64_t p = mul(a, d_[(b0 + m * j + i) & 63]);
      acc = i == 0 ? p : add(acc, p);
    }
    d_[(c0 + stride * j) & 63] = acc;
  }
}

// HIDDEN, INTERSECT, VISIBLE from the accumulated bits
uint32_t RefTec::clip_ro() const {
  bool hidden = false, outside = false;
  for (int a = 0; a < 3; a++) {
    const uint32_t f = clip_ >> (4 + 8 * a) & 15;   // backside, LT, inside, GT
    const bool back = f & 8, lt = f & 4, in = f & 2, gt = f & 1;
    if (f && !in && (!gt || !lt)) hidden = true;     // every point beyond one side
    if (back || lt || gt) outside = true;
  }
  if (hidden) return 1u << 30;
  return outside ? 1u << 29 : 1u << 28;
}

// ---- register access --------------------------------------------------------------

void RefTec::write(uint32_t off, uint32_t v) {
  off &= 0xffc;
  if (off == 0x000) {
    mv_ = v & 0xf73f;
  } else if (off == 0x004) {
    clip_ = v & 0x81ffffff;
  } else if (off == 0x008) {
    vdc_ = v & 0xf13f;
  } else if (off >= 0x010 && off < 0x020) {
    command(int(off >> 2 & 3) + 1, v);
  } else if (off >= 0x100 && off < 0x200) {
    const int i = int(off >> 2 & 63);
    d_[i] = from_host(int(vdc_ >> 13 & 7), v, d_[i]);
  } else if (off >= 0x800 && off < 0xe00) {
    const int type = int((off - 0x800) >> 9);
    const uint32_t rem = (off - 0x800) & 0x1ff, obj = rem >> 6;
    if (obj > 4 || (rem & 0x20)) return;
    switch (rem >> 2 & 3) {
      case 0: point(type, obj | (rem & 0x10), v); break;
      case 1: d_[1] = from_host(type, v, d_[1]); break;
      case 2: d_[2] = from_host(type, v, d_[2]); mv_ |= 1u << 12; break;
      case 3: d_[3] = from_host(type, v, d_[3]); mv_ |= 1u << 13; break;
    }
  }
}

uint32_t RefTec::read(uint32_t off) {
  off &= 0xffc;
  if (off == 0x000) return mv_;
  if (off == 0x004) return clip_ | clip_ro();
  if (off == 0x008) return vdc_;
  if (off >= 0x010 && off < 0x020) return cmd_;
  if (off >= 0x100 && off < 0x200) return to_host(int(vdc_ >> 13 & 7), d_[off >> 2 & 63]);
  return 0;
}

}  // namespace rtb

// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Drives libgxertl.so through dlopen, as QEMU's cg6 does, with no QEMU:
//
//   1. random rectangles, copies and FONT traffic, every read and the final
//      VRAM compared with the reference model (tb/cpp/ref_gx.cpp);
//   2. take_dirty covers what was drawn; set_vram moves the drawing;
//   3. if work/traces/prom301.trace exists, PROM 3.0.1's traffic, with the
//      final VRAM compared with QEMU's.
//
// gxe-rtl-selftest LIB [TRACE_DIR]

#include <dlfcn.h>

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "gx_regs.h"
#include "gxe_rtl.h"
#include "ref_gx.h"
#include "util.h"

using namespace rtb;

namespace {

struct Lib {
  uint32_t (*abi)(void);
  GxeRtl* (*make)(uint8_t*, uint32_t, uint32_t);
  void (*free_)(GxeRtl*);
  void (*set_vram)(GxeRtl*, uint8_t*);
  uint32_t (*read)(GxeRtl*, uint32_t, unsigned);
  void (*write)(GxeRtl*, uint32_t, uint32_t, unsigned);
  int (*take_dirty)(GxeRtl*, uint32_t*, uint32_t*);
  uint64_t (*cycles)(GxeRtl*);
  uint64_t (*max_access)(GxeRtl*);
};

int failures = 0;

void fail(const std::string& m) {
  if (failures++ < 20) fprintf(stderr, "FAIL: %s\n", m.c_str());
}

template <typename T>
void sym(void* h, const char* name, T* out) {
  *out = reinterpret_cast<T>(dlsym(h, name));
  if (!*out) {
    fprintf(stderr, "missing symbol %s\n", name);
    exit(2);
  }
}

constexpr uint32_t kTiming = GX_FBC_STATUS_BUSY_FIELD | GX_FBC_STATUS_FULL_FIELD;
#ifndef FBC_REV
#define FBC_REV 1
#endif
#ifndef DBUF
#define DBUF 0
#endif
// FBID 0x60, the build's REV, 1152 wide (RES 01 = width 010 when single-chip)
constexpr uint32_t kConfig = 0x60000800u | uint32_t(FBC_REV) << 20;
constexpr uint32_t kVram = 1u << VRAM_LOG2;

struct Pair {
  Lib& L;
  GxeRtl* r;
  RefGx ref{VRAM_LOG2};
  void w(uint32_t off, uint32_t v) {
    L.write(r, off, v, 4);
    ref.write(off, v);
  }
  uint32_t rd(uint32_t off) {
    const uint32_t v = L.read(r, off, 4);
    const uint32_t e = ref.read(off);
    const bool status = off == GX_FBC_STATUS || off == GX_FBC_DRAWSTATUS || off == GX_FBC_BLITSTATUS;
    const uint32_t m = status ? ~kTiming : ~0u;
    if ((v & m) != (e & m)) {
      char b[96];
      snprintf(b, sizeof(b), "read 0x%04x: RTL 0x%08x, model 0x%08x", off, v, e);
      fail(b);
    }
    return v;
  }
};

void random_traffic(Pair& p, uint8_t* vram) {
  Rng rng(1);
  for (uint32_t i = 0; i < kVram; i++) vram[i] = uint8_t(rng.u32());
  p.ref.vram().assign(vram, vram + kVram);
  p.w(GX_FBC_CLIPMAXX, 1151);
  p.w(GX_FBC_CLIPMAXY, 899);
  p.w(GX_FBC_PLANEMASK, 0xff);
  p.w(GX_FBC_PIXELMASK, 0xffffffff);
  for (int i = 0; i < 300; i++) {
    const uint32_t kind = rng.range(0, 2);
    if (rng.range(0, 1)) p.w(GX_FBC_RASTEROP, 0xA9800000u | (rng.u32() & 0xffff));
    p.w(GX_FBC_FCOLOR, rng.u32());
    p.w(GX_FBC_BCOLOR, rng.u32());
    if (rng.range(0, 3) == 0) p.w(GX_FBC_PLANEMASK, rng.u32());
    const uint32_t x = rng.range(0, 1100), y = rng.range(0, 850);
    if (kind == 0) {
      p.w(GX_FBC_IRECTABSY, y);
      p.w(GX_FBC_IRECTABSX, x);
      p.w(GX_FBC_IRECTABSY, y + rng.range(0, 60));
      p.w(GX_FBC_IRECTABSX, x + rng.range(0, 200));
      p.rd(GX_FBC_DRAWSTATUS);
    } else if (kind == 1) {
      const uint32_t w = rng.range(1, 150), h = rng.range(1, 40);
      const uint32_t dx = rng.range(0, 1000), dy = rng.range(0, 850);
      p.w(GX_FBC_MISC, 0x00220000u);
      p.w(GX_FBC_X0, x);
      p.w(GX_FBC_Y0, y);
      p.w(GX_FBC_X1, x + w - 1);
      p.w(GX_FBC_Y1, y + h - 1);
      p.w(GX_FBC_X2, dx);
      p.w(GX_FBC_Y2, dy);
      p.w(GX_FBC_X3, dx + w - 1);
      p.w(GX_FBC_Y3, dy + h - 1);
      p.rd(GX_FBC_BLITSTATUS);
    } else {
      const bool c8 = rng.range(0, 3) == 0;
      p.w(GX_FBC_MISC, c8 ? 0x00120000u : 0x00140000u);
      p.w(GX_FBC_AUTOINCX, c8 ? 4 : 0);
      p.w(GX_FBC_AUTOINCY, c8 ? 0 : 1);
      p.w(GX_FBC_X0, x);
      p.w(GX_FBC_X1, x + (c8 ? 3 : 15));
      p.w(GX_FBC_Y0, y);
      for (int k = 0; k < 16; k++) {
        if (c8 && rng.range(0, 2) == 0) p.rd(GX_FBC_FONT);
        else p.w(GX_FBC_FONT, rng.u32());
      }
    }
  }
  int n = 0;
  for (uint32_t i = 0; i < kVram; i++)
    if (vram[i] != p.ref.vram()[i] && n++ < 5) {
      char b[96];
      snprintf(b, sizeof(b), "VRAM (%u,%u): RTL %02x, model %02x", i % 1152, i / 1152, vram[i],
               p.ref.vram()[i]);
      fail(b);
    }
  printf("random traffic: %s, %d pixels differ\n", n ? "FAIL" : "ok", n);
}

void dirty_and_swap(Pair& p, uint8_t* vram) {
  uint32_t lo, hi;
  p.L.take_dirty(p.r, &lo, &hi);
  p.w(GX_FBC_RASTEROP, 0xA980FF00u);
  p.w(GX_FBC_FCOLOR, 0x5a);
  p.w(GX_FBC_IRECTABSY, 10);
  p.w(GX_FBC_IRECTABSX, 20);
  p.w(GX_FBC_IRECTABSY, 12);
  p.w(GX_FBC_IRECTABSX, 40);
  p.rd(GX_FBC_DRAWSTATUS);
  if (!p.L.take_dirty(p.r, &lo, &hi) || lo > 10 * 1152 + 20 || hi < 12 * 1152 + 40)
    fail("take_dirty does not cover the rectangle");
  std::vector<uint8_t> other(kVram, 0);
  p.L.set_vram(p.r, other.data());
  p.w(GX_FBC_IRECTABSY, 100);
  p.w(GX_FBC_IRECTABSX, 100);
  p.w(GX_FBC_IRECTABSY, 101);
  p.w(GX_FBC_IRECTABSX, 101);
  p.rd(GX_FBC_DRAWSTATUS);
  if (other[100 * 1152 + 100] != 0x5a) fail("set_vram: nothing drawn in the new buffer");
  p.L.set_vram(p.r, vram);
  p.ref.vram()[100 * 1152 + 100] = vram[100 * 1152 + 100];   // keep them aligned
  p.ref.vram()[100 * 1152 + 101] = vram[100 * 1152 + 101];
  p.ref.vram()[101 * 1152 + 100] = vram[101 * 1152 + 100];
  p.ref.vram()[101 * 1152 + 101] = vram[101 * 1152 + 101];
  printf("dirty and set_vram: done\n");
}

void prom_trace(Lib& L, const std::string& dir) {
  std::ifstream f(dir + "/prom301.trace");
  std::ifstream vf(dir + "/prom301.vram", std::ios::binary);
  if (FBC_REV >= 5 || VRAM_LOG2 != 20) {
    printf("PROM trace: a Sun-3 GX's (FBC_REV 1, 1 MiB), skipped\n");
    return;
  }
  if (!f || !vf) {
    printf("PROM trace: none in %s, skipped\n", dir.c_str());
    return;
  }
  std::vector<uint8_t> q((std::istreambuf_iterator<char>(vf)), std::istreambuf_iterator<char>());
  std::vector<uint8_t> vram(kVram, 0);
  GxeRtl* r = L.make(vram.data(), kVram, kConfig);
  std::string line;
  size_t n = 0;
  while (std::getline(f, line)) {
    std::istringstream is(line);
    std::string rw, blk;
    uint32_t off, size, val;
    is >> rw >> blk >> std::hex >> off >> size >> val;
    if (!is || blk != "fbc") continue;   // DAC/FHC/THC stay QEMU's
    if (rw == "W") L.write(r, off, val, size);
    else L.read(r, off, size);
    n++;
  }
  int d = 0;
  for (uint32_t i = 0; i < kVram && i < q.size(); i++) d += vram[i] != q[i];
  if (d) fail("PROM trace: " + std::to_string(d) + " bytes differ from QEMU's VRAM");
  printf("PROM trace: %zu FBC accesses, %s; longest access %llu clocks\n", n,
         d ? "FAIL" : "VRAM identical to QEMU's", (unsigned long long)L.max_access(r));
  L.free_(r);
}

}  // namespace

int main(int argc, char** argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: %s libgxertl.so [trace dir]\n", argv[0]);
    return 2;
  }
  void* h = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  if (!h) {
    fprintf(stderr, "%s\n", dlerror());
    return 2;
  }
  Lib L;
  sym(h, "gxe_rtl_abi", &L.abi);
  sym(h, "gxe_rtl_new", &L.make);
  sym(h, "gxe_rtl_free", &L.free_);
  sym(h, "gxe_rtl_set_vram", &L.set_vram);
  sym(h, "gxe_rtl_read", &L.read);
  sym(h, "gxe_rtl_write", &L.write);
  sym(h, "gxe_rtl_take_dirty", &L.take_dirty);
  sym(h, "gxe_rtl_cycles", &L.cycles);
  sym(h, "gxe_rtl_max_access", &L.max_access);
  if (L.abi() != GXE_RTL_ABI) {
    fprintf(stderr, "ABI %u, expected %u\n", L.abi(), GXE_RTL_ABI);
    return 2;
  }
  std::vector<uint8_t> vram(kVram);
  Pair p{L, L.make(vram.data(), kVram, kConfig)};
  p.ref.config = kConfig;
  p.ref.single_chip = FBC_REV >= 5;
  p.ref.dbuf = DBUF != 0;
  p.ref.has_poly = HAS_POLY != 0;
  random_traffic(p, vram.data());
  dirty_and_swap(p, vram.data());
  printf("%llu clocks simulated\n", (unsigned long long)L.cycles(p.r));
  L.free_(p.r);

  const char* root = getenv("GXE_TRACES");
  prom_trace(L, argc > 2 ? argv[2] : (root ? root : "work/traces"));

  printf("%s\n", failures ? "SELF TEST FAILED" : "self test passed");
  return failures ? 1 : 0;
}

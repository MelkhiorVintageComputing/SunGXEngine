// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Replays register traces recorded from QEMU's cg6 (scripts/qemu-trace.py,
// `make traces`) into the DUT:
//
// - every read is compared with what QEMU returned, with the bits that
//   depend on timing masked (BUSY, FULL, vertical blank and sync, the
//   current line), and with the reference model;
// - DRAWSTATUS / BLITSTATUS reads are retried while the DUT refuses for FULL
//   alone, as every driver does;
// - at the end, the DUT's VRAM must equal QEMU's, byte for byte.
//
// The traces live in work/ (they carry Sun's PROM font): without them these
// tests say so and pass.

#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

#ifndef GXE_TRACES
#define GXE_TRACES "work/traces"
#endif

namespace rtb {

namespace {

struct Access {
  bool write;
  std::string blk;
  uint32_t off, size, val;
  int line;
};

bool load(const std::string& path, std::vector<Access>* out) {
  std::ifstream f(path);
  if (!f) return false;
  std::string l;
  int n = 0;
  while (std::getline(f, l)) {
    n++;
    std::istringstream is(l);
    std::string rw;
    Access a;
    is >> rw >> a.blk >> std::hex >> a.off >> a.size >> a.val;
    if (!is) continue;
    a.write = rw == "W";
    a.line = n;
    out->push_back(a);
  }
  return true;
}

uint8_t lanes(uint32_t off, uint32_t size) {
  if (size >= 4) return 0xf;
  const uint32_t m = (1u << size) - 1;
  return uint8_t(m << (4 - size - (off & 3)));
}

constexpr uint32_t kTimingStatus = GX_FBC_STATUS_BUSY_FIELD | GX_FBC_STATUS_FULL_FIELD;
// MISC bits where the single-chip layout differs from the 1988 one
constexpr uint32_t kScMiscBits = 0x03c07f80u;

// Bits of a read that depend on when it happens.
uint32_t timing_mask(const std::string& blk, uint32_t off) {
  if (blk == "fbc") {
    if (off == GX_FBC_STATUS || off == GX_FBC_DRAWSTATUS || off == GX_FBC_BLITSTATUS)
      return kTimingStatus;
    if (off == GX_FBC_MISC) return GX_FBC_MISC_VBLANK_OCCURRED_FIELD;
  }
  if (blk == "fhc" && off >= 0x1000) {
    const uint32_t t = off - 0x1000;
    if (t == GX_THC_HCMISC) return 0x00000310u;    // SYNC_, VSYNC_, INT
    if (t == GX_THC_HCHSDVS) return 0x000007ffu;   // CVLINE
  }
  return 0;
}

struct Replay {
  Env& env;
  std::string err;
  int errors = 0;
  size_t draws = 0, blits = 0, fonts = 0;
  // The longest the host waited on one access, and where.
  u64 max_wait_ps = 0;
  int max_wait_line = 0;
  size_t long_waits = 0;   // accesses that waited more than 10 us
  // HAS_TEC_XFORM: the line of the first TEC autoload.  QEMU's TEC does not
  // transform, so from there on its FBC holds other vertices than the GX
  // (and the DUT): only the model is compared (doc/errata.md #16).
  int diverged = 0;

  void timed(const Access& a, u64 t0) {
    const u64 w = env.sim().time_ps() - t0;
    if (w > max_wait_ps) {
      max_wait_ps = w;
      max_wait_line = a.line;
    }
    if (w > 10 * US) long_waits++;
  }

  void fail(const Access& a, const std::string& m) {
    errors++;
    if (errors <= 8) {
      char b[64];
      snprintf(b, sizeof(b), "\n    line %d (%c %s %04x): ", a.line, a.write ? 'W' : 'R',
               a.blk.c_str(), a.off);
      err += b + m;
    }
  }

  static std::string hex(uint32_t v) {
    char b[16];
    snprintf(b, sizeof(b), "0x%08x", v);
    return b;
  }

  void run(const std::vector<Access>& tr) {
    WbHost& fbc = env.fbc_host();
    WbHost& sys = env.sys_host();
    RefGx& ref = env.ref();
    ref.has_poly = env.has_poly();
    ref.config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
    // The host waits as long as the engine needs (doc/interface.md 3): a
    // FONT word behind a full-screen fill waits for the fill.
    fbc.timeout_ps = 100 * MS;
    sys.timeout_ps = 100 * MS;
    // Debugging: GXE_TRACE_DUMP=<line> prints the DUT's and the model's
    // vertices and STATUS just before that trace line.
    const char* dump = getenv("GXE_TRACE_DUMP");
    // GXE_TRACE_WATCH=x,y logs the trace lines after which the model's pixel
    // (x, y) changed.
    long watch = -1;
    if (const char* w = getenv("GXE_TRACE_WATCH")) {
      int x = 0, y = 0;
      if (sscanf(w, "%d,%d", &x, &y) == 2) watch = long(y) * ref.pitch() + x;
    }
    int watched = watch >= 0 ? ref.vram()[size_t(watch)] : 0;
    size_t n = 0;
    for (const Access& a : tr) {
      // The memory model logs every beat; a long trace (trace_xgl) would
      // keep gigabytes of it, which nothing here reads
      if ((++n & 0xffff) == 0) env.fb().clear_log();
      if (watch >= 0 && ref.vram()[size_t(watch)] != watched) {
        logf("watch: pixel %02x -> %02x before line %d", watched, ref.vram()[size_t(watch)], a.line);
        watched = ref.vram()[size_t(watch)];
      }
      if (dump && a.line == atoi(dump)) {
        for (uint32_t o = GX_FBC_X0; o < GX_FBC_X0 + 0x40; o += 4)
          if (!(o & 8)) logf("DUT %03x = %08x model %08x", o, fbc.read32(o), ref.read(o));
        logf("DUT STATUS %08x model %08x", fbc.read32(GX_FBC_STATUS), ref.read(GX_FBC_STATUS));
      }
      const uint8_t sel = lanes(a.off, a.size);
      const uint32_t word = a.off & ~3u;
      const u64 t0 = env.sim().time_ps();
      if (a.blk == "fbc") {
        if (a.write) {
          if (env.tec_xform() && !diverged && word >= 0x1800 && word < 0x1e00 && !(word & 0x2c) &&
              (ref.read(0x1000 + GX_TEC_MV_MATRIX) & GX_TEC_MV_MATRIX_AUTOLOAD_FIELD)) {
            diverged = a.line;
            logf("line %d: the first TEC autoload; QEMU compared no further", a.line);
          }
          fbc.write32(word, a.val, sel);
          if (fbc.last_timeout()) fail(a, "write timed out");
          timed(a, t0);
          if (sel == 0xf) ref.write(word, a.val);
          if (word == GX_FBC_FONT) fonts++;
          continue;
        }
        uint32_t v;
        for (;;) {
          v = fbc.read32(word, sel);
          const bool issue = word == GX_FBC_DRAWSTATUS || word == GX_FBC_BLITSTATUS;
          if (!issue || !(v & 0x80000000u) || !(v & GX_FBC_STATUS_FULL_FIELD)) break;
        }
        if (fbc.last_timeout()) fail(a, "timed out");
        timed(a, t0);
        if (word == GX_FBC_DRAWSTATUS && !(v & 0x80000000u)) draws++;
        if (word == GX_FBC_BLITSTATUS && !(v & 0x80000000u)) blits++;
        if (word == GX_FBC_MISC && (v & GX_FBC_MISC_VBLANK_OCCURRED_FIELD)) ref.vblank();
        const uint32_t e = ref.read(word);
        uint32_t m = ~timing_mask(a.blk, word);
        // Without the system blocks, FHC.CONFIG is the integrator's: the
        // bench holds it at its reset value.
        if (!env.has_sys() && word == GX_FBC_CONFIG) m = 0;
        // Before the rasteriser (HAS_POLY = 0), a quad that is not axis
        // aligned is DRAW_SOFTWARE here and DRAW_HARDWARE in QEMU
        // (doc/errata.md #7).  Plain STATUS reads of leftover vertices
        // show it; DRAWSTATUS stays strict, so a real draw would fail.
        uint32_t mq = m;
        if (!env.has_poly() && word == GX_FBC_STATUS)
          mq &= ~(GX_FBC_STATUS_DRAW_HARDWARE_FIELD | GX_FBC_STATUS_DRAW_SOFTWARE_FIELD);
        // QEMU's TEC only stores: with HAS_TEC_XFORM, what the TEC computed
        // (data, CLIPCHECK) is the model's to check.
        if (env.tec_xform() && (word >= 0x1000 || diverged)) mq = 0;
        // QEMU's MISC has the 1988 buffer fields; a single-chip GX has
        // dbuf.c's (doc/errata.md #22): the model checks those bits.
        if (env.single_chip() && word == GX_FBC_MISC) mq &= ~kScMiscBits;
        if ((v & mq) != (a.val & mq))
          fail(a, "DUT " + hex(v) + ", QEMU " + hex(a.val));
        else if ((v & m) != (e & m))
          fail(a, "DUT and QEMU " + hex(v) + ", model " + hex(e));
        continue;
      }
      if (!env.has_sys()) continue;   // the integrator's blocks
      // ALT (the TurboGX's pixel-clock synthesiser) and DHC are the board's,
      // not the engine's
      if (a.blk != "dac" && a.blk != "fhc") continue;
      const uint32_t card = (a.blk == "dac" ? 0x000000u : 0x100000u) + word;
      if (a.write) {
        sys.write32(card, a.val, sel);
        if (sys.last_timeout()) fail(a, "write timed out");
        if (a.blk == "fhc" && word == 0) ref.config = env.drv().fhc_r();
        continue;
      }
      uint32_t v = sys.read32(card, sel);
      if (sys.last_timeout()) fail(a, "timed out");
      uint32_t lane_mask = 0;
      for (int i = 0; i < 4; i++)
        if (sel & (1u << i)) lane_mask |= 0xffu << (8 * i);
      const uint32_t m = ~timing_mask(a.blk, word) & lane_mask;
      if ((v & m) != (a.val & m)) fail(a, "DUT " + hex(v) + ", QEMU " + hex(a.val));
    }
  }
};

// qemu_vram: compare the final VRAM with QEMU's too, which only holds when
// the guest never writes VRAM directly (the PROM).  The model is always
// compared.
void replay(Env& env, const char* name, int abort_after = 0, bool qemu_vram = true) {
  const std::string base = std::string(GXE_TRACES) + "/" + name;
  std::vector<Access> tr;
  if (!load(base + ".trace", &tr)) {
    logf("no %s.trace: run `make traces` (needs scripts/setup-qemu.sh); not checked", name);
    return;
  }
  std::ifstream vf(base + ".vram", std::ios::binary);
  Bytes qvram((std::istreambuf_iterator<char>(vf)), std::istreambuf_iterator<char>());
  CHECK_EQ(qvram.size(), size_t(env.vram_size()));

  Replay r{env};
  env.fbc_host().abort_after = abort_after;
  env.sys_host().abort_after = abort_after;
  r.run(tr);
  if (abort_after)
    logf("%llu aborted and retried, %llu RTY", (unsigned long long)env.fbc_host().aborts(),
         (unsigned long long)env.fbc_host().retries());
  logf("longest host wait %.1f us at line %d; %zu accesses waited over 10 us",
       double(r.max_wait_ps) / double(US), r.max_wait_line, r.long_waits);
  CHECK_MSG(r.errors == 0, std::to_string(r.errors) + " reads differ:" + r.err);

  CHECK_DRV(env.drv().wait_idle());
  const Bytes& v = env.fb().image();
  std::string diff;
  int n = 0;
  for (size_t i = 0; i < qvram.size() && i < v.size(); i++) {
    if (v[i] == qvram[i]) continue;
    if (n++ < 8) {
      char b[80];
      snprintf(b, sizeof(b), "\n    (%zu,%zu) DUT %02x QEMU %02x", i % 1152, i / 1152, v[i],
               qvram[i]);
      diff += b;
    }
  }
  if (qemu_vram)
    CHECK_MSG(n == 0, std::to_string(n) + " VRAM bytes differ from QEMU:" + diff);
  else
    note(std::to_string(n) + " VRAM bytes differ from the recording's (the guest's own VRAM writes)");
  CHECK_EQ(gx_compare(env), std::string());
  note(std::to_string(tr.size()) + " accesses, " + std::to_string(r.draws) + " draws, " +
       std::to_string(r.blits) + " blits, " + std::to_string(r.fonts) + " FONT words");
}

// The Sun-3 traces are of QEMU's P4 GX: two chips, 1 MiB.
bool sun3_gx(Env& env) {
  if (env.single_chip()) {
    note("single-chip build: the Sun-3 traces are of a two-chip GX; not checked");
    return false;
  }
  if (env.vram_size() != (1u << 20)) {
    note("VRAM is not 1 MiB: not checked");
    return false;
  }
  return true;
}

// The TurboGX traces: a TGX (FHC REV 11) with 1 or 4 MiB.
bool tgx(Env& env, int vram_log2) {
  if (env.fbc_rev() != 11) {
    note("FBC_REV is not 11 (TGX): not checked");
    return false;
  }
  if (env.vram_size() != (1u << vram_log2)) {
    note("VRAM is not " + std::to_string(1 << (vram_log2 - 20)) + " MiB: not checked");
    return false;
  }
  return true;
}

}  // namespace

// The TurboGX PROMs draw text straight into VRAM, which a register trace
// does not carry: the final VRAM is the model's to check.
//
// The TurboGX (501-2325, 1 MiB, Bt458) PROM on a SPARCstation 5, from probe
// to the banner: STRAP, the load-clock timing (4 pixels a load clock), the
// pixel-clock synthesiser through ALT (not ours), FBC init, logo, banner.
TEST(trace_tgx) {
  if (!tgx(env, 20)) return;
  replay(env, "tgx", 0, false);
}

// The TurboGX+ (501-2253, 4 MiB, Bt467) PROM: 8 pixels a load clock, and
// STRAP's TWO_BUFFERS.
TEST(trace_tgxplus) {
  if (!tgx(env, 22)) return;
  replay(env, "tgxplus", 0, false);
}

// The TurboGX+ PROM's own self test (`8 words`, `test screen`), which ends
// "-- succeeded."
TEST(trace_tgxplus_test) {
  if (!tgx(env, 22)) return;
  replay(env, "tgxplus-test", 0, false);
}

// PROM 3.0.1 from power-on to the monitor prompt: probe, init (gx-spec 9.1),
// 15 vertical syncs, logo, banner.
TEST(trace_prom301_boot) {
  if (!sun3_gx(env)) return;
  replay(env, "prom301");
}

// The same, then `kb` typed twelve times: the console scrolls with BLIT.
TEST(trace_prom301_scroll) {
  if (!sun3_gx(env)) return;
  replay(env, "prom301-scroll");
}

// OpenWindows 2.0 starting on SunOS 4.1.1 (cosim/run-cosim.py openwin):
// xnews and olwm draw through pixrect.  They also write VRAM directly, which
// a register trace does not carry, so the VRAM is checked against the model
// only.  Recorded by hand into work/traces (cosim/README.md).
TEST(trace_openwin) {
  if (!sun3_gx(env)) return;
  replay(env, "openwin", 0, false);
}

// SunOS 4.1.1's XGL 1.1 demos (/usr/demo/XGL/SRCS) in OpenWindows 2.0
// (cosim/run-cosim.py xgl-*).  XGL's cg6 pipeline sends every point through
// the TEC's transforms, which QEMU's GX does not do (doc/errata.md #16), so
// these traces are the RTL's own, recorded in co-simulation with
// HAS_TEC_XFORM: the replay checks the RTL against the reference model's TEC,
// written from the TEC manual.  XGL also writes VRAM directly: the VRAM is
// the model's to check.
static bool xgl(Env& env) {
  if (!sun3_gx(env)) return false;
  // as the co-simulation library they were recorded from
  if (!env.tec_xform() || !env.has_poly() || !env.has_sys()) {
    note("recorded with the TEC transforms, the rasteriser and the FHC: needs HAS_TEC_XFORM=1 "
         "HAS_POLY=1 HAS_SYS_REGS=1; not checked");
    return false;
  }
  return true;
}

// mandelbrot: the set at its coarsest sample size, rectangles
TEST(trace_xgl_mandelbrot) {
  if (xgl(env)) replay(env, "xgl-mandelbrot", 0, false);
}

// test_sphere: 648 triangles, unshaded, then facet-shaded
TEST(trace_xgl_sphere) {
  if (xgl(env)) replay(env, "xgl-sphere", 0, false);
}

// xgl_logo: the logo's wire frame in perspective, two steps of its rotation
TEST(trace_xgl_logo) {
  if (xgl(env)) replay(env, "xgl-logo", 0, false);
}

}  // namespace rtb

namespace rtb {

// The boot again, through a host that gives up after 60 clocks and retries,
// as SBusFPGA's bridge does (~50 SBus clocks): nothing may happen twice.
TEST(trace_prom301_boot_rerun) {
  if (!sun3_gx(env)) return;
  replay(env, "prom301", 60);
}

}  // namespace rtb

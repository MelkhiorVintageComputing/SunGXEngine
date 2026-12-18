// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M12: the single-chip GX (gx-spec 12.1), built with FBC_REV >= 5 (5-8 the
// LSC, 11 the TGX of the TurboGX boards):
//
// - THC 0x080-0x0CC: the Sense Bus Register, the delay value, STRAP and the
//   load-clock timing registers, which drive the timing generator in place
//   of the 1988 ones;
// - FHC.CONFIG: the 3-bit width field 12:10 (1920 and 2048 too) and the
//   displayed buffer in bit 9;
// - MISC: the double-buffer layout of sundiag's dbuf.c (13:12 read, 11:10
//   and 9:8 write, 23:22 window, 25 flip request, 24 flip pending).
//
// A two-chip build runs what applies to it (the identity, the registers
// reading 0) and says so.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

constexpr uint32_t kFlipReq = 1u << 25, kFlipPending = 1u << 24;
constexpr uint32_t kDisp = 1u << 9;   // CONFIG: buffer 1 displayed

struct QReg {
  uint32_t off, reset;
};

// The reset values are what the TurboGX+ PROM programs for 1152x900
// (8 pixels a load clock), and STRAP as it writes it first.
constexpr QReg kQRegs[] = {
    {GX_THC_SENSE_BUS, 0},    {GX_THC_Q_DELAY, 0},     {GX_THC_STRAP, 0x000d327eu},
    {GX_THC_Q_HSS, 0x04},     {GX_THC_Q_HSE, 0x14},    {GX_THC_Q_HDS, 0x2e},
    {GX_THC_Q_HSEDVS, 0xb3},  {GX_THC_Q_HDE, 0xbe},    {GX_THC_Q_VSS, 0x01},
    {GX_THC_Q_VSE, 0x05},     {GX_THC_Q_VDS, 0x24},    {GX_THC_Q_VDE, 0x3a8},
};

// Ticks until the next vertical-blank pulse, -1 after limit.
int next_vblank(Env& env, int limit = 100000) {
  for (int i = 1; i <= limit; i++) {
    env.tick();
    if (env.vblank()) return i;
  }
  return -1;
}

// A 10-unit line and a 12-line frame: 120 clocks with UNIT_CLKS = 1.  Vertical
// sync on lines 2 and 3.
void tiny_timing(GxDriver& d) {
  d.thc_w(GX_THC_Q_HSS, 1);
  d.thc_w(GX_THC_Q_HSE, 2);
  d.thc_w(GX_THC_Q_HDS, 3);
  d.thc_w(GX_THC_Q_HSEDVS, 7);
  d.thc_w(GX_THC_Q_HDE, 9);
  d.thc_w(GX_THC_Q_VSS, 1);
  d.thc_w(GX_THC_Q_VSE, 3);
  d.thc_w(GX_THC_Q_VDS, 4);
  d.thc_w(GX_THC_Q_VDE, 11);
}

}  // namespace

// CONFIG's identity and write rules, in every build, with the halfword reads
// the TurboGX PROMs make.
TEST(reg_fhc_identity) {
  if (!env.has_sys()) return;
  GxDriver& d = env.drv();
  const uint32_t c = d.fhc_r();
  CHECK_EQ(c >> 20, 0x600u | uint32_t(env.fbc_rev()));
  CHECK_EQ(c & 0xfffffu, 0x00800u);   // 1152
  WbHost& h = env.sys_host();
  CHECK_EQ(h.read32(0x300000, 0xc) & 0xffff0000u, c & 0xffff0000u);
  CHECK_EQ(h.read32(0x300000, 0x3) & 0x0000ffffu, c & 0x0000ffffu);
  // The TurboGX+ PROM's sequence: RESET, TEST with the window codes, then
  // DST_DISABLE and 1152.  Bits 19:9 are written, 14 always reads 0.
  d.fhc_w(0x00008000u);
  CHECK_EQ(d.fhc_r(), (c & 0xfff00000u) | 0x8000u);
  d.fhc_w(0x000001ffu);
  CHECK_EQ(d.fhc_r(), (c & 0xfff00000u) | 0x1ffu);
  d.fhc_w(0x60b109ffu);
  CHECK_EQ(d.fhc_r(), (c & 0xfff00000u) | 0x109ffu);
  d.fhc_w(0x00000800u);   // TEST = 0 keeps the codes, clears TEST
  CHECK_EQ(d.fhc_r(), (c & 0xfff00000u) | 0x008ffu);
  CHECK_DRV(d.ok());
}

// THC 0x080-0x0FC: stored on a single-chip GX, 0 on a two-chip one.
TEST(reg_sc_thc_regs) {
  if (!env.has_sys()) return;
  GxDriver& d = env.drv();
  if (!env.single_chip()) {
    for (const QReg& q : kQRegs) {
      d.thc_w(q.off, 0x5a5a5a5au);
      CHECK_EQ(d.thc_r(q.off), 0u);
    }
    note("two-chip GX: THC 0x080-0x0CC read 0");
    CHECK_DRV(d.ok());
    return;
  }
  for (const QReg& q : kQRegs) CHECK_EQ(d.thc_r(q.off), q.reset);
  Rng rng(81);
  uint32_t v[sizeof(kQRegs) / sizeof(kQRegs[0])];
  for (int round = 0; round < 3; round++) {
    for (size_t i = 0; i < sizeof(kQRegs) / sizeof(kQRegs[0]); i++) {
      v[i] = rng.u32();
      d.thc_w(kQRegs[i].off, v[i]);
    }
    for (size_t i = 0; i < sizeof(kQRegs) / sizeof(kQRegs[0]); i++)
      CHECK_EQ(d.thc_r(kQRegs[i].off), v[i]);
  }
  // offsets no source names
  for (uint32_t o : {0x084u, 0x088u, 0x08cu, 0x098u, 0x09cu, 0x0b4u, 0x0bcu, 0x0d0u, 0x0fcu}) {
    d.thc_w(o, 0xffffffffu);
    CHECK_EQ(d.thc_r(o), 0u);
  }
  // HCMISC 21:20, DB1 mode: stored
  const uint32_t hm = d.thc_r(GX_THC_HCMISC);
  d.thc_w(GX_THC_HCMISC, (hm & 0x000004a0u) | 0x00100000u);
  CHECK_EQ((d.thc_r(GX_THC_HCMISC) >> 20) & 3u, 1u);
  d.thc_w(GX_THC_HCMISC, hm & 0x000004a0u);
  CHECK_EQ((d.thc_r(GX_THC_HCMISC) >> 20) & 3u, 0u);
  CHECK_DRV(d.ok());
}

// The timing generator follows the load-clock registers: a line is
// Q_HDE + 1 units, a frame Q_VDE + 1 lines, vertical sync on lines Q_VSS + 1
// to Q_VSE.  The 1988 registers no longer drive it.
TEST(reg_sc_timing) {
  if (!env.has_sys() || !env.single_chip()) {
    note("not a single-chip build with the system blocks: not checked");
    return;
  }
  GxDriver& d = env.drv();
  // the reset timing: 191 x 937 load clocks
  CHECK(next_vblank(env, 200000) > 0);
  CHECK_EQ(next_vblank(env, 200000), 191 * 937);
  tiny_timing(d);
  for (int strap : {0x000d327e, 0x000d3250}) {   // 8, then 4 pixels a load clock
    d.thc_w(GX_THC_STRAP, uint32_t(strap));
    CHECK(next_vblank(env) > 0);
    CHECK(next_vblank(env) > 0);
    CHECK_EQ(next_vblank(env), 120);
    int sync = 0;
    for (int i = 0; i < 120; i++) {
      env.tick();
      sync += env.vsync();
    }
    CHECK_EQ(sync, 20);
  }
  d.thc_w(GX_THC_HCHD, 0x00010003u);
  d.thc_w(GX_THC_HCVD, 0x00030005u);
  CHECK(next_vblank(env) > 0);
  CHECK_EQ(next_vblank(env), 120);
  // and the interrupt still comes from it
  d.thc_w(GX_THC_HCMISC, 0x04a0);   // VIDEO, SYNCEN, INTEN
  CHECK(next_vblank(env) > 0);
  env.tick(2);
  CHECK(env.irq());
  d.thc_w(GX_THC_HCMISC, 0x04b0);   // W1C INT
  CHECK_DRV(d.ok());
}

// The TEC page shows two THC values on a single-chip GX, for XGL, which maps
// only the FBC and TEC pages and flips buffers when the scan is outside its
// window: LINECOUNT (0x09C), the current line, and VDS (0x0C8), Q_VDS.  A
// two-chip GX reads 0 there (errata #27).
TEST(reg_sc_tec_linecount) {
  GxDriver& d = env.drv();
  if (!env.single_chip()) {
    CHECK_EQ(d.tec_r(GX_TEC_LINECOUNT), 0u);
    CHECK_EQ(d.tec_r(GX_TEC_VDS), 0u);
    note("two-chip GX: TEC 0x09C and 0x0C8 read 0");
    CHECK_DRV(d.ok());
    return;
  }
  if (!env.has_sys()) {
    // from the integrator's THC
    env.dut()->dut_ext_line_i = 517;
    env.dut()->dut_ext_vds_i = 0x24;
    CHECK_EQ(d.tec_r(GX_TEC_LINECOUNT), 517u);
    CHECK_EQ(d.tec_r(GX_TEC_VDS), 0x24u);
    env.dut()->dut_ext_line_i = 3;
    CHECK_EQ(d.tec_r(GX_TEC_LINECOUNT), 3u);
    env.dut()->dut_ext_line_i = 0;
    env.dut()->dut_ext_vds_i = 0;
    CHECK_DRV(d.ok());
    return;
  }
  CHECK_EQ(d.tec_r(GX_TEC_VDS), 0x24u);   // the reset timing
  tiny_timing(d);
  CHECK_EQ(d.tec_r(GX_TEC_VDS), 4u);
  d.thc_w(GX_THC_Q_VDS, 0x12345678u);     // all 32 bits, as stored
  CHECK_EQ(d.tec_r(GX_TEC_VDS), 0x12345678u);
  d.thc_w(GX_THC_Q_VDS, 4);
  // the line restarts at 0 with each vertical blank, counts to Q_VDE, and is
  // HCHSDVS.CVLINE's
  CHECK(next_vblank(env) > 0);
  CHECK(next_vblank(env) > 0);
  CHECK(d.tec_r(GX_TEC_LINECOUNT) <= 1u);
  bool seen[12] = {};
  int bad = 0, apart = 0;
  for (int i = 0; i < 300; i++) {
    const uint32_t l = d.tec_r(GX_TEC_LINECOUNT);
    if (l > 11) bad++;
    else seen[l] = true;
    const uint32_t c = d.thc_r(GX_THC_HCHSDVS) & 0x7ffu;
    if ((c + 12 - l) % 12 > 1) apart++;     // a read later: the same line or the next
  }
  int n = 0;
  for (bool b : seen) n += b;
  note(std::to_string(n) + " of 12 lines seen");
  CHECK_EQ(bad, 0);
  CHECK_EQ(n, 12);
  CHECK_EQ(apart, 0);
  // writes there change nothing
  d.tec_w(GX_TEC_VDS, 99);
  CHECK_EQ(d.tec_r(GX_TEC_VDS), 4u);
  CHECK_DRV(d.ok());
}

// MISC's single-chip buffer fields, read back through the mirror.
TEST(reg_sc_misc) {
  if (!env.single_chip()) {
    note("two-chip GX: the 1988 layout (draw_dbuf_*)");
    return;
  }
  gx_setup(env, 82);
  GxDriver& d = env.drv();
  // what every single-chip PROM writes: read buffer 0, write both
  d.fbc_w(GX_FBC_MISC, 0x00229540u);
  uint32_t m = d.fbc_r(GX_FBC_MISC);
  CHECK_EQ((m >> 12) & 3u, 1u);
  CHECK_EQ((m >> 10) & 3u, 1u);
  CHECK_EQ((m >> 8) & 3u, 1u);
  CHECK_EQ(m & ((1u << 14) | (1u << 7)), 0u);   // 1988 BWRITE0 and BDISP halves
  // 0 leaves a field as it is
  d.fbc_w(GX_FBC_MISC, 2u << 12 | 2u << 8);
  m = d.fbc_r(GX_FBC_MISC);
  CHECK_EQ((m >> 12) & 3u, 2u);
  CHECK_EQ((m >> 10) & 3u, 1u);
  CHECK_EQ((m >> 8) & 3u, 2u);
  // 23:22, the double-buffered window: stored as written (dbuf.c clears it
  // with 0)
  d.fbc_w(GX_FBC_MISC, 1u << 22);
  CHECK_EQ((d.fbc_r(GX_FBC_MISC) >> 22) & 3u, 1u);
  d.fbc_w(GX_FBC_MISC, 0);
  CHECK_EQ((d.fbc_r(GX_FBC_MISC) >> 22) & 3u, 0u);
  d.fbc_w(GX_FBC_MISC, 1u << 12 | 1u << 10 | 2u << 8);
  CHECK_DRV(d.ok());
}

// A flip request (MISC 25) is pending (MISC 24) until the next vertical
// blank, which toggles CONFIG's displayed buffer: dbuf.c's flip_buffer().
TEST(reg_sc_flip) {
  if (!env.has_sys() || !env.single_chip()) {
    note("not a single-chip build with the system blocks: not checked");
    return;
  }
  GxDriver& d = env.drv();
  tiny_timing(d);
  const uint32_t c0 = d.fhc_r() & kDisp;
  CHECK_EQ(env.bdisp(), 0);
  int flips = 0;
  for (int n = 1; n <= 3; n++) {
    CHECK(next_vblank(env) > 0);   // right after a blank: the next is 120 clocks away
    d.fbc_w(GX_FBC_MISC, d.fbc_r(GX_FBC_MISC) | kFlipReq);
    const uint32_t m = d.fbc_r(GX_FBC_MISC);
    CHECK(m & kFlipPending);
    CHECK(!(m & kFlipReq));
    CHECK_EQ(d.fhc_r() & kDisp, c0 ^ (n & 1 ? 0 : kDisp));
    for (int i = 0; i < 200 && (d.fbc_r(GX_FBC_MISC) & kFlipPending); i++) flips += env.flip();
    for (int i = 0; i < 4; i++) {
      env.tick();
      flips += env.flip();
    }
    CHECK(!(d.fbc_r(GX_FBC_MISC) & kFlipPending));
    const uint32_t disp = c0 ^ (n & 1 ? kDisp : 0);
    CHECK_EQ(d.fhc_r() & kDisp, disp);
    CHECK_EQ(env.bdisp(), env.dbuf() && disp ? 1 : 0);
  }
  // CONFIG writes set it directly
  d.fhc_w(d.fhc_r() & ~kDisp);
  CHECK_EQ(env.bdisp(), 0);
  d.fhc_w(d.fhc_r() | kDisp);
  CHECK_EQ(env.bdisp(), env.dbuf() ? 1 : 0);
  d.fhc_w(d.fhc_r() & ~kDisp);
  CHECK_DRV(d.ok());
  note(std::to_string(flips) + " flip_o pulses seen while polling");
}

// Every pitch of the width field, 1920 and 2048 included.
TEST(draw_sc_pitches) {
  if (!env.has_sys() || !env.single_chip()) {
    note("not a single-chip build with the system blocks: not checked");
    return;
  }
  const uint32_t codes[] = {0, 2, 4, 6, 1, 5};
  const int widths[] = {1024, 1152, 1280, 1600, 1920, 2048};
  for (int i = 0; i < 6; i++) {
    env.drv().fhc_w(codes[i] << 10);
    gx_setup(env, uint64_t(i) + 83, 2048, 1280);
    CHECK_EQ(env.ref().pitch(), widths[i]);
    const int w = widths[i];
    env.drv().fill_rect(5, 3, w - 1, 6, 0x7e);
    env.drv().fill_rect(w - 300, 0, w - 197, 2000, 0x18);
    env.drv().blit(w - 400, 1, 0, 10, 300, 20);
    CHECK_DRV(env.drv().ok());
    CHECK_EQ(gx_compare(env), std::string());
  }
}

}  // namespace rtb

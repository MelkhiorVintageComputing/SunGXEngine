// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The Verilated SunGXEngine behind cosim/rtl/gxe_rtl.h: tb/sv/tb_top.sv with
// the testbench's simulation kernel and Wishbone models, over a VRAM buffer
// the caller owns.  Built with HAS_SYS_REGS = 0 (QEMU keeps DAC/FHC/THC).

#include "gxe_rtl.h"

#include <verilated.h>

#include <cstdio>
#include <cstdlib>
#include <memory>

#include "Vtb_top.h"
#include "sim.h"
#include "wb.h"

#ifndef MEM_DW
#define MEM_DW 64
#endif
#ifndef VRAM_LOG2
#define VRAM_LOG2 20
#endif

using namespace rtb;

struct GxeRtl {
  std::unique_ptr<VerilatedContext> ctx;
  std::unique_ptr<Vtb_top> dut;
  std::unique_ptr<Sim> sim;
  Sim::Clock* clk = nullptr;
  std::unique_ptr<WbFbMem> fb;
  std::unique_ptr<WbHost> host;
  std::unique_ptr<WbHost> sys;   // tied off: HAS_SYS_REGS = 0
  bool trace = false;
  uint64_t max_access = 0;
};

namespace {

uint8_t lanes(uint32_t off, unsigned size) {
  if (size >= 4) return 0xf;
  const unsigned m = (1u << size) - 1;
  return uint8_t(m << (4 - size - (off & 3)));
}

void drain(GxeRtl* r) {
  // Until the engine is idle: QEMU's VRAM must be up to date on return.
  Vtb_top* d = r->dut.get();
  if (!r->sim->run_until([d]() { return !d->dut_busy_o; }, 1000 * MS))
    fprintf(stderr, "gxe_rtl: the engine stayed busy for a simulated second\n");
}

}  // namespace

extern "C" {

uint32_t gxe_rtl_abi(void) { return GXE_RTL_ABI; }

GxeRtl* gxe_rtl_new(uint8_t* vram, uint32_t size, uint32_t config) {
  if (size != (1u << VRAM_LOG2)) {
    fprintf(stderr, "gxe_rtl: built for %u bytes of VRAM, not %u\n", 1u << VRAM_LOG2, size);
    return nullptr;
  }
  GxeRtl* r = new GxeRtl;
  r->trace = getenv("GXE_RTL_TRACE") != nullptr;
  r->ctx.reset(new VerilatedContext());
  r->ctx->timeunit(-12);
  r->ctx->timeprecision(-12);
  r->dut.reset(new Vtb_top(r->ctx.get(), "gxe_rtl"));
  Vtb_top* d = r->dut.get();
  r->sim.reset(new Sim([d]() { d->eval(); }));
  r->clk = r->sim->add_clock(&d->clk, 10 * NS, "clk");

  d->dut_fb_base_i = 0;
  d->dut_ext_config_i = config;
  d->dut_ext_vblank_i = 0;

  WbFbPorts fp;
  fp.cyc = &d->dut_wbm_cyc_o;
  fp.stb = &d->dut_wbm_stb_o;
  fp.we = &d->dut_wbm_we_o;
  fp.sel = &d->dut_wbm_sel_o;
  fp.adr = &d->dut_wbm_adr_o;
  fp.dat_w = d->dut_wbm_dat_o.data();
  fp.dat_r = d->dut_wbm_dat_i.data();
  fp.cti = &d->dut_wbm_cti_o;
  fp.bte = &d->dut_wbm_bte_o;
  fp.ack = &d->dut_wbm_ack_i;
  fp.err = &d->dut_wbm_err_i;
  r->fb.reset(new WbFbMem(*r->sim, r->clk, fp, MEM_DW / 8, 0, vram, size));

  WbMasterPorts hp;
  hp.cyc = &d->dut_fbc_cyc_i;
  hp.stb = &d->dut_fbc_stb_i;
  hp.we = &d->dut_fbc_we_i;
  hp.sel = &d->dut_fbc_sel_i;
  hp.adr = &d->dut_fbc_adr_i;
  hp.dat_w = &d->dut_fbc_dat_i;
  hp.dat_r = &d->dut_fbc_dat_o;
  hp.ack = &d->dut_fbc_ack_o;
  hp.err = &d->dut_fbc_err_o;
  hp.rty = &d->dut_fbc_rty_o;
  r->host.reset(new WbHost(*r->sim, r->clk, hp));
  r->host->timeout_ps = 1000 * MS;   // drained after every access: never long

  WbMasterPorts sp;
  sp.cyc = &d->dut_sys_cyc_i;
  sp.stb = &d->dut_sys_stb_i;
  sp.we = &d->dut_sys_we_i;
  sp.sel = &d->dut_sys_sel_i;
  sp.adr = &d->dut_sys_adr_i;
  sp.dat_w = &d->dut_sys_dat_i;
  sp.dat_r = &d->dut_sys_dat_o;
  sp.ack = &d->dut_sys_ack_o;
  sp.err = &d->dut_sys_err_o;
  r->sys.reset(new WbHost(*r->sim, r->clk, sp));

  gxe_rtl_reset(r);
  return r;
}

void gxe_rtl_free(GxeRtl* r) {
  if (!r) return;
  r->dut->final();
  delete r;
}

void gxe_rtl_reset(GxeRtl* r) {
  r->dut->rst = 1;
  r->sim->run_cycles(r->clk, 8);
  r->dut->rst = 0;
  r->sim->run_cycles(r->clk, 2);
  r->fb->clear_log();
}

void gxe_rtl_set_vram(GxeRtl* r, uint8_t* vram) { r->fb->set_storage(vram); }

uint32_t gxe_rtl_read(GxeRtl* r, uint32_t off, unsigned size) {
  const uint64_t t0 = (r->sim->time_ps() / (10 * NS));
  const uint32_t v = r->host->read32(off & ~3u, lanes(off, size));
  drain(r);
  const uint64_t n = (r->sim->time_ps() / (10 * NS)) - t0;
  if (n > r->max_access) r->max_access = n;
  if (r->host->last_timeout()) fprintf(stderr, "gxe_rtl: read 0x%04x timed out\n", off);
  if (r->trace) fprintf(stderr, "gxe_rtl: R %04x %u -> %08x (%llu clk)\n", off, size, v,
                        (unsigned long long)n);
  return v;
}

void gxe_rtl_write(GxeRtl* r, uint32_t off, uint32_t value, unsigned size) {
  const uint64_t t0 = (r->sim->time_ps() / (10 * NS));
  r->host->write32(off & ~3u, value, lanes(off, size));
  drain(r);
  const uint64_t n = (r->sim->time_ps() / (10 * NS)) - t0;
  if (n > r->max_access) r->max_access = n;
  if (r->host->last_timeout()) fprintf(stderr, "gxe_rtl: write 0x%04x timed out\n", off);
  if (r->trace) fprintf(stderr, "gxe_rtl: W %04x %u <- %08x (%llu clk)\n", off, size, value,
                        (unsigned long long)n);
}

void gxe_rtl_set_config(GxeRtl* r, uint32_t config) {
  // in the trace too, so that a replay (trace_xgl) can set its FHC
  if (r->trace && config != r->dut->dut_ext_config_i)
    fprintf(stderr, "gxe_rtl: C %08x\n", config);
  r->dut->dut_ext_config_i = config;
  r->sim->run_cycles(r->clk, 2);
}

void gxe_rtl_vblank(GxeRtl* r) {
  r->dut->dut_ext_vblank_i = 1;
  r->sim->run_cycles(r->clk, 1);
  r->dut->dut_ext_vblank_i = 0;
  r->sim->run_cycles(r->clk, 1);
}

int gxe_rtl_take_dirty(GxeRtl* r, uint32_t* lo, uint32_t* hi) {
  bool any = false;
  uint32_t l = 0xffffffffu, h = 0;
  for (const auto& a : r->fb->log()) {
    if (!a.write || !a.sel) continue;
    for (int i = 0; i < r->fb->dw_bytes(); i++) {
      if (!(a.sel & (1u << i))) continue;
      const uint32_t b = a.adr + uint32_t(i);
      if (b < l) l = b;
      if (b > h) h = b;
      any = true;
    }
  }
  r->fb->clear_log();
  if (any) {
    *lo = l;
    *hi = h;
  }
  return any;
}

uint64_t gxe_rtl_cycles(GxeRtl* r) { return (r->sim->time_ps() / (10 * NS)); }
uint64_t gxe_rtl_max_access(GxeRtl* r) { return r->max_access; }

}  // extern "C"

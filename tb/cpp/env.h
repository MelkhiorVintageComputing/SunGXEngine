// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Per-test environment: a fresh DUT, the clock, the bus models, the driver
// and the reference model.  Shape taken from Wish7990's tb/cpp/env.h, by way
// of RD5480.
//
// Each test gets its own Env, so nothing leaks from one test to the next and a
// failing test can be rerun on its own with a waveform.

#pragma once

#include <memory>
#include <string>

#include "gx_driver.h"
#include "ldr.h"
#include "ref_gx.h"
#include "sim.h"
#include "wb.h"

class VerilatedContext;
class VerilatedVcdC;
class Vtb_top;

namespace rtb {

// Set by the Makefile, one build per combination (make test-all).
#ifndef MEM_DW
#define MEM_DW 64
#endif
#ifndef VRAM_LOG2
#define VRAM_LOG2 20
#endif
#ifndef CHUNK
#define CHUNK 32
#endif
#ifndef HAS_SYS_REGS
#define HAS_SYS_REGS 1
#endif
#ifndef HAS_POLY
#define HAS_POLY 1
#endif
#ifndef DBUF
#define DBUF 0
#endif
#ifndef HAS_TEC_XFORM
#define HAS_TEC_XFORM 0
#endif
#ifndef LITEDRAM
#define LITEDRAM 0
#endif
#ifndef FBC_REV
#define FBC_REV 1
#endif
#ifndef RTY_CLKS
#define RTY_CLKS 0
#endif

struct EnvConfig {
  u64 sys_period_ps = 10 * NS;        // 100 MHz, the target sys_clk
  int mem_dw_bytes = MEM_DW / 8;
  int vram_log2 = VRAM_LOG2;
  // Deliberately not zero, so a core that forgets to add it is caught.
  uint32_t fb_base = 0x4000'0000;
  int mem_wait_states = 0;
  bool litedram = LITEDRAM != 0;      // the build's VRAM port
  // HAS_SYS_REGS = 0: what the integrator's FHC would say.
  uint32_t ext_config = 0x6000'0800u | uint32_t(FBC_REV) << 20;
};

class Env {
 public:
  Env(const std::string& test_name, bool trace, EnvConfig cfg = EnvConfig());
  ~Env();

  Env(const Env&) = delete;
  Env& operator=(const Env&) = delete;

  void power_on_reset(int cycles = 8);
  void tick(int cycles = 1);

  Vtb_top* dut() { return dut_.get(); }
  Sim& sim() { return *sim_; }
  Sim::Clock* sysclk() { return sysclk_; }
  FbMem& fb() { return *fb_; }
  // The LiteDRAM model, in a MEM_PORT=litedram build; null otherwise.
  LdrFbMem* ldr() { return ldr_; }
  bool litedram() const { return cfg_.litedram; }
  WbHost& fbc_host() { return *fbc_; }   // FBC/TEC slave
  WbHost& sys_host() { return *sys_; }   // DAC/FHC/THC slave
  GxDriver& drv() { return *drv_; }
  RefGx& ref() { return *ref_; }
  const EnvConfig& cfg() const { return cfg_; }
  const std::string& name() const { return name_; }

  bool has_sys() const { return HAS_SYS_REGS != 0; }
  bool has_poly() const { return HAS_POLY != 0; }
  bool dbuf() const { return DBUF != 0; }
  bool tec_xform() const { return HAS_TEC_XFORM != 0; }
  int fbc_rev() const { return FBC_REV; }               // FHC CONFIG.REV
  bool single_chip() const { return FBC_REV >= 5; }     // LSC (5-8), TGX (11)
  int bdisp() const;   // the DUT's bdisp_o
  int rty_clks() const { return RTY_CLKS; }
  uint32_t vram_size() const { return 1u << cfg_.vram_log2; }
  // Byte address on the master bus of VRAM offset `off`.
  uint32_t fb_addr(uint32_t off) const { return cfg_.fb_base + off; }

  bool irq() const;
  bool busy() const;
  bool vblank() const;
  bool vsync() const;
  int flip() const;   // the DUT's flip_o (single-chip: toggle CONFIG's displayed buffer)

 private:
  void bind_models();

  std::string name_;
  EnvConfig cfg_;
  std::unique_ptr<VerilatedContext> ctx_;
  std::unique_ptr<Vtb_top> dut_;
  std::unique_ptr<VerilatedVcdC> tfp_;
  std::unique_ptr<Sim> sim_;
  Sim::Clock* sysclk_ = nullptr;
  std::unique_ptr<FbMem> fb_;
  LdrFbMem* ldr_ = nullptr;           // fb_, when it is the LiteDRAM model
  std::unique_ptr<WbHost> fbc_;
  std::unique_ptr<WbHost> sys_;
  std::unique_ptr<GxDriver> drv_;
  std::unique_ptr<RefGx> ref_;
};

}  // namespace rtb

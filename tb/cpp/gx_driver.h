// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The host side, as a driver writes it: register accesses on the two slaves,
// by the spec's offsets (generated/gx_regs.h), and the programming recipes of
// gx-spec 9 and 10.  Blocking: every call pumps the simulation.
//
// With a mirror set, every FBC/TEC access is also applied to the reference
// model, and the values read are compared (BUSY and FULL aside, which are
// timing), so a test that drives the DUT checks the model's register
// behaviour as well.

#pragma once

#include <cstdint>
#include <string>

#include "gx_regs.h"
#include "sim.h"
#include "wb.h"

namespace rtb {

// Single-chip TEC offsets gx-spec does not list; XGL 3.1's GxRegs.h names
// them, for its DGA mapping of the FBC and TEC pages (errata #27).
constexpr uint32_t GX_TEC_LINECOUNT = 0x09c;   // the current line
constexpr uint32_t GX_TEC_VDS = 0x0c8;         // THC Q_VDS

class RefGx;

class GxDriver {
 public:
  GxDriver(Sim& sim, WbHost& fbc, WbHost& sys) : sim_(sim), fbc_(fbc), sys_(sys) {}

  void set_mirror(RefGx* m) { mirror_ = m; }
  RefGx* mirror() { return mirror_; }

  // ---- raw accesses ---------------------------------------------------------
  void fbc_w(uint32_t off, uint32_t v);
  uint32_t fbc_r(uint32_t off);
  void tec_w(uint32_t off, uint32_t v) { fbc_w(0x1000 + off, v); }
  uint32_t tec_r(uint32_t off) { return fbc_r(0x1000 + off); }
  // System slave, by card offset (0x200000-0x3FFFFF)
  void sys_w(uint32_t card, uint32_t v, uint8_t sel = 0xf);
  uint32_t sys_r(uint32_t card);
  void dac_w(uint32_t port, uint8_t v) { sys_w(0x200000 + port, uint32_t(v) << 24); }
  uint8_t dac_r(uint32_t port) { return uint8_t(sys_r(0x200000 + port) >> 24); }
  void fhc_w(uint32_t v) { sys_w(0x300000, v); }
  uint32_t fhc_r() { return sys_r(0x300000); }
  void thc_w(uint32_t reg, uint32_t v) { sys_w(0x301000 + reg, v); }
  uint32_t thc_r(uint32_t reg) { return sys_r(0x301000 + reg); }

  // ---- recipes (gx-spec 10) ---------------------------------------------------
  // Polls STATUS until BUSY clears; false on timeout.
  bool wait_idle(uint64_t timeout_cycles = 2'000'000);
  // Reads DRAWSTATUS / BLITSTATUS, retrying while the refusal is only FULL
  // (gx-spec 10.1).  Returns the last value read.
  uint32_t issue_draw();
  uint32_t issue_blit();
  // A solid rectangle, inclusive corners (gx-spec 10.2).
  uint32_t fill_rect(int x0, int y0, int x1, int y1, uint8_t colour);
  // Screen to screen copy (gx-spec 10.3).
  uint32_t blit(int sx, int sy, int dx, int dy, int w, int h);
  // The usual defaults after reset: clip to the screen, masks open, COLOR8.
  void defaults(int width, int height);
  // Program the full init sequence of gx-spec 9.1 at 1152x900.
  void prom_init();

  bool ok() const { return err_.empty(); }
  const std::string& last_error() const { return err_; }
  void clear_error() { err_.clear(); }

 private:
  void fail(const std::string& m) {
    if (err_.empty()) err_ = m;
  }

  Sim& sim_;
  WbHost& fbc_;
  WbHost& sys_;
  RefGx* mirror_ = nullptr;
  std::string err_;
};

}  // namespace rtb

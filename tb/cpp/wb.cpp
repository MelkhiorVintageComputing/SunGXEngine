// SPDX-License-Identifier: MIT
//
// Adapted from Wish7990 (tb/cpp/wb.cpp).  See wb.h.

#include "wb.h"

#include <cstdio>

namespace rtb {

// ---------------------------------------------------------------------------
// FbMem
// ---------------------------------------------------------------------------

FbMem::FbMem(Sim& sim, int dw_bytes, uint32_t base, size_t size_bytes)
    : sim_(sim), dw_(dw_bytes), base_(base), own_(size_bytes, 0),
      mem_(own_.data()), size_(size_bytes) {}

FbMem::FbMem(Sim& sim, int dw_bytes, uint32_t base, uint8_t* storage,
             size_t size_bytes)
    : sim_(sim), dw_(dw_bytes), base_(base), mem_(storage), size_(size_bytes) {}

uint8_t FbMem::rd8(uint32_t a) const {
  return contains(a) ? mem_[a - base_] : 0;
}

uint32_t FbMem::rd32(uint32_t a) const {
  return uint32_t(rd8(a)) | uint32_t(rd8(a + 1)) << 8 |
         uint32_t(rd8(a + 2)) << 16 | uint32_t(rd8(a + 3)) << 24;
}

void FbMem::wr8(uint32_t a, uint8_t v) {
  if (!contains(a)) {
    oob_seen_ = true;
    oob_addr_ = a;
    return;
  }
  mem_[a - base_] = v;
}

void FbMem::wr32(uint32_t a, uint32_t v) {
  for (int i = 0; i < 4; i++) wr8(a + uint32_t(i), uint8_t(v >> (8 * i)));
}

void FbMem::write_block(uint32_t a, const Bytes& b) {
  for (size_t i = 0; i < b.size(); i++) wr8(uint32_t(a + i), b[i]);
}

Bytes FbMem::read_block(uint32_t a, size_t n) const {
  Bytes out(n);
  for (size_t i = 0; i < n; i++) out[i] = rd8(uint32_t(a + i));
  return out;
}

void FbMem::fill(uint8_t v) {
  for (size_t i = 0; i < size_; i++) mem_[i] = v;
}

int FbMem::next_wait() {
  if (wait_max_ > 0) return int(rng_.range(0, uint32_t(wait_max_)));
  return wait_fixed_;
}

void FbMem::transfer(bool write, uint32_t adr, uint32_t sel, uint8_t cti,
                     const uint32_t* wdata, uint32_t* rdata) {
  if (!contains(adr, size_t(dw_))) {
    oob_seen_ = true;
    oob_addr_ = adr;
  }
  Access acc{};
  acc.time_ps = sim_.time_ps();
  acc.write = write;
  acc.adr = adr;
  acc.sel = sel;
  acc.cti = cti;
  if (!write)
    for (int w = 0; w < kMaxBytes / 4; w++) rdata[w] = 0;
  for (int i = 0; i < dw_; i++) {
    const int w = i / 4, sh = 8 * (i % 4);
    if (write) {
      const uint8_t v = uint8_t(wdata[w] >> sh);
      acc.data[size_t(i)] = v;
      if (sel & (1u << i)) wr8(adr + uint32_t(i), v);
    } else {
      const uint8_t v = rd8(adr + uint32_t(i));
      acc.data[size_t(i)] = v;
      rdata[w] |= uint32_t(v) << sh;
    }
  }
  if (write)
    writes_++;
  else
    reads_++;
  log_.push_back(acc);
}

// ---------------------------------------------------------------------------
// WbFbMem
// ---------------------------------------------------------------------------

WbFbMem::WbFbMem(Sim& sim, Sim::Clock* clk, WbFbPorts ports, int dw_bytes,
                 uint32_t base, size_t size_bytes)
    : FbMem(sim, dw_bytes, base, size_bytes), p_(ports) {
  attach(clk);
}

WbFbMem::WbFbMem(Sim& sim, Sim::Clock* clk, WbFbPorts ports, int dw_bytes,
                 uint32_t base, uint8_t* storage, size_t size_bytes)
    : FbMem(sim, dw_bytes, base, storage, size_bytes), p_(ports) {
  attach(clk);
}

void WbFbMem::attach(Sim::Clock* clk) {
  *p_.ack = 0;
  *p_.err = 0;
  for (int i = 0; i < kMaxBytes / 4; i++) p_.dat_r[i] = 0;
  sim_.on_negedge(clk, [this]() { tick(); });
}

void WbFbMem::tick() {
  // An acknowledge given at the previous negedge was sampled by the master at
  // the rising edge just gone.  Inside an incrementing burst the master has
  // already put up the next beat, which may be served at once; otherwise the
  // cycle is over and the bus gets one idle clock, which is safe for any
  // classic master.
  if (*p_.ack || *p_.err) {
    const bool burst = last_cti_ == kCtiIncr && *p_.cyc && *p_.stb;
    *p_.ack = 0;
    *p_.err = 0;
    wait_cnt_ = next_wait();
    if (!burst) return;
  }

  if (!(*p_.cyc && *p_.stb)) {
    wait_cnt_ = next_wait();
    return;
  }
  if (wait_cnt_ > 0) {
    wait_cnt_--;
    return;
  }

  const uint32_t adr = uint32_t(uint64_t(*p_.adr) * uint64_t(dw_));
  const uint32_t lanes = dw_ >= 32 ? 0xffffffffu : ((1u << dw_) - 1);
  const uint32_t sel = *p_.sel & lanes;
  const uint8_t cti = *p_.cti & 7;
  const bool write = *p_.we != 0;

  if (cti != kCtiClassic && cti != kCtiIncr && cti != kCtiEnd) {
    char m[64];
    snprintf(m, sizeof(m), "reserved or unsupported CTI %u", cti);
    violation(m);
  }
  if (cti == kCtiIncr && (*p_.bte & 3) != 0)
    violation("incrementing burst with a wrapping BTE");
  if (*p_.sel & ~lanes) violation("SEL bit set beyond the bus width");
  transfer(write, adr, sel, cti, p_.dat_w, p_.dat_r);
  last_cti_ = cti;
  *p_.ack = 1;
}

// ---------------------------------------------------------------------------
// WbHost (Wish7990's)
// ---------------------------------------------------------------------------

WbHost::WbHost(Sim& sim, Sim::Clock* clk, WbMasterPorts ports)
    : sim_(sim), p_(ports) {
  deassert();
  sim_.on_negedge(clk, [this]() { tick(); });
}

void WbHost::deassert() {
  *p_.cyc = 0;
  *p_.stb = 0;
  *p_.we = 0;
  *p_.sel = 0;
  *p_.adr = 0;
  *p_.dat_w = 0;
}

void WbHost::tick() {
  switch (st_) {
    case St::Idle:
      break;
    case St::Gap:
      if (--gap_ <= 0) st_ = St::Start;
      break;
    case St::Hold:
      deassert();
      st_ = St::Idle;
      break;
    case St::Start:
      *p_.cyc = 1;
      *p_.stb = 1;
      *p_.we = write_ ? 1 : 0;
      *p_.sel = sel_;
      *p_.adr = adr_ >> 2;      // the bus carries a word address
      *p_.dat_w = wdata_;
      st_ = St::Wait;
      wait_ = 0;
      break;
    case St::Wait:
      if (abort_races_ack && abort_after > 0 && wait_ + 1 >= abort_after) {
        // timed out on this edge: whatever arrived with it is not seen
        if (*p_.ack) races_++;
        aborts_++;
        deassert();
        gap_ = retry_gap;
        st_ = St::Gap;
      } else if (*p_.err) {
        err_ = true;
        st_ = St::Hold;
        cycles_++;
      } else if (*p_.ack) {
        rdata_ = *p_.dat_r;
        st_ = St::Hold;
        cycles_++;
      } else if (p_.rty && *p_.rty) {
        retries_++;
        deassert();
        gap_ = retry_gap;
        st_ = St::Gap;
      } else if (abort_after > 0 && ++wait_ >= abort_after) {
        aborts_++;
        deassert();
        gap_ = retry_gap;
        st_ = St::Gap;
      }
      break;
  }
}

void WbHost::run_transaction() {
  err_ = false;
  timeout_ = false;
  st_ = St::Start;
  const bool ok = sim_.run_until([this]() { return st_ == St::Idle; }, timeout_ps);
  if (!ok) {
    timeout_ = true;
    deassert();
    st_ = St::Idle;
  }
}

void WbHost::write32(uint32_t adr, uint32_t data, uint8_t sel) {
  adr_ = adr;
  wdata_ = data;
  sel_ = sel;
  write_ = true;
  run_transaction();
}

uint32_t WbHost::read32(uint32_t adr, uint8_t sel) {
  adr_ = adr;
  wdata_ = 0;
  sel_ = sel;
  write_ = false;
  rdata_ = 0;
  run_transaction();
  return rdata_;
}

}  // namespace rtb

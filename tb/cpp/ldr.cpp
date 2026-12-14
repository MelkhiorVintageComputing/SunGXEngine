// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// See ldr.h.

#include "ldr.h"

#include <algorithm>

namespace rtb {

LdrFbMem::LdrFbMem(Sim& sim, Sim::Clock* clk, LdrFbPorts ports, int dw_bytes,
                   uint32_t base, size_t size_bytes)
    : FbMem(sim, dw_bytes, base, size_bytes), p_(ports) {
  *p_.cmd_ready = 0;
  *p_.wdata_ready = 0;
  *p_.rdata_valid = 0;
  for (int i = 0; i < kMaxBytes / 4; i++) p_.rdata_data[i] = 0;
  sim_.on_negedge(clk, [this]() { tick(); });
}

void LdrFbMem::tick() {
  clk_n_++;
  const uint32_t lanes = dw_ >= 32 ? 0xffffffffu : ((1u << dw_) - 1);

  // What the master saw at the rising edge just gone has been dealt with:
  // the beats and the command were committed when they were offered.
  *p_.rdata_valid = 0;
  *p_.wdata_ready = 0;

  const bool valid = *p_.cmd_valid != 0;
  const bool we = *p_.cmd_we != 0;
  const uint32_t addr = *p_.cmd_addr;
  // A command may be withdrawn (a BLT reset does), which LiteDRAM's
  // combinational cmd.ready tolerates, but not changed under cmd.valid.
  if (held_ && valid && (we != held_we_ || addr != held_addr_))
    violation("LiteDRAM command changed while waiting for cmd.ready");

  // ---- data: the oldest command's, once it is due ----------------------------
  if (!q_.empty() && q_.front().due <= clk_n_) {
    const Pending d = q_.front();
    q_.pop_front();
    if (d.write) {
      if (!*p_.wdata_valid) violation("wdata.ready with no write data owed (wdata.valid low)");
      if (*p_.wdata_we & ~lanes) violation("wdata.we bit set beyond the bus width");
      transfer(true, d.adr, *p_.wdata_we & lanes, 0, p_.wdata_data, nullptr);
      *p_.wdata_ready = 1;
    } else {
      if (!*p_.rdata_ready) violation("read data returned while rdata.ready was low");
      transfer(false, d.adr, lanes, 0, nullptr, p_.rdata_data);
      *p_.rdata_valid = 1;
    }
  }

  // ---- command -----------------------------------------------------------------
  if (dram_ && clk_n_ >= next_ref_) {
    // Refresh: once the commands taken so far have executed, every row
    // closes and nothing executes for tRFC.
    next_ref_ = clk_n_ + u64(t_refi);
    last_exec_ = std::max(last_exec_, clk_n_) + u64(t_rfc);
    for (int& r : open_row_) r = -1;
  }
  // A 2 KiB row per bank: 7 column bits in 128-bit words, 8 in 64-bit ones.
  int cb = 0;
  while ((dw_ << cb) < 2048) cb++;
  const int bank = int((addr >> cb) & 7);
  const int row = int(addr >> (cb + 3));
  bool ready = false;
  size_t waiting = q_.size();
  if (dram_) {
    waiting = 0;
    for (const auto& d : q_) waiting += d.exec > clk_n_ ? 1 : 0;
  }
  if (wait_cnt_ > 0)
    wait_cnt_--;
  else
    ready = int(waiting) < max_in_flight_;
  // The bank lock: another bank only once the last one's commands have run
  // and their data has moved.
  if (dram_ && valid && last_bank_ >= 0 && bank != last_bank_ && (clk_n_ < last_exec_ || !q_.empty()))
    ready = false;
  *p_.cmd_ready = ready ? 1 : 0;
  held_ = valid && !ready;
  held_we_ = we;
  held_addr_ = addr;
  if (valid && ready) {
    u64 due, exec = clk_n_;
    if (dram_) {
      // When it executes: after the one before it, a turnaround after a
      // change of direction, a precharge and activate on a row miss.
      exec = std::max(clk_n_ + 1, last_exec_ + 1);
      if (last_bank_ >= 0 && we != last_we_) exec = std::max(exec, last_exec_ + u64(t_turn));
      if (open_row_[bank] != row) exec += u64(t_row);
      open_row_[bank] = row;
      last_bank_ = bank;
      last_we_ = we;
      last_exec_ = exec;
      due = exec - 1 + u64(we ? wr_lat_ : rd_lat_);
    } else {
      due = clk_n_ + u64(we ? wr_lat_ : rd_lat_);
    }
    if (wait_max_ > 0) due += rng_.range(0, uint32_t(wait_max_));
    if (!q_.empty()) due = std::max(due, q_.back().due);
    if (prev_last_ && !q_.empty()) (q_.front().write ? runs_over_wr_ : runs_over_rd_)++;
    prev_last_ = *p_.cmd_last != 0;
    q_.push_back({we, uint32_t(uint64_t(addr) * uint64_t(dw_)), exec, due});
    commands_++;
    if (*p_.cmd_last) lasts_++;
    max_seen_ = std::max(max_seen_, q_.size());
    wait_cnt_ = next_wait();
  }
}

}  // namespace rtb

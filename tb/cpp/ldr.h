// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// LdrFbMem: the framebuffer behind a LiteDRAM native user port, a model of
// what LiteDRAM's crossbar shows a port (litedram/core/crossbar.py):
//
//   - one command per bus word (cmd: we, addr in bus words, last), taken
//     when cmd.ready is high, at most one per clock;
//   - the data of each command moves later, in command order, at most one
//     beat per clock: read data on rdata.valid, which the master cannot hold
//     off; write data pulled on wdata.ready, which the controller raises
//     without looking at wdata.valid;
//   - a bounded number of commands in flight (the bank machines' command
//     buffers).
//
// Data moves in command order, so a read after a write to the same word sees
// the written data, as LiteDRAM's per-port bank lock gives.
//
// DRAM timing, as a DDR3 x16 chip at 1:4 behind LiteDRAM (MT41K64M16 at
// 100 MHz, calibrated against the real controller with `make perf-dram`,
// doc/verification.md).  A command is taken into its bank's command buffer
// at once; DRAM timing decides when it executes, and its data moves the
// latency after that:
//   - 8 banks, each with an open row of 2 KiB; the port address is column
//     (7 bits at 128, 8 at 64), bank (3), row; a command to another row in its bank executes after a
//     precharge and an activate;
//   - a change between reads and writes costs a turnaround;
//   - a refresh every tREFI closes every row and stops execution for tRFC;
//   - LiteDRAM's crossbar keeps a port on one bank at a time: a command to
//     another bank is held off (cmd.ready low) until every command to the
//     last one has executed and its data has moved (the bank lock; with
//     overlapped runs, M14, the real controller holds that long: without the
//     data term the model was 5-10 points optimistic, with it 0-3, and 6 for
//     expansion);
//   - set_max_in_flight() then bounds the commands not yet executed (the
//     bank machines' command buffers), not those whose data is owed.
// set_dram_timing(false) gives the plain model: latency and depth only.
//
// Wait states (FbMem) hold cmd.ready low before each command; random waits
// also add a random delay to each command's data, keeping the order.  The
// model flags as protocol errors: read data the master was not ready for,
// write data pulled while the master said none was owed, a command that
// changed while it waited for cmd.ready, byte enables beyond
// the bus width.
//
// Attached to the negative edge, like WbFbMem.

#pragma once

#include <cstdint>
#include <deque>

#include "wb.h"

namespace rtb {

// The LiteDRAM port as tb_top brings it out: 256 data bits, 32 byte enables,
// whatever the DUT's width.
struct LdrFbPorts {
  uint8_t* cmd_valid = nullptr;
  uint8_t* cmd_ready = nullptr;    // driven by the model
  uint8_t* cmd_we = nullptr;
  uint8_t* cmd_last = nullptr;
  uint32_t* cmd_addr = nullptr;    // in units of the bus width
  uint8_t* wdata_valid = nullptr;
  uint8_t* wdata_ready = nullptr;  // driven by the model
  uint32_t* wdata_data = nullptr;  // 8 words
  uint32_t* wdata_we = nullptr;    // one bit per byte lane
  uint8_t* rdata_valid = nullptr;  // driven by the model
  uint8_t* rdata_ready = nullptr;
  uint32_t* rdata_data = nullptr;  // 8 words, driven by the model
};

class LdrFbMem : public FbMem {
 public:
  LdrFbMem(Sim& sim, Sim::Clock* clk, LdrFbPorts ports, int dw_bytes,
           uint32_t base, size_t size_bytes);

  // Clocks from a command's acceptance to its data, at least 1.  The defaults
  // are of the order of LiteDRAM's on a DDR3 board.
  void set_latency(int rd, int wr) {
    rd_lat_ = rd < 1 ? 1 : rd;
    wr_lat_ = wr < 1 ? 1 : wr;
  }
  void set_max_in_flight(int n) { max_in_flight_ = n < 1 ? 1 : n; }
  void set_dram_timing(bool on) { dram_ = on; }

  size_t commands() const { return commands_; }
  size_t in_flight() const { return q_.size(); }
  size_t in_flight_writes() const {
    size_t n = 0;
    for (const auto& d : q_) n += d.write ? 1 : 0;
    return n;
  }
  size_t last_flags() const { return lasts_; }     // commands with cmd.last
  size_t max_seen_in_flight() const { return max_seen_; }
  // Runs (a command after one with cmd.last, or the first) whose first
  // command was accepted while an earlier run still owed data, by the
  // direction of the oldest data owed.
  size_t runs_over_reads() const { return runs_over_rd_; }
  size_t runs_over_writes() const { return runs_over_wr_; }

 private:
  struct Pending {
    bool write;
    uint32_t adr;
    u64 exec;                // clock it executes (DRAM timing)
    u64 due;                 // clock count at which its data may move
  };

  void tick();

 public:
  // DRAM timing, in clocks (defaults: the calibration).
  int t_row = 6;           // precharge + activate (tRP + tRCD)
  int t_turn = 2;          // read <-> write
  int t_refi = 782;        // refresh interval
  int t_rfc = 35;          // refresh: tRFC + precharge

 private:
  LdrFbPorts p_;
  int rd_lat_ = 15;        // command taken to data, with nothing in the way
  int wr_lat_ = 8;
  int max_in_flight_ = 8;
  bool dram_ = true;
  int open_row_[8] = {-1, -1, -1, -1, -1, -1, -1, -1};
  int last_bank_ = -1;
  bool last_we_ = false;
  u64 last_exec_ = 0;      // clock the last command taken executes
  u64 next_ref_ = 782;
  std::deque<Pending> q_;
  u64 clk_n_ = 0;
  int wait_cnt_ = 0;
  // The command offered at the last negedge and not taken.
  bool held_ = false;
  bool held_we_ = false;
  uint32_t held_addr_ = 0;
  size_t commands_ = 0, lasts_ = 0, max_seen_ = 0;
  size_t runs_over_rd_ = 0, runs_over_wr_ = 0;
  bool prev_last_ = true;
};

}  // namespace rtb

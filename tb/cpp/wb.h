// SPDX-License-Identifier: MIT
//
// Wishbone B4 classic bus functional models.
//
// Adapted from Wish7990 (tb/cpp/wb.h).  WbHost is Wish7990's, unchanged apart
// from the namespace.  WbFbMem replaces Wish7990's 32-bit WbMem: it is as wide
// as the engine's framebuffer bus and accepts CTI incrementing bursts.
//
//   FbMem   - the framebuffer behind the engine's port, with wait states
//             and a full access log, which tests use as a scoreboard ("a fill
//             reads nothing").
//   WbFbMem - its Wishbone slave front, for the engine's master port.
//   WbHost  - master.  The host CPU on the register port or the host-data
//             port.  Its accessors are blocking: they pump the simulation until
//             the transfer completes, so tests read like driver code.
//
// Both attach to the negative edge of the bus clock: they see the values the
// DUT drove at the preceding rising edge and set up whatever the DUT will
// sample at the next one.
//
// Wishbone is word addressed, so ADR is the index of a bus word and SEL alone
// says which bytes are meant.  The models convert at the pin: everything a test
// sees is in byte addresses.

#pragma once

#include <array>
#include <cstdint>
#include <string>
#include <vector>

#include "sim.h"
#include "util.h"

namespace rtb {

// The framebuffer behind the engine's port, whichever bus reaches it:
// storage, backdoor, wait-state configuration and the access log.  The bus
// fronts derive from it: WbFbMem here, LdrFbMem (ldr.h) for the LiteDRAM
// native port.
class FbMem {
 public:
  static constexpr int kMaxBytes = 32;

  struct Access {
    u64 time_ps;
    bool write;
    uint32_t adr;            // byte address of the bus word
    uint32_t sel;
    uint8_t cti;             // Wishbone only; 0 on LiteDRAM
    std::array<uint8_t, kMaxBytes> data;   // lane i = byte adr + i
  };

  // dw_bytes: 4, 8, 16 (32 later).  The memory covers [base, base + size).
  FbMem(Sim& sim, int dw_bytes, uint32_t base, size_t size_bytes);
  // The same over storage someone else owns (the co-simulation hands it
  // QEMU's VRAM).  image() is not available then.
  FbMem(Sim& sim, int dw_bytes, uint32_t base, uint8_t* storage, size_t size_bytes);
  virtual ~FbMem() = default;

  // ---- backdoor, by byte address -------------------------------------------
  uint8_t rd8(uint32_t a) const;
  uint32_t rd32(uint32_t a) const;     // little endian
  void wr8(uint32_t a, uint8_t v);
  void wr32(uint32_t a, uint32_t v);
  void write_block(uint32_t a, const Bytes& b);
  Bytes read_block(uint32_t a, size_t n) const;
  void fill(uint8_t v);
  // The whole framebuffer, offset 0 = base().  The reference model works on a
  // copy of this.
  Bytes& image() { return own_; }
  const Bytes& image() const { return own_; }

  // Point the model at other storage of the same size (the co-simulation's
  // check mode draws into a shadow of QEMU's VRAM).  External storage only.
  void set_storage(uint8_t* storage) {
    if (own_.empty()) mem_ = storage;
  }

  uint32_t base() const { return base_; }
  size_t size() const { return size_; }
  int dw_bytes() const { return dw_; }
  bool contains(uint32_t a, size_t n = 1) const {
    return a >= base_ && uint64_t(a) + n <= uint64_t(base_) + size_;
  }

  // ---- configuration ---------------------------------------------------------
  // Fixed wait states before every acknowledge (Wishbone) or command
  // (LiteDRAM)...
  void set_wait_states(int n) { wait_fixed_ = n; wait_max_ = 0; }
  // ... or a random number in [0, max], reproducible from the seed.
  void set_random_waits(int max, uint64_t seed) {
    wait_max_ = max;
    rng_ = Rng(seed);
  }

  // ---- observation -----------------------------------------------------------
  const std::vector<Access>& log() const { return log_; }
  void clear_log() {
    log_.clear();
    reads_ = writes_ = 0;
  }
  size_t reads() const { return reads_; }
  size_t writes() const { return writes_; }
  size_t accesses() const { return reads_ + writes_; }
  bool oob_seen() const { return oob_seen_; }
  uint32_t oob_addr() const { return oob_addr_; }
  // A master protocol violation seen by the model (e.g. BTE other than linear,
  // a reserved CTI), with the first message kept.
  bool protocol_error() const { return !proto_msg_.empty(); }
  const std::string& protocol_message() const { return proto_msg_; }

 protected:
  int next_wait();
  void violation(const std::string& m) {
    if (proto_msg_.empty()) proto_msg_ = m;
  }
  // One bus word moved: writes the enabled lanes of a write, fills `rdata`
  // (8 words, little-endian lanes) for a read, and logs it.
  void transfer(bool write, uint32_t adr, uint32_t sel, uint8_t cti,
                const uint32_t* wdata, uint32_t* rdata);

  Sim& sim_;
  int dw_;
  uint32_t base_;
  Bytes own_;               // empty when the storage belongs to someone else
  uint8_t* mem_;
  size_t size_;
  int wait_fixed_ = 0;
  int wait_max_ = 0;
  Rng rng_{1};

 private:
  std::vector<Access> log_;
  size_t reads_ = 0, writes_ = 0;
  bool oob_seen_ = false;
  uint32_t oob_addr_ = 0;
  std::string proto_msg_;
};

// The framebuffer master as tb_top brings it out: 256 data bits whatever the
// DUT's width, so dat_* point at eight 32-bit words, little-endian lanes.
struct WbFbPorts {
  uint8_t* cyc = nullptr;
  uint8_t* stb = nullptr;
  uint8_t* we = nullptr;
  uint32_t* sel = nullptr;     // one bit per byte lane
  uint32_t* adr = nullptr;     // word address, in units of the bus width
  uint32_t* dat_w = nullptr;   // master -> slave, 8 words
  uint32_t* dat_r = nullptr;   // slave -> master, 8 words, driven by the model
  uint8_t* cti = nullptr;
  uint8_t* bte = nullptr;
  uint8_t* ack = nullptr;      // driven by the model
  uint8_t* err = nullptr;      // driven by the model
};

class WbFbMem : public FbMem {
 public:
  static constexpr uint8_t kCtiClassic = 0, kCtiIncr = 2, kCtiEnd = 7;

  WbFbMem(Sim& sim, Sim::Clock* clk, WbFbPorts ports, int dw_bytes,
          uint32_t base, size_t size_bytes);
  WbFbMem(Sim& sim, Sim::Clock* clk, WbFbPorts ports, int dw_bytes,
          uint32_t base, uint8_t* storage, size_t size_bytes);

 private:
  void attach(Sim::Clock* clk);
  void tick();

  WbFbPorts p_;
  int wait_cnt_ = 0;
  uint8_t last_cti_ = 0;
};

// Signals of a 32-bit Wishbone master interface, as seen by a master model.
struct WbMasterPorts {
  uint8_t* cyc = nullptr;  // driven by the model
  uint8_t* stb = nullptr;  // driven by the model
  uint8_t* we = nullptr;   // driven by the model
  uint8_t* sel = nullptr;  // driven by the model
  uint32_t* adr = nullptr; // word address, driven by the model
  uint32_t* dat_w = nullptr;  // master -> slave, driven by the model
  uint32_t* dat_r = nullptr;  // slave -> master
  uint8_t* ack = nullptr;
  uint8_t* err = nullptr;
  uint8_t* rty = nullptr;  // optional: the access is retried
};

class WbHost {
 public:
  WbHost(Sim& sim, Sim::Clock* clk, WbMasterPorts ports);

  void write32(uint32_t adr, uint32_t data, uint8_t sel = 0xf);
  // sel picks byte lanes on reads too, so an 8- or 16-bit access can be
  // modelled as one.
  uint32_t read32(uint32_t adr, uint8_t sel = 0xf);

  bool last_error() const { return err_; }
  bool last_timeout() const { return timeout_; }
  u64 timeout_ps = 10 * US;
  // Like a bridge with its own timeout (SBusFPGA's gives up after ~50 SBus
  // clocks and makes the host rerun): drop the cycle after this many clocks
  // without ACK and start the access again.  0: wait.
  int abort_after = 0;
  // Clocks between a RTY or an abort and the retry.
  int retry_gap = 2;
  // A bridge decides on the clock edge where the ACK appears, from what it
  // saw before: it gives up even though the ACK has just arrived.  races()
  // counts the aborts that met an ACK.
  bool abort_races_ack = false;
  uint64_t races() const { return races_; }
  uint64_t retries() const { return retries_; }
  uint64_t aborts() const { return aborts_; }
  // Bus cycles completed, for tests that count them.
  uint64_t cycles() const { return cycles_; }

 private:
  void tick();
  void run_transaction();
  void deassert();

  // Hold: ACK (or ERR) seen; the strobe stays up until the clock edge that
  // samples it has passed, as a synchronous master's does.
  enum class St { Idle, Gap, Start, Wait, Hold };

  Sim& sim_;
  WbMasterPorts p_;
  St st_ = St::Idle;
  uint32_t adr_ = 0, wdata_ = 0, rdata_ = 0;
  uint8_t sel_ = 0xf;
  bool write_ = false;
  bool err_ = false;
  bool timeout_ = false;
  uint64_t cycles_ = 0;
  uint64_t retries_ = 0, aborts_ = 0, races_ = 0;
  int wait_ = 0, gap_ = 0;
};

}  // namespace rtb

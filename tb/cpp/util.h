// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Small shared helpers: byte buffers, hex dumps, a reproducible random source.

#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace rtb {

using Bytes = std::vector<uint8_t>;

// Hex dump, at most `max` bytes, 16 to a line.
std::string hex_dump(const Bytes& b, size_t max = 256);

// xorshift64*: tiny, fast and identical on every host, so a seed printed by a
// failing random test reproduces it exactly.
class Rng {
 public:
  explicit Rng(uint64_t seed) : s_(seed ? seed : 0x9e3779b97f4a7c15ull) {}
  uint64_t next() {
    s_ ^= s_ >> 12;
    s_ ^= s_ << 25;
    s_ ^= s_ >> 27;
    return s_ * 0x2545f4914f6cdd1dull;
  }
  uint32_t u32() { return uint32_t(next() >> 32); }
  // Uniform in [lo, hi], inclusive.
  uint32_t range(uint32_t lo, uint32_t hi) {
    return lo + uint32_t(next() % (uint64_t(hi) - lo + 1));
  }
  Bytes bytes(size_t n) {
    Bytes b(n);
    for (auto& x : b) x = uint8_t(next() >> 56);
    return b;
  }

 private:
  uint64_t s_;
};

}  // namespace rtb

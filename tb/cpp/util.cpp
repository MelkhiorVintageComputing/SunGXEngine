// SPDX-License-Identifier: CERN-OHL-S-2.0

#include "util.h"

#include <cstdio>

namespace rtb {

std::string hex_dump(const Bytes& b, size_t max) {
  std::string out;
  char buf[24];
  const size_t n = b.size() < max ? b.size() : max;
  for (size_t i = 0; i < n; i++) {
    if (i % 16 == 0) {
      snprintf(buf, sizeof(buf), "\n%04zx:", i);
      out += buf;
    }
    snprintf(buf, sizeof(buf), " %02x", b[i]);
    out += buf;
  }
  if (n < b.size()) out += "\n... (" + std::to_string(b.size()) + " bytes)";
  return out;
}

}  // namespace rtb

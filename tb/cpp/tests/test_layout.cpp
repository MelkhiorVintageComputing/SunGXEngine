// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Pins the RTL package to the register database (SunGX_Analysis
// generated/gx-registers.json, flattened by scripts/gxlayout.py), so that a
// typo in src/gxe_pkg.sv cannot hide behind a testbench that would share it:
// the testbench takes its own offsets from generated/gx_regs.h.
//
// tb_top's layout_vals carries the package constants, in the order of
// kRtlLayout below.

#include <fstream>
#include <map>
#include <sstream>

#include "Vtb_top.h"
#include "test.h"

#ifndef GXE_LAYOUT
#define GXE_LAYOUT "build/gx_layout.csv"
#endif

namespace rtb {
namespace {

const char* const kRtlLayout[] = {
#include "layout_names.inc"
};

std::map<std::string, uint32_t> read_layout() {
  std::map<std::string, uint32_t> m;
  std::ifstream f(GXE_LAYOUT);
  std::string line;
  while (std::getline(f, line)) {
    const size_t c = line.rfind(',');
    if (c == std::string::npos) continue;
    m[line.substr(0, c)] = uint32_t(std::stoul(line.substr(c + 1)));
  }
  return m;
}

}  // namespace

TEST(layout_database_present) {
  const auto m = read_layout();
  CHECK_MSG(m.size() > 500, "build/gx_layout.csv missing or short: run make");
  CHECK_EQ(m.at("FBC.DRAWSTATUS"), uint32_t(GX_FBC_DRAWSTATUS));
}

TEST(layout_rtl_package) {
  const auto m = read_layout();
  const uint32_t* w = env.dut()->layout_vals.data();
  std::string bad;
  const size_t n = sizeof(kRtlLayout) / sizeof(kRtlLayout[0]);
  for (size_t i = 0; i < n; i++) {
    const auto it = m.find(kRtlLayout[i]);
    std::ostringstream os;
    if (it == m.end()) {
      os << "\n    " << kRtlLayout[i] << ": not in the database";
    } else if (it->second != w[i]) {
      os << "\n    " << kRtlLayout[i] << ": RTL " << w[i] << ", database " << it->second;
    }
    bad += os.str();
  }
  CHECK_MSG(bad.empty(), "package constants disagree with the database:" + bad);
}

}  // namespace rtb

// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// Helpers shared by the drawing tests: set up the mirror, compare the DUT's
// VRAM with the reference model's.

#pragma once

#include <cstdint>
#include <string>

#include "env.h"

namespace rtb {

// Mirror the driver into the model, align the model's CONFIG with the DUT's,
// fill both VRAMs with the same noise, program the defaults.
void gx_setup(Env& env, uint64_t seed = 1, int width = 1152, int height = 900);
// Wait for the engine, then compare VRAMs; "" when equal, else the first
// differences.
std::string gx_compare(Env& env);

}  // namespace rtb

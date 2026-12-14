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

// With the system blocks: a tiny screen (9 x 9 units, sync on lines 2 and 3),
// so that vertical blanks come fast (UNIT_CLKS = 1 in the bench).  A
// single-chip GX times from the load-clock registers, a two-chip one from the
// 1988 ones.
void tiny_screen(Env& env);

}  // namespace rtb

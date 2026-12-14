// SPDX-License-Identifier: CERN-OHL-S-2.0

#include "gx_check.h"

#include <cstdio>

#include "util.h"

namespace rtb {

void gx_setup(Env& env, uint64_t seed, int width, int height) {
  RefGx& ref = env.ref();
  ref.has_poly = env.has_poly();
  ref.dbuf = env.dbuf();
  ref.tec_xform = env.tec_xform();
  ref.single_chip = env.single_chip();
  ref.config = env.has_sys() ? env.drv().fhc_r() : env.cfg().ext_config;
  Rng rng(seed);
  Bytes& img = env.fb().image();
  for (size_t i = 0; i < img.size(); i += 8) {
    uint64_t v = rng.next();
    for (size_t j = 0; j < 8 && i + j < img.size(); j++) img[i + j] = uint8_t(v >> (8 * j));
  }
  ref.vram() = img;
  env.drv().set_mirror(&ref);
  env.drv().defaults(width, height);
}

std::string gx_compare(Env& env) {
  if (!env.drv().wait_idle()) return env.drv().last_error();
  const Bytes& a = env.fb().image();
  const auto& b = env.ref().vram();
  const int pitch = env.ref().pitch();
  std::string out;
  int n = 0;
  for (size_t i = 0; i < a.size(); i++) {
    if (a[i] == b[i]) continue;
    if (n < 8) {
      char m[80];
      snprintf(m, sizeof(m), "\n    (%d,%d) DUT %02x model %02x", int(i % size_t(pitch)),
               int(i / size_t(pitch)), a[i], b[i]);
      out += m;
    }
    n++;
  }
  if (n) out = std::to_string(n) + " pixels differ:" + out;
  if (env.fb().oob_seen()) {
    char m[64];
    snprintf(m, sizeof(m), "\n    access outside VRAM at 0x%08x", env.fb().oob_addr());
    out += m;
  }
  if (env.fb().protocol_error()) out += "\n    " + env.fb().protocol_message();
  return out;
}

void tiny_screen(Env& env) {
  if (!env.has_sys()) return;
  GxDriver& d = env.drv();
  if (env.single_chip()) {
    d.thc_w(GX_THC_Q_HDE, 8);
    d.thc_w(GX_THC_Q_VSS, 1);
    d.thc_w(GX_THC_Q_VSE, 2);
    d.thc_w(GX_THC_Q_VDS, 3);
    d.thc_w(GX_THC_Q_VDE, 8);
  } else {
    d.thc_w(GX_THC_HCHD, 0x00010008);
    d.thc_w(GX_THC_HCVS, 0x00010002);
    d.thc_w(GX_THC_HCVD, 0x00030008);
  }
}

}  // namespace rtb

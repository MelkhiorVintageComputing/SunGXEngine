// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// The bench itself: reset, both slaves answer, the master reaches VRAM.

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"

namespace rtb {

TEST(infra_reset_idle) {
  CHECK(!env.busy());
  CHECK(!env.irq());
  const uint32_t s = env.drv().fbc_r(GX_FBC_STATUS);
  CHECK_EQ(s & GX_FBC_STATUS_BUSY_FIELD, 0u);
  CHECK_EQ(env.fb().accesses(), size_t(0));
}

TEST(infra_fbc_rw) {
  env.drv().fbc_w(GX_FBC_PIXELMASK, 0xdeadbeef);
  env.drv().fbc_w(GX_FBC_CLIPMAXX, 0x12345678);
  CHECK_EQ(env.drv().fbc_r(GX_FBC_PIXELMASK), 0xdeadbeefu);
  CHECK_EQ(env.drv().fbc_r(GX_FBC_CLIPMAXX), 0x12345678u);
  CHECK_DRV(env.drv().ok());
}

TEST(infra_sys_answers) {
  const uint32_t c = env.drv().fhc_r();
  CHECK_DRV(env.drv().ok());
  if (env.has_sys()) {
    CHECK_EQ(c >> 24, 0x60u);
  } else {
    CHECK_EQ(c, 0u);
  }
  // CONFIG at the FBC mirrors FHC.CONFIG
  CHECK_EQ(env.drv().fbc_r(GX_FBC_CONFIG), env.has_sys() ? c : env.cfg().ext_config);
}

TEST(infra_master_reaches_vram) {
  gx_setup(env);
  env.fb().clear_log();
  env.drv().fill_rect(0, 0, 7, 0, 0x5a);
  CHECK_DRV(env.drv().wait_idle());
  CHECK(env.fb().writes() > 0);
  for (int i = 0; i < 8; i++) CHECK_EQ(int(env.fb().image()[size_t(i)]), 0x5a);
  CHECK_EQ(gx_compare(env), std::string());
}

}  // namespace rtb

namespace rtb {

// The checks themselves can fail: a pixel changed in the model only, and a
// register changed in the model only, must both be reported.
TEST(infra_checks_bite) {
  gx_setup(env, 9);
  env.drv().fill_rect(20, 20, 60, 30, 0x42);
  CHECK_EQ(gx_compare(env), std::string());
  env.ref().vram()[size_t(25 * env.ref().pitch() + 33)] ^= 0x10;
  CHECK_NE(gx_compare(env), std::string());
  env.ref().vram()[size_t(25 * env.ref().pitch() + 33)] ^= 0x10;
  env.ref().write(GX_FBC_PIXELMASK, 0x1234);
  env.drv().fbc_r(GX_FBC_PIXELMASK);
  CHECK(!env.drv().ok());
}

}  // namespace rtb

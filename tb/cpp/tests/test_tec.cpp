// SPDX-License-Identifier: CERN-OHL-S-2.0
//
// M11: the TEC transform pipeline (HAS_TEC_XFORM): host conversions, the
// arithmetic, COMMAND, the MV and VDC matrices, the clip check, the divide
// and autoload into the FBC (TEC manual ch. 3-5, doc/interface.md 6).
// Every access is mirrored into the reference model; the hand-worked values
// below also hold the model to the manual.

#include <algorithm>
#include <cmath>
#include <cstring>
#include <utility>
#include <vector>

#include "Vtb_top.h"
#include "gx_check.h"
#include "test.h"
#include "util.h"

namespace rtb {

namespace {

uint32_t fb(float f) {
  uint32_t u;
  memcpy(&u, &f, 4);
  return u;
}
float bf(uint32_t u) {
  float f;
  memcpy(&f, &u, 4);
  return f;
}

constexpr uint32_t kInt = 0x0000, kFixed = 0x2000, kFloat = 0x4000;   // VDC.TYPE
constexpr uint32_t kInternal0 = 0x8000, kInternal1 = 0xA000;
constexpr uint32_t kExc = 0x80000000u;

uint32_t data(int i) { return GX_TEC_DATA0 + 4 * uint32_t(i); }

// A TEC indexed port: type 0 int, 1 fixed, 2 float; obj 0 point .. 4 rect;
// coord 0 X, 1 Y, 2 Z, 3 W
uint32_t port(int type, int obj, bool rel, int coord) {
  return 0x800 + 0x200 * uint32_t(type) + 0x40 * uint32_t(obj) + (rel ? 0x10 : 0) + 4 * uint32_t(coord);
}

bool skip(Env& env) {
  if (env.tec_xform()) return false;
  note("no TEC transform in this build (HAS_TEC_XFORM=0)");
  return true;
}

// TEC-math matrices: element (r, c) at DATA[base + rows * c + r]
void load4(GxDriver& d, int base, const double m[4][4]) {
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  for (int c = 0; c < 4; c++)
    for (int r = 0; r < 4; r++) d.tec_w(data(base + 4 * c + r), fb(float(m[r][c])));
}

void mat_mul(const double a[4][4], const double b[4][4], double out[4][4]) {
  for (int r = 0; r < 4; r++)
    for (int c = 0; c < 4; c++) {
      out[r][c] = 0;
      for (int i = 0; i < 4; i++) out[r][c] += a[r][i] * b[i][c];
    }
}

// sundiag's view matrix, built as transform.c builds it: translation at
// DATA48, rotations at DATA32, products by COMMAND4 (stride 4) into DATA16
// and back.  Returns the same product in double precision.
void view_matrix(GxDriver& d, double ax, double ay, double az, double px, double py, double pz,
                 double h, double out[4][4]) {
  d.tec_w(GX_TEC_CLIPCHECK, 0);
  const double t[4][4] = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, h, 0}, {-px, -py, -pz * h / 2, 1}};
  const double cx = cos(ax), sx = sin(ax), cy = cos(ay), sy = sin(ay), cz = cos(az), sz = sin(az);
  const double rx[4][4] = {{1, 0, 0, 0}, {0, cx, -sx, 0}, {0, sx, cx, 0}, {0, 0, 0, 1}};
  const double ry[4][4] = {{cy, 0, sy, 0}, {0, 1, 0, 0}, {-sy, 0, cy, 0}, {0, 0, 0, 1}};
  const double rz[4][4] = {{cz, -sz, 0, 0}, {sz, cz, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}};
  load4(d, 48, t);
  load4(d, 32, rx);
  for (uint32_t k = 0; k < 4; k++) d.tec_w(GX_TEC_COMMAND3, 0xf0302010u + (k << 16) + k);
  load4(d, 32, ry);
  for (uint32_t k = 0; k < 4; k++) d.tec_w(GX_TEC_COMMAND3, 0xf0102030u + (k << 16) + k);
  load4(d, 32, rz);
  for (uint32_t k = 0; k < 4; k++) d.tec_w(GX_TEC_COMMAND3, 0xf0302010u + (k << 16) + k);
  double a[4][4], b[4][4];
  mat_mul(t, rx, a);
  mat_mul(a, ry, b);
  mat_mul(b, rz, out);
}

// The VDC matrix of sundiag (2D, at DATA12) and the MV/VDC setup for points.
void vdc_2d(GxDriver& d, double sx, double tx, double sy, double ty) {
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  d.tec_w(data(12), fb(float(sx)));
  d.tec_w(data(13), fb(float(tx)));
  d.tec_w(data(14), fb(float(sy)));
  d.tec_w(data(15), fb(float(ty)));
}

}  // namespace

// ---- conversions and arithmetic, worked by hand --------------------------------------

TEST(tec_convert) {
  gx_setup(env, 80);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  auto put = [&](uint32_t type, uint32_t v) {
    d.tec_w(GX_TEC_VDC_MATRIX, type);
    d.tec_w(data(0), v);
  };
  auto get = [&](uint32_t type) {
    d.tec_w(GX_TEC_VDC_MATRIX, type);
    return d.tec_r(data(0));
  };
  put(kFloat, fb(1.5f));
  CHECK_EQ(get(kFloat), fb(1.5f));
  // INT and 16.16: the value as FLOAT reads it, truncated toward zero (errata #26)
  CHECK_EQ(get(kInt), 1u);
  CHECK_EQ(get(kFixed), 0x18000u);
  put(kFloat, fb(-2.5f));
  CHECK_EQ(get(kInt), uint32_t(-2));
  put(kFloat, fb(0.99999994f));
  CHECK_EQ(get(kInt), 0u);
  put(kFloat, fb(-0.99999994f));
  CHECK_EQ(get(kInt), 0u);
  put(kFloat, fb(1.0f / 3));           // 0x5555.55
  CHECK_EQ(get(kFixed), 0x5555u);
  put(kFloat, fb(-1.0f / 3));
  CHECK_EQ(get(kFixed), uint32_t(-0x5555));
  put(kInt, uint32_t(-7));
  CHECK_EQ(get(kFloat), fb(-7.0f));
  put(kFixed, 0xffff8000u);             // -0.5
  CHECK_EQ(get(kFloat), fb(-0.5f));
  CHECK_EQ(get(kInt), 0u);
  put(kInt, 0x0123457u);                // 24 bits or fewer: exact
  CHECK_EQ(get(kInt), 0x0123457u);
  put(kInt, 0x0fffffffu);               // 28 bits are kept, and read through 24
  CHECK_EQ(get(kFloat), fb(268435456.0f));
  CHECK_EQ(get(kInt), 0x10000000u);
  put(kInt, 0x12345679u);               // 29 bits: 0x1234567a kept, 0x12345680 read
  CHECK_EQ(get(kInt), 0x12345680u);
  put(kFloat, fb(1e-40f));              // denormal: zero
  CHECK_EQ(get(kFloat), 0u);
  CHECK_EQ(d.tec_r(GX_TEC_CLIPCHECK) & kExc, 0u);
  CHECK_EQ(d.fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_TEC_EXCEPTION_FIELD, 0u);

  // overflow: saturated, and EXCEPTION in TEC CLIPCHECK and FBC STATUS
  put(kInt, 0x7fffffffu);               // rounds to 2^31
  CHECK_EQ(get(kInt), 0x7fffffffu);
  CHECK(d.tec_r(GX_TEC_CLIPCHECK) & kExc);
  CHECK(d.fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_TEC_EXCEPTION_FIELD);
  d.fbc_w(GX_FBC_IRECTABSY, 10);        // and DRAW is refused
  d.fbc_w(GX_FBC_IRECTABSX, 10);
  d.fbc_w(GX_FBC_IRECTABSY, 20);
  d.fbc_w(GX_FBC_IRECTABSX, 20);
  CHECK(d.issue_draw() & kExc);
  d.tec_w(GX_TEC_CLIPCHECK, 0);
  CHECK_EQ(d.fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_TEC_EXCEPTION_FIELD, 0u);
  put(kInt, 0x80000000u);               // -2^31 fits
  CHECK_EQ(get(kInt), 0x80000000u);
  CHECK_EQ(d.tec_r(GX_TEC_CLIPCHECK) & kExc, 0u);
  put(kFloat, 0x7f800000u);             // infinity
  CHECK(d.tec_r(GX_TEC_CLIPCHECK) & kExc);
  CHECK_EQ(get(kFloat), 0x7f7fffffu);
  d.tec_w(GX_TEC_CLIPCHECK, 0);

  // the internal views: 36 bits, INTERNAL1 the top 4
  put(kFloat, fb(-3.0f));
  const uint32_t lo = get(kInternal0), hi = get(kInternal1);
  CHECK_EQ(hi & ~0xfu, 0u);
  put(kInternal0, 0);
  put(kInternal1, 0);
  CHECK_EQ(get(kFloat), 0u);
  put(kInternal0, lo);
  put(kInternal1, hi);
  CHECK_EQ(get(kFloat), fb(-3.0f));
  CHECK_DRV(d.ok());
}

// COMMAND: C = A diag(+-1) B, A and C at the command's stride
TEST(tec_command) {
  gx_setup(env, 81);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  d.tec_w(data(0), fb(2.0f));
  d.tec_w(data(1), fb(3.0f));
  d.tec_w(data(8), fb(4.0f));
  d.tec_w(data(9), fb(5.0f));
  d.tec_w(GX_TEC_COMMAND0, 0x4000080cu);   // m 2, n 1, A 0, B 8, C 12
  CHECK_EQ(d.tec_r(data(12)), fb(23.0f));
  d.tec_w(GX_TEC_COMMAND0, 0x4800080cu);   // I11 = -1
  CHECK_EQ(d.tec_r(data(12)), fb(7.0f));
  // one register: every address reads the last command
  for (uint32_t i = 0; i < 4; i++) CHECK_EQ(d.tec_r(GX_TEC_COMMAND0 + 4 * i), 0x4800080cu);
  // stride 2, two columns: A = D0, D2; B = (D8 D9)(D10 D11); C = D20, D22
  d.tec_w(data(2), fb(-1.0f));
  d.tec_w(data(10), fb(0.5f));
  d.tec_w(data(11), fb(8.0f));
  d.tec_w(GX_TEC_COMMAND1, 0x50000814u);   // m 2, n 2
  CHECK_EQ(d.tec_r(data(20)), fb(2.0f * 4.0f - 5.0f));
  CHECK_EQ(d.tec_r(data(22)), fb(2.0f * 0.5f - 8.0f));
  CHECK_DRV(d.ok());
}

// sundiag's matrix concatenation (transform.c) against double precision
TEST(tec_matrix) {
  gx_setup(env, 82);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  double m[4][4];
  view_matrix(d, 0.7, -1.9, 2.4, 2880, 2880, 2000, 0.83, m);
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  double worst = 0;
  for (int r = 0; r < 4; r++)
    for (int c = 0; c < 4; c++) {
      const double got = bf(d.tec_r(data(16 + 4 * c + r)));
      worst = std::max(worst, std::fabs(got - m[r][c]) / std::max(1.0, std::fabs(m[r][c])));
    }
  note("largest relative error " + std::to_string(worst));
  CHECK(worst < 1e-6);
  CHECK_EQ(d.tec_r(GX_TEC_CLIPCHECK) & kExc, 0u);
  CHECK_DRV(d.ok());
}

// render_main.c's points: MV 4x4 at DATA16, VDC 2D at DATA12, integer
// results read from DATA08/09
TEST(tec_points) {
  gx_setup(env, 83);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  double m[4][4];
  view_matrix(d, 1.1, 0.4, -0.3, 2880, 2880, 2000, 1.0, m);
  vdc_2d(d, 0.1, 576, -0.1, 450);
  d.tec_w(GX_TEC_MV_MATRIX, 0x710);
  d.tec_w(GX_TEC_VDC_MATRIX, 0x100c);
  int n = 0, off = 0;
  for (int x = 0; x < 64; x += 7)
    for (int y = 0; y < 64; y += 5) {
      const int px = 90 * x, py = 90 * y, pz = int(300 * sin(x / 8.0) * cos(y / 6.0));
      d.tec_w(GX_TEC_IPOINTABSZ, uint32_t(pz));
      d.tec_w(GX_TEC_IPOINTABSY, uint32_t(py));
      d.tec_w(GX_TEC_IPOINTABSX, uint32_t(px));
      const int sx = int32_t(d.tec_r(data(8))), sy = int32_t(d.tec_r(data(9)));
      const double in[4] = {double(px), double(py), double(pz), 1};
      double o[4];
      for (int c = 0; c < 4; c++) {
        o[c] = 0;
        for (int r = 0; r < 4; r++) o[c] += in[r] * m[r][c];
      }
      const double ex = o[0] * 0.1 + 576, ey = o[1] * -0.1 + 450;
      // truncated toward zero (all positive here): sx in (ex - 1, ex]
      if (sx > ex + 1e-3 || sx < ex - 1.001 || sy > ey + 1e-3 || sy < ey - 1.001) off++;
      n++;
    }
  note(std::to_string(n) + " points, " + std::to_string(off) + " off by more than truncation");
  CHECK_EQ(off, 0);
  CHECK_EQ(d.tec_r(GX_TEC_MV_MATRIX), 0x710u);   // Z seen: cleared by the X write
  CHECK_DRV(d.ok());
}

// ---- the clip check (3.3) ------------------------------------------------------------

TEST(tec_clip) {
  gx_setup(env, 84);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  const double id[4][4] = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}};
  load4(d, 16, id);
  d.tec_w(GX_TEC_MV_MATRIX, 0x710);
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  const uint32_t en = 0x01030303u;   // ENABLE and every plane
  auto pt = [&](float x, float y, float z, float w) {
    d.tec_w(port(2, 0, false, 2), fb(z));
    d.tec_w(port(2, 0, false, 3), fb(w));
    d.tec_w(port(2, 0, false, 1), fb(y));
    d.tec_w(port(2, 0, false, 0), fb(x));
    return d.tec_r(GX_TEC_CLIPCHECK);
  };
  d.tec_w(GX_TEC_CLIPCHECK, en);
  CHECK_EQ(pt(0.5f, 0.5f, 0.5f, 1), 0x11232323u);   // inside: VISIBLE
  CHECK_EQ(pt(2, 0, 0.5f, 1), 0x21232337u);         // x > w: INTERSECT
  d.tec_w(GX_TEC_CLIPCHECK, en);
  CHECK_EQ(pt(-3, 0, 0.5f, 1), 0x4123234bu);        // x < -w alone: HIDDEN
  d.tec_w(GX_TEC_CLIPCHECK, en);
  CHECK_EQ(pt(0, 0, 0.5f, -1), 0x41178f8fu);        // w < 0: behind (BACKSIDE)
  // disabled: nothing changes
  d.tec_w(GX_TEC_CLIPCHECK, en & ~0x01000000u);
  CHECK_EQ(pt(9, 9, 9, 1), 0x10030303u);
  CHECK_DRV(d.ok());
}

// ---- divide, VDC and autoload into the FBC ----------------------------------------

TEST(tec_autoload_quads) {
  gx_setup(env, 85);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  const double id[4][4] = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 0, 0, 1}};
  load4(d, 16, id);
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  d.tec_w(data(40), fb(100));
  d.tec_w(data(41), fb(300));
  d.tec_w(data(42), fb(100));
  d.tec_w(data(43), fb(200));
  d.tec_w(GX_TEC_VDC_MATRIX, 0x1028);              // VDC on, 2D, at DATA40
  d.tec_w(GX_TEC_MV_MATRIX, 0xC710);               // DIVIDE, AUTOLOAD, 4x4
  d.tec_w(GX_TEC_CLIPCHECK, 0);
  d.fbc_w(GX_FBC_RASTEROP, 0xA980FF00u);
  d.fbc_w(GX_FBC_FCOLOR, 0x5a);
  auto quad = [&](const float v[4][4]) {
    for (int i = 0; i < 4; i++) {
      d.tec_w(port(2, 3, false, 2), fb(v[i][2]));
      d.tec_w(port(2, 3, false, 3), fb(v[i][3]));
      d.tec_w(port(2, 3, false, 1), fb(v[i][1]));
      d.tec_w(port(2, 3, false, 0), fb(v[i][0]));
    }
  };
  // x/w, y/w: corners (200,100) (400,100) (400,300) (200,300)
  const float q1[4][4] = {{-2, -2, 0, 2}, {4, -4, 0, 4}, {1, 1, 0, 1}, {-8, 8, 0, 8}};
  quad(q1);
  CHECK_EQ(d.fbc_r(GX_FBC_X0), 200u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y0), 100u);
  CHECK_EQ(d.fbc_r(GX_FBC_X2), 400u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y3), 300u);
  CHECK_EQ(d.issue_draw() & kExc, 0u);
  // with the clip check on, a vertex outside the pyramid gives a clip code
  // in FBC CLIPCHECK and the FBC refuses the quad (TEC_INTERSECT)
  d.fbc_w(GX_FBC_FCOLOR, 0x33);
  d.tec_w(GX_TEC_CLIPCHECK, 0x01030303u);
  const float q2[4][4] = {{0, 0, 0.5f, 1}, {0.5f, 0, 0.5f, 1}, {3, 0.5f, 0.5f, 1}, {0, 0.5f, 0.5f, 1}};
  quad(q2);
  CHECK(d.fbc_r(GX_FBC_CLIPCHECK) != 0);
  CHECK(d.issue_draw() & kExc);
  // all inside: drawn
  const float q3[4][4] = {{0, 0, 0.5f, 1}, {0.5f, 0, 0.5f, 1}, {0.5f, 0.5f, 0.5f, 1}, {0, 0.5f, 0.5f, 1}};
  quad(q3);
  CHECK_EQ(d.fbc_r(GX_FBC_CLIPCHECK), 0u);
  CHECK_EQ(d.issue_draw() & kExc, 0u);
  CHECK_DRV(d.ok());
  CHECK_EQ(env.ref().draws, 2);
  CHECK_EQ(gx_compare(env), std::string());
}

// Relative points: the previous MV output in place of the translation row;
// MV-only autoload (no VDC) of a 3x2 matrix
TEST(tec_relative) {
  gx_setup(env, 86);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  const float m[6] = {2, 0, 10, 0, 3, 20};   // x' = 2x + 10, y' = 3y + 20
  for (int i = 0; i < 6; i++) d.tec_w(data(20 + i), fb(m[i]));
  d.tec_w(GX_TEC_VDC_MATRIX, kInt);
  d.tec_w(GX_TEC_MV_MATRIX, 0x4114);          // AUTOLOAD, 3 rows, 2 columns, at DATA20
  d.tec_w(GX_TEC_IPOINTABSY, 7);
  d.tec_w(GX_TEC_IPOINTABSX, 5);
  CHECK_EQ(d.tec_r(data(4)), 20u);
  CHECK_EQ(d.tec_r(data(5)), 41u);
  d.tec_w(port(0, 0, true, 1), 1);
  d.tec_w(port(0, 0, true, 0), 5);
  CHECK_EQ(d.tec_r(data(4)), 30u);
  CHECK_EQ(d.tec_r(data(5)), 44u);
  // the FBC got both points (absolute): POINT loads every vertex
  CHECK_EQ(d.fbc_r(GX_FBC_X3), 30u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y3), 44u);
  // Autoload converts as INT reads do: x' = 0.75x + 11, y' = 0.5y + 1.25 to
  // the FLOAT value, truncated toward zero (errata #26)
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  const float m2[6] = {0.75f, 0, 11, 0, 0.5f, 1.25f};
  for (int i = 0; i < 6; i++) d.tec_w(data(20 + i), fb(m2[i]));
  d.tec_w(GX_TEC_VDC_MATRIX, kInt);
  d.tec_w(GX_TEC_IPOINTABSY, 7);
  d.tec_w(GX_TEC_IPOINTABSX, 5);                // (14.75, 4.75)
  CHECK_EQ(d.fbc_r(GX_FBC_X3), 14u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y3), 4u);
  d.tec_w(GX_TEC_IPOINTABSY, uint32_t(-16));
  d.tec_w(GX_TEC_IPOINTABSX, uint32_t(-4));     // (8, -6.75)
  CHECK_EQ(d.fbc_r(GX_FBC_X3), 8u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y3), uint32_t(-6));
  // 0.7f * 10 = 6.99999988: 28 bits keep it below 7, 24 bits make it 7
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  d.tec_w(data(20), fb(0.7f));
  d.tec_w(data(22), 0);
  d.tec_w(data(24), fb(1.0f));
  d.tec_w(data(25), 0);
  d.tec_w(GX_TEC_VDC_MATRIX, kInt);
  d.tec_w(GX_TEC_IPOINTABSY, 3);
  d.tec_w(GX_TEC_IPOINTABSX, 10);
  CHECK_EQ(d.fbc_r(GX_FBC_X3), 7u);
  CHECK_EQ(d.fbc_r(GX_FBC_Y3), 3u);
  // a quad's corners are truncated from all 28 bits: x = 10 gives 6
  const int qv[4][2] = {{10, 3}, {20, 3}, {20, 9}, {10, 9}};
  for (auto& v : qv) {
    d.tec_w(GX_TEC_IQUADABSY, uint32_t(v[1]));
    d.tec_w(GX_TEC_IQUADABSX, uint32_t(v[0]));
  }
  std::vector<std::pair<uint32_t, uint32_t>> got;
  const uint32_t xr[4] = {GX_FBC_X0, GX_FBC_X1, GX_FBC_X2, GX_FBC_X3};
  const uint32_t yr[4] = {GX_FBC_Y0, GX_FBC_Y1, GX_FBC_Y2, GX_FBC_Y3};
  for (int i = 0; i < 4; i++) got.push_back({d.fbc_r(xr[i]), d.fbc_r(yr[i])});
  std::sort(got.begin(), got.end());
  // 0.7f * 20 = 13.99999976
  const std::vector<std::pair<uint32_t, uint32_t>> want = {{6, 3}, {6, 9}, {13, 3}, {13, 9}};
  CHECK(got == want);
  CHECK_DRV(d.ok());
}

// ---- everything at random, against the model --------------------------------------

TEST(tec_random) {
  gx_setup(env, 87);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  Rng rng(88);
  auto value = [&](uint32_t type) -> uint32_t {
    switch (rng.range(0, 9)) {
      case 0: return 0;
      case 1: return rng.u32();                                   // anything
      default: break;
    }
    if (type == kFloat) {
      const float f = float((int(rng.range(0, 2000)) - 1000) / 37.0) *
                      std::ldexp(1.0f, int(rng.range(0, 24)) - 12);
      return fb(f);
    }
    return uint32_t(int(rng.range(0, 4000)) - 2000) << (type == kFixed ? rng.range(0, 16) : 0);
  };
  const uint32_t types[5] = {kInt, kFixed, kFloat, kInternal0, kInternal1};
  int points = 0, commands = 0, reads = 0, autoloads = 0;
  d.fbc_w(GX_FBC_RASTEROP, 0xA980FF00u);
  for (int i = 0; i < 1500; i++) {
    const uint32_t r = rng.range(0, 99);
    if (r < 30) {
      const uint32_t t = types[rng.range(0, 9) == 0 ? rng.range(3, 4) : rng.range(0, 2)];
      d.tec_w(GX_TEC_VDC_MATRIX, t);
      d.tec_w(data(int(rng.range(0, 63))), value(t));
    } else if (r < 42) {
      d.tec_w(GX_TEC_VDC_MATRIX, types[rng.range(0, 4)]);
      d.tec_r(data(int(rng.range(0, 63))));
      reads++;
    } else if (r < 52) {
      d.tec_w(GX_TEC_COMMAND0 + 4 * rng.range(0, 3), rng.u32() & 0xff3f3f3fu);
      commands++;
    } else if (r < 54) {
      d.tec_w(GX_TEC_MV_MATRIX, rng.u32());
    } else if (r < 56) {
      // a matrix that keeps points on screen, autoloaded through a VDC (or not)
      const int base = int(rng.range(16, 44)), vb = int(rng.range(48, 58));
      d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
      for (int e = 0; e < 16; e++)
        d.tec_w(data(base + e), fb(float((int(rng.range(0, 200)) - 100) / 100.0)));
      for (int e = 0; e < 6; e++)
        d.tec_w(data(vb + e), fb(e & 1 ? float(rng.range(200, 600)) : float(rng.range(20, 100)) / 10.0f));
      const uint32_t div = rng.range(0, 3) == 0 ? 0x8000u : 0;
      d.tec_w(GX_TEC_MV_MATRIX, div | 0x4000u | rng.range(0, 3) << 8 | rng.range(0, 1) << 10 | uint32_t(base));
      d.tec_w(GX_TEC_VDC_MATRIX, (rng.range(0, 1) ? 0x1000u : 0) | rng.range(0, 1) << 8 | uint32_t(vb));
      if (d.tec_r(GX_TEC_CLIPCHECK) & kExc || rng.range(0, 1)) d.tec_w(GX_TEC_CLIPCHECK, 0);
      // and an object from small coordinates
      const int type = int(rng.range(0, 2)), obj = int(rng.range(0, 4));
      for (int v = 0; v < 4; v++) {
        auto small = [&]() -> uint32_t {
          const int n = int(rng.range(0, 200)) - 100;
          return type == 2 ? fb(float(n) / 50.0f) : uint32_t(n) << (type == 1 ? 10 : 0);
        };
        if (rng.range(0, 1)) d.tec_w(port(type, obj, false, 2), small());
        if (div && rng.range(0, 1)) d.tec_w(port(type, obj, false, 3), type == 2 ? fb(1.5f) : 3u << (type == 1 ? 15 : 0));
        d.tec_w(port(type, obj, false, 1), small());
        d.tec_w(port(type, obj, false, 0), small());
        points++;
      }
      d.fbc_w(GX_FBC_FCOLOR, rng.u32());
      if (!(d.issue_draw() & kExc)) autoloads++;
    } else if (r < 60) {
      d.tec_w(GX_TEC_VDC_MATRIX, rng.u32() & ~0x8000u);   // not INTERNAL: data reads too
    } else if (r < 63) {
      d.tec_w(GX_TEC_CLIPCHECK, rng.range(0, 3) ? 0x01030303u : rng.u32());
    } else if (r < 66) {
      d.tec_r(GX_TEC_MV_MATRIX);
      d.tec_r(GX_TEC_CLIPCHECK);
      d.tec_r(GX_TEC_VDC_MATRIX);
      d.tec_r(GX_TEC_COMMAND0);
      reads += 4;
    } else if (r < 68) {
      if (d.fbc_r(GX_FBC_STATUS) & GX_FBC_STATUS_TEC_EXCEPTION_FIELD) d.tec_w(GX_TEC_CLIPCHECK, 0);
      d.fbc_w(GX_FBC_FCOLOR, rng.u32());
      if (!(d.issue_draw() & kExc)) autoloads++;
    } else {
      // a point: Z, W sometimes, then Y and X, through a random port
      const int type = int(rng.range(0, 2)), obj = int(rng.range(0, 4));
      const bool rel = rng.range(0, 3) == 0;
      const uint32_t t = type == 0 ? kInt : type == 1 ? kFixed : kFloat;
      if (rng.range(0, 1)) d.tec_w(port(type, obj, rel, 2), value(t));
      if (rng.range(0, 2) == 0) d.tec_w(port(type, obj, rel, 3), value(t));
      d.tec_w(port(type, obj, rel, 1), value(t));
      d.tec_w(port(type, obj, rel, 0), value(t));
      points++;
    }
    if (!d.ok()) break;
  }
  note(std::to_string(points) + " points, " + std::to_string(commands) + " commands, " +
       std::to_string(reads) + " reads, " + std::to_string(autoloads) + " autoloaded objects drawn");
  CHECK_DRV(d.ok());
  CHECK(points > 300);
  CHECK(commands > 100);
  CHECK(autoloads > 15);
  CHECK_EQ(gx_compare(env), std::string());
}

// ---- sundiag's wings, a frame ----------------------------------------------------------

// render_main.c's loop on a grid of our own: transform a 64 x 64 height
// field through the TEC, read the screen coordinates back and draw the
// quads with DRAWSTATUS, in a clip window, the planes split as sundiag
// splits them.
TEST(recipe_tec_wings) {
  gx_setup(env, 89);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  d.fbc_w(GX_FBC_CLIPMINX, 50);
  d.fbc_w(GX_FBC_CLIPMINY, 50);
  d.fbc_w(GX_FBC_CLIPMAXX, 1101);
  d.fbc_w(GX_FBC_CLIPMAXY, 849);
  d.fbc_w(GX_FBC_RASTEROP, 0xe980cc00u);
  int drawn = 0;
  static int grid[64][64][2];
  for (int frame = 0; frame < 2; frame++) {
    d.wait_idle();
    d.fbc_w(GX_FBC_PLANEMASK, frame ? 0x0f : 0xf0);
    double m[4][4];
    view_matrix(d, 0.3 + frame * 0.05, 0.2, 0.1 * frame, 2880, 2880, 2000, 0.9, m);
    vdc_2d(d, 0.1, 575.5, -0.1, 449.5);
    d.tec_w(GX_TEC_MV_MATRIX, 0x710);
    d.tec_w(GX_TEC_CLIPCHECK, 0);
    d.tec_w(GX_TEC_VDC_MATRIX, 0x100c);
    for (int x = 0; x < 64; x++)
      for (int y = 0; y < 64; y++) {
        d.tec_w(GX_TEC_IPOINTABSZ, uint32_t(int(400 * sin(x / 6.0) * cos(y / 9.0))));
        d.tec_w(GX_TEC_IPOINTABSY, uint32_t(90 * y));
        d.tec_w(GX_TEC_IPOINTABSX, uint32_t(90 * x));
        grid[x][y][0] = int32_t(d.tec_r(data(8)));
        grid[x][y][1] = int32_t(d.tec_r(data(9)));
      }
    CHECK_EQ(d.tec_r(GX_TEC_CLIPCHECK) & kExc, 0u);
    d.wait_idle();
    for (int x = 0; x < 63; x++)
      for (int y = 0; y < 63; y++) {
        d.fbc_w(GX_FBC_FCOLOR, uint32_t((x * 5 + y * 3) & 0xff));
        const int c[4][2] = {{x, y}, {x + 1, y}, {x + 1, y + 1}, {x, y + 1}};
        for (auto& v : c) {
          d.fbc_w(GX_FBC_IQUADABSY, uint32_t(grid[v[0]][v[1]][1]));
          d.fbc_w(GX_FBC_IQUADABSX, uint32_t(grid[v[0]][v[1]][0]));
        }
        if (!(d.issue_draw() & kExc)) drawn++;
      }
    if (!d.ok()) break;
  }
  note(std::to_string(drawn) + " quads drawn");
  CHECK_DRV(d.ok());
  // without the rasteriser, only rectangles are hardware
  if (env.has_poly()) CHECK(drawn > 2 * 63 * 63 * 3 / 4);
  CHECK_EQ(gx_compare(env), std::string());
}

// ---- how long a point takes ----------------------------------------------------------

// Clocks per point, host accesses included (each takes a few clocks on the
// bench's bus): sundiag's case (4x4 MV, 2D VDC, two INT reads), and a 3D
// point through clip check, divide, VDC and autoload of a quad vertex.
TEST(perf_tec_points) {
  gx_setup(env, 89);
  if (skip(env)) return;
  GxDriver& d = env.drv();
  double m[4][4];
  view_matrix(d, 1.1, 0.4, -0.3, 2880, 2880, 2000, 1.0, m);
  vdc_2d(d, 0.1, 576, -0.1, 450);
  d.tec_w(GX_TEC_MV_MATRIX, 0x710);
  d.tec_w(GX_TEC_VDC_MATRIX, 0x100c);
  const int n = 64;
  u64 t0 = env.sim().time_ps();
  for (int i = 0; i < n; i++) {
    d.tec_w(GX_TEC_IPOINTABSZ, uint32_t(3 * i));
    d.tec_w(GX_TEC_IPOINTABSY, uint32_t(40 * i));
    d.tec_w(GX_TEC_IPOINTABSX, uint32_t(45 * i));
    d.tec_r(data(8));
    d.tec_r(data(9));
  }
  const double sundiag = double(env.sim().time_ps() - t0) / double(10 * NS) / n;

  // 3D: MV 4x4 at DATA16 with W, clip check, divide, 3D VDC at DATA40, autoload
  d.tec_w(GX_TEC_VDC_MATRIX, kFloat);
  for (int e = 0; e < 6; e++) d.tec_w(data(40 + e), fb(e & 1 ? 300.0f : 100.0f));
  d.tec_w(GX_TEC_MV_MATRIX, 0xc710);   // DIV, AUTOLOAD, 4x4, Z, H at 16
  d.tec_w(GX_TEC_VDC_MATRIX, 0x1128);  // 3D, at 40
  d.tec_w(GX_TEC_CLIPCHECK, 0x01000000);
  t0 = env.sim().time_ps();
  for (int i = 0; i < n; i++) {
    d.tec_w(port(0, 4, false, 3), 2000);
    d.tec_w(port(0, 4, false, 2), uint32_t(i));
    d.tec_w(port(0, 4, false, 1), uint32_t(10 * i));
    d.tec_w(port(0, 4, false, 0), uint32_t(20 * i));
  }
  d.tec_r(GX_TEC_CLIPCHECK);   // waits for the last point
  const double full = double(env.sim().time_ps() - t0) / double(10 * NS) / n;
  char b[160];
  snprintf(b, sizeof(b), "clocks per point: %.1f (sundiag: 4x4, 2D VDC, two reads), "
           "%.1f (4x4, clip, divide, 3D VDC, autoload)", sundiag, full);
  note(b);
  CHECK(sundiag < 400);
  CHECK(full < 1000);
  CHECK_DRV(d.ok());
}

}  // namespace rtb

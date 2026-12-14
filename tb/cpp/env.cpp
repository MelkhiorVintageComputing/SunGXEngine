// SPDX-License-Identifier: CERN-OHL-S-2.0

#include "env.h"

#include <verilated.h>
#include <verilated_vcd_c.h>

#include <sys/stat.h>
#include <sys/types.h>

#include "Vtb_top.h"

namespace rtb {

Env::Env(const std::string& test_name, bool trace, EnvConfig cfg)
    : name_(test_name), cfg_(cfg) {
  ctx_.reset(new VerilatedContext());
  ctx_->timeunit(-12);       // the kernel counts in picoseconds
  ctx_->timeprecision(-12);
  if (trace) ctx_->traceEverOn(true);

  dut_.reset(new Vtb_top(ctx_.get(), (name_ + "_dut").c_str()));
  sim_.reset(new Sim([this]() { dut_->eval(); }));

  if (trace) {
    tfp_.reset(new VerilatedVcdC());
    dut_->trace(tfp_.get(), 99);
    ::mkdir("build", 0755);
    ::mkdir("build/waves", 0755);
    tfp_->open(("build/waves/" + name_ + ".vcd").c_str());
    sim_->set_trace(tfp_.get());
  }

  sysclk_ = sim_->add_clock(&dut_->clk, cfg_.sys_period_ps, "clk");
  bind_models();
}

Env::~Env() {
  if (tfp_) tfp_->close();
  dut_->final();
}

void Env::bind_models() {
  Vtb_top* d = dut_.get();

  d->dut_fb_base_i = cfg_.fb_base;
  d->dut_ext_config_i = cfg_.ext_config;
  d->dut_ext_vblank_i = 0;

  WbFbPorts fp;
  fp.cyc = &d->dut_wbm_cyc_o;
  fp.stb = &d->dut_wbm_stb_o;
  fp.we = &d->dut_wbm_we_o;
  fp.sel = &d->dut_wbm_sel_o;
  fp.adr = &d->dut_wbm_adr_o;
  fp.dat_w = d->dut_wbm_dat_o.data();
  fp.dat_r = d->dut_wbm_dat_i.data();
  fp.cti = &d->dut_wbm_cti_o;
  fp.bte = &d->dut_wbm_bte_o;
  fp.ack = &d->dut_wbm_ack_i;
  fp.err = &d->dut_wbm_err_i;
  LdrFbPorts lp;
  lp.cmd_valid = &d->dut_ldr_cmd_valid_o;
  lp.cmd_ready = &d->dut_ldr_cmd_ready_i;
  lp.cmd_we = &d->dut_ldr_cmd_we_o;
  lp.cmd_last = &d->dut_ldr_cmd_last_o;
  lp.cmd_addr = &d->dut_ldr_cmd_addr_o;
  lp.wdata_valid = &d->dut_ldr_wdata_valid_o;
  lp.wdata_ready = &d->dut_ldr_wdata_ready_i;
  lp.wdata_data = d->dut_ldr_wdata_data_o.data();
  lp.wdata_we = &d->dut_ldr_wdata_we_o;
  lp.rdata_valid = &d->dut_ldr_rdata_valid_i;
  lp.rdata_ready = &d->dut_ldr_rdata_ready_o;
  lp.rdata_data = d->dut_ldr_rdata_data_i.data();
  // Only the port the DUT is built with gets a model; the other's inputs stay 0.
  const size_t vram = size_t(1) << cfg_.vram_log2;
  if (cfg_.litedram) {
    ldr_ = new LdrFbMem(*sim_, sysclk_, lp, cfg_.mem_dw_bytes, cfg_.fb_base, vram);
    fb_.reset(ldr_);
    d->dut_wbm_ack_i = 0;
    d->dut_wbm_err_i = 0;
  } else {
    fb_.reset(new WbFbMem(*sim_, sysclk_, fp, cfg_.mem_dw_bytes, cfg_.fb_base, vram));
    d->dut_ldr_cmd_ready_i = 0;
    d->dut_ldr_wdata_ready_i = 0;
    d->dut_ldr_rdata_valid_i = 0;
  }
  fb_->set_wait_states(cfg_.mem_wait_states);

  WbMasterPorts rp;
  rp.cyc = &d->dut_fbc_cyc_i;
  rp.stb = &d->dut_fbc_stb_i;
  rp.we = &d->dut_fbc_we_i;
  rp.sel = &d->dut_fbc_sel_i;
  rp.adr = &d->dut_fbc_adr_i;
  rp.dat_w = &d->dut_fbc_dat_i;
  rp.dat_r = &d->dut_fbc_dat_o;
  rp.ack = &d->dut_fbc_ack_o;
  rp.err = &d->dut_fbc_err_o;
  rp.rty = &d->dut_fbc_rty_o;
  fbc_.reset(new WbHost(*sim_, sysclk_, rp));

  WbMasterPorts sp;
  sp.cyc = &d->dut_sys_cyc_i;
  sp.stb = &d->dut_sys_stb_i;
  sp.we = &d->dut_sys_we_i;
  sp.sel = &d->dut_sys_sel_i;
  sp.adr = &d->dut_sys_adr_i;
  sp.dat_w = &d->dut_sys_dat_i;
  sp.dat_r = &d->dut_sys_dat_o;
  sp.ack = &d->dut_sys_ack_o;
  sp.err = &d->dut_sys_err_o;
  sys_.reset(new WbHost(*sim_, sysclk_, sp));

  drv_.reset(new GxDriver(*sim_, *fbc_, *sys_));
  ref_.reset(new RefGx(cfg_.vram_log2));
  ref_->tec_xform = HAS_TEC_XFORM != 0;
  ref_->single_chip = FBC_REV >= 5;
}

void Env::power_on_reset(int cycles) {
  dut_->rst = 1;
  sim_->run_cycles(sysclk_, u64(cycles));
  dut_->rst = 0;
  sim_->run_cycles(sysclk_, 2);
}

void Env::tick(int cycles) { sim_->run_cycles(sysclk_, u64(cycles)); }

bool Env::irq() const { return dut_->dut_irq_o != 0; }
bool Env::busy() const { return dut_->dut_busy_o != 0; }
int Env::bdisp() const { return dut_->dut_bdisp_o; }
bool Env::vblank() const { return dut_->dut_vblank_o != 0; }
bool Env::vsync() const { return dut_->dut_vsync_o != 0; }
int Env::flip() const { return dut_->dut_flip_o; }

}  // namespace rtb

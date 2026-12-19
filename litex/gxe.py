# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# LiteX/Migen wrappers for SunGXEngine (doc/interface.md, doc/porting-sbusfpga.md).
#
#   GXEngine   gxe_top with the integrator owning DAC/FHC/THC (HAS_SYS_REGS = 0):
#              a 32-bit Wishbone slave for FBC + TEC (8 KiB), a MEM_DW-bit
#              Wishbone master to VRAM (fb_bus), and the FHC.CONFIG / vblank
#              inputs.  Given ldr_port (a LiteDRAMNativePort from the
#              controller's crossbar), the VRAM goes over that port instead
#              (LITEDRAM = 1), MEM_DW = the port's width, with fb_base a byte
#              offset in the port's address space.
#   GXEAccel   drop-in for SBusFPGA's cg6_accel.CG6Accel: same constructor,
#              same `bus`, VRAM reached through a LiteDRAM native port of its
#              own (or, with native=False, through LiteDRAMWishbone2Native).
#
# LiteX buses have no RTY: keep rty_clks = 0 and let the bridge abandon and
# retry slow cycles (SBusFPGA's reruns), which the slave is safe against.

import os

from migen import *

from litex.soc.interconnect import wishbone

GXE_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src")
GXE_SOURCES = ["gxe_pkg.sv", "gxe_fifo.sv", "gxe_tec_fpu.sv", "gxe_tec.sv", "gxe_fbc.sv", "gxe_sys.sv", "gxe_edge.sv", "gxe_engine.sv",
               "gxe_wbm.sv", "gxe_litedram.sv", "gxe_top.sv"]

# FHC.CONFIG.RES: the pitch.  The engine draws at these widths only.
RES = {1024: 0, 1152: 1, 1280: 2, 1600: 3}
# A single-chip GX (FHC REV >= 5): the width field 12:10, two more widths.
SC_WIDTH = {1024: 0, 1152: 2, 1280: 4, 1600: 6, 1920: 1, 2048: 5}


def fhc_config(hres, fbid=0x60, rev=1, cpu=0):
    """FHC.CONFIG as a PROM leaves it: ID, revision, RES (or the single-chip
    width field), CPU (two-chip only)."""
    if rev >= 5:
        if hres not in SC_WIDTH:
            raise ValueError(f"a single-chip GX draws 1024 to 2048 pixels wide, not {hres}")
        return (fbid << 24) | (rev << 20) | (SC_WIDTH[hres] << 10)
    if hres not in RES:
        raise ValueError(f"the GX draws 1024, 1152, 1280 or 1600 pixels wide, not {hres}")
    return (fbid << 24) | (rev << 20) | (RES[hres] << 11) | (cpu << 9)


def vram_log2_for(hres, vres):
    """The smallest VRAM, 1 to 4 MiB, holding hres x vres at 8 bits."""
    for log2 in (20, 21, 22):
        if hres * vres <= (1 << log2):
            return log2
    raise ValueError(f"{hres}x{vres} needs more than 4 MiB")


class GXEngine(Module):
    def __init__(self, platform, mem_dw=128, vram_log2=20, fb_base=0, config=None,
                 hres=1152, chunk=32, cq_depth=16, aq_depth=16, rty_clks=0,
                 fbid=0x60, fbc_rev=1, has_poly=True, ldr_port=None, dbuf=False,
                 tec_xform=False):
        if ldr_port is not None:
            mem_dw = ldr_port.data_width
        assert mem_dw in (64, 128)
        assert rty_clks == 0, "LiteX buses carry no RTY"
        lg = log2_int(mem_dw // 8)

        # FBC at +0x0000, TEC at +0x1000: word address, 11 bits used
        self.bus = bus = wishbone.Interface(data_width=32)
        # VRAM: word address in units of mem_dw; VRAM offset 0 is fb_base
        self.fb_bus = fb = wishbone.Interface(data_width=mem_dw, adr_width=32 - lg)
        # FHC.CONFIG (RES sets the pitch), from the integrator's FHC
        self.config = Signal(32, reset=config if config is not None else fhc_config(hres, fbid, fbc_rev))
        # one clock per vertical blank: sets MISC.VBLANK_OCCURRED
        self.vblank = Signal()
        # fbc_rev >= 5: the scan-out's current line (0 at the end of the
        # active area, as THC HCHSDVS.CVLINE) and THC Q_VDS, which the TEC
        # page shows to DGA clients (XGL flips by them)
        self.line = Signal(11)
        self.vds = Signal(32)
        self.busy = Signal()
        # dbuf: the VRAM is two buffers, buffer 1 in its upper half; bdisp is
        # 1 while software wants buffer 1 displayed (MISC.BDISP, or on a
        # single-chip GX, fbc_rev >= 5, CONFIG bit 9)
        self.bdisp = Signal()
        # fbc_rev >= 5: one clock at the vertical blank after software asked
        # for a flip (MISC bit 25); the FHC (whoever drives config) toggles
        # CONFIG bit 9 then
        self.flip = Signal()
        # tec_xform: the TEC transforms points (matrices, clip check,
        # autoload into the FBC) instead of only storing its registers

        fb_adr = Signal(32 - lg)
        if ldr_port is None:
            self.comb += fb.adr.eq(fb_adr)
            port_pins = dict(
                o_wbm_cyc_o=fb.cyc, o_wbm_stb_o=fb.stb, o_wbm_we_o=fb.we, o_wbm_sel_o=fb.sel,
                o_wbm_adr_o=fb_adr, o_wbm_dat_o=fb.dat_w, o_wbm_cti_o=fb.cti, o_wbm_bte_o=fb.bte,
                i_wbm_dat_i=fb.dat_r, i_wbm_ack_i=fb.ack, i_wbm_err_i=fb.err,
                i_ldr_cmd_ready_i=0, i_ldr_wdata_ready_i=0, i_ldr_rdata_valid_i=0,
                i_ldr_rdata_data_i=Constant(0, mem_dw),
                o_ldr_cmd_valid_o=Signal(), o_ldr_cmd_we_o=Signal(), o_ldr_cmd_last_o=Signal(),
                o_ldr_cmd_addr_o=Signal(32 - lg), o_ldr_wdata_valid_o=Signal(),
                o_ldr_wdata_data_o=Signal(mem_dw), o_ldr_wdata_we_o=Signal(mem_dw // 8),
                o_ldr_rdata_ready_o=Signal(),
            )
        else:
            # LiteDRAM's crossbar ignores rdata.ready and the core keeps it
            # at 1; cmd.addr is cut to the port's width.
            self.comb += ldr_port.cmd.addr.eq(fb_adr)
            port_pins = dict(
                i_wbm_dat_i=Constant(0, mem_dw), i_wbm_ack_i=0, i_wbm_err_i=0,
                o_wbm_cyc_o=Signal(), o_wbm_stb_o=Signal(), o_wbm_we_o=Signal(),
                o_wbm_sel_o=Signal(mem_dw // 8), o_wbm_adr_o=Signal(32 - lg),
                o_wbm_dat_o=Signal(mem_dw), o_wbm_cti_o=Signal(3), o_wbm_bte_o=Signal(2),
                o_ldr_cmd_valid_o=ldr_port.cmd.valid, i_ldr_cmd_ready_i=ldr_port.cmd.ready,
                o_ldr_cmd_we_o=ldr_port.cmd.we, o_ldr_cmd_last_o=ldr_port.cmd.last,
                o_ldr_cmd_addr_o=fb_adr,
                o_ldr_wdata_valid_o=ldr_port.wdata.valid, i_ldr_wdata_ready_i=ldr_port.wdata.ready,
                o_ldr_wdata_data_o=ldr_port.wdata.data, o_ldr_wdata_we_o=ldr_port.wdata.we,
                i_ldr_rdata_valid_i=ldr_port.rdata.valid, o_ldr_rdata_ready_o=ldr_port.rdata.ready,
                i_ldr_rdata_data_i=ldr_port.rdata.data,
            )

        self.specials += Instance("gxe_top",
            p_MEM_DW=mem_dw, p_LITEDRAM=int(ldr_port is not None), p_VRAM_LOG2=vram_log2, p_CHUNK=chunk,
            p_CQ_DEPTH=cq_depth, p_AQ_DEPTH=aq_depth,
            p_HAS_SYS_REGS=0, p_HAS_POLY=int(has_poly), p_DBUF=int(dbuf),
            p_HAS_TEC_XFORM=int(tec_xform), p_RTY_CLKS=0,
            p_FBID=fbid, p_FBC_REV=fbc_rev,
            i_clk_i=ClockSignal("sys"), i_rst_i=ResetSignal("sys"),

            i_wbs_fbc_cyc_i=bus.cyc, i_wbs_fbc_stb_i=bus.stb, i_wbs_fbc_we_i=bus.we,
            i_wbs_fbc_sel_i=bus.sel, i_wbs_fbc_adr_i=bus.adr[:11], i_wbs_fbc_dat_i=bus.dat_w,
            o_wbs_fbc_dat_o=bus.dat_r, o_wbs_fbc_ack_o=bus.ack, o_wbs_fbc_err_o=bus.err,
            o_wbs_fbc_rty_o=Signal(),

            i_wbs_sys_cyc_i=0, i_wbs_sys_stb_i=0, i_wbs_sys_we_i=0,
            i_wbs_sys_sel_i=Constant(0, 4), i_wbs_sys_adr_i=Constant(0, 19),
            i_wbs_sys_dat_i=Constant(0, 32),
            o_wbs_sys_dat_o=Signal(32), o_wbs_sys_ack_o=Signal(), o_wbs_sys_err_o=Signal(),

            **port_pins,

            i_fb_base_i=Constant(fb_base, 32), i_ext_config_i=self.config, i_ext_vblank_i=self.vblank,
            i_ext_line_i=self.line, i_ext_vds_i=self.vds,
            o_irq_o=Signal(), o_busy_o=self.busy, o_bdisp_o=self.bdisp, o_flip_o=self.flip,
            o_vblank_o=Signal(), o_vsync_o=Signal(),
            o_vid_we_o=Signal(), o_vid_sel_o=Signal(2), o_vid_idx_o=Signal(8),
            o_vid_data_o=Signal(32), o_dac_ctrl_o=Signal(32), o_cursor_xy_o=Signal(32),
            o_hcmisc_o=Signal(32), o_timing_o=Signal(192), o_qtiming_o=Signal(320),
        )
        for f in GXE_SOURCES:
            platform.add_source(os.path.join(GXE_DIR, f))


class GXEAccel(Module):
    """Drop-in for SBusFPGA's cg6_accel.CG6Accel(soc, base_fb, hres, vres).

    In sbus_to_fpga_soc.py, replace the CG6Accel instance and its two R5
    masters (ibus, dbus) and microcode RAMs by this; `bus` goes to the same
    "cg6_fbc" region (0x700000, 0x2000).  base_fb is the system address of
    VRAM, as for CG6Accel (doc/porting-sbusfpga.md).

    The identity defaults to what SBusFPGA's cg6_fb reports (FHC 0x64b509ff:
    FBID 0x64, REV 11, a TurboGX), so that the engine's MISC and CONFIG
    layouts are the ones software picks from that FHC.  `config` is the FHC
    CONFIG the engine takes its pitch from: cg6_fb's FHC must read the same
    value (bits 12:10, the width, and 9, the displayed buffer, at least).
    dbuf doubles the VRAM (buffer 1 in its upper half); tec_xform adds the
    TEC transforms (XGL on Solaris).
    """
    def __init__(self, soc, base_fb, hres, vres, has_poly=True, native=True,
                 fbid=0x64, fbc_rev=11, config=None, dbuf=False, tec_xform=False):
        port = soc.sdram.crossbar.get_port()
        assert port.data_width in (64, 128)
        main_ram = soc.bus.regions["main_ram"].origin
        vram_log2 = vram_log2_for(hres, vres) + int(dbuf)
        if config is None:
            config = fhc_config(hres, fbid, fbc_rev)
        common = dict(vram_log2=vram_log2, hres=hres, has_poly=has_poly, fbid=fbid,
                      fbc_rev=fbc_rev, config=config, dbuf=dbuf, tec_xform=tec_xform)
        if native:
            # the engine on the port itself: fb_base is an offset in it
            self.submodules.gxe = gxe = GXEngine(soc.platform, fb_base=base_fb - main_ram,
                                                 ldr_port=port, **common)
        else:
            from litedram.frontend.wishbone import LiteDRAMWishbone2Native
            self.submodules.gxe = gxe = GXEngine(soc.platform, mem_dw=port.data_width,
                                                 fb_base=base_fb, **common)
            self.submodules.wb2native = LiteDRAMWishbone2Native(
                wishbone=gxe.fb_bus, port=port, base_address=main_ram)
        self.bus = gxe.bus
        self.busy = gxe.busy
        self.config = gxe.config
        self.vblank = gxe.vblank
        self.line = gxe.line
        self.vds = gxe.vds
        self.bdisp = gxe.bdisp
        self.flip = gxe.flip

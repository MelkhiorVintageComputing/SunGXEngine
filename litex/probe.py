#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# M1b probe: elaborate GXEngine inside a LiteX SoC, as SBusFPGA would hold it,
# and write the SoC's Verilog for `make litex-probe` to lint with the RTL.
#
#   probe.py OUT_DIR [--mem-dw 128] [--ldr]
#
# The SoC: no CPU, a 32-bit main bus, 1 MiB of main RAM (the VRAM), the FBC
# slave at a cg6_fbc-like region, the engine's MEM_DW master on the main bus
# (LiteX inserts the width converter), and a Wishbone port for a host.
# With --ldr the engine has a LiteDRAM native port instead (LITEDRAM = 1),
# brought out of the SoC as it would face a controller's crossbar: this
# checks the wiring, not LiteDRAM.

import argparse
import os
import sys

from migen import *

from litex.build.generic_platform import Pins, Subsignal
from litex.build.sim import SimPlatform
from litex.soc.cores.clock import *
from litex.soc.integration.soc import SoCRegion
from litex.soc.integration.soc_core import SoCMini
from litex.soc.interconnect import wishbone
from litex.gen.fhdl.module import *

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from gxe import GXEngine, fhc_config  # noqa: E402

IOS = [("sys_clk", 0, Pins(1)), ("sys_rst", 0, Pins(1))]

MAIN_RAM = 0x40000000
FBC = 0x50700000   # as SBusFPGA's cg6_fbc, at 0x700000 in its window


class _CRG(Module):
    def __init__(self, platform):
        self.clock_domains.cd_sys = ClockDomain()
        self.comb += [self.cd_sys.clk.eq(platform.request("sys_clk")),
                      self.cd_sys.rst.eq(platform.request("sys_rst"))]


class Probe(SoCMini):
    def __init__(self, platform, mem_dw, ldr=False):
        SoCMini.__init__(self, platform, clk_freq=int(100e6), ident="SunGXEngine probe")
        self.submodules.crg = _CRG(platform)
        self.add_ram("main_ram", origin=MAIN_RAM, size=1 << 20)
        if ldr:
            from litedram.common import LiteDRAMNativePort
            # a 256 MiB port, as a DDR3 x16 chip gives
            self.ldr_port = port = LiteDRAMNativePort("both", address_width=28 - log2_int(mem_dw // 8),
                                                      data_width=mem_dw)
            # a TurboGX (TGX, FHC REV 11) with the TEC transforms; its FHC is
            # this register, which a flip toggles
            self.submodules.gxe = GXEngine(platform, vram_log2=20, fb_base=0x0100000,
                                           config=fhc_config(1152, rev=11), fbc_rev=11,
                                           ldr_port=port, tec_xform=True)
            self.sync += If(self.gxe.flip, self.gxe.config[9].eq(~self.gxe.config[9]))
            pins = platform.request("ldr")
            self.comb += [
                pins.cmd_valid.eq(port.cmd.valid), pins.cmd_we.eq(port.cmd.we),
                pins.cmd_last.eq(port.cmd.last), pins.cmd_addr.eq(port.cmd.addr),
                port.cmd.ready.eq(pins.cmd_ready),
                pins.wdata_valid.eq(port.wdata.valid), port.wdata.ready.eq(pins.wdata_ready),
                pins.wdata_data.eq(port.wdata.data), pins.wdata_we.eq(port.wdata.we),
                port.rdata.valid.eq(pins.rdata_valid), pins.rdata_ready.eq(port.rdata.ready),
                port.rdata.data.eq(pins.rdata_data),
            ]
        else:
            self.submodules.gxe = GXEngine(platform, mem_dw=mem_dw, vram_log2=20,
                                           fb_base=MAIN_RAM, config=fhc_config(1152))
            self.bus.add_master(name="gxe_fb", master=self.gxe.fb_bus)
        self.bus.add_slave("gxe_fbc", self.gxe.bus,
                           SoCRegion(origin=FBC, size=0x2000, cached=False))
        # a host port, as the SBus bridge is
        self.host = wishbone.Interface(data_width=32)
        self.bus.add_master(name="host", master=self.host)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--mem-dw", type=int, default=128)
    ap.add_argument("--ldr", action="store_true", help="a LiteDRAM native port for the VRAM")
    a = ap.parse_args()
    ios = list(IOS)
    if a.ldr:
        lg = log2_int(a.mem_dw // 8)
        ios.append(("ldr", 0,
                    Subsignal("cmd_valid", Pins(1)), Subsignal("cmd_ready", Pins(1)),
                    Subsignal("cmd_we", Pins(1)), Subsignal("cmd_last", Pins(1)),
                    Subsignal("cmd_addr", Pins(28 - lg)),
                    Subsignal("wdata_valid", Pins(1)), Subsignal("wdata_ready", Pins(1)),
                    Subsignal("wdata_data", Pins(a.mem_dw)), Subsignal("wdata_we", Pins(a.mem_dw // 8)),
                    Subsignal("rdata_valid", Pins(1)), Subsignal("rdata_ready", Pins(1)),
                    Subsignal("rdata_data", Pins(a.mem_dw))))
    platform = SimPlatform("sim", ios)
    soc = Probe(platform, a.mem_dw, a.ldr)
    out = os.path.abspath(a.out)
    os.makedirs(out, exist_ok=True)
    os.chdir(out)            # LiteX writes memory .init files here
    soc.finalize()
    v = platform.get_verilog(soc, name="probe")
    v.write("probe.v")
    with open("sources.txt", "w") as f:
        for path, lang, lib in platform.sources:
            f.write(path + "\n")
    print(f"{out}/probe.v written; regions:")
    for n, r in soc.bus.regions.items():
        print(f"  {n:10s} 0x{r.origin:08x} 0x{r.size:x}")


if __name__ == "__main__":
    main()

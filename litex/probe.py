#!/usr/bin/env python3
# SPDX-License-Identifier: CERN-OHL-S-2.0
#
# M1b probe: elaborate GXEngine inside a LiteX SoC, as SBusFPGA would hold it,
# and write the SoC's Verilog for `make litex-probe` to lint with the RTL.
#
#   probe.py OUT_DIR [--mem-dw 128]
#
# The SoC: no CPU, a 32-bit main bus, 1 MiB of main RAM (the VRAM), the FBC
# slave at a cg6_fbc-like region, the engine's MEM_DW master on the main bus
# (LiteX inserts the width converter), and a Wishbone port for a host.

import argparse
import os
import sys

from migen import *

from litex.build.generic_platform import Pins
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
    def __init__(self, platform, mem_dw):
        SoCMini.__init__(self, platform, clk_freq=int(100e6), ident="SunGXEngine probe")
        self.submodules.crg = _CRG(platform)
        self.add_ram("main_ram", origin=MAIN_RAM, size=1 << 20)
        self.submodules.gxe = GXEngine(platform, mem_dw=mem_dw, vram_log2=20,
                                       fb_base=MAIN_RAM, config=fhc_config(1152))
        self.bus.add_slave("gxe_fbc", self.gxe.bus,
                           SoCRegion(origin=FBC, size=0x2000, cached=False))
        self.bus.add_master(name="gxe_fb", master=self.gxe.fb_bus)
        # a host port, as the SBus bridge is
        self.host = wishbone.Interface(data_width=32)
        self.bus.add_master(name="host", master=self.host)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--mem-dw", type=int, default=128)
    a = ap.parse_args()
    platform = SimPlatform("sim", IOS)
    soc = Probe(platform, a.mem_dw)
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

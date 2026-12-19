# SunGXEngine

A synthesizable SystemVerilog drawing engine that software sees as the Sun
GX (cg6) accelerator: the FBC and TEC, and optionally the FHC, THC and Bt458
DAC registers. It is built from the analysis in `Inputs/doc/SunGX_Analysis`
and checked against QEMU's cg6 model (`Inputs/ref/qemu-sun3`) by
co-simulation. The goal is that all software written for a GX runs
unchanged, not silicon equivalence.

- registers: 32-bit Wishbone B4 classic slaves (FBC/TEC, and DAC/FHC/THC);
- framebuffer: a 64- or 128-bit Wishbone B4 master with bursts, or a
  LiteDRAM native port;
- for Sun-3_FPGA (P4 GX on a Sun-3/60) and SBusFPGA (SBus cg6), at 100 MHz
  on Artix-7.

`doc/interface.md` is the integration contract. The boards' integration is
done in their own projects, with a guide for each: `doc/porting-sbusfpga.md`
and `doc/porting-sun3fpga.md`. `doc/PLAN.md` holds the plan and milestones.
`doc/errata.md` lists where sources disagree and what was chosen.

## Status

M0 to M12 are done. M13, the integration on the boards, is open: the LiteX
wrapper (`litex/gxe.py`) is written and elaborates in a LiteX SoC. Still to
do: the Sun-3_FPGA P4 card top, and running on the hardware.

The engine has:

- rectangle DRAW, BLIT in any overlap direction, FONT (COLOR1 and COLOR8,
  reads too), the full raster-op model, plane and pixel masks, patterns;
- points, lines, triangles and quads (`HAS_POLY`), with the spec's status
  classification;
- double buffering (`DBUF`) and PICK (HRMONO and LINEAR report the
  exception instead: errata #15);
- the TEC's transform pipeline (`HAS_TEC_XFORM`): matrices, clip check,
  perspective divide, autoload into the FBC;
- the single-chip boards' THC timing, STRAP and MISC (`FBC_REV` 5-8 and 11:
  LSC, TurboGX, TurboGX+), up to 8 MiB of VRAM.

`make ooc` (Vivado, place and route, out of context), Artix-7 -1:

| Part | `MEM_DW` | Configuration | Fmax (MHz) | LUTs |
|---|--:|---|--:|--:|
| XC7A100T | 64 | sys regs, rasteriser | 117.5 | 9,372 |
| XC7A35T | 128 | rasteriser, no sys regs | 114.9 | 9,867 |
| XC7A100T | 64 | TurboGX+, 4 MiB, transforming TEC | 112.6 | 11,367 |
| XC7A35T | 128 | TurboGX+, 4 MiB, transforming TEC, no sys regs | 111.5 | 11,854 |

## Testing

The regression (`tb/`) checks the RTL against a reference model written from
gx-spec: 92 tests in each of 24 configurations (`make test-all`).
Register traces recorded in QEMU (PROMs, SunOS) replay into both.

The co-simulation (`cosim/`, `cosim/README.md`) runs whole systems in
QEMU with the Verilated engine as the card's FBC and TEC, and compares the
screen and VRAM with QEMU's own FBC:

| Machine | Software | Result |
|---|---|---|
| Sun-3/60, P4 GX | PROM 3.0.1, SunOS 4.1.1, SunView, OpenWindows 2.0, sundiag's `cg6test` | identical |
| Sun-3/60, P4 GX | SunOS 4.1.1's XGL 1.1 demos in OpenWindows 2.0 (QEMU's GX cannot draw them: no TEC transforms) | drawn; the RTL's traces match the reference model |
| SPARCstation 5, TurboGX+ | SunOS 4.1.4, OpenWindows 3, `cg6test` with double buffering | identical |
| SPARCstation 5, TurboGX+ | Solaris 2.4: console, OpenWindows 3.4 | identical |
| SPARCstation 5, TurboGX+ | Solaris 2.4: XGL 3.1's test suite (DDK), against images taken on a real cg6 | 605 of 611 tests pass (`doc/solaris.md`) |
| SPARCstation 5, TurboGX+ | NetBSD 11.1: wsdisplay console, X.Org's `suncg6` (EXA) | identical |
| SPARCstation 5, GX | our own FCode PROM (`cosim/fcode`): 1920x1080, 8 MiB | identical |

## Building and testing

Needs Verilator 5, a C++14 compiler and Python 3; Yosys and Icarus for
`make synth` / `make lint-icarus`; Vivado for `make ooc`; LiteX for
`make litex-probe`.

```sh
git submodule update --init
. scripts/env.sh
make test                 # MEM_DW=64 VRAM_LOG2=20, sys regs and rasteriser
make test MEM_DW=128 HAS_SYS_REGS=0 MEM_PORT=litedram   # other configurations
make test FBC_REV=11 VRAM_LOG2=22 HAS_TEC_XFORM=1       # a TurboGX+ with the TEC
make test-all             # all of them
make lint synth
make ooc                  # Fmax and area
```

The co-simulation builds QEMU under `work/` (`make qemu`, network needed
once). The Sun-3 workloads need nothing more. The SPARCstation 5 ones need
Sun's OBP, the TurboGX+ PROM and the SunOS 4.1.4 or Solaris 2.4 CDs in
`Inputs/OS/`, which are Sun's and never committed. NetBSD's setup downloads
its CD itself. `CLAUDE.md` lists the commands.

## Licence

RTL and testbench: CERN-OHL-S-2.0 (`LICENSES/`). The simulation kernel
and bus models in `tb/cpp/{sim,test,wb}.*` come from Wish7990 by way of
RD5480, MIT. The FCode PROM `cosim/fcode/gx.fth` comes from SBusFPGA's cg6
driver, GPL-2.0; `cosim/qemu-patches` are GPL-2.0-or-later, like the QEMU
files they change.

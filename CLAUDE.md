# CLAUDE.md

Guidance for Claude Code in this repository.

## What this is

A synthesizable SystemVerilog engine that software sees as the **Sun GX
(cg6)** accelerator. It has a 32-bit Wishbone B4 classic slave for FBC/TEC,
an optional one for DAC/FHC/THC (`HAS_SYS_REGS`), and a 64/128-bit Wishbone
master or LiteDRAM native port to VRAM. It targets Sun-3_FPGA (XC7A100T, the whole
Sun-3) and SBusFPGA (XC7A35T) at 100 MHz, so ≥110 MHz out of context on
Artix-7 -1. The goal is full software compatibility, not silicon
equivalence. The engine does not hold the bus unless an answer must wait.

`doc/PLAN.md` holds the plan and milestones. `doc/interface.md` is the
contract. `doc/errata.md` lists the disagreements.

## Where answers come from

- **gx-spec** (`Inputs/doc/SunGX_Analysis`) is the authority on registers and
  semantics; `generated/gx-registers.json` and `generated/gx_regs.h` are its
  machine-readable form. The testbench takes offsets from `gx_regs.h`, the
  RTL from `src/gxe_pkg.sv`, and `layout_` tests pin the package to the JSON.
- **QEMU's cg6** (`Inputs/ref/qemu-sun3`) is the co-simulation reference
  and decides behaviour where the spec leaves room. It is GPL: cross-check
  only, never copy.
- `Inputs/` holds submodules and is read-only: never edit them.
- A disagreement between sources is a finding for `doc/errata.md`.
- Sister project `~/RD5480Blitter` is the template: structure, testbench,
  memory master, co-simulation.

## Commands

Source `scripts/env.sh` first: the host is shared (4 cores / 16 GiB).

```sh
make test                  # MEM_DW=64 VRAM_LOG2=20 CHUNK=32 HAS_SYS_REGS=1 HAS_POLY=1
make test T=blit FLAGS=-v  # a subset, with notes
make test MEM_DW=128 VRAM_LOG2=22 HAS_SYS_REGS=0
make test MEM_PORT=litedram  # the VRAM over a LiteDRAM native port (DDR3 model)
make test DBUF=1 VRAM_LOG2=21  # two buffers, buffer 1 in the VRAM's upper half
make test HAS_TEC_XFORM=1   # the TEC transforms (tec_ tests; they skip without it)
make test VRAM_LOG2=23 FBC_REV=11  # 8 MiB, the most an SBus GX's map holds
make test FBC_REV=11 VRAM_LOG2=22  # a single-chip GX (TurboGX+; 5-8 the LSC): STRAP, load-clock timing, dbuf.c's MISC
make test-all              # every configuration in TEST_ALL; build/test-*.log
make wave T=<test>         # build/waves/<test>.vcd
make lint                  # Verilator -Wall over 18 parameter sets: must stay silent
make lint-icarus           # Icarus parse
make synth                 # Yosys elaboration of every module
make qemu                  # QEMU with the cg6 model (Sun-3 P4, and SBus on a SPARCstation 5), under work/ (needs network once)
make traces                # record PROM 3.0.1 (and, with the SunOS disk, OpenWindows; with Inputs/OS, the TurboGX PROMs) traces for trace_ tests
make litex-probe           # litex/gxe.py in a LiteX SoC: generate, lint, elaborate (LITEX_PYTHON)
make ooc                   # Vivado out of context, place and route: Fmax and area (OOC_CFGS); gate 110 MHz
make cosim                 # QEMU with the RTL as its FBC vs QEMU's own (cosim/README.md)
cosim/setup-sunos.sh; cosim/run-cosim.py sunos sunview   # SunOS 4.1.1 and SunView
make -C cosim/rtl HAS_TEC_XFORM=1; cosim/run-cosim.py xgl-mandelbrot xgl-sphere xgl-logo   # SunOS 4.1.1's XGL demos: RTL only, traces for trace_xgl_*
cosim/setup-ss5.sh; make -C cosim/rtl FBC_REV=11 VRAM_LOG2=22; cosim/run-cosim.py ss5-cg6test ss5-openwin   # SS-5, TurboGX+, SunOS 4.1.4
cosim/setup-sol24.sh; cosim/setup-denizen.sh; cosim/run-cosim.py sol24-console sol24-openwin   # Solaris 2.4 (doc/solaris.md)
make -C cosim/rtl FBC_REV=11 VRAM_LOG2=22 HAS_TEC_XFORM=1 DBUF=1; cosim/run-cosim.py --denizen ALL sol24-denizen   # XGL's test suite, hours
cosim/setup-netbsd.sh; cosim/run-cosim.py netbsd-console netbsd-x11   # NetBSD 11.1: cgsix.c's console, X's suncg6 (EXA)
make -C cosim/fcode MODE=1920x1080x60; cosim/run-cosim.py --rom work/fcode/gx-1920x1080x60-4M.bin ss5-openwin   # our FCode PROM (toke), any mode
                           # 8 MiB: cosim/rtl VRAM_LOG2=23, cosim/fcode VMSIZE=8, run-cosim.py --vram 8
```

`trace_` tests replay QEMU's register traffic into the DUT and compare reads
and the final VRAM with QEMU's. Without `work/traces` they log that and pass.
The Sun-3 traces need a two-chip build with 1 MiB (`trace_xgl_*` also `HAS_TEC_XFORM=1`: QEMU cannot
draw XGL, so their traces are the RTL's own, from `run-cosim.py xgl-*`); the TurboGX ones
`FBC_REV=11` with 1 MiB (`tgx`) or 4 MiB (`tgxplus*`), and their VRAM is
checked against the model only (errata #25).
The traces carry Sun's PROM font and stay in `work/`, uncommitted.
`work/sbusfpga` is a shallow clone of SBusFPGA, for reference (M1b).

## Layout

- `src/gxe_pkg.sv`: offsets, fields, `cmd_t`/`attr_t`.
- `src/gxe_fbc.sv`: FBC/TEC slave, classifier, command and attribute queues.
- `src/gxe_sys.sv`: DAC, FHC, THC, timing (and the single-chip THC, `FBC_REV` ≥ 5).
- `src/gxe_engine.sv`: DRAW, BLIT and FONT, per bus word.
- `src/gxe_edge.sv`: one quad edge walked a scan line at a time (`HAS_POLY`).
- `src/gxe_tec.sv`, `src/gxe_tec_fpu.sv`: the TEC transform pipeline and its
  36-bit arithmetic (`HAS_TEC_XFORM`).
- `src/gxe_wbm.sv`: Wishbone master (from RD5480).
- `src/gxe_litedram.sv`: LiteDRAM native port in its place (`LITEDRAM`, from RD5480).
- `src/gxe_top.sv`.
- `litex/gxe.py`: LiteX wrappers; `litex/probe.py`: the M1b probe SoC.
  `doc/porting-sbusfpga.md`, `doc/porting-sun3fpga.md`: integration guides
  for the two boards, whose projects do the integration.
- `doc/solaris.md`: Solaris 2.4, what its SDK and DDK hold for the GX, XGL and
  its test suite (denizen).
- `tb/sv/tb_top.sv`: wiring, plus the `layout_vals` export, in the same order as
  `tb/cpp/tests/layout_names.inc`.
- `tb/cpp/ref_gx.*`: the reference model, written from gx-spec. Never derive
  it from the RTL. `tb/cpp/ref_tec.*`: its TEC, from the TEC manual.
- `tb/cpp/gx_driver.*`: register access and gx-spec 10 recipes. With a mirror
  set, every FBC/TEC access goes to the model too and reads are compared.
- `tb/cpp/gx_check.*`: VRAM comparison.
- `tb/cpp/ldr.*`: LiteDRAM port model with DDR3 timing (from RD5480).
- Tests: `tb/cpp/tests/test_*.cpp`, prefixes `infra_ layout_ reg_ draw_ blit_ font_
  mem_ recipe_ bus_ trace_ perf_ tec_`.

## Conventions (as RD5480)

- `always_ff` / `always_comb`; synchronous active-high reset; `_i`/`_o`
  suffixes; two-space indent; package items as `gxe_pkg::NAME`, no import.
- Yosys: no `return`, no whole unpacked array assignments, no `$bits(type)`.
- Icarus: no variable part-select of a struct member; copy it to a wire first.
- SPDX header on every source file; British spelling.
- Every milestone writes its tests first. Random tests must also check how
  much they actually drew.
- Commit only when asked.

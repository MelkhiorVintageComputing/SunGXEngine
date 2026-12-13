# SunGXEngine

A synthesizable SystemVerilog drawing engine that software sees as the Sun
GX (cg6) accelerator: the FBC and TEC, and optionally the FHC, THC and Bt458
DAC registers. It is built from the analysis in `Inputs/doc/SunGX_Analysis`
and checked against QEMU's cg6 model (`Inputs/ref/qemu-sun3`) by
co-simulation.

- registers: 32-bit Wishbone B4 classic slaves (FBC/TEC, and DAC/FHC/THC);
- framebuffer: 64- or 128-bit Wishbone B4 master with bursts (a LiteDRAM
  native port is planned);
- for Sun-3_FPGA (P4 GX on a Sun-3/60) and SBusFPGA (SBus cg6), at 100 MHz
  on Artix-7.

`doc/interface.md` is the integration contract. `doc/PLAN.md` holds the plan
and milestones. `doc/errata.md` lists where sources disagree.

## Status

M0 (scaffolding) is done; M1 to M4 (registers, rectangle DRAW, BLIT, FONT)
are implemented and pass the regression against the reference model. Next:
co-simulation with QEMU (M5), then the polygon rasteriser (M6).

## Building and testing

Needs Verilator 5, a C++14 compiler and Python 3; Yosys and Icarus for
`make synth` / `make lint-icarus`.

```sh
git submodule update --init
. scripts/env.sh
make test                 # MEM_DW=64 VRAM_LOG2=20
make test MEM_DW=128      # other configurations
make test-all             # all of them
make lint synth
```

## Licence

RTL and testbench: CERN-OHL-S-2.0 (`LICENSES/`). The simulation kernel
and bus models in `tb/cpp/{sim,test,wb}.*` come from Wish7990 by way of RD5480, MIT.

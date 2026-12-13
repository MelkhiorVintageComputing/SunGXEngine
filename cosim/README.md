# Co-simulation

The regression in `tb/` checks the engine against a model written from the
spec. This checks it inside the machine: QEMU's Sun-3/60 with a GX, running
Sun's PROM 3.0.1, SunOS 4.1.1 and SunView, with the Verilated SunGXEngine as
the card's FBC and TEC (after RD5480's `cosim/`). The screen must end up
identical to the one QEMU's own FBC draws.

This loop is separate and slower, and not part of `make test`. Nothing in
`src/` or `tb/` depends on it.

## Running it

```sh
make qemu                       # QEMU under work/, with cosim/qemu-patches applied
make cosim                      # the library, its self test, then boot and scroll
cosim/setup-sunos.sh            # once: SunOS 4.1.1 on work/sunos/disks/sunos411.img
cosim/run-cosim.py sunos sunview
```

| Workload | What | FBC/TEC accesses |
|---|---|--:|
| `boot` | PROM 3.0.1 to the banner and the `>` prompt | 43,023 |
| `scroll` | then `kb` typed 12 times: the console scrolls | 340,866 |
| `sunos` | SunOS 4.1.1 boots, root logs in, `ls -l /` and `ls -l /usr/bin` scroll the console | 1,565,177 |
| `sunview` | SunView with a console and a shelltool; the same listings in the shelltool | 815,766 |

`setup-sunos.sh` runs qemu-sun3's unattended installer from a tree of links
in `work/sunos`, so that nothing is written into `Inputs/`. The SunOS
workloads boot the disk with QEMU's `-snapshot`: every run starts from the
same disk. They type on QEMU's keyboard and wait for the card to be quiet
after each line. SunView gets a `.sunview` without the clock, whose hands
would differ between the two runs.

Each workload runs twice: with QEMU's FBC (`work/runs/<w>-ref.*`) and with the
RTL (`<w>-rtl.*`). Each run leaves `.ppm` (the screen), `.vram` and `.trace`.
The runner fails if the screens or VRAMs differ, or if register reads differ
in a way `doc/errata.md` does not explain (`KNOWN` in `run-cosim.py`).

## How it fits together

- `qemu-patches/0001-*.patch` (GPL-2.0-or-later, like the file it changes):
  with `GXE_RTL` naming the library, `hw/display/cg6.c` sends every FBC/TEC
  access to the RTL. It also passes on FHC.CONFIG and one vertical blank per
  frame, and marks what the RTL drew for the display. DAC, FHC and THC stay
  QEMU's, as they do on SBusFPGA. The patch carries a copy of `gxe_rtl.h`.
- `rtl/gxe_rtl.h` (MIT) is the C ABI, version-checked at load.
  `rtl/gxe_rtl.cpp` is `tb/sv/tb_top.sv` with the testbench's kernel and
  Wishbone models, over QEMU's VRAM. An access runs until it completes and
  the engine is idle again. The CPU and the engine share the VRAM, as D2 (a)
  has it.
- `rtl/selftest.cpp` drives the library through `dlopen`, with no QEMU:
  - random fills, copies and FONT traffic against the reference model;
  - the dirty range and moving VRAM (`gxe_rtl_set_vram`);
  - the recorded PROM trace, if `work/traces` has it, against QEMU's VRAM.

  Run it first when the guest misbehaves: it has one unknown instead of three.

Environment, for QEMU:

| Variable | Effect |
|---|---|
| `GXE_RTL` | path of `libgxertl.so`; unset: QEMU's own FBC |
| `GXE_RTL_CHECK=1` | QEMU's FBC also runs, on a scratch VRAM; register reads that differ are listed once per register and bit pattern, with counts at exit |
| `GXE_RTL_TRACE=1` | the library logs every access and how many clocks it took |

`make -C cosim/rtl MEM_DW=128` builds the 128-bit engine instead, and
`HAS_POLY=0` the engine without the rasteriser.

## Results (2026-12-13)

MEM_DW = 64, HAS_POLY = 1 (`make -C cosim/rtl HAS_POLY=0` for the other):

| Workload | Screen and VRAM vs QEMU | Clocks | Longest access | Reads that differ |
|---|---|--:|--:|---|
| boot | identical | 921,284 | 274,507 | none |
| scroll | identical | 22,722,855 | 333,701 | none |
| sunos | identical | 32,000,472 | 333,701 | none |
| sunview | identical | 29,845,142 | 408,607 | none |

The four take 9 minutes together. The SunView run found errata #11
(undefined register bits read back).

With HAS_POLY = 0, STATUS differs 1,226 and 9,742 times in its DRAW_HW/SW
bits (errata #7); screens and VRAM are identical either way.

Clock counts move by a few clocks between runs: the vertical blanks fall
at different points of QEMU's real-time clock.

The longest access (3.3 ms at 100 MHz) is a FONT write behind a full-screen
clear or scroll; see `doc/interface.md` on waits.

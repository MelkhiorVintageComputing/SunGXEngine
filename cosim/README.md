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
| `sunview-mouse` | SunView with the mouse: drag the shelltool down by its frame, hold the root menu open | 462,024 |
| `cg6test` | sundiag's cg6 test from the console: each section compares the card with pixrect's memory model and stops at the first difference; ends with `cg6test status 0` | 3,229,998 |
| `openwin` | OpenWindows 2.0: xnews, olwm, a cmdtool, the File Manager | 586,576 |
| `openwin-mouse` | OpenWindows with the mouse: drag the File Manager by its title bar, hold olwm's workspace menu open | 590,907 |

`setup-sunos.sh` runs qemu-sun3's unattended installer from a tree of links
in `work/sunos`, so that nothing is written into `Inputs/`. The SunOS
workloads boot the disk with QEMU's `-snapshot`: every run starts from the
same disk. They type on QEMU's keyboard and wait for the card to be quiet
after each line. SunView gets a `.sunview` without the clock, whose hands
would differ between the two runs.

Each workload runs twice: with QEMU's FBC (`work/runs/<w>-ref.*`) and with the
RTL (`<w>-rtl.*`). Each run leaves `.ppm` (the screen), `.vram` and `.trace`.
The runner fails if the VRAMs differ, or if register reads differ in a way
`doc/errata.md` does not explain (`KNOWN` in `run-cosim.py`), or if the
screens differ anywhere but in one 32×32 box. The screen is VRAM through
QEMU's own palette and hardware cursor, and where OpenWindows leaves the
pointer depends on timing.

The guest runs at the host's pace, and the RTL makes card accesses slower,
so processes can interleave differently in the two runs (the OpenWindows
command streams do). The result must still be the same.

Mouse steps are lines starting with `!` in `--keys` (`scripts/qemu-trace.py`).
`!move` sends a 4-pixel step only once the guest has dealt with the last
one (card traffic, then a moment of quiet). SunView and xnews accelerate the
pointer by how many steps arrive together: paced by the clock instead, the
slower RTL run let steps pile up and menus opened a few pixels away from
QEMU's.

To find the command behind a difference, record the workload's register
trace (`scripts/qemu-trace.py work/traces/openwin ...`, the same `--keys`),
then `GXE_TRACE_WATCH=x,y make test T=trace_openwin FLAGS=-v` lists the
trace lines after which the model's pixel (x, y) changed. `trace_openwin`
replays that trace into the RTL and the model; it skips if the trace is
absent.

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
`HAS_POLY=0` the engine without the rasteriser. `HAS_TEC_XFORM=1` builds the
engine whose TEC transforms: QEMU's only stores, so TEC data reads, and
whatever xnews draws from them, then differ by design (doc/errata.md #16).
The library is rebuilt whenever the configuration changes.

## Results (2026-12-13)

MEM_DW = 64, HAS_POLY = 1 (`make -C cosim/rtl HAS_POLY=0` for the other):

| Workload | Screen and VRAM vs QEMU | Clocks | Longest access | Reads that differ |
|---|---|--:|--:|---|
| boot | identical | 594,965 | 136,807 | none |
| scroll | identical | 15,320,699 | 222,470 | none |
| sunos | identical | 22,960,146 | 222,470 | none |
| sunview | identical | 21,511,943 | 270,907 | none |
| sunview-mouse | identical | 14,704,040 | 270,907 | none |
| cg6test | identical, status 0 | 37,716,607 | 270,907 | none |
| openwin | identical but for the pointer | 14,536,026 | 222,470 | none |
| openwin-mouse | identical | 15,418,959 | 222,470 | none |

Clocks are the engine's at 0 wait states, after M8's throughput work (about
a third fewer than before it). `cg6test` takes 6 minutes (both runs). The SunView run found errata #11 (undefined register bits read back). The
OpenWindows run found errata #12: software writes VRAM right after FONT
without waiting for BUSY, and `busy_o` had a one-clock hole after a FONT
write's ACK.

With HAS_TEC_XFORM = 1 (2026-12-14): `cg6test` ends with status 0 and the
screen and VRAM are identical to QEMU's, though 532,803 TEC data reads
differ (sundiag's sine test reads the points' screen coordinates; QEMU
answers 0). In `openwin`, xnews's TEC reads differ, and the final VRAM
differs in 6 pixels: a mark QEMU leaves left of the Wastebasket icon is not
drawn (doc/errata.md #16).

With HAS_POLY = 0, STATUS differs 1,226 and 9,742 times in its DRAW_HW/SW
bits (errata #7); screens and VRAM are identical either way.

Clock counts move by a few clocks between runs: the vertical blanks fall
at different points of QEMU's real-time clock.

The longest access (3.3 ms at 100 MHz) is a FONT write behind a full-screen
clear or scroll; see `doc/interface.md` on waits.

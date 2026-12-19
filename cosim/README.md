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

## XGL: SunOS 4.1.1's demos

SunOS 4.1.1 ships XGL 1.1 (`/usr/lib/libxgl.so.1.1`) and three demos built
with it, `/usr/demo/XGL/SRCS`: `mandelbrot`, `test_sphere` and `xgl_logo`,
XView programs for OpenWindows. XGL has a GX pipeline of its own: it maps
the FBC and TEC, and sends every point through the TEC's transforms, which
QEMU's GX does not have (errata #16). On QEMU none of the demos draws:
mandelbrot's canvas stays black, test_sphere shows one large triangle, and
xgl_logo nothing. So these workloads run on the RTL alone, with the TEC
transforms, and record its register trace into `work/traces`. The
`trace_xgl_*` tests replay that into the RTL and the reference model, whose
TEC is written from the TEC manual, and compare every read and the VRAM.

```sh
make -C cosim/rtl FBC_REV=1 VRAM_LOG2=20 HAS_TEC_XFORM=1
cosim/run-cosim.py xgl-mandelbrot xgl-sphere xgl-logo   # about 8 minutes each
make test T=trace_xgl HAS_TEC_XFORM=1                   # under a minute
```

| Workload | What | FBC/TEC accesses |
|---|---|--:|
| `xgl-mandelbrot` | the Fractal Demo: the set at its coarsest sample size (32 pixels) | 620,887 |
| `xgl-sphere` | test_sphere: 648 triangles unshaded, then facet shading from its menu, redrawn | 700,399 |
| `xgl-logo` | xgl_logo: three clicks on Step (the first gives the window focus), the logo's wire frame in perspective | 603,455 |

Each starts the demo from `/.openwin-init`. The menu steps of `xgl-sphere`
depend on the pointer landing on the right items. The screen is in
`work/runs/<w>-rtl.ppm`.

How XGL uses the GX, from the traces:

- mandelbrot's blocks are rectangles through the TEC's 2-D matrix,
  autoloaded into the FBC and drawn by it. The replay's VRAM is the
  co-simulation's, byte for byte.
- xgl_logo's lines go the same way, and its VRAM also matches.
- test_sphere writes each vertex to the TEC's float triangle port (z, y,
  then x, which starts the transform). It reads DATA10 and CLIPCHECK, then
  MISC for the autoload INDEX, then the triangle's three vertices back from
  the FBC's X/Y registers. It never issues DRAW: the CPU fills and shades
  the triangle in VRAM. The replay checks the readbacks; its VRAM lacks the
  sphere, about 104,000 bytes, and is compared with the model only.

Once, in a session driven by hand, one facet of the shaded sphere came out
red (a back face) and its neighbours in other greys. It did not recur in
four traced runs, so its cause is unknown. One candidate, unconfirmed: the
kernel's context switch (`cg6_cntxsave` and `cg6_cntxrestore` on a page
fault) does not restore MISC.INDEX. A MISC write loads INDEX only with
INDEX_MOD, which reads 0 (gx-spec, QEMU and the RTL agree). So if another
process's autoloads move INDEX between XGL's x write and its MISC read, XGL
reads the wrong vertex slots. Each traced run had 30 to 38 context switches
while the sphere drew, none in that window.

## The SPARCstation 5 and its TurboGX+

The single-chip GX (`FBC_REV` 11, 4 MiB) runs in QEMU's SPARCstation 5,
with Sun's OBP 2.15 (`Inputs/OS/ss5.bin`), the TurboGX+ FCode PROM
(`SUNW,501-2253.bin`) and SunOS 4.1.4 (Solaris 1.1.2) installed from
`Inputs/OS/Solaris1_1_2.iso`. None of these are committed.

```sh
make qemu                                   # with cosim/qemu-patches 0001-0005
cosim/setup-ss5.sh                          # once, about 3 minutes: work/ss5
make -C cosim/rtl check FBC_REV=11 VRAM_LOG2=22
cosim/run-cosim.py ss5-cg6test ss5-openwin
```

| Workload | What | FBC/TEC accesses |
|---|---|--:|
| `ss5-cg6test` | sundiag's cg6 test on `/dev/cgsix0`; with 4 MiB and hardware double buffering it also runs `dbuf.c` (buffer 1, 100 flips); ends with `cg6test status 0` | 6,379,027 |
| `ss5-openwin` | OpenWindows 3: xnews, olwm, the console cmdtool, the File Manager; then `ls -l /etc /usr/bin` scrolls the console cmdtool | 354,759 |

`setup-ss5.sh` does what suninstall would, from the miniroot's shell,
through `ss5-console.py`, which drives QEMU through a serial port as an
expect script would (`REGEX=>TEXT` steps; see its header). It saves two
NVRAMs as well: QEMU's is not in OBP's format, so OBP would otherwise start
from its defaults every time. `qemu-patches/0003` loads one
(`-M SS-5,nvram=FILE`). `nvram.bin` puts the console on ttya (the install);
`nvram-gx.bin` gives it to the GX's keyboard and screen, as xnews needs
(`/dev/kbd`, `/dev/fb`). The ss5 workloads use the second and drive a root
shell on ttyb, where the install enabled a login.

Two traps on the way. SunOS 4.1.4 expects 512-byte CD blocks
(`scsi-cd,physical_block_size=512`; otherwise "data_ovr"). And it spins
in `rc.boot` (before "le0: AUI Ethernet") unless OBP has first tried a
network boot, as its defaults do; so both NVRAMs boot from `net disk`.
That network boot fails at once (QEMU's LANCE fails OBP's loopback test),
and OBP goes on to the disk.

The console text is no workload here: the TurboGX PROM and the kernel
draw it into VRAM themselves (errata #25). Nor is the screen settling a
sign that a step is done: the guest writes VRAM directly, and the RTL's
slower accesses change the pace. So the steps wait for the guest (a prompt,
or `/.openwin-init` writing to ttyb), and `^quiet N` waits for N seconds of
still VRAM only at the end. OW3's Help Viewer is left out: it renders its
page through Display PostScript at its own pace, and two QEMU runs end with
different pages.

Reads that differ, and why (`KNOWN_SS5` and the TEC rule in `run-cosim.py`):
MISC's buffer fields, which are dbuf.c's in the engine and the 1988 ones in
QEMU (errata #22); and in `ss5-cg6test` the kernel's context save reading
TEC DATA registers through VDC INTERNAL1, whose second words the engine
keeps apart (0 when never written) and QEMU does not (errata #16).

`--rtl-only ss5-cg6test` runs the RTL alone and judges by cg6test's status,
for builds QEMU cannot match: with `DBUF=1` the engine has two buffers where
QEMU's GX has one.

Results (2026-12-14, MEM_DW = 64): both workloads identical in screen and
VRAM, with no reads differing but those above. `ss5-cg6test` takes 61.4
million clocks, `ss5-openwin` 11.2 million; the longest access is 270,907
clocks. With `DBUF=1` (RTL only), cg6test ends with status 0 after
`dbuf.c`'s tests in buffer 1 and its 100 flips (MISC bit 24, flip pending,
read 310,775 times while it waits for the vertical blanks); 97.8 million
clocks, longest access 441,358.

### Our own FCode PROM

`fcode/gx.fth` is an FCode PROM for the SBus GX that takes its display mode
and VRAM size as parameters, so the card is not limited to the modes of
Sun's boards. It comes from SBusFPGA's cg6 driver (GPL-2.0, as is this file):
the console is OBP's `fb8` text, cleared and scrolled by the FBC. It sets up
the THC, the DAC and the FBC as the TurboGX+ PROM does (`make traces`
recorded that), and creates the properties SunOS's cgsix driver reads:
`width`, `height`, `linebytes`, `vmsize`, `dblbuf` and the timing.
`fcode/mode.py` turns a mode into `params.fth`, including the THC's
single-chip timing registers (errata #24). For 1152x900 at 66 Hz they are
the TurboGX+ PROM's own values. Its modes are the TurboGX+ PROM's (from
1024x768x60 to 1600x1280x76) and 1920x1080x60, with CEA-861's 148.5 MHz
clock and 2200 x 1125 total, but the line's blanking split 88/40/152 (not
88/44/148) to count in 8-pixel load clocks. 1920x1080 fits twice in 4 MiB:
each buffer is half the VRAM, 2 MiB, and the screen 2,073,600 bytes.
`qemu-patches/0004` has QEMU's GX follow: its screen takes the size the
timing registers give, and CONFIG's width codes 1920 and 2048 set its pitch.
It also allows 8 MiB of VRAM (`vram-size=8`), which no Sun board had: from
the VRAM's offset, `0x800000`, it fills the card's 16 MiB window. 16 MiB
would not fit, and SunOS's cgsix maps 8 MiB at most anyway.

```sh
make -C cosim/fcode MODE=1152x900x66 VMSIZE=4   # toke (fcode-utils): work/fcode/gx-1152x900x66-4M.bin
cosim/run-cosim.py --rom work/fcode/gx-1152x900x66-4M.bin ss5-cg6test ss5-openwin
make -C cosim/fcode MODE=1920x1080x60
cosim/run-cosim.py --rom work/fcode/gx-1920x1080x60-4M.bin ss5-cg6test ss5-openwin
make -C cosim/rtl FBC_REV=11 VRAM_LOG2=23; make -C cosim/fcode MODE=1152x900x66 VMSIZE=8
cosim/run-cosim.py --vram 8 --rom work/fcode/gx-1152x900x66-8M.bin ss5-cg6test ss5-openwin
```

SunOS 4.1.4 sees `cgsix0: screen 1152x900, double buffered, 4M mappable,
rev 11`, as with Sun's PROM. With this PROM the console's scrolling is FBC
work, which Sun's PROM does not use (errata #25).

Results (2026-12-14, MEM_DW = 64): both workloads pass, with the reads
listed above. `ss5-cg6test` takes 61.1 million clocks, `ss5-openwin` 11.0 to
11.3 million. Once in four QEMU runs, `ss5-openwin` ends with one more
entry in xnews's off-screen pixmap cache (rows 3200-3263, below the
screen): the guest itself, as two runs on QEMU's own FBC show, with
identical screens. Run it again when only that differs.

At 1920x1080 SunOS sees `cgsix0: screen 1920x1080, double buffered, 4M
mappable, rev 11`, and both workloads pass, screen and VRAM identical:
`ss5-cg6test` 3.0 million accesses, 51.1 million clocks, longest access
538,927 clocks (a 1920-pixel-wide copy); `ss5-openwin` 12.3 million clocks.
cg6test skips `dbuf.c` there ("Resolution not supported for double
buffering"): it knows the widths 1024, 1152 and 1280 only, and writes
CONFIG's width code itself.

With 8 MiB (`VRAM_LOG2 = 23`) SunOS sees `8M mappable`, and both workloads
pass at 1920x1080 and `ss5-openwin` at 1152x900. Only xnews uses the VRAM
past the screen, for its pixmap cache near the end of what the cgsix driver
calls accessible (`vmsize` MiB / width lines), but never at or past line
4096. At 1152x900 that puts it at lines 3840-3903, 4.2 MiB in, so beyond
4 MiB. At 1920 wide, where 8 MiB gives 4369 lines, it caches nothing
off screen.

## Solaris 2.4

The same SPARCstation 5 and TurboGX+ run Solaris 2.4 (SunOS 5.4), installed
from `Inputs/OS/solaris_2.4_sparc.iso` with the CD's 36 patches, after
SunLEOEngine's recipe. XGL 3.1, the 3D library of Solaris 2.4, drives the GX's
TEC directly, and the Driver Developer Kit's test suite for it, denizen, checks
what it draws against images taken on a real cg6. `doc/solaris.md` has what
the kits hold and the results.

```sh
make qemu                                   # with cosim/qemu-patches 0001-0005
cosim/setup-ss5.sh                          # its NVRAMs
cosim/setup-sol24.sh                        # once, about 40 minutes: work/sol24
cosim/setup-denizen.sh                      # once: denizen, from the DDK, onto that disk
make -C cosim/rtl FBC_REV=11 VRAM_LOG2=22
cosim/run-cosim.py sol24-console sol24-openwin
make -C cosim/rtl FBC_REV=11 VRAM_LOG2=22 HAS_TEC_XFORM=1 DBUF=1
cosim/run-cosim.py --denizen ALL sol24-denizen   # hours; the default is the line area
```

| Workload | What |
|---|---|
| `sol24-console` | boot to a root shell on ttyb, list `/etc` and `/usr/bin` on the GX console |
| `sol24-openwin` | OpenWindows 3.4: the X11R5 server, olwm, the console cmdtool, the listing in it |
| `sol24-denizen` | denizen's areas (`--denizen`, `ALL` for all 25), on the RTL alone with `HAS_TEC_XFORM = 1`; the images of the tests that fail are kept in `work/runs/sol24-denizen-rtl.img/` with Sun's and a difference map |

`sol24-denizen` needs the transforming TEC: QEMU's only stores what it is
given, so XGL draws little or nothing on it (with QEMU's own FBC, 10 of the
27 line tests fail). `DBUF = 1` gives XGL the two buffers the PROM promises
(`dblbuf`); `qemu-patches/0005` shows the VRAM's halves where XGL looks for
them (errata #28) and answers the TEC page's LINECOUNT and VDS from QEMU's
THC (errata #27). Without it the first double-buffered test (`ras4`) takes
XGL past the end of QEMU's 4 MiB of VRAM, and Solaris reboots.

`cosim/denizen-img.py` decodes denizen's `.img` files and compares two by
colour (each machine allocates colour indices its own way).

## NetBSD

NetBSD 11.1/sparc on the same machine. Its `cgsix` driver
(`sys/dev/sun/cgsix.c`) draws the wsdisplay console with the FBC itself, and
X.Org's `suncg6` driver (`xf86-video-suncg6`, EXA) accelerates X: code
written apart from Sun's, and the one SBusFPGA's `cg6_accel` emulates today.

```sh
make qemu                                   # with cosim/qemu-patches 0001-0005
cosim/setup-netbsd.sh                       # once, about 10 minutes: the CD (350 MB), work/netbsd
make -C cosim/rtl FBC_REV=11 VRAM_LOG2=22
cosim/run-cosim.py netbsd-console netbsd-x11
```

| Workload | What | FBC/TEC accesses |
|---|---|--:|
| `netbsd-console` | boot to a root shell on ttyb, list `/bin` and `/usr/bin` on the GX console | 765,498 |
| `netbsd-x11` | the same boot, then X: an xterm lists `/bin` and `/usr/bin`, then ctwm starts | 225,009 |

What the drivers use (a trace of `netbsd-x11`, `GXE_RTL_TRACE=1`). The
console: Gallant 12x22 (sparc's GENERIC has no anti-aliased font), each
glyph a FONT write a row in COLOR1 with INCY 1 and the stipple ALU;
scrolling by BLIT, erasing by ARECT, the text cursor by an ALU flip. X:
fills by ARECT and RRECT (relative), copies, PLANEMASK, pixmaps in the
VRAM below the screen (3 MB), and uploads by FONT writes in COLOR8 clipped
by CLIPMINX/MAXX. The TEC is written once, at setup.

`setup-netbsd.sh` downloads the release's CD once and checks it against its
SHA512, then installs from the CD's microroot shell, as `setup-ss5.sh` does
from SunOS's miniroot: newfs, the sets base, etc, kern-GENERIC, modules,
xbase, xetc, xfont and xserver, device nodes, configuration, boot block.
Its traps:

- OBP lists the SS-5's parallel port (`SUNW,bpp`), which QEMU does not
  have behind it, and GENERIC's `bpp` faults on its first register read.
  Both NVRAMs' `nvramrc` rename the node (`nobpp`), after a `probe-all`:
  OBP 2.15 runs `nvramrc` before its own probe, and spells `encode-string`
  and `property` `xdrstring` and `attribute`. QEMU and the other workloads
  are unchanged.
- The microroot has no node for the second CD-ROM (`cd1`, the CD on target
  6; target 2 is QEMU's empty one), so one is made.
- ttyb's getty waits for carrier unless the line is `local`.
- Text written to `/dev/console` from ttyb gets `onlcr` only once someone has
  logged in on the console, so the workload sets it (`stty -f`).
- Started together, xterm and ctwm take colour cells in either order: the
  screens are then identical and the VRAM's pixel values not. The
  workload's `.xinitrc` starts ctwm once the listing is done.

Reads that differ: MISC's buffer fields only (errata #22).

Results (2026-12-19, MEM_DW = 64, `HAS_TEC_XFORM = 1`): both workloads
identical to QEMU in screen and VRAM. `netbsd-console` takes 151.6 million
clocks, `netbsd-x11` 25.2 million; the longest access is 262,556 clocks.
Both runs of both take 7 minutes.

## How it fits together

- `qemu-patches/0001-*.patch` (GPL-2.0-or-later, like the file it changes):
  with `GXE_RTL` naming the library, `hw/display/cg6.c` sends every FBC/TEC
  access to the RTL. It also passes on FHC.CONFIG and one vertical blank per
  frame, and marks what the RTL drew for the display. DAC, FHC and THC stay
  QEMU's, as they do on SBusFPGA. The patch carries a copy of `gxe_rtl.h`.
- `qemu-patches/0002-*.patch`: the GX as an SBus card in QEMU's sun4m
  machines (`-vga cg6`, its FCode PROM, VRAM size and FHC ID), and the
  single-chip THC registers. `0003`: `-M SS-5,nvram=FILE`, OBP's NVRAM
  from a file. `0004`: on a single-chip GX, the screen's size from the THC's
  timing registers, and the pitches 1920 and 2048; 8 MiB of VRAM. `0005`:
  XGL's views of a single-chip GX (the VRAM again at +4 MiB, the TEC page's
  LINECOUNT and VDS).
- `ss5-console.py` drives a SPARCstation 5 through ttya or ttyb;
  `setup-ss5.sh` uses it to install SunOS 4.1.4, `setup-sol24.sh` Solaris
  2.4 (and `setup-denizen.sh` denizen onto it), `setup-netbsd.sh` NetBSD
  11.1, `run-cosim.py` for the ss5, sol24 and netbsd workloads.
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
`FBC_REV=11 VRAM_LOG2=22` builds the SPARCstation 5's TurboGX+ (`DBUF` stays 0:
QEMU's GX has one buffer). The library is rebuilt whenever the configuration changes.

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

The XGL demos (2026-12-19, HAS_TEC_XFORM = 1, the RTL alone): all three
draw, and `trace_xgl_*` passes for each, with every read and the VRAM equal to
the model's. `xgl-mandelbrot` takes 17.2 million clocks, `xgl-sphere` 18.8
million and `xgl-logo` 15.8 million; the longest access is 222,470 clocks.

Clock counts move by a few clocks between runs: the vertical blanks fall
at different points of QEMU's real-time clock.

The longest access (3.3 ms at 100 MHz) is a FONT write behind a full-screen
clear or scroll; see `doc/interface.md` on waits.

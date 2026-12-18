# SunGXEngine: Solaris 2.4

Solaris 2.4 (SunOS 5.4, 1994) on QEMU's SPARCstation 5, with the TurboGX+
(FHC REV 11, 4 MiB) and Sun's FCode PROM, as `cosim/README.md` sets it up.
What its Software and Driver Developer Kits hold for the GX, and how the engine
fares with the software that uses it. None of Sun's files are in this
repository: the install CD and the kits are in `Inputs/OS/` (not committed),
and everything extracted from them stays in `work/`.

## The software that drives the GX

| Component | Package | What it uses |
|---|---|---|
| Kernel driver `cgsix` 1.76 | the CD | FHC, THC, DAC; the context of the FBC registers and of the TEC (MV, CLIP, VDC and the 64 DATA registers, through VDC INTERNAL0 then INTERNAL1) for every process that maps the FBC |
| X server (OpenWindows 3.4), `ddxSUNWcg6.so.1` | the CD | the FBC only: FONT, BLIT, DRAW; its source is the DDK's `sunGX.c` |
| XGL 3.1 PATCH 01, `xglSUNWcg6.so.4` | SUNWxgldg, with the CD's patch 101753-01 | DGA: maps the FBC and TEC pages and the VRAM. Drives the TEC heavily: 2D and 3D matrices in DATA, FLOAT points, lines, triangles and quads through the TEC's indexed ports with autoload, the clip check, the VDC; reads back FLOAT results to clip lines itself. Double buffers with MISC's single-chip fields, FHC CONFIG bit 9 and the TEC page's LINECOUNT (below) |
| XIL | SUNWxildg | DGA, VRAM copies only |

So in Solaris 2.4 the TEC is XGL's: gx-spec 10.11 ("no OS or X server uses
the TEC") holds for the X server, and SunOS 4's xnews was the exception
(errata #16). QEMU's TEC only stores what it is given, so on QEMU XGL draws
little or nothing; the engine with `HAS_TEC_XFORM = 1` draws it.

## The kits

**Driver Developer Kit** (`Sun_Solaris_2.4_x86_SPARC_DDK.tar.gz`):

- `SUNWDrvs`: the source of the `cgsix` driver (`cgsix.c` 1.11, 94/06/22, and
  `cg6io.h`): the PROM properties it reads (`dblbuf` becomes
  `hdb_capable`; `vmsize` > 1 makes 8 MiB of VRAM mappable), the revision
  from FHC CONFIG, the TEC context save, the "LSC DFB BUG KLUDGE" (on FHC
  REV 5 the VRAM mapping is private and part of the context), and its ioctls
  (`VIS_GETIDENTIFIER`, `CG6IOPUTCMAP`/`GETCMAP`, `GATTR`/`SATTR`,
  `GVIDEO`/`SVIDEO`, `GXINFO`, `MONINFO`, `VERTICAL`, `VRTOFFSET`, cursor).
  There is no double-buffer ioctl: XGL flips through DGA.
- `SUNWxgldk`: the source of XGL's GX pipeline (`xgl/src/cg6`, about 21,700
  lines, with `GxRegs.h` and `GxAddrs.h`). It names three things gx-spec
  lacks: the TEC page's LINECOUNT and VDS (errata #27), and the buffers'
  places in an 8 MiB VRAM mapping (errata #28). Its other names agree with
  gx-spec and with our choices: MV bits 13:12 the point size (2D, 3D, 2H,
  3H), FBC CLIPCHECK codes 1 LT, 2 GT, 3 BACK (errata #18's "both": both
  together is w < 0), STATUS bits 30, 18, 17, 16.
- `SUNWxglts`: **denizen**, XGL's test suite, 620 prebuilt SPARC tests in
  25 areas, with reference images and Sun's own log of a run on a cg6
  (`logs/cg6/run_denizenlog.cg6`, June 1994: 614 passed; `nurbs1`,
  `win_backing_store`, `sf_extent5` and `sf_extent6` failed). Each test
  checks itself, by its own pixel checks or against a reference image read
  back from the screen: a real GX's output, so ground truth for the TEC.
- `SUNWxwddk`: the X server's DDX for the GX (`sunGX.c`, `sunCG6C.c`).
- `SUNWfcode`: Sun's FCode tokenizer.

**Software Developer Kit** (`Sun_Solaris_2_4_SPARC_SDK.tar.gz`): the XGL
headers (SUNWxglh), the `cgsix(7)` manual page, and patch 101571-03, the
same XGL libraries with their symbols. Nothing else for the GX.

## Workloads

`cosim/setup-sol24.sh` installs Solaris 2.4 from the CD with its 36
patches; `cosim/setup-denizen.sh` adds denizen. `cosim/run-cosim.py`:

| Workload | What |
|---|---|
| `sol24-console` | boot to a root shell and list two directories on the GX console (the PROM's and the kernel's terminal emulator through the FBC) |
| `sol24-openwin` | OpenWindows 3.4 (X11R5 server), its console cmdtool, a long listing in it |
| `sol24-denizen` | denizen, on the RTL alone (`--denizen AREAS`, `ALL` for every area); decodes the images of failed tests and compares them with Sun's |

## Results

The engine as the SPARCstation 5's TurboGX+ (`FBC_REV = 11`, 4 MiB,
`HAS_TEC_XFORM = 1`, `DBUF = 1`), with `qemu-patches/0005`:

| Workload | Result |
|---|---|
| `sol24-console` | screen and VRAM identical to QEMU's own FBC's (2,953 FBC accesses; with `DBUF = 1` buffer 1, which QEMU lacks, differs) |
| `sol24-openwin` | the same drawing (about 200,000 FBC accesses; the X server leaves the TEC alone); one run identical, others not, as the RTL is slower and the screen is taken at another moment: cmdtool's jump scroll stopped at another line, or the Waste icon was not up yet |
| `sol24-denizen`, `ALL` | 611 tests, all the kit holds (Sun's log has 618: the kit lacks the `cgm` area and `win_backing_store`). 605 pass; the run takes over two hours here, with 36 million FBC and TEC accesses. Sun's own failures among them (`nurbs1`, a core dump; `sf_extent5`, `sf_extent6`) pass |

The six that fail:

- `el3` and `el5`, clipped elliptical arcs: 11 and 1 pixels of 250,000
  differ from Sun's images, row ends at the narrow tips of NONOVERLAP fans
  (the fill rule; errata #10's family).
- `gc_sf3`, 3D stroke text: 97 pixels of 3,000. Its lines' coordinates lie
  just below integers; with all 28 bits truncated 19 pixels differ, and no
  conversion tried gives none (errata #26).
- `clip_viewportclip_pg_3d`: one of its six orientation and mapping cases
  (Y up, no VDC map), a hexagon drawn as TEC quads among polygons XGL fills
  itself. It checks pixels in `libdenizen.so`, which comes without source,
  and has no reference image.
- `copy_buffer0` and `copy_buffer1`: the kit lacks their reference images
  (Sun's log has them pass).

What it took (`doc/errata.md`):

- **#26, how the TEC converts to integers.** Rounding to nearest, as the
  engine did, failed `el1` and `el3`-`el5` by 187 to 2,320 pixels: the GX
  truncates. The run also showed where values a hair below an integer go,
  which differs between quads and the other objects.
- **#27, the TEC page's LINECOUNT and VDS.** XGL waits on them before a
  buffer flip on a single-chip GX; reading 0, a double-buffered window near
  the top of the screen would wait for ever.
- **#28, where the buffers are.** XGL reaches them at VRAM + 4 and + 6 MiB.
  QEMU decoded 4 MiB, and the first double-buffered test (`ras4`) rebooted
  Solaris; with the VRAM shown again at + 4 MiB it passes.

On QEMU's own FBC and TEC, which store what they are given without
transforming it, 17 of the 27 line tests pass and the rest draw little or
nothing. The X server and XIL do not use the TEC.

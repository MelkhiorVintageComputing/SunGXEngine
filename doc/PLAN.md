# SunGXEngine: project plan

A synthesizable SystemVerilog drawing engine whose **programming model is the
Sun GX (cg6 / cgsix)**. Software written for a real GX (boot PROMs, SunOS and
Solaris drivers, libpixrect, SunView, OpenWindows/Xsun, the NetBSD, OpenBSD and
Linux drivers) must run unchanged. The implementation is FPGA-oriented:

- registers: 32-bit Wishbone B4 slaves, split as SBusFPGA splits the cg6
  today: one for the drawing engine (FBC + TEC), one optional for the
  "system" blocks (DAC, FHC + THC);
- framebuffer: a Wishbone B4 master of 64 or 128 bits (`MEM_DW`, chosen at
  synthesis); later a LiteDRAM native port of the same widths, selected the
  same way.

Downstream users are FPGA re-implementations of cg6 boards. Both run their
system clock at **100 MHz**, so the standalone gate is **≥ 110 MHz on an
Artix-7 speed grade -1**, for place-and-route margin:

| Project | FPGA | Context | What it already has |
|---|---|---|---|
| [`Sun-3_FPGA`](https://github.com/MelkhiorVintageComputing/Sun-3_FPGA) | XC7A100T (Wukong); also an Intel MAX 10 10M50 (DECA) | a whole Sun-3/60; P4 card base `0xFF000000`, level 4; plain Vivado/Quartus build, no LiteX; memory over Wishbone to MIG DDR3 | bw2 scan-out on HDMI |
| [`SBusFPGA`](https://github.com/MelkhiorVintageComputing/SBusFPGA) | XC7A35T | SBus peripherals only; LiteX/Migen, LiteDRAM | a cg6: `cg6_fb.py` (DAC, FHC/THC, ALT, video) and `cg6_accel.py` (FBC registers, FONT FIFO, with the drawing done in C, `blit_cg6.c`, on a VexRiscv). It already runs NetBSD's accelerated console and X11 |

They provide the host bus bridge, the FCode/P4 PROM and the video output
(§7, D1). The first integration target is to replace SBusFPGA's
`cg6_accel` (the FBC/TEC slave and the VexRiscv), keeping its `cg6_fb`.

**Compatibility, not silicon equivalence.** The goal is that all software
works; reproducing the real chip's behaviour exactly is not. Where the
hardware's observable behaviour is only an artefact of its implementation
(timing, when FULL or BUSY appear, queue depths, bus stalls), the engine is
free to do better, as long as no software can tell the difference in a way
that breaks it. Examples: accepting writes into deep queues instead of holding the
bus; drawing objects that the real FBC would hand back to software (DRAW_SOFTWARE),
when they can be drawn correctly (gx-spec §3.4 explicitly allows a wider test
window). What stays exact: register read-back, the status semantics
software tests (EXCEPTION, HIDDEN, the accumulated bits), and pixels wherever
the spec defines them.

## 1. Sources and how they are used

| Source | Role |
|---|---|
| `Inputs/doc/SunGX_Analysis/spec/gx-spec.md` | **Authority on semantics.** Cite its section in RTL comments (e.g. `// gx-spec §3.2`). |
| `Inputs/doc/SunGX_Analysis/spec/gx-registers.yaml` and `generated/gx-registers.json`, `gx_regs.h` | **Authority on register layout.** The layout tests check the RTL package against the JSON. |
| `gx-spec.md` §13 (implementer's checklist), §11 (registers written while busy) | The compatibility target, in priority order. |
| `gx-spec.md` §14.1 (conflicts), §14.2 (open questions) | Take the resolution chosen there. A new disagreement found here goes to `doc/errata.md`, not into a silent choice. |
| `Inputs/doc/SunGX_Analysis/Inputs/doc/*.pdf` (FBC/TEC manuals, Priem 1990, L64845, STP3010) | Primary documents, for anything the spec leaves open. |
| `Inputs/ref/qemu-sun3` (patchset `03-cg6-p4`, `hw/display/cg6.c`) | **Cross-check and co-simulation host only.** It is GPL-2.0-or-later and was written from the same spec: do not copy code from it, and do not treat its pixels as ground truth where the spec is open (line and polygon edges, §3.5). |
| SBusFPGA `cg6_accel.py`, `blit_cg6.c`, `cg6_fb.py` | What NetBSD's console and X11 actually exercise (the emulation's subset), and the integration point in a LiteX SoC. |
| `~/RD5480Blitter` | Sister project with the same bus layout: reuse its testbench framework (Wish7990 kernel and Wishbone models, MIT), its LiteDRAM model and its co-simulation pattern. Its errata #17 (back-pressure on a shared bus) applies here directly (§4.4). |

`Inputs/` is immutable: never edit the two submodules. Changes to QEMU live
in this repository as patches applied on top of `qemu-sun3`'s tree (§6).

## 2. What the engine is, and what it is not

**In scope** (software-visible, card offsets from `gx-spec.md` §8.1). Two
slaves: `wbs_fbc` covers the 8 KiB FBC/TEC region; `wbs_sys` (parameter
`HAS_SYS_REGS`) covers DAC and FHC/THC. Without `wbs_sys`, the engine takes the few
facts it needs from them as inputs (pitch from FHC RES, the vblank pulse
for MISC.VBLANK_OCCURRED), and the integrator's existing blocks own the rest.

| Block | Offset | Content |
|---|---|---|
| DAC | `0x200000` | Bt458 register behaviour: ADDR, palette, control (read/blink mask, command, test), overlay; R/G/B sequencing, commit on blue (§7.2). Bt467 ID as an option. |
| FHC | `0x300000` | CONFIG: FBID, REV (parameters), RES (pitch), CPU, endianness, cache-disable bits (stored, no effect), test window, RESET; read-only alias at FBC+0. |
| THC | `0x301000` | Timing registers, HCMISC (VIDEO, SYNCEN, INTEN, INT W1C, VSYNC/SYNC status, REV), cursor position and bitmaps. |
| FBC | `0x700000` | The drawing engine: every register of §3. |
| TEC | `0x701000` | Registers, including DATA00-63 through the INTERNAL0/1 views for context switching (§11). The transform pipeline is a late, optional milestone. |
| VRAM (DFB) | `0x800000` | Direct CPU access: see decision D2 (§7). |

**Out of scope:** the host bus (SBus, P4), the boot/FCode PROM (`0x000000`,
`0x380000`), the pixel-clock synthesizer behind ALT (`0x280000`), the DHC
(contents unknown), the VRAM chips themselves.

**Variant.** The baseline is the two-chip GX, FHC REV 2 (FBC2), FBID `0x60`,
1 MiB, 1152×900: it is what `qemu-sun3` models and what the Sun-3/60 PROM 3.0.1
and SunOS 4.1.1 drive. FBID, REV, the THC REV, the VRAM size (1, 2, 4 or 8 MiB)
and the set of pitches are parameters. Single-chip (LSC, TGX) additions came
late (M12, `FBC_REV` ≥ 5).

## 3. Architecture

```
            Wishbone B4 slave, 32-bit             Wishbone B4 master, 64/128-bit
  host ───► gxe_regs ──► gxe_fbc_front ──► gxe_raster ──► gxe_pixel ──► gxe_mem port ──► framebuffer
  bridge     │  DAC/FHC/THC/TEC/FBC regs   (vertex ring,   (spans:        (ROP, masks,     (gxe_wbm | gxe_litedram)
             │  write queue, bus stall      classifier,     DRAW, BLIT,     pattern, RMW,
             │                              issue)          FONT rows)      SEL lanes)
             ├──► gxe_thc_timing ──► vsync, vblank, irq_o
             └──► video state out (palette, cursor, timing) or gxe_scanout (D1)
```

Modules (prefix `gxe_`), as planned. As built, the blocks are grouped
differently: `gxe_fbc` is the slave, register file, classifier and queues
(`gxe_regs` and `gxe_fbc_front`); `gxe_engine` draws (`gxe_raster` and
`gxe_pixel`), with `gxe_edge` walking quad edges; `gxe_sys` is DAC, FHC,
THC and timing; `gxe_tec` and `gxe_tec_fpu` the TEC transforms (M11). See
CLAUDE.md's layout.

- **`gxe_pkg`**: offsets, field positions and enums, hand-written from
  `gx-registers.yaml`, checked by the layout tests (never `import`ed: always
  `gxe_pkg::NAME`).
- **`gxe_regs`**: the slave(s) and the register file. Implements the
  access-time semantics that software depends on: MISC fields where 0 means
  "unchanged" (§13.4), STATUS write with and without ACC_CLEAR (§3.11),
  MISC.VBLANK W1C, HCMISC INT W1C, the DAC sequencer, the indexed vertex
  ports (Table 3-1 ring, ABS + RASTEROFF, REL + previous vertex, INDEX
  advance on X, and on Y for IRECT). Writes are **acknowledged at once**
  and go into a write queue, applied in order behind the work already
  accepted. All writes go through it, including the attribute writes that software is supposed
  to make only when idle (§11), so ordering is always right. Reads that
  depend on queued work wait for it to drain (§4.4).
- **`gxe_fbc_front`**: the classifier and the issue logic. The status bits are
  recomputed on every vertex or clip write (§3.3), so they are maintained
  incrementally, one register stage per write, and a DRAWSTATUS/BLITSTATUS
  read is answered once they are settled. Classification: coordinate range
  [-2^14, 2^14-1], relation to the clip window (VISIBLE / INTERSECT /
  HIDDEN), test window, two-active-edges check (§3.4), BLIT rules (§3.6).
  Reading the status port with EXCEPTION = 0 pushes a command (a snapshot of
  vertices and attributes) into a command queue. A full queue gives FULL,
  which software retries (§10.1), and any work queued or in progress gives BUSY. So
  software that waits for !BUSY before touching VRAM (§3.3) sees every
  pending pixel written.
- **`gxe_raster`**: turns a command into spans `(y, x_left, x_right)` with
  edge masks. Rectangles are trivial; points, lines, triangles and quads use
  two Bresenham edge walkers, sorted per scan line, clipped, with the OVERLAP
  / NONOVERLAP rules (§3.5) and the choice of top-down or bottom-up scan
  order. BLIT produces source/destination span pairs in a direction chosen
  from the overlap. FONT produces one span per CPU word.
- **`gxe_pixel`**: one span at a time, `MEM_DW`/8 pixels per bus word (16 at
  128 bits, the original FBC's datapath width). Per-plane ROP selected by
  (FCOLOR[p], BCOLOR[p]) with s and d (§3.9); RASTEROP PLANE/PIXEL/PATT
  overrides; the 16×16 pattern with additive PATTALIGN (conflict #3); COLOR1
  expansion; PIXELMASK (bit 31 = x mod 32 = 0). **Memory traffic rule:** read D
  only when the ROP or PLANEMASK needs it. Clip edges, PIXELMASK and span ends
  become byte enables (`SEL`). A PLANEMASK other than 0xFF forces a
  read-modify-write, because VRAM write-per-bit has no Wishbone equivalent.
  BLIT has a funnel shifter for unaligned source and destination.
- **`gxe_wbm` / `gxe_litedram`**: the memory port behind a small "run of
  consecutive words" interface, so the two are interchangeable (as in
  RD5480 M12). Wishbone B4 classic with incrementing bursts (D5).
- **`gxe_thc_timing`**: a counter from the THC registers. It produces vsync,
  vblank, the current line (HCHSDVS.CVLINE) and the interrupt. It must run even
  with no display attached, because PROM 3.0.1 polls HCMISC.VSYNC with no
  timeout. Without a pixel clock it runs from `clk_i` with a divider
  parameter.

**Clocking and reset:** one clock `clk_i` for the slave and the engine,
synchronous active-high reset, as in RD5480. A video clock exists only in the
optional scan-out (D1), with its own CDC.

**Vendor-neutral RTL:** Sun-3_FPGA also builds with Quartus for a MAX 10, so
the RTL uses no vendor primitives. RAMs are inferred, with simple one-write-port
patterns that both Vivado and Quartus map.

## 4. Interface contract

`doc/interface.md` is the contract, and authoritative where this summary
leaves something out.

### 4.1 Parameters

| Parameter | Values | Meaning |
|---|---|---|
| `MEM_DW` | 64, 128 | framebuffer bus width |
| `LITEDRAM` | 0, 1 | framebuffer port: Wishbone master, or LiteDRAM native port (M9) |
| `VRAM_LOG2` | 20-23 | 1, 2, 4, 8 MiB (GX; GX+ and TurboGX+ 4; 8 fills an SBus GX's map) |
| `FBID`, `FBC_REV`, `THC_REV` | default `0x60`, 1, 1 | identity seen by software, as QEMU's (errata #1); `FBC_REV` ≥ 5 is a single-chip GX (M12) |
| `HAS_SYS_REGS` | 0/1 | include `wbs_sys` (DAC, FHC, THC, timing); 0 for SBusFPGA, which keeps its `cg6_fb` |
| `CQ_DEPTH`, `AQ_DEPTH` | 16, 16 (M8, §9) | command and attribute-set queue depths (§4.4) |
| `HAS_POLY`, `DBUF`, `HAS_TEC_XFORM`, `RTY_CLKS` | | optional features: the rasteriser (M6), double buffering (M10), the TEC transforms (M11), bounded slave waits (errata #8). When absent, software sees the exception a real board would give, or the register merely stores |

### 4.2 Byte and bit order

- **Registers:** `DAT` bit 31 is register bit 31 (the MSB, as in the spec).
  Big-endian lane mapping on the slave: `SEL[3]` is the byte at the lowest
  card address (bits 31:24). The bridge from a big-endian host therefore
  passes words through unchanged. DAC data is in bits 31:24 and bits 23:0
  are ignored on writes (§7.1).
- **Framebuffer:** byte-addressed, one byte per pixel, pixel (x, y) at
  `fb_base_i + buffer_offset + y·pitch + x`. On the master bus, byte lane *i*
  (`DAT[8i+7:8i]`) is address +*i*, which is the LiteDRAM and LiteX convention.
  Every GX pitch (1024, 1152, 1280, 1600, and the single-chip 1920 and
  2048) is a multiple of 16, so every scan line starts on a 128-bit word.
- **1-bit data and COLOR8 FONT words** follow the spec's MSB-first order
  (bit 31 = leftmost pixel, bits 31:24 = pixel X0). Converting to the little-endian
  memory lanes happens in `gxe_engine`. The 80386 mode (FHC LITTLE_ENDIAN)
  is stored but treated as unsupported, since no software uses it.

### 4.3 Outputs

`irq_o` (vertical blank: INTEN & INT), `busy_o`, `vsync_o`/`vblank_o`, and
the video state (palette write port, overlay colours, DAC masks and command,
cursor bitmaps and position, VIDEO enable, timing values, displayed-buffer
select) for a downstream scan-out (D1a); `doc/interface.md` lists them.

### 4.4 Bus holding policy

The real GX holds the host bus on FONT and on vertex writes while busy.
**This engine does not**, except where the answer cannot exist yet:

| Access | Behaviour |
|---|---|
| any write (registers, FONT, indexed vertices) | acknowledged at once into the write queue. FONT words carry their X0/X1/Y0 snapshot, as SBusFPGA's FIFO does. Only if the queue is full does the slave wait for a free slot, which is bounded by one queued operation's memory time and is not expected with SBus or 68020 write rates. |
| DRAWSTATUS / BLITSTATUS / STATUS | waits until the queue ahead has been applied and the classifier has settled: a few clocks, no memory traffic. A full command queue is reported as FULL, without waiting. |
| FONT read (COLOR8 readback) | waits for the queue ahead, then for the memory read. This is the only access that needs the framebuffer. |
| reads of other registers | wait only for queued writes ahead of them, so read-after-write is coherent |

The queue depths are parameters, sized in M8 against SBus and 68020 write
rates: 16 (§9). On the integration side, RD5480's errata #17 still
applies: the CPU's
access must not be able to block the engine's own memory traffic. In SBusFPGA
the FBC slave and the engine's memory port are separate SoC bus ports, which
keeps them apart.

## 5. Verification strategy

Same layout and rules as RD5480 (`make test` must stay green, test first,
pending tests are the to-do list):

- **Verilator + C++ testbench** (`tb/`): the event kernel and Wishbone models
  from Wish7990/RD5480, a framebuffer model with an access log used as a
  scoreboard (fills must not read; D read only when needed), the framebuffer
  at a non-zero `fb_base`. Test prefixes by trust: `infra_`, `layout_`,
  `reg_`, `draw_`, `blit_`, `font_`, `mem_`, `recipe_`, `bus_`, `trace_`,
  `perf_`, `tec_`.
- **Layout tests:** `gxe_pkg` (through `tb_top` outputs) and the C++ side
  (`generated/gx_regs.h`, used directly) against `gx-registers.json`.
- **Reference model** (`tb/cpp/ref_gx.*`): written from `gx-spec.md`, never
  from the RTL or QEMU. Early tests compute their expected pixels inline from
  the spec, so the model is checked as well as used.
- **Driver sequences as tests:** the recipes of `gx-spec.md` §9-§10, the PROM
  init sequence, and pixrect/Xsun/NetBSD register sequences, replayed against
  the RTL and the model.
- **Pixel-exactness where it is defined:** rectangles, BLIT, FONT, ROPs and
  masks must be bit-exact. For lines and polygons the spec is open
  (§14.2), so the target is pixrect's scan-line fill: sundiag requires
  hardware quads to match it. Differences from QEMU's model are recorded
  as findings, not fixed by imitation.
- **Lint and synthesis:** `make lint` (Verilator `-Wall`, fatal), Icarus
  parse, Yosys elaboration, and an out-of-context timing/area run on the
  target FPGA (D3).

## 6. Co-simulation with `qemu-sun3`

The system-level check, run separately from `make test`, follows RD5480's
`cosim/` pattern:

- `cosim/rtl/`: the Verilated engine (`HAS_SYS_REGS = 0`) as a shared
  library with a small, versioned C ABI (`gxe_rtl.h`: register read/write,
  FHC.CONFIG, vblank, VRAM pointer, dirty range). Its VRAM is QEMU's. Each
  access runs until the engine is idle again. A self test drives it through
  `dlopen` against the reference model and the PROM trace.
- `cosim/qemu-patches/`: QEMU patches on top of `qemu-sun3`'s stack, applied
  by `make qemu` (`cosim/README.md` lists them). With `GXE_RTL=<lib>` set,
  `cg6.c` sends FBC/TEC accesses to
  the RTL, which draws into the cg6 VRAM; DAC, FHC and THC stay QEMU's, as on
  SBusFPGA. Unset, QEMU's own model runs, and `cosim/run-cosim.py` compares
  the two screens and VRAMs.
- `GXE_RTL_CHECK=1`: QEMU's FBC runs alongside on a scratch VRAM, and
  register reads that differ are reported. Commands against the reference
  model are covered by the trace replay (`trace_` tests, the self test).
- Workloads, in increasing cost:
  1. PROM 3.0.1 to the banner and `>` prompt (FONT text, fills, scrolling
     BLITs), plus a scripted `prom-expect.py` session that scrolls;
  2. SunOS 4.1.1 console, then SunView (shelltool, clock, textedit). Its
     direct VRAM writes (D2) are covered by the live run, not by traces;
  3. OpenWindows 2.0 (xnews, olwm, cmdtool, File Manager): lines, polygons,
     patterns, cursor;
  4. (M12) SunOS 4.1.4 on a SPARCstation 5 with a TurboGX+: sundiag's
     `cg6test` and OpenWindows 3, with Sun's PROM or our own FCode PROM
     (`cosim/fcode`) at any of its modes, up to 1920×1080 and 8 MiB.
- `scripts/setup-qemu.sh` builds QEMU into `work/`; `cosim/run-cosim.py`
  runs each workload headless both ways and leaves the screens, VRAMs and
  traces in `work/runs/`.

## 7. Decisions (the choice in bold)

- **D1. Video output (a done; b open, M13).** (a) **The engine holds the
  THC/DAC state, generates timing and vblank, and exports palette, cursor
  and timing for the downstream video pipeline**; (b) also ship an optional
  `gxe_scanout` (second read master, palette lookup, 32×32 cursor overlay,
  RGB + sync out) in a late milestone. Both downstream projects already
  have scan-out (SBusFPGA's `cg6_fb`, Sun-3_FPGA's bw2 path), so (a) first.
- **D2. Direct VRAM access (DFB) (decided at M5: a).** (a) **The integrator
  maps VRAM straight onto its memory, and the engine exports `busy_o`**
  (software already waits for idle before touching VRAM, §3.3); (b)
  optionally a 32-bit DFB slave that goes through the engine's own memory
  port. The co-simulation runs that way: the CPU and the engine share QEMU's
  VRAM, pixel (x, y) at byte `y·pitch + x`, the layout `SBusFPGA`'s `cg6_fb`
  scans out. No byte order needs fixing, so (b) is not needed.
- **D3. Target FPGA and clock (decided).** 100 MHz in both systems. The gate
  is ≥ 110 MHz out of context on XC7A35T-1 and XC7A100T-1 at every
  `MEM_DW`. Area matters most on the A35T (20.8k LUTs, 50 BRAM36, shared with
  the SBus logic and the other peripherals): the budget is set in M8 against
  what `cg6_accel` with its VexRiscv, ROM and RAM uses today. An occasional
  MAX 10 synthesis checks portability. The A35T budget is still open: it
  needs `cg6_accel`'s own build to compare with (M8).
- **D4. Licence (decided).** **CERN-OHL-S-2.0**, as RD5480; MIT for the
  files taken from Wish7990; GPL-2.0 for the FCode PROM `cosim/fcode/gx.fth`
  (from SBusFPGA's driver) and, like the QEMU files they change,
  GPL-2.0-or-later for `cosim/qemu-patches`.
- **D5. Wishbone flavour for the master (decided at M2).** **Classic with
  incrementing bursts** (CTI `010`, BTE linear), as RD5480; LiteDRAM's
  native port is the other choice (`LITEDRAM`, M9).

## 8. Milestones

Each milestone starts by writing its tests as pending with real bodies.

| # | Content | Done when |
|---|---|---|
| **M0** | Scaffolding: `Makefile`, `scripts/env.sh`, `tb/` framework imported, `doc/interface.md`, `gxe_pkg` and the layout tests against `gx-registers.json`, `make lint` / `synth`. | `infra_` and `layout_` pass; lint silent. |
| **M1** | Register slave and everything that does not draw: block decode, FHC (ID, REV, RO alias, RES → pitch), THC registers and HCMISC, cursor, `gxe_thc_timing` with vsync/vblank/irq, Bt458 sequencing, TEC register storage incl. INTERNAL0/1, FBC plain registers, MISC "0 = unchanged", STATUS write semantics, vertex ring and indexed ports. | The PROM 3.0.1 and SunOS `cg6_init` register sequences (§9) play back with the right read values; context save/restore round-trips (§11). |
| **M1b** | Integration probe: the FBC/TEC slave alone (`HAS_SYS_REGS=0`) wrapped for LiteX next to SBusFPGA's `cg6_fb`, register-compatible with `cg6_accel` (same region, same interrupt and vblank inputs). No drawing yet. | It elaborates in SBusFPGA's SoC. The interface is frozen before the engine grows. |
| **M2** | Memory port (`gxe_wbm`, 64/128) and the span engine: rectangle DRAW via IRECT and X/Y registers with DRAWSTATUS issue, clip, full ROP model, PLANEMASK (RMW), PIXELMASK, pattern and PATTALIGN, PATT/PLANE/PIXEL overrides, BUSY. | §10.2 and §10.8 recipes bit-exact; access-log rules hold (fills never read). |
| **M3** | BLIT: any overlap direction, unaligned source/destination, ROP, clip on the destination, BLIT_SRC_CHK classification, exceptions. | §10.3 recipe; random BLITs against the model. |
| **M4** | FONT: COLOR1 expansion (opaque and transparent), COLOR8 write and **read**, AUTOINCX/Y, spans wider than 32, PIXELMASK between writes, the bus stall on a busy FONT. | §10.4/§10.5; pixrect text and stencil sequences. **PROM 3.0.1 now has everything it uses.** |
| **M5** | Co-simulation (§6) with workload 1: the banner, the prompt and scrolling identical to QEMU's model, every command matching the reference model. | Screens identical; D2 decided. |
| **M6** | Rasteriser: points, lines (balanced, both end points), triangles, quads (two edge walkers, sorted spans, hourglass), OVERLAP/NONOVERLAP, test window, scan direction, DRAW_SOFTWARE for four-edge scan lines, coordinate overflow. | Bit-exact against pixrect's scan-line fill on a random corpus; deviations from QEMU written up. |
| **M7** | Co-simulation workloads 2 and 3 (SunOS 4.1.1, SunView, OpenWindows). | Screens identical, or every difference explained in `doc/errata.md` and resolved against the spec. |
| **M8** | Throughput and area: command queue depth (FULL), overlapping span set-up with memory, read-ahead for BLIT/RMW, `perf_` tests with floors; out-of-context timing on the D3 target. | Fill at 128 bits close to one bus word per clock; documented area per configuration. |
| **M9** | LiteDRAM native port (64/128), the regression running on both ports, a DDR3-like latency model (reuse RD5480's `ldr` model). | `make test-all` green on every width × port. |
| **M10** | Remaining FBC features: double buffering (BWRITE0/1, BREAD, BDISP, `vmsize` ≥ 2 MiB), PICK and accumulated status, HRMONO and LINEAR raster ops (optional parameter). | Directed tests from the FBC manual. |
| **M11** | TEC transform pipeline (optional, `HAS_TEC_XFORM`): MV/VDC matrices, clip check, perspective divide, autoload into the FBC, int/fixed/float views. Used by sundiag, XGL and, as M11 found, xnews (errata #16). | sundiag-style sequences (§10.11). |
| **M12** | Single-chip variants for SBus boards: LSC/TGX timing registers (THC `0x0A0`-`0x0CC`), STRAP, sense, REV 6/8/11 behaviour (and their idle rules), Bt467 ID. | PROM sequences from IPX/LX/TurboGX+ (`work/notes/tgxplus.md`) play back. |
| **M13** | Integration: LiteX wrapper (`litex/gxe.py`) replacing SBusFPGA's `cg6_accel`; a P4 card for Sun-3_FPGA (all three blocks, `HAS_SYS_REGS=1`, its own scan-out fed from the exported state); the integration guides (`doc/porting-sbusfpga.md`, `doc/porting-sun3fpga.md`), the integration itself being done in each board's project; optional `gxe_scanout` (D1b). | NetBSD's accelerated console and X11 on SBusFPGA at least as well as the VexRiscv emulation; SunOS 4.1.1 SunView on Sun-3_FPGA. |

M0-M5 is the shortest path to something the downstream projects can try:
it covers the PROM's console, which uses only rectangle fills, BLIT and FONT.

**Status (2026-12-18):** M0 to M12 are done, with one gap: M12's IPX and LX
PROM sequences, whose images are not at hand (the LSC, `FBC_REV` 5-8, is
built from gx-spec 12.1 and checked by the directed tests only). M13 is the
only open milestone. `litex/gxe.py` and the two integration guides are
written, and the wrapper elaborates in a mainline LiteX SoC (M1b). The
boards' integration (SBusFPGA's SoC, Sun-3_FPGA's P4 card and scan-out) is
done in their own projects. Still open here: the optional `gxe_scanout` (D1b), and the
done-when itself, which needs the boards. The regression has 88 tests in
24 `test-all` configurations. The notes below record what each milestone
found, in order.

M1 to M4: the RTL passed the regression against the reference model in
every `test-all` configuration, then 32 tests covering registers,
classification, rectangles, BLIT in all overlap directions, FONT
COLOR1/COLOR8 write and read. After them, `make qemu` builds the patched
QEMU under `work/`, `make traces`
records PROM 3.0.1's register traffic, and the `trace_` tests replay it.
Both the boot and a scrolling console session end with VRAM identical to
QEMU's, and every read matches QEMU and the model. The replay showed FONT
accesses waiting up to 3.3 ms behind a clear or a scroll, which led to
`RTY_CLKS` and retry-safe FONT reads (errata #8). Also added: the gx-spec 10
recipes (text, wide bitmaps, stencils, upload/readback, pattern fill,
NONOVERLAP, pixrect's fill), the §11 context switch, and memory traffic
rules. Measured then: a full-screen fill took 2.7 ms at 64 bits, about
2 clocks per bus word (1.06 since M8).

M1b: `litex/gxe.py` (`GXEngine`, and `GXEAccel` as a drop-in for
SBusFPGA's `CG6Accel`) elaborates in a mainline LiteX SoC (`make
litex-probe`). Elaborating inside SBusFPGA's own SoC needs the LiteX fork it
builds with, so that step is left to the SBusFPGA side (doc/porting-sbusfpga.md). The
FONT abort race found there is fixed (FONT accesses take effect in their ACK
cycle).

M5 workload 1: `cosim/run-cosim.py` boots PROM 3.0.1 in QEMU with the RTL
as the FBC/TEC, then scrolls the console. Both runs end with screen and VRAM
identical to QEMU's own FBC: 43,023 and 340,866 accesses. The only register
reads that differ are errata #7's. A broken engine (FCOLOR bit 0 inverted)
fails at once. The scroll takes 2 minutes with both runs. D2 decided (a).

M6: `src/gxe_edge.sv` walks each quad edge a scan line at a time: one
division at the start, then an add and a select per row. True rectangles
keep the direct path. Points, lines, triangles and quads in both POLYG
modes match the reference model in every `test-all` configuration (six
`draw_poly_` tests, including coordinates at the ±2^14 limit and 400 random
objects through every indexed port). With `HAS_POLY = 1`, now the default, the
co-simulation reads match QEMU's FBC everywhere (errata #7 needs
`HAS_POLY = 0`). The classifier's rectangle rule was tightened (errata #7).
There is no test window (errata #9). Against pixrect's scan-line fill
(SunOS 4.1.4's `pr_polygon2.c`), sundiag's hourglass is identical and so is
every shape with only 45-degree, vertical and horizontal edges; other slopes
differ by a pixel at row ends, as they may on the card (errata #10).

M7, first part: `cosim/setup-sunos.sh` installs SunOS 4.1.1 with
qemu-sun3's unattended installer, under `work/`. The `sunos` (console) and
`sunview` (shelltool) workloads end with screen and VRAM identical to
QEMU's own FBC: 1.6 and 0.8 million accesses, with no register read that
differs. SunView found errata #11 (FCOLOR, BCOLOR, PLANEMASK and PATTALIGN
now keep all 32 bits). OpenWindows 2.0 (`openwin`) too, after errata #12:
`busy_o` and STATUS.BUSY now cover a FONT word from its ACK, and integrators
hold direct VRAM accesses while `busy_o` is high, because OpenWindows writes
VRAM right after FONT without waiting. The mouse came next (menus, moving
windows, xnews' lines and polygons). The SunView demos in
`/usr/demo/sunview1` animate without end, so they cannot end in a screen to
compare; instead `qemu-trace.py` sends mouse moves and clicks, and
`sunview-mouse` drags the shelltool by its frame and holds the root menu
open, and `openwin-mouse` drags the File Manager by its title bar and holds
olwm's workspace menu open: both identical to QEMU. M7 is done: sundiag's `cg6test`
(`cg6test` workload) passes with the RTL as the card, screen and VRAM identical
to QEMU's.

M8 (first part), throughput and timing. A chunk's write is issued with the
computation of its first word (the master reads WBUF a beat at a time, one
clock behind), and the next chunk's bounds are worked out while the current
one is on the bus, so it starts the clock after the write is done. Measured
by the `perf_` tests (full screen, 0 wait states, 32-word chunks):

| | 64 bits | 128 bits |
|---|--:|--:|
| fill, clocks per bus word | 1.06 (was 2.12) | 1.08 |
| BLIT, per word read or written | 1.04 (was 1.57) | 1.06 |
| XOR fill (read-modify-write) | 1.05 (was 1.58) | 1.06 |

What is left is an idle bus clock between runs and three clocks a row; the
tests hold each configuration to that, so a regression fails them.

`make ooc` (Vivado 2025.2, out of context, place and route, 9.09 ns):

| Part | `MEM_DW` | Port | Sys regs | Rasteriser | Fmax | LUTs (of them LUT RAM) | FFs | BRAM36 |
|---|--:|:-:|:-:|:-:|--:|--:|--:|--:|
| XC7A100T-1 | 64 | Wishbone | yes | yes | 117.5 | 9,372 (784) | 4,950 | 0.5 |
| XC7A100T-1 | 128 | Wishbone | yes | yes | 112.0 | 10,270 (1,092) | 5,085 | 0.5 |
| XC7A35T-1 | 128 | Wishbone | no | yes | 114.9 | 9,867 (1,060) | 4,562 | 0 |
| XC7A35T-1 | 128 | Wishbone | no | no | 114.7 | 7,134 (1,060) | 3,079 | 0 |
| XC7A100T-1 | 64 | LiteDRAM | yes | yes | 116.1 | 9,420 (792) | 4,976 | 0.5 |
| XC7A35T-1 | 128 | LiteDRAM | no | yes | 112.2 | 9,922 (1,068) | 4,588 | 0 |

(With WBUF's second slot, M9; `make ooc OOC_EXTRA="LITEDRAM=1'b1"` for the
LiteDRAM rows.)

The first run gave 93.6 MHz and 12.9k LUTs on the A35T. The fixes: the
vertices' bounding box, BLIT's offsets and the rectangle test are worked out
in S_ATTR, a clock before the clip; a quad row's span test compares bounds
side by side; each edge walker takes a clock to order its ends before
measuring them; the FONT read picks its word from X0's low bits; and DBUF,
which the FONT read no longer reads at fixed addresses, is LUT RAM instead
of 32 × `MEM_DW` flip-flops. On the A35T the engine is 47% of the LUTs with
the rasteriser, 34% without; the four edge walkers are about 2.6k LUTs and
the FBC (registers, classifier, queues) about 3.8k. The budget against what
SBusFPGA's `cg6_accel` uses today still needs that design's own build.

M8, rest: `perf_font` (8×16 text, 9 clocks a FONT word) and
`perf_planemask_fill` settle the queue depths and the PLANEMASK cost (§9).

M9: `gxe_litedram` (RD5480's port without its BLT abort) drives a LiteDRAM
native port (`LITEDRAM = 1`, `make test MEM_PORT=litedram`), checked
against RD5480's DDR3 model (`tb/cpp/ldr.*`, which flags protocol errors).
`test-all` runs four LiteDRAM configurations beside the nine Wishbone ones,
13 × 65 tests. WBUF now has two slots, so a chunk's write drains while the
next chunk is computed: on LiteDRAM that took a fill from 1.44 to 1.13
clocks a word and text from 19.5 to 9.5 clocks a FONT word; on Wishbone it
changes nothing. A chunk that reads still waits for its data (BLIT and
read-modify-write 1.4-1.7 at 32-word chunks); reading the next chunk ahead
would need SBUF and DBUF doubled too, for a scroll that already takes 2 ms.
`GXEAccel` takes its own crossbar port directly (`native=False` keeps the
Wishbone converter), and `make litex-probe` elaborates both forms.

M10: double buffering (`DBUF = 1`, MISC as in the 1988 FBC manual) splits
the VRAM in two, buffer 1 in its upper half; the engine reads from BREAD's
buffer and writes each enabled buffer in its own pass, keeping that buffer's
protected planes (errata #14). `bdisp_o` tells the scan-out which half to
show; `GXEngine(dbuf=True)` passes it on. PICK is exact (errata #13): DRAW and
BLIT are walked without memory accesses and stop at the first row inside the
clip window, so ACC_PICK is now set by the engine. HRMONO and LINEAR stay
exceptions (errata #15). Found on the way: the M6 poly tests had built their
NONOVERLAP ROP as mode 3 (OVERLAP), and a BLIT from x = 0 on row 0 read the
word before VRAM offset 0, harmless with one buffer (it wraps to the end and
feeds no pixel) but not with two. `test-all` adds three DBUF configurations,
16 × 69 tests; `make ooc OOC_EXTRA="DBUF=1'b1"`: XC7A35T, 128 bits, no sys
regs, 114.5 MHz, 10,157 LUTs (+290); XC7A100T, 64 bits, 4 MiB, 113.8 MHz,
9,472 LUTs (+100).

M11: the TEC transform pipeline, `HAS_TEC_XFORM = 1` (default 0, which
keeps QEMU's storage-only TEC; `doc/interface.md` 6). `gxe_tec` sequences
points (MV, clip check, divide, VDC, autoload) and COMMANDs through one
36-bit arithmetic unit, `gxe_tec_fpu` (28-bit significands, round to
nearest, ties away; multiply 8 clocks, add 7, divide 37), and the FBC holds
every access while it works. The model (`ref_tec.cpp`) is written from the
TEC manual, and `tec_` tests check hand-worked values, sundiag's view matrix
and points, the clip check, autoloaded quads drawn, relative points, a
random mix, sundiag's wings and a timing (10 tests; they skip without the parameter).
A sundiag point takes about 330 clocks, host accesses included. The manual's
3.4 (divide) is lost, so the divide is ours (errata #17-21). The OpenWindows
trace shows xnews using the TEC, against gx-spec (errata #16): with the
transforming RTL in co-simulation, a stray 6-pixel mark that QEMU leaves on
the OpenWindows screen is gone. `test-all` adds three configurations with the
parameter, 19 × 79 tests. `make ooc OOC_EXTRA="HAS_TEC_XFORM=1'b1"`: XC7A100T,
64 bits, 4 MiB, 114.8 MHz, 11,117 LUTs (+1,745), 5,846 FFs, 4 DSPs; XC7A35T,
128 bits, no sys regs, 111.9 MHz, 11,676 LUTs (+1,809). The first run made
86.9 MHz: the clip check compared a LUT RAM read in the clock it was read;
it now takes two clocks an axis.

M12: the single-chip GX, `FBC_REV` ≥ 5 (5-8 the LSC, 11 the TGX;
`doc/interface.md` 7). THC 0x080-0x0CC hold the Sense Bus Register, the delay
value, STRAP and the load-clock timing registers, which drive the timing
generator in place of the 1988 ones (8 or 4 pixels a load clock, from
STRAP.DAC_MUX); FHC.CONFIG has the 3-bit width field (1920 and 2048 added to
the engine's pitches) and the displayed buffer in bit 9; MISC has sundiag's
`dbuf.c` buffer fields and the flip at vertical blank (`flip_o`, for an
integrator's FHC). The QEMU groundwork (a cg6 in the SPARCstation 5's SBus
slot, `cosim/qemu-patches/0002`) records the TurboGX and TurboGX+ PROMs and
the TurboGX+ self test; `trace_tgx`, `trace_tgxplus` and `trace_tgxplus_test`
replay them, every read matching QEMU (the self test's 68 DRAWs and 66 BLITs
included). Their VRAM is the model's to check, as the PROMs draw text into
VRAM themselves (errata #25). Choices: errata #22-#25. The IPX and LX PROMs
are not at hand, so the LSC (REV 5-8) is built from gx-spec 12.1 alone and
runs the directed tests only; nothing REV-specific beyond the identity was
found, and rev 5's "no VRAM access while busy" is the integrator's rule
(`busy_o`). Bt467's ID was already there (`BT467`); neither TurboGX PROM
reads it. `test-all` adds three single-chip configurations, 22 × 88 tests.
`make ooc OOC_EXTRA="FBC_REV=4'd11 DBUF=1'b1"`: XC7A100T, 64 bits, 4 MiB,
116.0 MHz, 9,642 LUTs (+170 on M10's DBUF build); XC7A35T, 128 bits, no
sys regs, 114.5 MHz, 10,269 LUTs (+112).

M12's co-simulation: SunOS 4.1.4 on QEMU's SPARCstation 5 with the TurboGX+
(`cosim/setup-ss5.sh`, unattended, about 3 minutes; `cosim/qemu-patches/0003`
keeps OBP's NVRAM in a file). `ss5-cg6test` (sundiag's cg6 test with
`dbuf.c`, 6.4 million accesses) and `ss5-openwin` (OpenWindows 3) give
screens and VRAM identical to QEMU's, the RTL as `FBC_REV = 11`, 4 MiB; with
`DBUF = 1`, RTL only, cg6test passes with its buffer-1 tests and 100 flips.
The kernel's context save found one more storage difference in the TEC's
DATA registers (errata #16). Our own FCode PROM (`cosim/fcode`, from
SBusFPGA's) runs the same at any of its modes; at 1920x1080 in 4 MiB, with
`qemu-patches/0004` for QEMU's screen, both workloads are identical too,
as they are with 8 MiB (`VRAM_LOG2 = 23`, the most an SBus GX's map holds).
`make ooc OOC_CFGS=xc7a100tfgg676-1:64:23:1:1 OOC_EXTRA="FBC_REV=4'd11"`:
113.9 MHz, 9,730 LUTs. `test-all` has two 8 MiB configurations.

Solaris 2.4 (`doc/solaris.md`), installed on the same SPARCstation 5
(`cosim/setup-sol24.sh`): the console and OpenWindows 3.4 use the FBC alone,
but XGL 3.1 drives the TEC through DGA, and the DDK's test suite for it,
denizen (`cosim/setup-denizen.sh`), checks against images taken on a real
cg6. Its 611 tests found three things gx-spec does not say: how the TEC
converts to integers (truncation, errata #26), the THC's line count and
VDS in the TEC page (errata #27), and where XGL expects the two buffers in
an 8 MiB view (errata #28, `qemu-patches/0005`). With them 605 pass; the
six left are in `doc/solaris.md`. `make ooc OOC_EXTRA="HAS_TEC_XFORM=1'b1"`:
XC7A100T, 64 bits, 4 MiB, 112.6 MHz, 11,367 LUTs; XC7A35T, 128 bits, no sys
regs, 111.5 MHz, 11,854 LUTs. `test-all`: 24 configurations × 89 tests.

NetBSD 11.1 (`cosim/setup-netbsd.sh`, `cosim/README.md`), on the same
machine, is the first software not Sun's: `cgsix.c`'s wsdisplay console and
X.Org's `suncg6` driver with EXA, the code SBusFPGA's `cg6_accel` serves
today, and so the closest the co-simulation comes to M13's done-when. Both
workloads, console and X, are identical to QEMU in screen and VRAM, with no
new finding.

## 9. Risks

- **Line and polygon edges** are not fully specified (§14.2). Mitigation:
  pixrect as the reference, a random corpus, and errata.
- **Classification timing:** the status must be correct on the read that
  follows the last vertex write, and the classifier is comparator-heavy
  (the original used 56 comparisons for 44 status bits). Mitigation: update
  it incrementally on each write, and stall the status read until it is
  ready.
- **Queue sizing** (§4.4): deep enough that the slave never waits at SBus
  or 68020 write rates, small enough for the A35T. Measured in M8
  (`perf_font`): the engine draws an 8×16 glyph row in 9 clocks, FONT write
  to FONT write, while a 68020 at 20 MHz needs 15 clocks or more a write
  and SBus more still. Text therefore never fills the queue; only a long
  command ahead (a scroll: 2.7 ms) does, and then any depth only postpones
  the wait (`RTY_CLKS` covers it). The depths stay at 16: the queues are
  LUT RAM, which costs the same at any depth up to 32, so there is nothing
  to save either. SBusFPGA's 2048-entry FIFO was needed only because its
  drawing ran in software.
- **PLANEMASK cost:** every masked write is a read-modify-write, unlike the
  VRAM's free write-per-bit. Measured in M8 (`perf_planemask_fill`): a read
  and a write a word, each at the full rate, so twice a plain fill's time.
- **Unknown registers** (FBC `0x020`-`0x07C`, COLORn, I*COL): read 0,
  ignore writes, and log them in simulation.

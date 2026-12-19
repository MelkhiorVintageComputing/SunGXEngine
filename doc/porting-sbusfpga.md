# Integrating SunGXEngine into SBusFPGA

A guide to replacing SBusFPGA's `cg6_accel` (the VexRiscv that emulates the
FBC) with the engine. The work is done in SBusFPGA itself.
`doc/interface.md` is the contract; `litex/gxe.py` is the wrapper. File and
line references are to `sbus-to-ztex-gateware-migen/` at SBusFPGA commit
`f4c5c0e` (V1_3), and may have moved since.

What has been checked here: the engine's regression in this configuration;
`GXEAccel` elaborating, both memory paths; co-simulation in QEMU's
SPARCstation 5 with a TurboGX+ (`FBC_REV=11`). That co-simulation runs
NetBSD 11.1's console and X11, SunOS 4.1.4 with OpenWindows, and Solaris 2.4
with XGL's test suite, with the same screens and VRAM as QEMU's own GX
(`cosim/README.md`). Nothing has been built into SBusFPGA's SoC, nor run on
the board.

## 1. What changes

| Block | Now | With the engine |
|---|---|---|
| DAC (`cg6_bt`, `0x200000`) | `cg6_fb.bus` | unchanged |
| FHC/THC (`cg6_fhc`, `0x300000`) | `cg6_fb.bus2` | unchanged, but for the FHC word (§3) |
| ALT (`cg6_alt`, `0x280000`) | `cg6_fb.bus3` | unchanged |
| FBC/TEC (`cg6_fbc`, `0x700000`, `0x2000`) | `CG6Accel.bus` | `GXEAccel.bus` |
| Drawing | VexRiscv, `blit_cg6.raw`, ROM `0x410000`, RAM `0x420000`, two SoC masters | in the engine; none of these |
| VRAM | `base_fb`, the top of DDR3 | the same, through a LiteDRAM crossbar port of the engine's own |
| Scan-out | `cg6_fb` | unchanged |

The emulation's limits go away: FONT words are never dropped, and the
engine has the whole FBC. That covers patterns, offsets, Y clipping,
points, lines, triangles and quads, the TEC, and any ALU, MODE and plane
mask. It reports STATUS as the GX does.

## 2. The SoC

In `sbus_to_fpga_soc.py`, the `if (cg6):` block (line 612) becomes:

```python
            if (cg6):
                sys.path.append("<SunGXEngine>/litex")
                from gxe import GXEAccel
                self.submodules.cg6_accel = GXEAccel(soc=self, base_fb=base_fb, hres=hres, vres=vres)
                self.bus.add_slave("cg6_fbc", self.cg6_accel.bus, SoCRegion(origin=self.mem_map.get("cg6_fbc", None), size=0x2000, cached=False))
                self.bus.add_slave("cg6_fhc", self.cg6.bus2, SoCRegion(origin=self.mem_map.get("cg6_fhc", None), size=0x2000, cached=False))
                self.bus.add_slave("cg6_alt", self.cg6.bus3, SoCRegion(origin=self.mem_map.get("cg6_alt", None), size=0x2000, cached=False))
                self.comb += self.cg6.fhc.eq(self.cg6_accel.config)       # §3
                self.comb += self.cg6_accel.vblank.eq(self.cg6.vblank)    # §5
```

Removed: the `cg6_accel_r5_i` / `cg6_accel_r5_d` masters, the
`cg6_accel_rom` / `cg6_accel_ram` memories and `blit_cg6.raw` (so the
build no longer needs an rv32 GCC). Keep the two `mem_map` entries: jareth
uses them. The bridge's `FBC_ROM` prefix (`0x041`) then reads nothing;
leave it or drop it.

`GXEAccel(soc, base_fb, hres, vres, has_poly=True, native=True, fbid=0x64,
fbc_rev=11, config=None, dbuf=False, tec_xform=False)`:

| Argument | Default | Meaning |
|---|---|---|
| `base_fb` | | VRAM's system address, as for `CG6Accel` (`base_fb`, line 449) |
| `hres`, `vres` | | the mode; VRAM is the smallest of 1, 2 or 4 MiB that holds it, as `cg3_rounded_size` gives |
| `has_poly` | True | the rasteriser (2.7k LUTs). Without it, quads that are not rectangles report DRAW_SOFTWARE, and drivers draw them in software |
| `native` | True | the engine on a LiteDRAM crossbar port of its own (`LITEDRAM = 1`). False: its Wishbone master through `LiteDRAMWishbone2Native`, correct, but one word at a time |
| `fbid`, `fbc_rev` | `0x64`, 11 | what `cg6_fb` reports (§3) |
| `config` | from the above | FHC.CONFIG, the engine's pitch |
| `dbuf` | False | two buffers (§7) |
| `tec_xform` | False | the TEC transforms, for XGL on Solaris (§7) |

The engine's sources are added to the platform (`platform.add_source`), so
nothing else is needed for Vivado. `RTY_CLKS` stays 0: LiteX buses carry no
RTY (§4).

## 3. Identity and pitch

`cg6_fb` answers the FHC word with `0x64b509ff` whatever the mode
(`cg6_fb.py:196`): FBID `0x64`, REV 11, a TurboGX. The PROM says `chiprev`
`0xb`. Software picks the register layouts from that REV, so the engine is
built as REV 11 too (`fbc_rev=11`): single-chip MISC and CONFIG, and drivers
that leave the FHC alone (NetBSD writes it only below REV 5).

The engine takes its pitch from FHC.CONFIG's width field (bits 12:10 at REV
≥ 5: 1024, 1152, 1280, 1600, 1920 or 2048). The constant `0x64b509ff` says 1152
even in a 1280×1024 build. So let `cg6_fb`'s FHC read what the engine uses,
in `cg6_fb.py`:

```python
        self.fhc = Signal(32, reset=0x64b509ff)
        ...
                                    0: [ NextValue(bus2.dat_r, self.fhc) ],
```

and drive it from `cg6_accel.config` (§2). The engine draws at the widths
above only; modes of other widths (LiteX's 640 or 800) need a pitch the GX
cannot express.

## 4. The host's accesses

Every host access, to the FBC, the FHC, the DAC or VRAM, takes one path:
the SBus FSM (`sbus_to_fpga_fsm.py`, `sbus` clock) → `wb_async_reg` (the
clock crossing) → `wishbone_master_sys` → the SoC bus (`soc.py:471`, `548`).

### 4.1 Waits and reruns

The engine answers at once, except where the answer must wait
(`doc/interface.md` §3):

| Access | Can wait | Effect |
|---|---|---|
| FONT write | for room in the command queue: up to 3.3 ms behind a full-screen scroll | draws a row |
| FONT read, COLOR8 | for the queue to drain, then the memory read | takes pixels |
| STATUS, DRAW, BLIT reads | 3 clocks | DRAW, BLIT issue a command |
| any access while the TEC transforms (`tec_xform`) | for the point or COMMAND | |
| VRAM, held while `busy` (§4.2) | for the queue to drain: milliseconds | |

The FSM gives up after 50 SBus clocks (2 µs at 25 MHz, `fsm.py:51`) and
answers ACK_RERUN; the host retries. Writes are posted: the FSM acknowledges
them at once, the Wishbone write finishes on its own, and the next access
reruns until it has. So FONT writes, the usual long wait, are safe.

Reads are where to look. When the FSM gives up, it drops CYC, but
`wb_async_reg` does not: once it has started a cycle in `sys`, it holds it
until the slave acknowledges (`wb_async_reg.v:130-152`). The ACK then comes
back as a one-clock pulse, and what happens to it depends on where the FSM
is by then:

- **retrying the same read**: it takes the pulse as its own. Right.
- **idle** (the host has not retried yet): the pulse is lost, and the retry
  starts a second Wishbone read. The access happens twice: twice the
  command for DRAW and BLIT (with XOR, nothing drawn), the next pixels for
  a FONT read.
- **in another access** (a write the host posted between): it takes the
  pulse as that access's end. The write is never issued, or a read returns
  the old data.

Without the TEC, only a COLOR8 FONT read can wait that long among register
accesses. Held VRAM reads
(§4.2) do, but have no side effect: only the last two cases matter for them.
The fix belongs in the FSM: **remember a read it gave up on** (its address,
and that its ACK is due), start no new Wishbone cycle until that ACK has
come, then serve the retry from it if the retry is the same read, and drop it
otherwise. That makes any wait safe, at the bridge, for every slave.

### 4.2 Holding VRAM while the engine draws

The engine queues commands; software touches VRAM without waiting for
STATUS.BUSY (OpenWindows writes it right after FONT writes, errata #12).
So a host access to VRAM must wait while `busy` is high
(`doc/interface.md`, "Direct VRAM access"). The emulation has the same race
and does not hold. (Its FONT FIFO draws some time after the host has
written.)

Do it in `sys`, between the clock crossing and the SoC bus, where `busy`
lives and the accesses are already in order. Only the VRAM range waits: the
FBC is reached through the same master, and its accesses are what lets `busy`
fall. In `soc.py`, around lines 471 and 548:

```python
        wishbone_master_sys = wishbone.Interface(data_width=self.bus.data_width)
        self.submodules.wishbone_master_sbus = WishboneDomainCrossingMaster(...)   # as now
        self.vram_hold = Signal()          # driven by the cg6 block
        wishbone_master_gated = wishbone.Interface(data_width=self.bus.data_width)
        self.comb += [
            wishbone_master_sys.connect(wishbone_master_gated, omit={"cyc", "stb"}),
            wishbone_master_gated.cyc.eq(wishbone_master_sys.cyc & ~self.vram_hold),
            wishbone_master_gated.stb.eq(wishbone_master_sys.stb & ~self.vram_hold),
        ]
        ...
        self.bus.add_master(name="SBusBridgeToWishbone", master=wishbone_master_gated)
```

and in the `if (cg6):` block:

```python
                adr = wishbone_master_sys.adr       # words
                in_vram = (adr >= (base_fb >> 2)) & (adr < ((base_fb + cg3_fb_size) >> 2))
                self.comb += self.vram_hold.eq(in_vram & self.cg6_accel.busy)
```

`busy` rises the clock after the FBC access that queued work. The crossing
needs several `sys` clocks before it can present the next access, so that
access sees it. `busy` cannot rise during a held VRAM access, as nothing
else feeds the queue. A held write is posted at the SBus, so it is safe. A
held read reruns: see §4.1.

### 4.3 Sizes and lanes

The FSM passes only word accesses to the FBC (byte and half-word give
ACK_ERR), which is all the GX's software uses there. Register words pass
unchanged; the engine's slave wants `SEL = 1111` for a write to take
effect.

VRAM byte *i* lands at `base_fb + i` (`sbus_wishbone_le`, `fsm.py:554`,
`756`). That is the engine's lane order: pixel (x, y) is byte
`base_fb + y·pitch + x`, lane *i* at address + *i*, and `cg6_fb` scans out the
same. Nothing to swap.

## 5. Vertical blank, line, VDS

`cg6_fb` has no vblank pulse, line counter or THC vertical-blank state. The
engine needs:

| Input | Who reads it | Without it |
|---|---|---|
| `vblank`: one `sys` clock a frame | MISC.VBLANK_OCCURRED: sundiag's tests | software polling MISC waits forever |
| `line` (11 bits): the scan-out's line, 0 at the end of the active area, as THC HCHSDVS.CVLINE | XGL on Solaris, in the TEC page, to time flips (errata #27) | reads 0 |
| `vds` (32 bits): THC Q_VDS | the same | reads 0 |

Take them from the video timing generator in `cg6_fb` (`self.video_framebuffer_vtg`,
`cg6_fb.py:38`): the start of vertical sync, or the first line after the active
area, through a `PulseSynchronizer` from the video clock to `sys`; the line
number through a `BusSynchronizer`. Export them from `cg6_fb` (`self.vblank`,
`self.line`) and connect them in the `if (cg6):` block, as `vblank` in §2.
The console, NetBSD and X need none of them.

## 6. The THC, the DAC, and which systems run

`cg6_fb`'s FHC/THC block takes cursor writes and answers the FHC word. It
ignores other writes and reads `0xDEADBEEF` elsewhere. Its DAC is
write-only, and it raises no interrupt. That is what the PROM, NetBSD's
`cgsix` and X's `suncg6` need, and they run as they do now (SBusFPGA's
README:58), with the engine doing the drawing.

SunOS and Solaris ask more of the THC. SunOS 4.1.4's `cgsix.c`:

- loads the colour map from the **vertical-blank interrupt**. FBIOPUTCMAP
  stores the map, sets INTEN in HCMISC (`cg6_int_enable`), and
  `cgsixintr` writes the DAC (lines 700-752, 1062-1120). With no interrupt,
  colour maps never reach the DAC. The PROM's `intr` property already
  names one (`cg6.fth:165`);
- read-modify-writes HCMISC (interrupt enable and acknowledge, `0x400`
  VIDEO), and reads it back for FBIOGVIDEO;
- programs the THC timing (lines 517-525), which a fixed LiteX timing can
  ignore.

So, before SunOS or Solaris: an HCMISC register that reads back, its
interrupt (INTEN, the INT status set by the vertical blank, cleared by a
write of 1), an SBus interrupt line, and the DAC's colour map readable if
software reads it back. The engine's own `gxe_sys`
(`HAS_SYS_REGS = 1`) has all of that, with `vid_*` events for a scan-out to
follow (`doc/interface.md` §1.2), but `GXEngine` builds it without
(`HAS_SYS_REGS = 0`). Either extend `cg6_fb`, or add a variant of the
wrapper that exposes `wbs_sys`, `irq_o` and the `vid_*` ports, and let
`cg6_fb` keep only its scan-out.

## 7. Double buffering and the TEC (Solaris, XGL)

Only XGL uses them. Leave both off until SunOS and Solaris run (§6).

- `tec_xform=True`: the TEC's transform pipeline, about 1,800 LUTs and four
  DSPs.
- `dbuf=True`: VRAM doubles (buffer 1 in its upper half). `cg3_fb_size` and
  `base_fb` must make room for both, the PROM must say `dblbuf` 1 and the
  doubled `vmsize`, and the scan-out must follow `cg6_accel.bdisp`: change
  the DMA's base between frames, to `base_fb` or `base_fb + size`. A flip is
  a pulse on `cg6_accel.flip` at the vertical blank, after which the FHC's
  bit 9 must toggle. Keep `fhc` a register then, toggled by `flip`, and feed it
  to `cg6_accel.config` (rather than the other way round, §2). With 4 MiB,
  Solaris maps 8 MiB of VRAM: the FSM's VRAM window must show the VRAM
  again from + 4 MiB (errata #28).

## 8. Clocks and resources

The engine runs in `sys`, 100 MHz. It meets 110 MHz out of context on the
XC7A35T-1 (`make ooc`, `doc/PLAN.md` M8), at 128 bits:

| Port | Rasteriser | TEC transforms | LUTs | FFs | BRAM |
|---|:-:|:-:|--:|--:|--:|
| LiteDRAM | yes | no | 9,922 | 4,588 | 0 |
| Wishbone | yes | no | 9,867 | 4,562 | 0 |
| Wishbone | no | no | 7,134 | 3,079 | 0 |
| Wishbone, TurboGX+, 4 MiB | yes | yes | 11,854 | | 0, 4 DSP |

That is about half the A35T's 20,800 LUTs. What it replaces comes back: the
VexRiscv and its caches, its ROM and RAM, the 2048-entry FONT FIFO. SBusFPGA
records no utilisation for a cg6 build, so only a build will tell what
fits beside the bridge, DDR3, USB and the rest. Drop `has_poly` first if it
is short (-2.7k LUTs); the console, NetBSD and X lose nothing they use often.

## 9. Bring-up

1. **SunGXEngine's regression** in this configuration:
   `make test MEM_DW=128 VRAM_LOG2=20 HAS_SYS_REGS=0 FBC_REV=11 MEM_PORT=litedram`.
2. **Elaboration**: SBusFPGA's build, with its own LiteX fork. (`make
   litex-probe` here elaborates the same wrapper in a mainline LiteX SoC: the
   fork's `gated_replicas` is missing from mainline.)
3. **The PROM's console**: its `init-fbc` (`fbc_init.fth:110`), rectangle
   fills and BLITs (`fbc_init.fth:234-279`), text drawn by the CPU after
   `fbc-busy-wait`.
4. **NetBSD**: `cgsix0` at boot, the console (Gallant 12×22, one COLOR1 FONT
   write a glyph row, BLIT scrolls), then X with `suncg6` (EXA: fills, copies,
   plane masks, COLOR8 FONT uploads clipped by CLIPMINX/MAXX). The co-simulation
   workloads `netbsd-console` and `netbsd-x11` are the same.
5. **SunOS 4.1.4 and Solaris 2.4**, once §6 is done: `ss5-*` and `sol24-*`
   in `cosim/README.md`.

If a screen goes wrong, SunGXEngine finds the command at fault: record the
workload's register trace in QEMU's SS-5 (`scripts/qemu-trace.py`), replay it
into the RTL and the reference model (`trace_` tests), and watch a pixel
(`GXE_TRACE_WATCH=x,y`).

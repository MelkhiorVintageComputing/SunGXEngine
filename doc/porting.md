# SunGXEngine: integrating it

`doc/interface.md` is the contract. This file is the recipe for the two
downstream projects.

## SBusFPGA (LiteX, XC7A35T)

SBusFPGA keeps its own `cg6_fb` (DAC, FHC, THC, scan-out). The engine
replaces `cg6_accel` (the VexRiscv emulation of the FBC). `litex/gxe.py`
provides `GXEAccel`, with `CG6Accel`'s constructor and its `bus`:

- `bus`: the FBC + TEC slave, for the existing `cg6_fbc` region
  (`0x700000`, `0x2000`);
- VRAM: a LiteDRAM crossbar port of its own (128 bits on SBusFPGA), driven
  directly by `gxe_litedram` (`LITEDRAM = 1`). `base_fb` stays the system
  address of VRAM; the wrapper turns it into an offset in the port.
  `native=False` keeps `cg6_accel`'s path instead, the Wishbone master
  through `LiteDRAMWishbone2Native`: correct, but slower, as the converter
  (at equal widths) issues one word's command and waits for its data before
  the next;
- FHC.CONFIG: derived from `hres` (RES) with FBID `0x60`, REV 1. The GX
  draws at 1024, 1152, 1280 or 1600 pixels wide only;
- no microcode ROM/RAM, no R5 masters;
- `has_poly=False` leaves out the rasteriser if the A35T is short of room:
  quads that are not rectangles then report DRAW_SOFTWARE, and NetBSD and
  X draw them in software, as they do for any DRAW_SOFTWARE. Out of context
  on the A35T at 128 bits the engine takes about 9.8k LUTs with the
  rasteriser and 7.1k without (`make ooc`, doc/PLAN.md M8), and no BRAM;
  the VexRiscv, its ROM and RAM it replaces come back.

In `sbus_to_fpga_soc.py`, the `if (cg6):` block that builds the accelerator
becomes:

```python
            if (cg6):
                sys.path.append("<SunGXEngine>/litex")
                from gxe import GXEAccel
                self.submodules.cg6_accel = GXEAccel(soc=self, base_fb=base_fb, hres=hres, vres=vres)
                self.bus.add_slave("cg6_fbc", self.cg6_accel.bus, SoCRegion(origin=self.mem_map.get("cg6_fbc", None), size=0x2000, cached=False))
                self.bus.add_slave("cg6_fhc", self.cg6.bus2, SoCRegion(origin=self.mem_map.get("cg6_fhc", None), size=0x2000, cached=False))
                self.bus.add_slave("cg6_alt", self.cg6.bus3, SoCRegion(origin=self.mem_map.get("cg6_alt", None), size=0x2000, cached=False))
                # removed: the cg6_accel_r5_i / cg6_accel_r5_d masters and the
                # cg6_accel_rom / cg6_accel_ram memories (blit_cg6.raw)
```

Points to know:

- **Slow accesses.** A FONT access can wait for milliseconds behind a
  full-screen clear or a scroll (doc/interface.md 3). SBusFPGA's bridge
  reruns any access slower than about 50 SBus clocks; the engine is safe
  against that, including the abort on the very edge of the ACK. LiteX has
  no RTY, so `RTY_CLKS` stays 0. The host sees reruns, not errors. The
  emulation instead buffered 2048 FONT words and dropped what overflowed.
- **Direct VRAM access.** The host's VRAM accesses (the `cg6` VRAM window,
  through the bridge to main RAM) must wait while `cg6_accel.busy` is high
  (doc/interface.md, "Direct VRAM access"): gate STB/CYC of that path with
  `~busy`. OpenWindows depends on it (errata #12). (The VexRiscv emulation
  also draws FONT words some time after the host wrote them, so it may show
  the same race.)
- **Vertical blank.** `cg6_fb` exports no vblank pulse. MISC.VBLANK_OCCURRED
  stays clear until `cg6_accel.vblank` is driven with one clock per frame.
  Only software that polls MISC for vblank (sundiag) needs it; the PROM and
  the kernels use the THC.
- **A single-chip GX** (`fbc_rev` ≥ 5, as the TurboGX+). Drive
  `cg6_accel.line` with the scan-out's current line (0 at the end of the
  active area) and `cg6_accel.vds` with the THC's Q_VDS: XGL reads them in
  the TEC page to time its buffer flips (errata #27). With two buffers in
  4 MiB, make the VRAM window show the VRAM again from + 4 MiB: XGL reaches
  the buffers at + 4 MiB and + 6 MiB (errata #28).
- **Byte lanes.** The engine writes pixel (x, y) at byte `base_fb + y·pitch + x`,
  with lane *i* at address + *i*. That is LiteX's convention, and the one
  `cg6_fb` scans out.
- **Not yet done here:** elaborating inside SBusFPGA's SoC itself. It needs
  the LiteX fork SBusFPGA builds with (`create_clkout(gated_replicas=…)`),
  which mainline LiteX lacks. `make litex-probe` elaborates the same wrapper
  in a mainline LiteX SoC instead: generated, linted with the RTL (no
  port-connection warnings allowed), and elaborated by Yosys.

## Sun-3_FPGA (XC7A100T, no LiteX)

All three blocks come from the engine (`HAS_SYS_REGS = 1`). The P4 card
window decodes:

| card offset | to |
|---|---|
| `0x200000`-`0x3FFFFF` | `wbs_sys`, word address = (offset − `0x200000`) / 4 |
| `0x700000`-`0x701FFF` | `wbs_fbc`, word address = (offset − `0x700000`) / 4 |
| `0x800000`- | VRAM, mapped by the integrator to the same memory as `fb_base_i` |

- The 68020 is big-endian. Register words pass through unchanged (`SEL[3]` is
  the byte at the lowest address). The DAC is byte-wide on bits 31:24.
- Hold the CPU's VRAM accesses while `busy_o` is high (errata #12).
- `irq_o` is the THC vertical-blank interrupt (level 4 on the P4 bus).
- The VRAM port: `wbm_*` to a Wishbone memory (as the MIG behind a
  Wishbone bridge), or, if the board's memory is LiteDRAM, `ldr_*` on a
  crossbar port of its own (`LITEDRAM = 1`, doc/interface.md §4).
- The scan-out is the integrator's. It follows `vid_*` (palette, overlay,
  cursor), `dac_ctrl_o`, `cursor_xy_o`, `hcmisc_o` (VIDEO enable) and
  `timing_o`. `vblank_o` and `vsync_o` come from the engine's own timing
  generator (`UNIT_CLKS` sets its pace).
- The bus may wait (`RTY_CLKS = 0`) as long as its own timeout allows
  milliseconds. Otherwise set `RTY_CLKS` and turn RTY into a 68020 retry
  (BERR + HALT).

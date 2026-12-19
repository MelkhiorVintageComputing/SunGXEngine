# Integrating SunGXEngine into Sun-3_FPGA

A guide for adding a GX (cg6) on the P4 bus of
[Sun-3_FPGA](https://github.com/MelkhiorVintageComputing/Sun-3_FPGA)'s
Sun-3/60. The work is done in that project. `doc/interface.md` is the
contract it relies on; this file says how to meet it there. It was
written from Sun-3_FPGA at commit `788750d`: file and line references are
to that tree, and may have moved since.

Nothing here has run on the board yet. The engine itself is checked by its
regression and by co-simulation in QEMU's Sun-3/60 with a P4 GX, where PROM
3.0.1, SunOS 4.1.1, SunView, OpenWindows 2.0 and sundiag's `cg6test` give
the same screens and VRAM as QEMU's own GX (`cosim/README.md`).

## 1. What the card is

| | |
|---|---|
| Where | obmem (type 0) `0xFF000000`, 16 MiB: the P4 slot of a 3/60 |
| Blocks | all three from the engine (`HAS_SYS_REGS = 1`): DAC, FHC/THC and FBC/TEC |
| Interrupt | level 4, autovectored, the THC's vertical blank |
| VRAM | 1 MiB in DDR3, shared by the CPU and the engine |
| Scan-out | Sun-3_FPGA's, 8 bits a pixel through the DAC's palette (§6) |

SunOS's kernel configuration for a 3/60 has it as `cgsix0 at obmem 7 csr
0xff000000 priority 4`; its driver maps the P4 register, which is FHC CONFIG
at `0x300000` (ID byte `0x60`, read only). Boot PROM Rev 3.0.1 probes that
register first (Sun-3_FPGA's `CLAUDE.md`) and puts its console on the GX;
it is the PROM the co-simulation runs, so build with `ROM_VER=3.0.1`. What
Rev 1.9, the project's default, does with a GX has not been tried: at worst
the console stays on ttya, and SunOS still finds the card.

The on-board bw2 is also at `0xFF000000`, so the two cannot both be decoded
there. A GX build replaces the bw2: `MATCH_FB` (`rtl/sun3/sun3_fpga.v:625`)
gives way to the GX's decode, and a GX build leaves `SUN3_FB` off.

## 2. Engine parameters

| Parameter | Value | Why |
|---|---|---|
| `MEM_DW` | 128 | the width of the MIG's and BrianHG's beat |
| `LITEDRAM` | 0 | the Wishbone master `wbm_*` |
| `VRAM_LOG2` | 20 | 1 MiB, a P4 GX's; 1152×900 fits |
| `HAS_SYS_REGS` | 1 | the engine holds the DAC, FHC and THC |
| `FBID`, `FBC_REV`, `THC_REV` | `0x60`, 1, 1 | a two-chip GX, as QEMU's and the co-simulation's |
| `HAS_POLY` | 1 | SunView and OpenWindows draw lines and polygons |
| `HAS_TEC_XFORM` | 0 or 1 | 1 for sundiag's sine test and xnews's TEC use (errata #16); about 1,800 LUTs |
| `DBUF` | 0 | a P4 GX has one buffer |
| `RTY_CLKS` | 0 | the 68020 bus has no retry here (`P_HALT_n` is tied high, `sun3_fpga.v:160`) |
| `UNIT_CLKS` | 14 at 83.33 MHz | clocks per 16 pixels at 92.94 MHz (§6.4) |

These are what the Sun-3 co-simulation runs, but for its 64-bit bus
(`make -C cosim/rtl` defaults: `FBC_REV=1 VRAM_LOG2=20`). Before integrating, the same configuration passes
SunGXEngine's regression: `make test MEM_DW=128 VRAM_LOG2=20`.

## 3. Clocks

The engine has one clock, `clk_i`, and a synchronous active-high reset. It
meets 110 MHz out of context on the XC7A100T (`make ooc`), so it runs in
the memory controller's user clock with room to spare:

| Board | Engine clock | Source |
|---|---|---|
| Wukong | MIG `ui_clk`, 83.33 MHz | DDR3-667 at 4:1 (`syn/mig/sun3_mig.prj`) |
| DECA | BrianHG `CMD_CLK`, 125 MHz | above what the engine is known to meet on a MAX 10 (§9) |

On the Wukong this puts the engine's VRAM master in the domain of
`mig_arb`'s clients (no crossing). Its register slaves are then reached from
the CPU clock across the same kind of crossing the memory path already has
(§4). There is no 100 MHz clock on either board; spare outputs of MMCM A or
PLL A could make one, but nothing needs it.

Reset: hold the engine in reset until the memory controller has calibrated,
as the rest of the machine is (`reset_sync`).

## 4. The CPU's path to the card

### 4.1 Decoding

Next to `MATCH_FB` in `rtl/sun3/sun3_fpga.v`:

```verilog
// GX: the 16 MiB P4 window at obmem 0xFF000000
assign MATCH_GX = (EN_DEV) & (TYPE == 2'h0) & !DISACC & (ma_pmap2devices[18:11] == 8'hFF) & C_S6;
```

The card offset is `PA[23:0] = {ma_pmap2devices[10:0], SUN3_ADR_IN[12:0]}`,
the same physical address `wish7990_sun3_regs` gets (`sun3_fpga.v:1077`).
Sub-decode it:

| Card offset | Goes to | Wishbone address |
|---|---|---|
| `0x200000`-`0x3FFFFF` | `wbs_sys` (DAC, FHC with the P4 register, THC) | `adr = PA[20:2]` |
| `0x700000`-`0x701FFF` | `wbs_fbc` (FBC, TEC) | `adr = PA[12:2]` |
| `0x800000`-`0x8FFFFF` | VRAM: DDR3 at the VRAM base (§5) | as `MATCH_FB`'s remap |
| anything else | nothing: acknowledge, read 0 | |

Every access in the window must be answered, unused offsets included: the
window is exempt from the bus timeout (below), so a missing DSACK would
hang the CPU. `wbs_sys` already answers its whole range (the P4 ROM at
`0x380000` reads 0, which SunOS does not use).

`MATCH_GX` joins the data mux (`sun3_fpga.v:879`), `DO_ACK` (`:915`) and the
timeout's exemption list (`:305`). The exemption is needed: an FBC access
can wait milliseconds (a FONT write behind a full-screen scroll waits up to
3.3 ms, `doc/interface.md` §3), and the timeout fires after about nine CPU
clocks.

### 4.2 Byte lanes

The 68020 is big-endian and Sun-3_FPGA's bridges pass that through: byte
address +0 is `DAT[31:24]` / `SEL[3]` (`sun3_wishbone_bridge.v:60`). That is
what the engine's register slaves expect (`doc/interface.md` §2): register
words pass unchanged, writes take effect only with `SEL = 1111`, and the DAC
takes bytes on `SEL[3]` (bits 31:24). Reads are always `SEL = 1111` there,
which the engine accepts.

### 4.3 The crossing, and ordering

The engine's slaves run in its clock; the CPU in its own. Use the pattern
the memory path already has: with `WB_FIFO=1` (the default),
`sun3_cached_fifo_bridge` queues the CPU's accesses and replays them in
`ui_clk`. **Send the GX's register accesses through that same queue**, and
split them from memory on its `ui_clk` side:

- **Order.** CPU writes to memory are posted: acknowledged once queued
  (16 deep). If the engine's registers were reached by another path, a BLIT
  started by an FBC access could read VRAM before the CPU's earlier pixel
  writes left the queue. One queue keeps them in program order.
- **Reads wait.** FBC and TEC reads must return their data (STATUS,
  DRAWSTATUS, FONT reads in COLOR8, TEC data): use the bridge's tagged reads,
  as for memory.
- **Not cached.** Neither the registers nor the VRAM window may go through the
  read cache (`CACHEABLE = MATCH_MEM & ~MATCH_FB`, `sun3_cached_fifo_bridge.v:113`):
  the engine writes VRAM behind its back. Treat `MATCH_GX` as the bridge
  treats `MATCH_FB`.
- **Posted register writes** are fine: the GX's own bus posts nothing, but
  the engine has the order it needs once writes arrive in order.

### 4.4 Holding VRAM accesses while the engine draws

The engine queues commands, and software touches VRAM without waiting for
STATUS.BUSY (OpenWindows writes it right after FONT writes, errata #12).
So a CPU access to VRAM must wait while `busy_o` is high
(`doc/interface.md`, "Direct VRAM access").

Do it on the queue's `ui_clk` side, in the engine's clock, where both are
in order: before the bridge issues an access to the VRAM window, wait
while `busy_o` is high, **or while the previous access was a GX register
access acknowledged in the last clock** (`busy_o` rises the clock after the
access that queued the work). Holding it in the CPU's clock instead would
need `busy_o` across a synchroniser, and an FBC write followed at once by a
VRAM access could slip past the stale value.

Only VRAM accesses wait. Register accesses must not be held on `busy_o`: the
engine answers them itself, and a FONT write behind a long command is what
makes `busy_o` fall in the first place.

### 4.5 WB_FIFO = 0

With `sun3_wishbone_bridge` (one master in the CPU clock), the simplest
build runs the engine in the CPU clock too (20 to 40 MHz): no crossing, and
the ordering is the bus's own. It draws a third or a quarter as fast, and
its VRAM master then needs `wb_to_mig_ui`'s crossing like the CPU's. Prefer
`WB_FIFO = 1`.

## 5. VRAM

### 5.1 Where

Give the VRAM 1 MiB of DDR3 that main memory does not use, e.g. the top
megabyte below the bw2's window: DDR3 bytes `0x0FD00000`-`0x0FDFFFFF` (main
memory ends at 24 MiB at most). Then:

- the CPU's window: `wb_adr = {VRAM_BASE[31:20], PA[19:2]}` for card
  offsets `0x800000`-`0x8FFFFF`, as `MATCH_FB`'s `{11'h07F, P_ADR_IN[20:2]}`;
- the engine: `fb_base_i = VRAM_BASE` (a byte address on its master port).

### 5.2 Byte order

The engine numbers its master's byte lanes little-endian: pixel (x, y) is
byte `fb_base_i + y·pitch + x`, on lane *i* = address mod 16
(`doc/interface.md` §2). Sun-3_FPGA packs CPU words into a 128-bit beat
with word *k* (`PA[3:2]`) in bits `[32k +: 32]` and its bytes big-endian,
so CPU byte *A* is in beat bits `[32·A[3:2] + 8·(3 − A[1:0]) +: 8]`
(`sun3_cached_fifo_bridge.v:56`, `wb_to_mig_ui.sv:95`).

To make the engine's pixel *x* the CPU's byte *x*, **reverse the bytes in
each 32-bit group** of the engine's master port, and nothing else (wiring
only):

```verilog
// engine lane 4k+j <-> memory lane 4k+3-j, for k = 0..3, j = 0..3
for (genvar k = 0; k < 4; k++) begin : g_lanes
  for (genvar j = 0; j < 4; j++) begin : g_byte
    assign mem_wdat[32*k + 8*(3-j) +: 8] = gxe_wbm_dat_o[32*k + 8*j +: 8];
    assign gxe_wbm_dat_i[32*k + 8*j +: 8] = mem_rdat[32*k + 8*(3-j) +: 8];
    assign mem_sel[4*k + (3-j)]           = gxe_wbm_sel_o[4*k + j];
  end
end
```

The 32-bit words keep their order, so addresses need no change: the
engine's `wbm_adr_o` counts 16-byte beats, the MIG's `app_addr` 2-byte units
(`{wbm_adr_o, 3'b000}`) and BrianHG's `CMD_addr` bytes (`{wbm_adr_o, 4'b0000}`).
The MIG's mask is active high for "do not write" (`~mem_sel`), BrianHG's for
"write" (`mem_sel`).

### 5.3 A third memory client

`boards/Wukong/mig_arb.sv` has two clients (the CPU, the bw2's scan-out),
one beat a request and one transaction in flight. The engine needs:

- a client that writes as well as reads (masked writes);
- its Wishbone bursts (`CTI = 010`, up to `CHUNK` beats, then `111`) taken a
  beat at a time: each beat one MIG request, ACK when it completes. The
  engine accepts any number of wait states between beats, and needs no burst
  support from the memory;
- the scan-out first, then the CPU and the engine in turn: the scan-out is
  the only client with a deadline.

That is correct, but slow: one read in flight is about 21 `ui_clk` a beat,
63 MB/s, so a full-screen copy (a read and a write a beat) takes some 20 ms.
Fills only write, and run much faster. The real limit is the scan-out (§6.2):
fix `mig_arb` for it and the engine gains too.

On the DECA, BrianHG's controller has several ports: raise `N_DDR3` by one
(`deca_top.sv:355`) and adapt the engine's master the way the scan-out's port
is adapted (`deca_top.sv:516`), writes included.

## 6. Scan-out

There is none in the engine (PLAN D1). Sun-3_FPGA's `fb_scanout.sv` shows
the bw2 at one bit a pixel; the GX needs eight, through the DAC.

### 6.1 What the engine exports

All in the engine's clock (`doc/interface.md` §1.2):

| Port | Use |
|---|---|
| `vid_we`, `vid_sel`, `vid_idx`, `vid_data` | one event a write: `sel` 0 palette entry `idx` (`data` = `{8'h00, R, G, B}`), 1 overlay colour `idx` 0-3, 2 cursor plane A row `idx`, 3 cursor plane B row `idx` (bit 31 the leftmost pixel) |
| `dac_ctrl_o` | Bt458 registers: read mask 7:0, blink mask 15:8, command 23:16, test 31:24 |
| `cursor_xy_o` | X in 31:16, Y in 15:0, signed, the cursor's top-left corner; −32,−32 is off |
| `hcmisc_o` | bit 10 VIDEO: 0 blanks the screen |
| `timing_o` | the THC timing registers, if the scan-out wants the window from software |

Keep palette (256 × 24), overlay (4 × 24) and cursor (2 × 32 × 32) in
dual-clock RAMs written in the engine's clock by the `vid_*` events and
read in the pixel clock. `dac_ctrl_o`, `cursor_xy_o` and `hcmisc_o` change
rarely: take them across with a synchroniser that copies a stable word
(sample when unchanged for two clocks, or a handshake), and latch the
cursor position at the start of vertical blank, as the THC does.

### 6.2 Reading VRAM

1152 bytes a line, 72 beats of 128 bits. Pixel *x* of a line is the CPU's
byte *x* (§5.2), so in the beat at `x / 16` it is bits
`[32·x[3:2] + 8·(3 − x[1:0]) +: 8]`.

The bw2's 9 beats a line fit `mig_arb`'s one read in flight; 72 do not. At
about 21 `ui_clk` a read, a line takes some 18 µs to fetch, and 1280×1024 at
60 Hz shows one every 15.6 µs, with the CPU and the engine to serve as
well. The scan-out therefore needs several reads in flight: settle the
MIG's read ordering (`ORDERING = "STRICT"`, or tags, as `mig_arb.sv:11`
says) and keep, say, 8 reads outstanding. The line buffer grows from 2 × 9
to 2 × 72 beats: one RAMB36 at 128 bits.

### 6.3 Pixels

gx-spec 7.4 and 6.3. For each pixel inside the 1152×900 window, with `P`
the VRAM byte, `A` and `B` the cursor planes' bits at that position (0
outside the cursor), `CR` the command register, `RM` the read mask:

```
ol  = {B & CR[1], A & CR[0]}               // plane A (CURSORA, 0x900) is OL0
rgb = ol != 0 ? overlay[ol]
    : CR[6]   ? palette[P & RM]
    :           overlay[0]
rgb = hcmisc[10] ? rgb : 0                 // VIDEO
```

Blinking can be ignored: no Sun software turns it on. Outside the window,
black, as the bw2's border.

### 6.4 Timing

Keep the HDMI timing as it is (1280×1024 at 60 Hz, the 1152×900 window
centred). The engine's THC counts its own frames for software: the vertical
blank (MISC.VBLANK_OCCURRED, the interrupt, `vblank_o`) comes at the pace
its timing registers give, `UNIT_CLKS` clocks per 16 pixels.
The PROM programs 1152×900 at 66 Hz, 92.94 MHz pixels: 16 pixels are 172 ns,
14 clocks at 83.33 MHz (17 at 100 MHz, 22 at 125 MHz). It need not match the
HDMI frame; software only uses it to pace itself and to load the colour
map in the blank.

## 7. Interrupt

`irq_o` is a level (HCMISC INT and INTEN). OR it into `sun3_fpga`'s
`V_INT` input at the board's top (`wukong_top.sv:417`), the level-4 source
the bw2's vertical blank uses today; `sun3_fpga` synchronises it into the
CPU clock (`sun3_fpga.v:1021`).

The interrupt register latches level 4 until software turns EN.INT4 off
(`sun3_irq_priority.v:60`). SunOS's GX driver does that: `cgsixintr` ends
with `cg6_int_disable`, which clears EN.INT4 (`setintrenable(0)`) and
acknowledges INT in HCMISC, and `cg6_int_enable` sets both again when it next
wants a vertical blank. (QEMU's Sun-3 does not latch, and the co-simulation
passes with it; the latch is what a real 3/60 does with its video
interrupt.)

## 8. Build

SunGXEngine as a submodule under `Inputs/`, as the project keeps its
third-party cores. A `GX=1` knob:

- `syn/Makefile`: `GX ?= 0`, in the output directory's name, passed to
  `build.tcl` (one more argument) and as `-gx` to `quartus.tcl`;
- `build.tcl` / `quartus.tcl`: `lappend defines SUN3_GX`, and the sources in
  this order (`gxe_pkg.sv` first):

  ```
  gxe_pkg.sv gxe_fifo.sv gxe_tec_fpu.sv gxe_tec.sv gxe_fbc.sv gxe_sys.sv
  gxe_edge.sv gxe_engine.sv gxe_wbm.sv gxe_litedram.sv gxe_top.sv
  ```

- `rtl/sun3/sun3_config.vh`: a default for `SUN3_GX`, and `SUN3_FB` off
  when it is on (both decode `0xFF000000`);
- the GX's scan-out in place of `fb_scanout` with `VIDEO=1`;
- `sim/compile_sun3.sh`: the same files, for xsim.

The RTL is plain SystemVerilog-2012 with no vendor primitives; its RAMs are
inferred (one write port). The parameters are set on `gxe_top`'s instance
(§2).

## 9. Resources

Out of context on the XC7A100T-1 (`make ooc`, `doc/PLAN.md` M8):

| `MEM_DW` | Options | LUTs | FFs | BRAM36 |
|--:|---|--:|--:|--:|
| 64 | sys regs, rasteriser | 9,372 | 4,950 | 0.5 |
| 128 | sys regs, rasteriser | 10,270 | 5,085 | 0.5 |
| 64 | TurboGX+, 4 MiB, TEC transforms | 11,367 | | 0.5, 4 DSP |

A full Wukong build uses some 20,000-23,000 of the A100T's 63,400 LUTs, so
the engine fits with the scan-out's line buffer and colour RAMs beside it.

The DECA is another matter. With Ethernet, SCSI and video it already uses
40,879 of the 10M50's 49,760 LEs (82%) and 161 of 182 M9Ks, and the engine
is some 10,000 six-input LUTs, more in four-input LEs. It does not fit
without taking something out (the bus trace RAMs, the cache, Ethernet).
**The engine has never been through Quartus**: nothing here says it meets
timing on a MAX 10 at 125 MHz; run it in a slower clock there if it does
not (it needs no particular speed, only the memory and the bus wait longer).

## 10. Bring-up

In order, each step before the next:

1. **SunGXEngine's regression** in the chosen configuration:
   `make test MEM_DW=128 VRAM_LOG2=20` (and `HAS_TEC_XFORM=1` if used).
2. **Registers alone** (xsim, then the board): from the PROM's monitor,
   read the P4 register (`0xFF300000`: `0x60` in the top byte, read only),
   write and read FBC registers (`0xFF700000` + offset), fill a rectangle
   (`doc/interface.md`'s recipes, gx-spec 10.2) and look at VRAM through
   the CPU's window.
3. **PROM 3.0.1's console** on the GX (`ROM_VER=3.0.1`): banner, logo,
   scrolling. QEMU's `boot` and `scroll` workloads show what it must look
   like (`cosim/README.md`).
4. **SunOS 4.1.1**: `cgsix0` at boot, the console, then SunView (lines,
   polygons, the cursor), sundiag's `cg6test` (it checks every section
   against pixrect's memory model and reports the first difference), then
   OpenWindows 2.0.

If a screen goes wrong, SunGXEngine's tools find the command at fault:
record the workload's register trace in QEMU (`scripts/qemu-trace.py`) and
replay it into the RTL and the reference model (`trace_` tests,
`GXE_TRACE_WATCH=x,y`).

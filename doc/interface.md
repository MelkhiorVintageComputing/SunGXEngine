# SunGXEngine: interface contract

This is the contract between the engine and the downstream projects
(Sun-3_FPGA, SBusFPGA). `doc/PLAN.md` holds the plan. The register semantics
are those of `Inputs/doc/SunGX_Analysis` (gx-spec), plus the choices listed
in §5, where the spec leaves room or the engine differs on purpose.

## 1. Top level: `gxe_top`

### 1.1 Parameters

| Parameter | Default | Values | Meaning |
|---|---|---|---|
| `MEM_DW` | 64 | 64, 128 | VRAM port data width |
| `LITEDRAM` | 0 | 0, 1 | VRAM port: 0 the Wishbone master `wbm_*`, 1 a LiteDRAM native user port `ldr_*` (§4) |
| `VRAM_LOG2` | 20 | 20, 21, 22, 23 | VRAM size, 1 / 2 / 4 / 8 MiB. 8 MiB is all an SBus GX's map has room for (VRAM at `0x800000` of 16 MiB) |
| `CHUNK` | 32 | 8 to 32 | longest burst the engine asks for, in bus words |
| `CQ_DEPTH`, `AQ_DEPTH` | 16, 16 | powers of two | command queue, attribute-set queue |
| `HAS_SYS_REGS` | 1 | 0, 1 | include DAC, FHC and THC behind `wbs_sys` |
| `HAS_TEC` | 1 | 0, 1 | store the TEC registers (context switches read them back) |
| `HAS_TEC_XFORM` | 0 | 0, 1 | the TEC transforms (§6): matrices, clip check, divide, COMMAND, autoload into the FBC. 0: the TEC page is storage, as in QEMU (errata #16) |
| `HAS_POLY` | 1 | 0 | 1: the rasteriser draws any quad (points, lines, triangles, quads, OVERLAP and NONOVERLAP). 0: only rectangles; other quads report DRAW_SOFTWARE (errata #7), which saves the four edge walkers |
| `DBUF` | 0 | 0, 1 | double buffering (§5.11): the VRAM is two buffers, buffer 1 in its upper half, each with `2^(VRAM_LOG2-1)` bytes (so `VRAM_LOG2` ≥ 21 for 1152×900). 0: one buffer, the whole VRAM |
| `RTY_CLKS` | 0 | 0, or ≥ 2 | FBC slave: 0 waits as long as needed; otherwise an access that has waited this many clocks ends with RTY, without effect (§3) |
| `FBID`, `FBC_REV`, `THC_REV` | `0x60`, 1, 1 | | identity seen by software (FHC.CONFIG, HCMISC.REV). 1/1 matches QEMU's cg6. `FBID` 3:0 is the monitor sense, as the single-chip boards report it (7 − the code) |
| `FBC_REV` ≥ 5 | | 5-8, 11 | a single-chip GX (§7): 5-8 the LSC (SPARCstation IPX, LX, the later GX), 11 the TGX (TurboGX, TurboGX+) |
| `BT467` | 0 | 0, 1 | DAC answers Bt467 ID reads |
| `UNIT_CLKS` | 17 | ≥ 1 | clocks per 16 pixels, the unit of the 1988 THC timing registers: at 1152×900, 66 Hz, the pixel clock is 92.94 MHz, so 17 clocks at 100 MHz is close enough for vblank pacing. A single-chip load clock (8 or 4 pixels) lasts half or a quarter of it, at least one clock |

### 1.2 Ports

All synchronous to `clk_i`. `rst_i` is synchronous and active high.

| Group | Signals | Notes |
|---|---|---|
| `wbs_fbc_*` | 32-bit Wishbone B4 classic slave; `adr[10:0]` word address; ACK, ERR (never), RTY (only with `RTY_CLKS`) | FBC at card `0x700000` (words 0-1023), TEC at `0x701000` (words 1024-2047) |
| `wbs_sys_*` | 32-bit Wishbone B4 classic slave; `adr[18:0]` word address | card `0x200000`-`0x3FFFFF`: DAC `0x200000`, FHC `0x300000`, THC `0x301000` |
| `wbm_*` | Wishbone B4 classic master, `MEM_DW` data bits, `adr` in bus words | CTI incrementing bursts (`010`, last beat `111`); BTE always linear |
| `ldr_*` | LiteDRAM native user port, `MEM_DW` data bits: `cmd` (`valid`, `ready`, `we`, `last`, `addr` in bus words), `wdata` (`valid`, `ready`, `data`, `we` byte enables), `rdata` (`valid`, `ready`, `data`) | with `LITEDRAM = 1`; the other port's outputs are held at 0 (§4) |
| `fb_base_i` | 32 bits, byte address | where VRAM offset 0 is on the VRAM port; must be a multiple of `MEM_DW/8` (the low bits are ignored) |
| `ext_config_i`, `ext_vblank_i` | | used only with `HAS_SYS_REGS = 0`: FHC.CONFIG as the integrator's FHC holds it (RES picks the pitch), and a one-clock pulse per vertical blank (sets MISC.VBLANK_OCCURRED) |
| `ext_line_i`, `ext_vds_i` | 11 and 32 bits | used only with `HAS_SYS_REGS = 0` on a single-chip GX: the scan-out's current line (0 at the end of the active area, as HCHSDVS.CVLINE) and the THC's Q_VDS, which TEC `0x09C` and `0x0C8` read (§7.5) |
| `irq_o` | | HCMISC.INT & HCMISC.INTEN; level, cleared by writing INT = 1 |
| `busy_o` | | something is queued or being drawn, from the clock after the access that queued it. Hold direct host accesses to VRAM while it is high (below) |
| `bdisp_o` | | MISC.BDISP selects buffer 1 (on a single-chip GX, FHC.CONFIG bit 9) and `DBUF = 1` (0 otherwise): the scan-out shows the VRAM's upper half |
| `flip_o` | | single-chip GX: one-clock pulse at the vertical blank after software asked for a flip (MISC bit 25). The engine's FHC toggles CONFIG bit 9 then; with `HAS_SYS_REGS = 0`, the integrator's must |
| `vblank_o`, `vsync_o` | | one-clock pulse at the start of vertical blank; vertical sync level |
| `vid_*` | `we`, `sel[1:0]`, `idx[7:0]`, `data[31:0]` | video state events for a scan-out: `sel` 0 palette entry `idx` (`data` = `{8'h00, R, G, B}`), 1 overlay colour (`idx` 0-3, same format), 2 cursor plane A row, 3 cursor plane B row (`idx` 0-31, `data` = the row) |
| `dac_ctrl_o` | `{test, command, blink mask, read mask}`: Bt458 control registers 7 to 4 | |
| `cursor_xy_o`, `hcmisc_o`, `timing_o` | THC cursor position, HCMISC, and `{HCREFRESH, HCVD, HCVS, HCHD, HCHSDVS, HCHS}` at 32 bits each (HCHS in bits 31:0) | |
| `qtiming_o` | single-chip GX: `{STRAP, Q_VDE, Q_VDS, Q_VSE, Q_VSS, Q_HDE, Q_HSEDVS, Q_HDS, Q_HSE, Q_HSS}` at 32 bits each (Q_HSS in bits 31:0); 0 on a two-chip GX | the timing a scan-out of a single-chip GX follows (§7) |

With `HAS_SYS_REGS = 0`, `wbs_sys` acknowledges everything, reads return 0,
and the video outputs are held at 0.

There is no scan-out (D1). A downstream project reads VRAM itself and builds
its picture from `vid_*`, `dac_ctrl_o`, `cursor_xy_o` and `hcmisc_o`.

## 2. Byte and bit order

- **Registers:** `DAT` bit 31 is register bit 31. Writes take effect only
  with `SEL = 1111`; any other SEL is acknowledged and ignored (gx-spec 2.3:
  the GX has no byte writes to its registers). The DAC is the exception: it
  takes byte writes on `SEL[3]`, data in bits 31:24, and reads return the
  byte in bits 31:24.
- **Framebuffer:** one byte per pixel. Pixel (x, y) is at
  `fb_base_i + y·pitch + x`, with pitch 1024, 1152, 1280 or 1600
  (FHC.CONFIG.RES). On the master bus, byte lane *i* (`DAT[8i+7:8i]`) is
  address + *i*. The number of lines is `2^VRAM_LOG2 / pitch`.
- **FONT data:** COLOR1 bit 31 is pixel X0. COLOR8 bits 31:24 are pixel X0.

## 3. Bus behaviour

Nothing holds the bus while drawing, except where the answer must wait:

| Access | Latency |
|---|---|
| any write except FONT | acknowledged on the next clock |
| FONT write | the next clock, or once there is room in the command queue |
| STATUS, DRAWSTATUS, BLITSTATUS | 3 clocks after the last write (the classifier settles). A refused issue (queue full) comes back at once with FULL and the exception bit; drivers already retry it (gx-spec 10.1) |
| FONT read, COLOR8 | waits for everything queued ahead of it, then for the memory read |
| TEC data read (`HAS_TEC_XFORM`) | a few clocks: the conversion to the host's type |
| any FBC or TEC access while the TEC works (`HAS_TEC_XFORM`) | waits for the point or COMMAND to finish (§6.5) |
| other reads | the next clock |

Writes to attribute registers while commands are queued are safe. Every
command carries a snapshot of the attributes it was issued with, so a driver
that changes FCOLOR right after DRAWSTATUS still gets the colour it asked for.

**How long the waits last.** A FONT access waits for the commands queued
ahead of it. Sun's software writes FONT without waiting for idle (gx-spec
11). PROM 3.0.1 clears the screen and starts writing text at once, and the
console scrolls with a near full-screen BLIT before each new line. Replaying
the PROM's own register traces (`trace_` tests), single FONT accesses wait
up to **2.7 ms** after a clear and **3.3 ms** after a scroll (64-bit bus,
100 MHz, memory without wait states). A host bus with a timeout must not
see that as an error:

- **`RTY_CLKS = 0`** (default): the slave holds ACK. Fine for a bus with no
  timeout, or one the integrator sets (Sun-3_FPGA).
- **`RTY_CLKS = n`**: after *n* clocks the access ends with RTY and has no
  effect. The bridge retries it (SBus: ACK_RERUN; 68020: retry). Set *n*
  below the bridge's own timeout. SBusFPGA's gives up after about
  50 SBus clocks (2 µs, so `RTY_CLKS` ≤ ~150 at 100 MHz).
- **A host that abandons a cycle on its own** (drops CYC before it has
  sampled ACK) and retries is safe, even when it gives up on the very clock
  edge the ACK appears. That is SBusFPGA's bridge, and LiteX buses have no
  RTY. A FONT access takes effect in its ACK cycle, and only if the master
  still holds the same access then. A compliant classic master keeps STB up
  until the edge that samples ACK. A COLOR8 FONT read asks for its pixels
  once and keeps them until a FONT read takes them.
  (`bus_abort_races_ack` checks this; the bench host can provoke the race.)

## 4. Memory port

The master moves runs of up to `CHUNK` (+1 for BLIT sources) consecutive
words as one burst. It never issues a burst that crosses the end of VRAM:
such a run is split into two. The destination is read only when the result
depends on it: a ROP that uses the destination, or a PLANEMASK that keeps
some planes. PIXELMASK and the ends of a span become byte selects, not
reads. A span whose PIXELMASK is all zeroes, or with BWRITE0 disabled,
moves nothing. An `ERR` ends the beat like `ACK`.

A chunk's write may still be in flight while the next chunk is computed:
the engine keeps two chunks' worth of write data and owes at most two write
runs. A read is issued only after every earlier write run has been issued,
and both ports keep a port's data in command order, so a read sees the
writes before it.

**LiteDRAM** (`LITEDRAM = 1`, `gxe_litedram`, from RD5480): one command per
bus word, `cmd.last` on a run's last; the data then moves on the
controller's schedule. `rdata.ready` is always 1 (LiteDRAM's crossbar cannot
be held off), and write data is presented whenever some is owed, as
`wdata.ready` is raised without looking at `wdata.valid`. The port relies on
LiteDRAM keeping a port's commands in order (its bank lock). Connect it to a
user port of LiteDRAM's crossbar at `MEM_DW` bits; `fb_base_i` is then a byte
offset in that port's address space. `rst_i` must reset LiteDRAM too, or
come only when the engine is idle. Measured against RD5480's DDR3 model
(`make test MEM_PORT=litedram`), a fill takes 1.13-1.25 clocks a bus word
and text 9.5 clocks a FONT word, as on Wishbone; a BLIT or a
read-modify-write 1.4-1.7, because a chunk that reads waits for its data.

## 5. Behaviour choices

Where the spec leaves room, the engine follows QEMU's cg6 (the co-simulation
reference) unless that would break software. All the choices below are
checked by `tb/cpp/ref_gx.cpp`, which is written from the spec.

1. **Reset values** are QEMU's: MISC = EXCLUDE / COLOR8 / RENDER / BWRITE0
   ENABLE; RASTEROP = PLANE, PIXEL, PATT ONES, OVERLAP; FHC.CONFIG =
   `FBID, REV, RES 1152`; HCMISC.REV = `THC_REV`; CURSOR_XY = `0xffe0ffe0`.
2. **Drawing is clipped to the screen** (pitch × lines) as well as to the clip
   window. Nothing is ever written outside VRAM.
3. **TEC summary bits** in STATUS: TEC_INTERSECT if FBC.CLIPCHECK ≠ 0,
   otherwise TEC_VISIBLE. TEC_INTERSECT makes DRAWSTATUS an exception, so
   software draws it.
4. **BLIT** is hardware if the destination is hidden, if INCLUDE is set and the
   source is hidden, or if: coordinates are in range, no unimplemented mode
   is set, INCLUDE is not set with an intersecting source, and source and
   destination are the same size. Any overlap direction is correct.
5. **DRAW** is hardware when the quad is hidden, or when its coordinates are
   in range, no scan line crosses more than two edges, and no unimplemented
   mode is set. There is no test window (errata #9). With `HAS_POLY = 0`,
   the quad must also be a rectangle: edges alternately horizontal and
   vertical, or all four vertices on one horizontal or vertical line.
6. **Not implemented, reported as exceptions:** HRMONO data (STATUS.HRMONO)
   and the LINEAR raster (RASTEROP.RAST): DRAW_SOFTWARE and BLIT_SOFTWARE.
   FONT writes in those modes are dropped (X0/X1/Y0 still advance).
7. **ACC_OVERFLOW** is never set by the engine; it is only stored (what
   overflows is in the missing chapter 4 of the FBC manual).
   FCOLOR, BCOLOR, PLANEMASK and PATTALIGN keep and read back all 32 bits
   written; only their defined fields draw (errata #11).
8. **Z ports** of the indexed vertex interface clear the CLIPCHECK Z bits of
   the vertices they load, and store nothing.
9. **FONT read** outside COLOR8 returns 0 and does not auto-increment.
10. **HCMISC.VSYNC_ / SYNC_** read low during vertical sync, as the real pins.
11. **Double buffering** (`DBUF = 1`; MISC bits 14:7 as in the 1988 FBC
    manual and pixrect's `cg6fbc.h`). On the GX the two buffers are VRAM
    banks at the same addresses, with their own write enables; here buffer 1
    is the VRAM's upper half. Every read the engine makes (BLIT source,
    destination, FONT read) is from BREAD's buffer (0 if BREAD is 0); each
    buffer BWRITE0/BWRITE1 enable (BWRITE0 unless DISABLE, BWRITE1 if ENABLE)
    gets the result, and the plane mask, which is the VRAM's write mask on the
    GX, protects each buffer's own planes. Writing both buffers costs two
    write passes, and a partial plane mask on a buffer other than BREAD's a
    read of that buffer too. `bdisp_o` tells the scan-out which buffer to
    show; host accesses to VRAM see both buffers, one after the other. With
    `DBUF = 0` BWRITE1, BREAD and BDISP are stored and read back, and change
    nothing. A single-chip GX has sundiag's layout instead (§7).
12. **PICK** (MISC.DRAW = PICK): a DRAW or BLIT sets ACC_PICK if any pixel it
    would draw, after clipping to the clip window and the screen, lies in the
    clip window; a FONT write if its span X0..X1 at Y0 meets the clip window.
    Nothing is written; the plane mask and BWRITE do not matter. DRAW and BLIT
    hits are found by the engine as it walks the object, so ACC_PICK is
    complete once STATUS.BUSY is 0, as for anything else the engine does.

## Direct VRAM access

The host's own reads and writes of VRAM do not go through the engine: the
integrator maps VRAM onto the same memory (PLAN D2). With `DBUF = 1` and
4 MiB on a single-chip GX, the integrator should also show the VRAM again at
card `0xC00000` (VRAM + 4 MiB): Solaris maps 8 MiB of VRAM whenever the PROM
says `dblbuf`, and XGL reaches buffer 0 at VRAM + 4 MiB and buffer 1 at
VRAM + 6 MiB, which are then the VRAM's two halves, where the engine draws
them (errata #28). gx-spec 3.3 has software
wait for STATUS.BUSY = 0 before touching VRAM, but not all software does:
OpenWindows writes VRAM right after FONT writes (errata #12), which works on
the GX and in QEMU because a FONT row is drawn before the host can get there.
The engine queues commands, so **the integrator must hold a host access to
VRAM while `busy_o` is high**. `busy_o` rises the clock after the access that
queued the work, before the host can start another access, and only falls when
everything accepted has been written to memory (on LiteDRAM: when the
controller has taken the last write's data, which it does when it executes
the write). While the host is in a VRAM
access it issues no FBC access, so `busy_o` cannot rise again during the wait.

## 6. TEC transform (`HAS_TEC_XFORM = 1`)

The TEC manual (Sun, January 1988) is the source; its §3.4 (the perspective
divide) and chapter 2 are missing, and where it is silent the choices below
are ours (errata #16 to #21). `tb/cpp/ref_tec.cpp` models all of it, and
`tec_` tests compare the two. With `HAS_TEC_XFORM = 0` the TEC page is
storage with QEMU's masks, as before.

### 6.1 Registers

| Offset | Register | Behaviour |
|---|---|---|
| `0x000` | MV_MATRIX | bits 15 DIV, 14 AUTOLOAD, 13 H (W seen), 12 Z (Z seen), 10 I (0: 3 rows, 1: 4), 9:8 J (columns − 1), 5:0 base; reads back with mask `0xf73f`. Z and H are set by Z and W port writes and cleared at the end of each point |
| `0x004` | CLIPCHECK | bit 31 EXCEPTION, 24 enable, then per axis x (7:0), y (15:8), z (23:16): bit 7 BACK, 6 LT, 5 IN, 4 GT accumulated since the last write, 3:2 the last point's LT/GT, 1:0 the LE/HE (≤ / ≥) selects. Writable bits `0x81ffffff`; 30:28 read the summary (§6.3) |
| `0x008` | VDC_MATRIX | bits 15:13 TYPE (the data view), 12 VDC_EN, 8 K (0: 2D, 1: 3D), 5:0 base; mask `0xf13f` |
| `0x010`-`0x01c` | COMMAND0-3 (the manual's COMMAND1-4) | one register: a write starts the command, with stride 1 to 4; any of the four reads the last command written |
| `0x100`-`0x1fc` | DATA00-63 | 36-bit registers, read and written through TYPE's view (§6.2) |
| `0x800`-`0xdff` | indexed ports | write only: X, Y, Z, W of point, line, triangle, quad, rect; absolute or relative; INT, FIXED, FLOAT at `0x800`, `0xa00`, `0xc00` as on the FBC. Y, Z, W go to DATA01-03 (Z and W set MV.Z, MV.H); X goes to DATA00 and runs the point |

### 6.2 Numbers

Inside, a number is 36 bits: sign (35), exponent (34:27, bias 127, 0 is
zero) and a 27-bit fraction after a hidden 1. Every product, sum and
quotient is the exact result rounded to a 28-bit significand, to nearest
with ties away from zero. Beyond the largest magnitude a result saturates
and sets CLIPCHECK.EXCEPTION; below the smallest it is zero.

| TYPE | Write | Read |
|---|---|---|
| 0 INT | exact | the FLOAT value (24 bits) truncated toward zero; saturates and sets EXCEPTION beyond 32 bits |
| 1 FIXED | 16.16, exact | 16.16, the same way |
| 2 FLOAT | IEEE single; denormals are zero, infinities and NaNs saturate with EXCEPTION | rounded to 24 bits; beyond the single range `±0x7f7fffff` with EXCEPTION |
| 4 INTERNAL0 | bits 31:0 of the register | bits 31:0 |
| 5 INTERNAL1 | bits 35:32 from data bits 3:0, the rest kept | bits 35:32 in data bits 3:0 |
| 3, 6, 7 | ignored | 0 |

INTERNAL0 then INTERNAL1 is how the kernel saves and restores the 64 data
registers on a context switch (`cgsix.c`): the pair is exact both ways.

### 6.3 A point

An X write to an indexed port runs, in order:

1. **MV** (always). The input is (x, y, z or 0, w or 1), z and w as the
   port wrote them for this point. Column c (c ≤ J) of the matrix starts at
   DATA[base + rows·c], rows 3 (x, y, w) or 4 (x, y, z, w). DATA04+c is the
   input times column c; for a relative port, DATA04+c (the previous
   result) takes the place of the last row's element.
2. **Clip check** (CLIPCHECK bit 24). w is DATA07 if J = 3, otherwise the
   port's W (1 if none); its sign is the sign of the input W. Each axis x, y
   and, if J ≥ 2, z, is compared with ±w under the LE/HE selects (manual
   3.3); the last point's LT/GT and the accumulated bits are updated.
   The summary in CLIPCHECK 30:28 reads HIDDEN (bit 30) if some axis has
   accumulated bits, none of them IN, and not both LT and GT; otherwise
   INTERSECT (bit 29) if any axis has LT, GT or BACK; otherwise VISIBLE
   (bit 28).
3. **Divide** (MV.DIV): x/w, y/w and, with a 3D VDC, z/w, w as in 2.
4. **VDC** (VDC_EN or DIV): DATA08+a = v_a · VDC[2a] + VDC[2a + 1], for
   x, y and, if K = 1, z, where v is the divide's result, or DATA04+a.
5. **Autoload** (MV.AUTOLOAD): z (if there is one), then y, then x, each
   converted to INT, are written to the FBC's **absolute** port of
   the same object (`0x800 + 0x40·object + 4·axis`), with clip codes for
   FBC.CLIPCHECK: 0 inside, 1 LT, 2 GT, 3 both, all 0 when the clip check
   is off. The values come from the VDC when VDC_EN or DIV is set,
   otherwise from DATA04-06 (z if J ≥ 2, y if J ≥ 1). The conversion
   is 6.2's, except for a quad's corners, whose full 28 bits are
   truncated toward zero: what XGL 3.1 draws on a real GX shows both
   (errata #26).

Host X and Y writes to the FBC's own indexed ports leave the FBC's clip
codes alone; a host Z write sets the Z codes of the vertices it loads to 0.

### 6.4 COMMAND

A write to `0x010 + 4·(s − 1)` (s = 1 to 4, the stride) computes

C[j] = Σᵢ (±A[a + s·i]) · B[b + m·j + i], written to DATA[c + s·j],

for i < m and j < n, with m − 1 in bits 31:30, n − 1 in 29:28, the bases
a, b, c in 21:16, 13:8 and 5:0, and bit 27 − i negating A's i-th element
(manual ch. 5). So A and C are rows of a matrix stored by columns, as the
MV matrix is, and B is stored by columns too. sundiag builds its view matrix
this way (stride 4, `0xf0302010 + k·0x10001`). Products and sums are rounded
one at a time, in that order.

### 6.5 Bus and timing

The TEC does one operation at a time through one arithmetic unit
(`gxe_tec_fpu.sv`): from start to result, 8 clocks a multiply, 7 an add,
37 a divide.
While a point or COMMAND runs, **every FBC and TEC access waits**, with RTY
after `RTY_CLKS` like any other wait. So a read after a point sees its
result, and the FBC sees autoloaded vertices before the next host access.
Measured on the bench (`perf_tec_points`, host accesses included): about
330 clocks per sundiag point (4×4 MV, 2D VDC, two INT reads) and 480 for a
4×4 point with clip check, divide, 3D VDC and autoload.

CLIPCHECK.EXCEPTION also shows in FBC STATUS as TEC_EXCEPTION, which makes
DRAWSTATUS an exception (software draws the object).

## 7. Single-chip GX (`FBC_REV` ≥ 5)

gx-spec 12.1 is the source, with the TurboGX and TurboGX+ PROMs (their traces
on QEMU's SPARCstation 5 play back: `trace_tgx`, `trace_tgxplus`,
`trace_tgxplus_test`) and sundiag's `dbuf.c`. Everything else is as on the
two-chip GX. Choices are in `doc/errata.md` #22-#25, #27 and #28.

### 7.1 THC

| Offset | Register | Reset | Behaviour |
|---|---|---|---|
| `0x080` | Sense Bus Register | 0 | stored, 32 bits |
| `0x090` | delay value | 0 | stored, 32 bits |
| `0x094` | STRAP | `0x000D327E` | stored, 32 bits; DAC_MUX (bit 3) sets the load clock: 8 pixels (1) or 4 (0) |
| `0x0A0`-`0x0B0` | Q_HSS, Q_HSE, Q_HDS, Q_HSEDVS, Q_HDE | 4, 0x14, 0x2E, 0xB3, 0xBE | stored, 32 bits; in load clocks |
| `0x0C0`-`0x0CC` | Q_VSS, Q_VSE, Q_VDS, Q_VDE | 1, 5, 0x24, 0x3A8 | stored, 32 bits; in lines |

The reset values are the TurboGX+ PROM's 1152×900 (8 pixels a load clock).
Other offsets below `0x800` read 0. The timing generator counts these
registers as it counts the 1988 ones, which they replace: a line is Q_HDE + 1
load clocks, a frame Q_VDE + 1 lines, vertical sync is on lines Q_VSS + 1 to
Q_VSE, and the vertical blank (`vblank_o`, MISC.VBLANK_OCCURRED, the
interrupt) starts at the end of line Q_VDE. Q_HDE and Q_VDE count 11 bits. The
1988 registers are still stored and read back, and drive nothing. HCMISC
21:20 ("DB1 mode") is stored.

### 7.2 FHC.CONFIG

| Bits | | |
|---|---|---|
| 27:24 | monitor sense, 7 − the code | from `FBID` 3:0, read only |
| 12:10 | width | 000 1024, 010 1152, 100 1280, 110 1600, 001 1920, 101 2048; with bit 10 set, bit 12 alone picks (011 is 1920, 111 2048) |
| 9 | displayed buffer | `bdisp_o` with `DBUF = 1`; toggled by a flip |

The rest is as on the two-chip GX (bits 19:9 written; RESET stored; TEST
loads the window codes). There is no CPU field. The engine draws at the six
widths; at 2048 a 1 MiB buffer holds 512 lines.

### 7.3 MISC

The 1988 buffer fields (14:7) are replaced by sundiag's `dbuf.c` layout. The
2-bit fields keep the rule that 0 leaves them unchanged, and the buffers mean
what they mean with `DBUF = 1` (§5.11).

| Bits | Field | |
|---|---|---|
| 25 | flip | write 1: flip at the next vertical blank; reads 0 |
| 24 | flip pending | 1 from the write until that vertical blank, which toggles CONFIG bit 9 (`flip_o`) |
| 23:22 | double-buffered window | stored as written, also 0; drives nothing |
| 13:12 | read buffer | 01 buffer 0, 10 buffer 1 |
| 11:10 | buffer 0 write | 01 enable, 10 disable |
| 9:8 | buffer 1 write | 01 enable, 10 disable |

Bits 14 and 7 read 0. The PROMs write `0x00229540`: read buffer 0, write
both.

### 7.4 Not modelled

The ALT block (the TurboGX's ICS1562 pixel-clock synthesiser, card
`0x280000`) and the DHC (`0x240000`) are the board's: the integrator decodes
them, or ignores them as the trace replay does. FBC rev 5's "no VRAM access
while busy" (gx-spec 11) is a host rule the engine does not need: direct VRAM
access is the integrator's, ordered by `busy_o` at every revision.

### 7.5 THC values in the TEC page

XGL maps only the FBC and TEC pages, and on a single-chip GX reads two THC
values there to flip buffers when the scan is outside its window (errata
#27). Reads only; writes there change nothing.

| TEC offset | | |
|---|---|---|
| `0x09C` | LINECOUNT | the current line, 0 at the end of the active area (HCHSDVS.CVLINE's count); `ext_line_i` with `HAS_SYS_REGS = 0` |
| `0x0C8` | VDS | THC Q_VDS, all 32 bits; `ext_vds_i` with `HAS_SYS_REGS = 0` |

XGL's header also names `0x098` HCMISC; nothing uses it, and it reads 0
(as on a two-chip GX, where all three read 0).

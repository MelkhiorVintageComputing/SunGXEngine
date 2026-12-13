# SunGXEngine: errata and findings

Disagreements between sources, and places where the engine differs on
purpose. A finding is written here before code picks a side.

| # | Topic | Sources | Resolution |
|---|---|---|---|
| 1 | FHC.CONFIG.REV and HCMISC.REV after reset | PLAN §4.1 suggested FBC_REV 2 (P4 GX); QEMU's cg6 reports 1 and 1 | Default 1/1 to match the co-simulation; both are parameters. Revisit at M12 (single-chip variants). |
| 2 | HCMISC.VSYNC_ / SYNC_ | gx-spec: low during sync; QEMU: a stretched pulse derived from its own timer | The real pin polarity. Recheck at M5 that nothing in the PROM or SunOS polls it in a way that only works with QEMU's. |
| 3 | ACC_OVERFLOW | gx-spec: set when the accumulated pick overflows; QEMU never sets it | Never set (only stored). No driver depends on it. |
| 4 | Z ports of the indexed vertex interface | gx-spec stores Z for the TEC; QEMU clears the CLIPCHECK Z bits only | QEMU's behaviour. The TEC transform pipeline (M11) will revisit it. |
| 5 | Drawing outside the screen | gx-spec: the FBC writes wherever the clip window allows, wrapping in VRAM; QEMU clips to the screen | Clip to the screen (pitch × lines). Nothing outside VRAM is ever written, which the downstream SoCs need. |
| 6 | TEC summary bits in STATUS | gx-spec: from the TEC's own clip check; QEMU: TEC_INTERSECT if FBC.CLIPCHECK ≠ 0 | QEMU's. With TEC_INTERSECT, DRAWSTATUS raises an exception, so software takes over. |
| 7 | Non-rectangular quads before M6 | | Reported as DRAW_SOFTWARE (`HAS_POLY = 0`); the driver falls back to its own rasteriser, as it must for any DRAW_SOFTWARE. Seen in PROM 3.0.1's trace: a STATUS read after X0/Y0/X1 were set up for FONT shows DRAW_SOFTWARE where QEMU shows DRAW_HARDWARE. The PROM never issues that draw. |
| 8 | FONT behind long commands | gx-spec 11: Sun software writes FONT without waiting for idle, and the GX holds the bus. QEMU draws instantly. SBusFPGA's emulation buffers 2048 FONT words and ignores overflow. SBusFPGA's SBus bridge reruns any access slower than ~50 SBus clocks | The PROM traces show waits up to 3.3 ms on one FONT access. The engine keeps the GX's semantics (wait, nothing lost) and adds `RTY_CLKS` so a bridge can turn the wait into retries. Accesses abandoned by the host, even on the clock edge the ACK appears, are safe: FONT accesses take effect in their ACK cycle (doc/interface.md 3). Making fills faster (M8) shortens the waits but cannot bound them. |

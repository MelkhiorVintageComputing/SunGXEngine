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
| 7 | Non-rectangular quads before M6 | | Reported as DRAW_SOFTWARE (`HAS_POLY = 0`); the driver falls back to its own rasteriser, as it must for any DRAW_SOFTWARE. |

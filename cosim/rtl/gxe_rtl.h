/* SPDX-License-Identifier: MIT
 *
 * The C interface between QEMU's cg6 and the Verilated SunGXEngine (after
 * RD5480's rd5480_rtl.h).  MIT, because a copy of it goes into QEMU.
 *
 * QEMU keeps the DAC, FHC and THC, as SBusFPGA does; the library is the FBC
 * and TEC (gxe_top with HAS_SYS_REGS = 0).  Its VRAM is a buffer the caller
 * owns: QEMU's own VRAM, or a shadow of it.
 *
 * Nothing runs in the background: every access runs the simulation until
 * the access has completed and the engine is idle again, so when a call
 * returns, VRAM is up to date.
 */

#ifndef GXE_RTL_H
#define GXE_RTL_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GXE_RTL_ABI 1

typedef struct GxeRtl GxeRtl;

/* Bumped whenever anything below changes shape.  The caller checks it. */
uint32_t gxe_rtl_abi(void);

/* vram: size bytes; NULL if the library was not built for that size.
 * config: FHC.CONFIG (RES sets the pitch). */
GxeRtl *gxe_rtl_new(uint8_t *vram, uint32_t size, uint32_t config);
void gxe_rtl_free(GxeRtl *r);
void gxe_rtl_reset(GxeRtl *r);

/* Draw into another buffer of the same size from now on. */
void gxe_rtl_set_vram(GxeRtl *r, uint8_t *vram);

/* FBC (off 0x0000-0x0FFF) and TEC (0x1000-0x1FFF).  size 1, 2 or 4 bytes at
 * off; value as the register's 32 bits, big-endian lanes (a byte at off & 3
 * == 0 is bits 31:24).  A read returns the whole register. */
uint32_t gxe_rtl_read(GxeRtl *r, uint32_t off, unsigned size);
void gxe_rtl_write(GxeRtl *r, uint32_t off, uint32_t value, unsigned size);

/* FHC.CONFIG changed; one vertical blank went by. */
void gxe_rtl_set_config(GxeRtl *r, uint32_t config);
void gxe_rtl_vblank(GxeRtl *r);

/* VRAM bytes written since the last call, as [*lo, *hi].  0 if none. */
int gxe_rtl_take_dirty(GxeRtl *r, uint32_t *lo, uint32_t *hi);

/* Diagnostics: simulated clocks, and the longest single access in clocks. */
uint64_t gxe_rtl_cycles(GxeRtl *r);
uint64_t gxe_rtl_max_access(GxeRtl *r);

#ifdef __cplusplus
}
#endif

#endif /* GXE_RTL_H */

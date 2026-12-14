/* CE data cache maintenance for DPA payloads that read or modify packet buffers.
 *
 * The CE D$ is not coherent with the packet writer (PW), the packet reader (PR) or the lane cache. A payload that
 *   reads a packet:     dpa_dc_inval_range(buf, len) before reading it (drops stale lines of an earlier use of the buffer);
 *   modifies a packet:  dpa_dc_clean_range(...) of every line it wrote, then dpa_dc_sync(), then dpa_tx_post().
 * dpa_dc_inval_* DISCARDS the line: only use it on lines the CE has not written since their last clean
 * (dpa_dc_flush_* = clean + invalidate is always safe).
 *
 * Core selection: build define CE_VEX2 = VexiiRiscv (compute_engine_vex2), default = VexRiscv (compute_engine_vex).
 *
 * VexRiscv (hw/riscv-cores/hw/cores/vex/GenVexRiscvU55.scala): write-through, no write-allocate, 32 B lines, 256 sets.
 *   Stores go to the bus at once (posted, up to 7 in flight): clean is a no-op. Invalidate is the VexRiscv D$
 *   management instruction (MISC-MEM, funct3 = 5): rs1 = address invalidates the line at the INDEX of rs1 (any tag),
 *   rs1 = x0 invalidates the whole D$ (a walk of all 256 lines).
 *
 * VexiiRiscv (hw/riscv-cores/hw/cores/vex2/GenVexiiRiscvU55.scala): write-back, write-allocate, 64 B lines, 128 sets,
 *   Zicbom (legal in M-mode without menvcfg setup). Behaviour of this VexiiRiscv (execute/lsu/LsuL1Plugin.scala, LsuPlugin.scala):
 *   - cbo.inval: drops the line if present (no write-back, even if dirty); no-op if absent;
 *   - cbo.clean: writes the line back if dirty, the line stays valid; no-op if absent or clean;
 *   - cbo.flush: decoded as cbo.clean (the line is NOT invalidated): dpa_dc_flush_line issues clean + inval instead;
 *   - after any cbo, a later fence / load / atomic is replayed until every D$ write-back that was in flight at the cbo
 *     (including dirty-line evictions) has its AXI B: cbo.clean + fence orders the written lines before a later io store
 *     (dpa_tx_post). An io store alone is NOT held: the fence is required (dpa_tx_post has one before the VALID tag);
 *   - no whole-D$ invalidate (fence.i only writes the dirty lines back): DPA_DC_HAS_INVAL_ALL = 0.
 * Self-contained: only <stdint.h>.
 */
#ifndef DPA_DCACHE_H
#define DPA_DCACHE_H

#include <stdint.h>

#if defined(CE_VEX2)

#define DPA_DC_LINE           64u
#define DPA_DC_WRITE_BACK     1
#define DPA_DC_HAS_INVAL_ALL  0

static inline void dpa_dc_inval_line(uint32_t a)    /* cbo.inval (a) */
{
    __asm__ volatile (".insn i 0x0F, 2, x0, %0, 0" :: "r"(a) : "memory");
}

static inline void dpa_dc_clean_line(uint32_t a)    /* cbo.clean (a) */
{
    __asm__ volatile (".insn i 0x0F, 2, x0, %0, 1" :: "r"(a) : "memory");
}

static inline void dpa_dc_flush_line(uint32_t a)
{
    dpa_dc_clean_line(a);
    dpa_dc_inval_line(a);
}

#else  /* VexRiscv */

#define DPA_DC_LINE           32u
#define DPA_DC_WRITE_BACK     0
#define DPA_DC_HAS_INVAL_ALL  1

static inline void dpa_dc_inval_line(uint32_t a)    /* VexRiscv: invalidate the line at the index of a */
{
    __asm__ volatile (".insn i 0x0F, 5, x0, %0, 0" :: "r"(a) : "memory");
}

static inline void dpa_dc_clean_line(uint32_t a)    /* write-through: nothing to write back */
{
    (void)a;
}

static inline void dpa_dc_flush_line(uint32_t a)
{
    dpa_dc_inval_line(a);
}

static inline void dpa_dc_inval_all(void)           /* rs1 = x0: whole D$ */
{
    __asm__ volatile (".word 0x0000500F" ::: "memory");
}

#endif

/* Every D$ line overlapping [a, a + len). */
#define DPA_DC_FOR_LINES(a, len, op)                                              \
    do {                                                                          \
        uint32_t dc_a_ = (uint32_t)(a) & ~(DPA_DC_LINE - 1u);                     \
        uint32_t dc_e_ = (uint32_t)(a) + (uint32_t)(len);                         \
        for (; dc_a_ < dc_e_; dc_a_ += DPA_DC_LINE) op(dc_a_);                    \
    } while (0)

static inline void dpa_dc_inval_range(uint32_t a, uint32_t len) { DPA_DC_FOR_LINES(a, len, dpa_dc_inval_line); }
static inline void dpa_dc_clean_range(uint32_t a, uint32_t len) { if (DPA_DC_WRITE_BACK) DPA_DC_FOR_LINES(a, len, dpa_dc_clean_line); }
static inline void dpa_dc_flush_range(uint32_t a, uint32_t len) { DPA_DC_FOR_LINES(a, len, dpa_dc_flush_line); }

/* Order the cleaned lines before what follows. VexiiRiscv: the fence completes only when the write-backs have their B.
 * VexRiscv: whether the fence waits for the B of the posted write-through stores is open (spec open question 7). */
static inline void dpa_dc_sync(void)
{
    __asm__ volatile ("fence rw,rw" ::: "memory");
}

#endif /* DPA_DCACHE_H */

/* DPA lane desc_mem map (CE view) and descriptor helpers.
 *
 * Single C source of truth of the lane descriptor memory layout (spec F6/F7).
 * Mirrored in hw/reconic/compute/dpa/dpa_pkg.sv: keep both in sync.
 * Used by the payloads (sw/dpa/payloads) and by the bootroms
 * (sw/dpa/bootrom/<core>) through -I../../platform.
 * Self-contained: only <stdint.h>.
 */
#ifndef DPA_DESC_MAP_H
#define DPA_DESC_MAP_H

#include <stdint.h>

/* desc_mem window of one lane, CE view. Host view: BAR2 0x410000 + lane*0x1000. */
#define DESC_BASE            0x10000000u
#define DESC_SIZE            0x1000u

/* Bootrom mailbox: word0 = entry address, word1 = go flag (bootrom writes 0 as ack). */
#define DESC_MBOX_OFFSET     0x000u
#define MBOX_STRIDE          8u
#define MBOX_HARTS           16u
#define MBOX_GO              0xB0070001u

/* Job area */
#define DESC_JOB_OFFSET      0x080u
#define DESC_JOB_SIZE        0x780u

/* Rings */
#define DESC_RX_RING_OFFSET  0x800u
#define DESC_TX_RING_OFFSET  0xC00u
#define DESC_RING_ENTRIES    128u

/* Descriptor tags */
#define DESC_TAG_INVALID     0u
#define DESC_TAG_FREE        1u
#define DESC_TAG_VALID       2u
#define DESC_TAG_BUSY        3u

/* MUST equal cache_ss_pkg::CACHE_BLOCK_SIZE. Every RX/TX buffer address and every
 * RX capacity is a multiple of it; buffers are always line-aligned. */
#define DPA_CACHE_LINE       64u

/* Buffer address rule: cache-line aligned and in the DRAM window (bit 31 set). */
#define DPA_BUF_ALIGN_OK(a)  ((((a) & (DPA_CACHE_LINE - 1u)) == 0u) && ((a) & 0x80000000u))

/* Little-endian image of desc_pkg::desc_t {addr[31:0], len[15:0], tag[15:0]}:
 * the tag is at the lowest byte address. */
typedef struct {
    uint16_t tag;
    uint16_t len;
    uint32_t addr;
} dpa_desc_t;

#define DPA_RX_DESC(i) ((volatile dpa_desc_t *)(DESC_BASE + DESC_RX_RING_OFFSET + 8u * (i)))
#define DPA_TX_DESC(i) ((volatile dpa_desc_t *)(DESC_BASE + DESC_TX_RING_OFFSET + 8u * (i)))

/* Arm an RX entry: buffer address and capacity first, tag FREE last (F7).
 * buf must satisfy DPA_BUF_ALIGN_OK, cap is a multiple of DPA_CACHE_LINE.
 * Only call on an entry owned by firmware (INVALID, or VALID already consumed). */
static inline void dpa_rx_arm(uint32_t i, uint32_t buf, uint32_t cap)
{
    volatile dpa_desc_t *d = DPA_RX_DESC(i);
    d->addr = buf;
    d->len  = (uint16_t)cap;
    __asm__ volatile ("fence w,w" ::: "memory");
    d->tag  = DESC_TAG_FREE;
}

/* Post a TX entry: addr and len first, tag VALID last (F7).
 * Rules:
 *  - the writes of the TX buffer contents must be complete before VALID (F8); whether
 *    fence waits for the AXI B of CE DRAM stores is core dependent (spec open question 7);
 *  - there is no BUSY write on the TX ring: the reader owns a VALID TX entry until it
 *    becomes FREE/INVALID, so firmware NEVER modifies a VALID TX entry;
 *  - buf satisfies DPA_BUF_ALIGN_OK (64 B aligned, bit 31 set).
 * len of a VALID RX entry is the packet size in bytes (D14). */
static inline void dpa_tx_post(uint32_t i, uint32_t buf, uint32_t len)
{
    volatile dpa_desc_t *d = DPA_TX_DESC(i);
    d->addr = buf;
    d->len  = (uint16_t)len;
    __asm__ volatile ("fence rw,rw" ::: "memory");
    d->tag  = DESC_TAG_VALID;
}

#endif /* DPA_DESC_MAP_H */

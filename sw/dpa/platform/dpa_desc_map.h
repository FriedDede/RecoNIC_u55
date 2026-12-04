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
#define DESC_JOB_SIZE        0x380u

/* Rings */
#define DESC_RX_RING_OFFSET  0x400u
#define DESC_RX_RING_ENTRIES 256u      /* 2 KB, 0x400..0xBFF */
#define DESC_TX_RING_OFFSET  0xC00u
#define DESC_TX_RING_ENTRIES 128u      /* 1 KB, 0xC00..0xFFF */

/* Descriptor tags */
#define DESC_TAG_INVALID     0u
#define DESC_TAG_FREE        1u
#define DESC_TAG_VALID       2u
#define DESC_TAG_BUSY        3u

/* Alignment unit of every RX/TX buffer address and every RX capacity: 64 B, the DMA/cache beat. It is NOT the RTL cache
 * line size (cache_ss_pkg::CACHE_BLOCK_SIZE, 64/128/256): buffers aligned to 64 B and sized in multiples of it are legal
 * for any line size (the hardware checks line granularity itself). The index geometry below uses DPA_CACHE_IDX_LINE for the RTL line. */
#define DPA_CACHE_LINE       64u

/* Cache set index hash of the DPA lane cache (cache_ss_pkg::CACHE_INDEX_HASH, default 1): the set of a line is
 * idx ^ fold(tag), idx = addr[OB +: IB], tag = addr[31:OB+IB], fold = XOR of the tag split into IB-bit chunks from bit 0.
 * OB = log2(line), IB = log2(CACHE_SIZE / (line * ways)) and the tag is addr[31:OB+IB] (cache_ss_pkg::CACHE_WAYS ways, default 4, 1 = direct mapped).
 * DPA_CACHE_IDX_LINE is the RTL line size used for the index (default DPA_CACHE_LINE; the lane TB scripts pass -DDPA_CACHE_IDX_LINE=<L>
 * because DPA_CACHE_LINE stays 64 for the alignment rules); DPA_CACHE_WAYS must equal cache_ss_pkg::CACHE_WAYS and
 * DPA_CACHE_SIZE_LOG2 = log2(cache_ss_pkg::CACHE_SIZE) (the scripts pass both). */
#ifndef DPA_CACHE_INDEX_HASH
#define DPA_CACHE_INDEX_HASH 1u       /* MUST equal cache_ss_pkg::CACHE_INDEX_HASH */
#endif
#ifndef DPA_CACHE_IDX_LINE
#define DPA_CACHE_IDX_LINE   DPA_CACHE_LINE
#endif
#ifndef DPA_CACHE_WAYS
#define DPA_CACHE_WAYS       4u       /* MUST equal cache_ss_pkg::CACHE_WAYS (1, 2, 4 or 8) */
#endif
#ifndef DPA_CACHE_SIZE_LOG2
#define DPA_CACHE_SIZE_LOG2  16u      /* MUST equal log2(cache_ss_pkg::CACHE_SIZE): 64 KB */
#endif

static inline uint32_t dpa_cache_fold(uint32_t tag, uint32_t ib)
{
    uint32_t f = 0u;
    while (tag) { f ^= tag & ((1u << ib) - 1u); tag >>= ib; }
    return f;
}

/* Address in the CACHE_SIZE-sized frame `new_tag` (address bits [31:DPA_CACHE_SIZE_LOG2]) that maps to the same cache set (and the same byte offset in the line) as `a`.
 * With WAYS ways the RTL tag is addr[31:OB+IB] = {frame, way-bits of the offset in the frame}; the way bits are kept, the index is corrected
 * for the change of the frame. A set holds one line of each of WAYS frames: more than WAYS frames are needed to force an eviction. */
static inline uint32_t dpa_cache_alias(uint32_t a, uint32_t new_tag)
{
    const uint32_t ob = (uint32_t)__builtin_ctz(DPA_CACHE_IDX_LINE);
    const uint32_t lw = (uint32_t)__builtin_ctz(DPA_CACHE_WAYS);
    const uint32_t ib = DPA_CACHE_SIZE_LOG2 - ob - lw;
    const uint32_t s  = ob + ib;                                   /* tag LSB */
    const uint32_t tw = (a & ((1u << DPA_CACHE_SIZE_LOG2) - 1u)) >> s;   /* way bits of the tag inside the frame */
    uint32_t idx = (a >> ob) & ((1u << ib) - 1u);
    if (DPA_CACHE_INDEX_HASH)
        idx ^= dpa_cache_fold(((a >> DPA_CACHE_SIZE_LOG2) << lw) | tw, ib) ^ dpa_cache_fold((new_tag << lw) | tw, ib);
    return (new_tag << DPA_CACHE_SIZE_LOG2) | (tw << s) | (idx << ob) | (a & (DPA_CACHE_IDX_LINE - 1u));
}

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

/* DPA coherence payload (spec F9 / F7b / F11): the CE reads the bytes the packet writer (PW) just wrote
 * through the lane cache, transforms them in place and posts the packet on the TX ring.
 *
 * For every VALID RX entry (packet of `len` bytes at buf, any target_cache mode 00/01/11):
 *   1. invalidate the CE D$ lines of the packet (not coherent with the PW; ../../platform/dpa_dcache.h: VexRiscv write-through
 *      32 B lines, VexiiRiscv (CE_VEX2) write-back 64 B lines),
 *   2. read all bytes, checksum  s1 += b; s2 += s1  (uint32 arithmetic, LE byte order)  chk = s2 ^ (s1 << 7) ^ len,
 *   3. write in place (order matters, the testbench model in tb_dpa_lane_tests.svh coh_xform replays it):
 *        word  buf[4..7]   = chk                      (header line)
 *        byte  buf[8]      = seq[7:0],  buf[9] = seq[15:8]
 *        byte  buf[16..23] ^= 0x5A                    (read-modify-write, header line)
 *        for off in {63,127,255,511,1023} with off+1 < len: buf[off] ^= 0x11, buf[off+1] ^= 0x22  (line boundaries)
 *        buf[len/2] ^= 0xFF ; buf[len-1] = ~buf[len-1]                                            (middle, tail)
 *   4. read the touched bytes back (D$ hits); VexiiRiscv: clean (write back) the written lines; invalidate them,
 *      read them again through the lane cache: mismatch -> job err++ (on VexiiRiscv this checks the write-back)
 *   5. optional: read conf_lines lines that alias (same set, other tag) the packet's lines in the cache (CACHE_WAYS + 1 aliases per line)
 *      (read-miss evictions of dirty lines while the PW keeps writing),
 *   6. post TX (same buffer, len) on the next TX slot (RX 256 entries, TX 128: the TX slot is not the RX index, see tx_map;
 *      the RX entry is re-armed when its TX entry completes).  seq counts handled packets from 0.
 *
 * Job area (host writes before GO, CE view 0x1000_0080): [0] base [1] stride [2] nbuf [3] cap [4] conf_lines
 *   [5] err (CE) [6] handled (CE).  BUF(i) = base + (i % nbuf) * stride. base/stride are multiples of DPA_CACHE_LINE.
 */
#include "dpa_desc_map.h"
#include "dpa_dcache.h"

#define JOB(n)     (((volatile uint32_t *)(DESC_BASE + DESC_JOB_OFFSET))[n])
#define J_BASE     0
#define J_STRIDE   1
#define J_NBUF     2
#define J_CAP      3
#define J_CONF     4
#define J_ERR      5
#define J_DONE     6

#define CONF_BASE  0x88000000u        /* aligned to the cache frame (CACHE_SIZE), never used as a packet buffer */
#define CONF_TAG   (CONF_BASE >> DPA_CACHE_SIZE_LOG2)   /* tag of CONF_BASE; same set, other tag: dpa_cache_alias() (index hash) */

static uint16_t tx_map[DESC_TX_RING_ENTRIES];     /* TX slot -> RX slot (RX 256 entries, TX 128: no index pairing) */

/* FLUSH_MODE (build-time, -DFLUSH_MODE=n), D$ maintenance from dpa_dcache.h:
 * 1 = whole-D$ invalidate (VexRiscv only: rs1 = x0, 256 line walk; VexiiRiscv has no whole-D$ invalidate),
 * 2 = single-line operations on exactly the lines the CE reads (invalidate) and writes (VexiiRiscv: clean, then invalidate),
 * 0 = no flush (timing experiments only: the data is wrong).
 * */
#ifndef FLUSH_MODE
#define FLUSH_MODE 2
#endif
#if FLUSH_MODE == 1 && !DPA_DC_HAS_INVAL_ALL
#error "FLUSH_MODE=1 (whole-D$ invalidate) is not available on this core: use FLUSH_MODE=2"
#endif
#define DLINE DPA_DC_LINE

static inline void dflush(void)
{
#if FLUSH_MODE == 1
    dpa_dc_inval_all();
#endif
}

static inline void dflush_range(uint32_t a, uint32_t len)
{
#if FLUSH_MODE == 2
    uint32_t e = (a + len + DLINE - 1u) & ~(DLINE - 1u);
    for (a &= ~(DLINE - 1u); a < e; a += DLINE) dpa_dc_inval_line(a);
#endif
}

static uint32_t base, stride, nbuf, cap, conf_lines, seq;

static uint32_t buf_of(uint32_t i) { return base + (i % nbuf) * stride; }

static void handle(uint32_t i, uint32_t len, uint32_t tx_slot)
{
    volatile uint8_t  *b8  = (volatile uint8_t *)buf_of(i);
    volatile uint32_t *b32 = (volatile uint32_t *)buf_of(i);
    uint32_t s1 = 0, s2 = 0, chk, k, n4 = len >> 2;
    uint32_t offs[40], vals[40], nt = 0;

    dflush();
    dflush_range((uint32_t)(uintptr_t)b8, len);      /* b8: buf_of(i) computed once (the modulo is a ~35 cycle DIV on the core) */
    for (k = 0; k < n4; k++) {
        uint32_t w = b32[k];
        s1 += w & 0xFFu;         s2 += s1;
        s1 += (w >> 8) & 0xFFu;  s2 += s1;
        s1 += (w >> 16) & 0xFFu; s2 += s1;
        s1 += w >> 24;           s2 += s1;
    }
    for (k = n4 << 2; k < len; k++) { s1 += b8[k]; s2 += s1; }
    chk = s2 ^ (s1 << 7) ^ len;

    b32[1] = chk;
    b8[8]  = (uint8_t)seq;
    b8[9]  = (uint8_t)(seq >> 8);
    for (k = 16; k < 24; k++) b8[k] ^= 0x5A;
    {
        static const uint16_t bnd[5] = {63, 127, 255, 511, 1023};
        for (k = 0; k < 5; k++)
            if ((uint32_t)bnd[k] + 1u < len) { b8[bnd[k]] ^= 0x11; b8[bnd[k] + 1u] ^= 0x22; }
    }
    b8[len >> 1] ^= 0xFF;
    b8[len - 1u] = (uint8_t)~b8[len - 1u];

    /* touched offsets: final values from the D$ copy, then compare against the bytes re-read from the cache */
    offs[nt++] = 4; offs[nt++] = 5; offs[nt++] = 6; offs[nt++] = 7; offs[nt++] = 8; offs[nt++] = 9;
    for (k = 16; k < 24; k++) offs[nt++] = k;
    {
        static const uint16_t bnd[5] = {63, 127, 255, 511, 1023};
        for (k = 0; k < 5; k++)
            if ((uint32_t)bnd[k] + 1u < len) { offs[nt++] = bnd[k]; offs[nt++] = bnd[k] + 1u; }
    }
    offs[nt++] = len >> 1; offs[nt++] = len - 1u;
    for (k = 0; k < nt; k++) vals[k] = b8[offs[k]];
#if FLUSH_MODE == 2 && DPA_DC_WRITE_BACK
    /* write-back D$: write the modified lines to the lane cache (the PR reads them after the TX post); the fence below
       waits for their B (dpa_dcache.h). The touched offsets are exactly the bytes written above. */
    {
        uint32_t last = 0xFFFFFFFFu, a;
        for (k = 0; k < nt; k++) {
            a = ((uint32_t)(uintptr_t)b8 + offs[k]) & ~(DLINE - 1u);
            if (a != last) { dpa_dc_clean_line(a); last = a; }
        }
    }
#endif
    dpa_dc_sync();
    dflush();
#if FLUSH_MODE == 2
    {
        uint32_t last = 0xFFFFFFFFu, a;
        for (k = 0; k < nt; k++) {
            a = ((uint32_t)(uintptr_t)b8 + offs[k]) & ~(DLINE - 1u);
            if (a != last) { dpa_dc_inval_line(a); last = a; }
        }
    }
#endif
    for (k = 0; k < nt; k++)
        if (b8[offs[k]] != vals[k]) JOB(J_ERR) = JOB(J_ERR) + 1u;

    if (conf_lines) {
        volatile uint32_t *c;
        uint32_t t, j;
        for (j = 0; j < conf_lines; j++)
            for (t = 1; t <= DPA_CACHE_WAYS + 1u; t++) {      /* more aliases than ways (2 for the direct-mapped cache) */
                c = (volatile uint32_t *)dpa_cache_alias(buf_of(i) + j * 64u, CONF_TAG + t);
                (void)*c;
            }
    }

    seq++;
    JOB(J_DONE) = seq;
    dpa_tx_post(tx_slot, buf_of(i), len);
}

int main(void)
{
    uint32_t i, rx_i = 0, tx_p = 0, tx_c = 0;       /* tx_p - tx_c = TX entries owned by the PR */

    base = JOB(J_BASE); stride = JOB(J_STRIDE); nbuf = JOB(J_NBUF); cap = JOB(J_CAP); conf_lines = JOB(J_CONF);
    seq = 0;
    for (i = 0; i < DESC_RX_RING_ENTRIES; i++)
        dpa_rx_arm(i, buf_of(i), cap);

    for (;;) {
        /* TX completions in ring order: re-arm the RX entry of the packet */
        while (tx_c != tx_p) {
            uint32_t ttag = DPA_TX_DESC(tx_c % DESC_TX_RING_ENTRIES)->tag;
            if (ttag != DESC_TAG_FREE && ttag != DESC_TAG_INVALID) break;
            i = tx_map[tx_c % DESC_TX_RING_ENTRIES];
            dpa_rx_arm(i, buf_of(i), cap);
            tx_c++;
        }
        /* RX entries in ring order while a TX slot is free */
        while (tx_p - tx_c < DESC_TX_RING_ENTRIES) {
            volatile dpa_desc_t *rx = DPA_RX_DESC(rx_i);
            uint32_t rtag = rx->tag;
            if (rtag == DESC_TAG_VALID) {
                uint32_t len = rx->len;
                __asm__ volatile ("fence rw,rw" ::: "memory");
                tx_map[tx_p % DESC_TX_RING_ENTRIES] = (uint16_t)rx_i;
                handle(rx_i, len, tx_p % DESC_TX_RING_ENTRIES);
                tx_p++;
            } else if (rtag == DESC_TAG_INVALID) {
                dpa_rx_arm(rx_i, buf_of(rx_i), cap);     /* bad entry skipped by the PW: re-arm, nothing to post */
            } else break;
            rx_i = (rx_i + 1u) % DESC_RX_RING_ENTRIES;
        }
    }
    return 0;
}

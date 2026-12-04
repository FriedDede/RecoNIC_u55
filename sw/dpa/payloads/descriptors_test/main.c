/* DPA minimal loopback payload (spec 6.5): every received packet is posted back on the TX ring.
 * The CE never touches packet data: PW writes the buffer, PR reads it.
 *
 * The RX ring (256 entries) and the TX ring (128 entries) have different sizes, so entries no longer pair by index:
 *   - rx_i scans the RX ring in order (the PW completes entries in ring order); a VALID entry is posted to the next
 *     free TX slot (tx_p, in order, so the PR sends the packets in arrival order) and tx_map[] remembers its RX slot;
 *   - tx_c walks the TX ring in the same order: when TX[tx_c] is FREE/INVALID the PR is done with that buffer and
 *     the mapped RX entry is re-armed;
 *   - an INVALID RX entry (bad FREE entry invalidated by the PW, which has already moved on) is simply re-armed: it has
 *     no packet, so nothing is posted (before, TX[i] had to be skipped to keep the index pairing). */
#include "dpa_desc_map.h"

#define BUF_BASE  0x80100000u           /* 256 buffers x 2 KB = 512 KB: 0x80100000..0x8017FFFF */
#define BUF_SIZE  2048u                 /* multiple of DPA_CACHE_LINE */
#define CAP       BUF_SIZE
#define BUF(i)    (BUF_BASE + (i) * BUF_SIZE)

static uint16_t tx_map[DESC_TX_RING_ENTRIES];     /* TX slot -> RX slot of the packet posted there */

int main(void)
{
    uint32_t i, rx_i = 0, tx_p = 0, tx_c = 0;       /* tx_p - tx_c = TX entries owned by the PR (free-running counters) */

    /* TX entries stay untouched (INVALID after reset / driver clear) */
    for (i = 0; i < DESC_RX_RING_ENTRIES; i++)
        dpa_rx_arm(i, BUF(i), CAP);

    for (;;) {
        /* completions, in TX ring order */
        while (tx_c != tx_p) {
            uint32_t ttag = DPA_TX_DESC(tx_c % DESC_TX_RING_ENTRIES)->tag;
            if (ttag != DESC_TAG_FREE && ttag != DESC_TAG_INVALID) break;
            i = tx_map[tx_c % DESC_TX_RING_ENTRIES];
            dpa_rx_arm(i, BUF(i), CAP);
            tx_c++;
        }
        /* new packets, in RX ring order, while a TX slot is free */
        while (tx_p - tx_c < DESC_TX_RING_ENTRIES) {
            volatile dpa_desc_t *rx = DPA_RX_DESC(rx_i);
            uint32_t rtag = rx->tag;
            if (rtag == DESC_TAG_VALID) {
                uint32_t len = rx->len;              /* packet bytes (D14) */
                __asm__ volatile ("fence rw,rw" ::: "memory");
                tx_map[tx_p % DESC_TX_RING_ENTRIES] = (uint16_t)rx_i;
                dpa_tx_post(tx_p % DESC_TX_RING_ENTRIES, BUF(rx_i), len);   /* RX stays VALID until the PR is done */
                tx_p++;
            } else if (rtag == DESC_TAG_INVALID) {
                dpa_rx_arm(rx_i, BUF(rx_i), CAP);     /* bad entry skipped by the PW: just re-arm */
            } else break;                             /* FREE (not filled yet) or BUSY */
            rx_i = (rx_i + 1u) % DESC_RX_RING_ENTRIES;
        }
    }
    return 0;
}

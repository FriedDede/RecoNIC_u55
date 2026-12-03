/* DPA minimal loopback payload (spec 6.5): every received packet is posted back on the TX ring.
 * The CE never touches packet data: PW writes the buffer, PR reads it. */
#include "dpa_desc_map.h"

#define BUF_BASE  0x80100000u
#define BUF_SIZE  2048u                 /* multiple of DPA_CACHE_LINE */
#define CAP       BUF_SIZE
#define BUF(i)    (BUF_BASE + (i) * BUF_SIZE)

static uint32_t pending[DESC_RING_ENTRIES / 32u];

#define PEND_GET(i)  ((pending[(i) >> 5] >> ((i) & 31u)) & 1u)
#define PEND_SET(i)  (pending[(i) >> 5] |=  (1u << ((i) & 31u)))
#define PEND_CLR(i)  (pending[(i) >> 5] &= ~(1u << ((i) & 31u)))

int main(void)
{
    uint32_t i;

    /* TX entries stay untouched (INVALID after reset / driver clear) */
    for (i = 0; i < DESC_RING_ENTRIES; i++)
        dpa_rx_arm(i, BUF(i), CAP);

    for (;;) {
        for (i = 0; i < DESC_RING_ENTRIES; i++) {
            volatile dpa_desc_t *rx = DPA_RX_DESC(i);
            volatile dpa_desc_t *tx = DPA_TX_DESC(i);
            uint32_t rtag = rx->tag;

            if (!PEND_GET(i)) {
                if (rtag == DESC_TAG_VALID) {
                    uint32_t len = rx->len;          /* packet bytes (D14) */
                    __asm__ volatile ("fence rw,rw" ::: "memory");
                    dpa_tx_post(i, BUF(i), len);
                    PEND_SET(i);                     /* RX stays VALID until the PR is done */
                } else if (rtag == DESC_TAG_INVALID) {
                    /* PW invalidated a bad FREE entry and moved on. Keep TX in step with RX:
                     * post a len 0 TX entry the PR skips (writes back INVALID), so the PR
                     * does not wait at TX[i]; RX[i] is re-armed on that completion below. */
                    dpa_tx_post(i, BUF(i), 0);
                    PEND_SET(i);
                }
            } else {
                uint32_t ttag = tx->tag;
                if (ttag == DESC_TAG_FREE || ttag == DESC_TAG_INVALID) {
                    dpa_rx_arm(i, BUF(i), CAP);
                    PEND_CLR(i);
                }
            }
        }
    }
    return 0;
}

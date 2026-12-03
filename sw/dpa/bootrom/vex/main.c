// ReCoNIC DPA zero-stage bootrom: mailbox boot (spec C5/F12).
// The host writes word0 = entry address, word1 = MBOX_GO into the lane desc_mem
// (CE view 0x1000_0000 + 8*hartid); the bootrom acks by writing word1 = 0 and jumps.
#include "platform.h"
#include <stdint.h>

int main()
{
    uint32_t hartid;
    asm volatile ("csrr %0, mhartid" : "=r"(hartid));
    if (hartid >= MBOX_HARTS)
        for (;;) {}
    volatile uint32_t *mbox = (volatile uint32_t *)(DESC_BASE + DESC_MBOX_OFFSET + MBOX_STRIDE * hartid);
    while (mbox[1] != MBOX_GO) {}
    __asm__ volatile ("fence rw,rw" ::: "memory");
    uint32_t entry = mbox[0];
    mbox[1] = 0;
    __asm__ volatile ("fence rw,rw" ::: "memory");
    ((void (*)(void))entry)();
    return 0;
}

void handle_trap(void)
{
    while (1) {}
}

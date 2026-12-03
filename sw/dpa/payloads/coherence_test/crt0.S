/* DPA loopback payload startup: hart 0 only, stack at top of 512 KB, zero .bss. */
    .section .text.start, "ax"
    .globl _start
_start:
    csrr  t0, mhartid
    bnez  t0, 2f
    li    sp, 0x80080000
    la    t0, __bss_start
    la    t1, __bss_end
1:  bgeu  t0, t1, 3f
    sw    zero, 0(t0)
    addi  t0, t0, 4
    j     1b
3:  call  main
2:  j     2b

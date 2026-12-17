/* Startup: stack, clear .bss, call main, report the result to the finisher. */
    .section .text.start
    .globl _start
_start:
    la   sp, __stack_top
    la   t0, __bss_start
    la   t1, __bss_end
1:  bgeu t0, t1, 2f
    sw   zero, 0(t0)
    addi t0, t0, 4
    j    1b
2:  call main
    li   t0, 0x05000000      /* finisher: 0 = pass, else fail code */
    sw   a0, 0(t0)
3:  j    3b

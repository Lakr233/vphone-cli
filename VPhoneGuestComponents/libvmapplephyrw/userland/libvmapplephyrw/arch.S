/* SPDX-License-Identifier: MIT */
#if defined(__aarch64__) || defined(__arm64__)
    .text
    .p2align 2
    .globl _vmapplephyrw_host_call
_vmapplephyrw_host_call:
    bti     c
    str     x4, [sp, #-16]!
    hvc     #0
    ldr     x4, [sp], #16
    cbz     x4, 1f
    str     x1, [x4]
1:
    ret
#endif

/* SPDX-License-Identifier: MIT */
    .text

    .p2align 2
    .globl _vmapplekrw_kr64
_vmapplekrw_kr64:
    bti     c
    ldr     x0, [x0]
    ret

    .p2align 2
    .globl _vmapplekrw_kw64
_vmapplekrw_kw64:
    bti     c
    str     x1, [x0]
    ret

    .p2align 2
    .globl _vmapplekrw_arch_at_s1e1r
_vmapplekrw_arch_at_s1e1r:
    bti     c
    mrs     x9, daif
    msr     daifset, #2
    at      s1e1r, x0
    isb
    mrs     x0, par_el1
    msr     daif, x9
    ret

    .p2align 2
    .globl _vmapplekrw_arch_xpaci
_vmapplekrw_arch_xpaci:
    bti     c
    xpaci   x0
    ret

    .p2align 2
    .globl _vmapplekrw_arch_xpacd
_vmapplekrw_arch_xpacd:
    bti     c
    xpacd   x0
    ret

    .p2align 2
    .globl _vmapplekrw_arch_tcr_el1
_vmapplekrw_arch_tcr_el1:
    bti     c
    mrs     x0, tcr_el1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_ttbr1_el1
_vmapplekrw_arch_ttbr1_el1:
    bti     c
    mrs     x0, ttbr1_el1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_mair_el1
_vmapplekrw_arch_mair_el1:
    bti     c
    mrs     x0, mair_el1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_pacia
_vmapplekrw_arch_pacia:
    bti     c
    pacia   x0, x1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_pacib
_vmapplekrw_arch_pacib:
    bti     c
    pacib   x0, x1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_pacda
_vmapplekrw_arch_pacda:
    bti     c
    pacda   x0, x1
    ret

    .p2align 2
    .globl _vmapplekrw_arch_pacdb
_vmapplekrw_arch_pacdb:
    bti     c
    pacdb   x0, x1
    ret

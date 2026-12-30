/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEPHYRW_HOST_H
#define VMAPPLEPHYRW_HOST_H

/*
 * Hypervisor ABI for physical memory access and kernel info in an Apple-silicon
 * iOS VM.
 *
 * Instruction: HVC #0 (0xd4000002), SMCCC vendor hypervisor service range.
 *
 * Physical read / write:
 *   in   X0  VMAPPLEPHYRW_HOST_PHYS_READ or VMAPPLEPHYRW_HOST_PHYS_WRITE
 *        X1  physical address (IPA), aligned to X2
 *        X2  access width in bytes: 1, 2, 4 or 8
 *        X3  value to write (for _WRITE)
 *   out  X0  signed result code (sign-extended to 64 bits)
 *        X1  value read, zero-extended from X2 bytes (only when _READ returns DONE)
 *
 * Kernel info query:
 *   in   X0  VMAPPLEPHYRW_HOST_PHYS_INFO
 *        X1  info key (VMAPPLEPHYRW_HOST_INFO_*)
 *   out  X0  signed result code (DONE, BAD_ACCESS for unknown key, NOTHING if absent)
 *        X1  64-bit value (only when DONE)
 *
 * Entry paths:
 *   - EL0 (userspace): HVC #0 traps as an undefined instruction to EL1. When
 *     enabled, the hypervisor intercepts HVC #0 with one of the function IDs
 *     below in X0 in its user-undef hook, performs the operation, writes the
 *     saved X0/X1, advances saved PC by 4, and returns via the kernel's
 *     saved-state signing path. When disabled, or when X0 is another value,
 *     the exception continues to normal triage (SIGILL).
 *   - EL1 (kernel): HVC #0 traps directly to EL2 with the same register ABI.
 *     When disabled, returns VMAPPLEPHYRW_HOST_UNSUPPORTED (-1).
 *
 * Probe convention:
 *   Calling VMAPPLEPHYRW_HOST_PHYS_READ with X1=0, X2=0 performs no memory or
 *   MMIO access and returns VMAPPLEPHYRW_HOST_BAD_ACCESS (-3) when enabled, or
 *   raises SIGILL (EL0) / returns -1 (EL1) when disabled.
 *
 * Semantics:
 *   One access of width X2 to RAM or an MMIO device register, bypassing guest
 *   stage-1 page tables, PPL, SPTM and KTRR. On RAM writes, the host updates
 *   its shadow page-table copies and invalidates instruction caches; guest
 *   TLBs keep old translations until invalidated by the guest.
 */
#define VMAPPLEPHYRW_HOST_PHYS_READ   0xC6004B00ULL
#define VMAPPLEPHYRW_HOST_PHYS_WRITE  0xC6004B01ULL
#define VMAPPLEPHYRW_HOST_PHYS_INFO   0xC6004B02ULL

#define VMAPPLEPHYRW_INFO_ABI_VERSION 1U

#define VMAPPLEPHYRW_HOST_INFO_ABI_VERSION    0ULL
#define VMAPPLEPHYRW_HOST_INFO_PAGE_SIZE      1ULL
#define VMAPPLEPHYRW_HOST_INFO_KERNEL_SLIDE   2ULL
#define VMAPPLEPHYRW_HOST_INFO_KERNEL_BASE    3ULL
#define VMAPPLEPHYRW_HOST_INFO_KC_BASE        4ULL
#define VMAPPLEPHYRW_HOST_INFO_KERNEL_PA      5ULL
#define VMAPPLEPHYRW_HOST_INFO_KC_PA          6ULL
#define VMAPPLEPHYRW_HOST_INFO_TTBR1_EL1      7ULL
#define VMAPPLEPHYRW_HOST_INFO_TCR_EL1        8ULL
#define VMAPPLEPHYRW_HOST_INFO_MAIR_EL1       9ULL
#define VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_LO 10ULL
#define VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_HI 11ULL
#define VMAPPLEPHYRW_HOST_INFO_DRAM_BASE      12ULL
#define VMAPPLEPHYRW_HOST_INFO_DRAM_SIZE      13ULL

#define VMAPPLEPHYRW_HOST_DONE        0
#define VMAPPLEPHYRW_HOST_UNSUPPORTED (-1)
#define VMAPPLEPHYRW_HOST_BAD_ACCESS  (-3) /* size, alignment, or unknown info key */
#define VMAPPLEPHYRW_HOST_NOTHING     (-4) /* nothing is there, cannot write, or info absent */

#endif /* VMAPPLEPHYRW_HOST_H */

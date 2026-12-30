/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEPHYRW_H
#define VMAPPLEPHYRW_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Kernel and physical memory layout reported by the hypervisor.
 *
 * Field names and semantics align with libvmapplekrw's vmapplekrw_info_t:
 *   - kernel_slide: runtime KASLR slide added to unslid kernel VAs
 *   - kernel_base:  slid virtual base of com.apple.kernel (MH_FILESET) or the
 *                   kernel image (MH_EXECUTE)
 *   - kc_base:      slid virtual base of the outer kernelcache header
 *   - kernel_pa:    live physical address of kernel_base (or boot PA fallback)
 *   - kc_pa:        live physical address of kc_base (or boot PA fallback)
 *   - ttbr1_el1:    guest TTBR1_EL1 (real guest root, not a shadow copy)
 *   - tcr_el1:      guest TCR_EL1
 *   - mair_el1:     guest MAIR_EL1
 *   - dram_base:    guest DRAM physical base
 *   - dram_size:    guest DRAM size in bytes
 *   - kernel_uuid:  LC_UUID of com.apple.kernel (or outer kernelcache)
 *
 * Fields unavailable on a given boot path are left zeroed.
 */
typedef struct vmapplephyrw_info {
    uint32_t abi_version;
    uint32_t page_size;
    uint64_t kernel_slide;
    uint64_t kernel_base;
    uint64_t kc_base;
    uint64_t kernel_pa;
    uint64_t kc_pa;
    uint64_t ttbr1_el1;
    uint64_t tcr_el1;
    uint64_t mair_el1;
    uint64_t dram_base;
    uint64_t dram_size;
    uint8_t  kernel_uuid[16];
} vmapplephyrw_info_t;

#ifdef __cplusplus
static_assert(sizeof(vmapplephyrw_info_t) == 104, "vmapplephyrw_info_t must be 104 bytes");
#else
_Static_assert(sizeof(vmapplephyrw_info_t) == 104, "vmapplephyrw_info_t must be 104 bytes");
#endif

/*
 * Check whether the virtual machine exposes the physical memory interface.
 * Performs a zero-size probe call with SIGILL protection so calling this on
 * real hardware or in a VM with physical access disabled returns ENOTSUP
 * instead of terminating the process.
 *
 * Returns 0 if available, ENOTSUP if unavailable.
 */
int vmapplephyrw_probe(void);

/*
 * Query kernel addresses, KASLR slide, page-table registers and DRAM bounds
 * from the hypervisor. Unavailable when physical access is disabled or when
 * the host hypervisor does not implement VMAPPLEPHYRW_HOST_PHYS_INFO.
 *
 * Errors:
 *   EINVAL   out_info is NULL
 *   ENOTSUP  physical access or info query is unavailable
 */
int vmapplephyrw_get_info(vmapplephyrw_info_t *out_info);

/*
 * One aligned access of 1, 2, 4 or 8 bytes to a physical address (RAM or MMIO
 * device register). Bypasses guest page tables, PPL, SPTM and KTRR.
 *
 * Errors:
 *   ENOTSUP  virtual machine does not offer physical memory
 *   EINVAL   invalid pointer, size not in {1, 2, 4, 8}, or unaligned pa
 *   EFAULT   nothing responds at pa, or the region cannot be written (e.g. ROM)
 */
int vmapplephyrw_phys_load(uint64_t pa, uint32_t size, uint64_t *out_value);
int vmapplephyrw_phys_store(uint64_t pa, uint32_t size, uint64_t value);

int pr64(uint64_t pa, uint64_t *out_value);
int pw64(uint64_t pa, uint64_t value);
int pr32(uint64_t pa, uint32_t *out_value);
int pw32(uint64_t pa, uint32_t value);

/*
 * Transfer any length in accesses of `granule` bytes (1, 2, 4 or 8), to which
 * both `pa` and `len` must be aligned. With `granule == 0`, any alignment and
 * length are split into the largest aligned accesses that fit (RAM only; pass
 * an explicit granule for MMIO registers).
 */
int vmapplephyrw_physread(uint64_t pa, void *buf, size_t len, uint32_t granule);
int vmapplephyrw_physwrite(uint64_t pa, const void *buf, size_t len, uint32_t granule);

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEPHYRW_H */

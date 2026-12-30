/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_ABI_H
#define VMAPPLEKRW_ABI_H

#include <stdint.h>

#define VMAPPLEKRW_ABI_VERSION  2U
#define VMAPPLEKRW_SERVICE_NAME "VMAppleKRWService"
#define VMAPPLEKRW_ENTITLEMENT  "dev.owngoal.libvmapplekrw.allow"
#define VMAPPLEKRW_LINEAR_RUNS  16U

typedef enum vmapplekrw_selector {
    kVMAppleKRWSelectorGetInfo = 0, /* in: vmapplekrw_pac_key_t, context; structure out: vmapplekrw_info_t */
    kVMAppleKRWSelectorKR64    = 1, /* in: address; out: value */
    kVMAppleKRWSelectorKW64    = 2  /* in: address, value */
} vmapplekrw_selector_t;

/* How the bases in vmapplekrw_info_t are signed. */
typedef enum vmapplekrw_pac_key {
    VMAPPLEKRW_PAC_NONE = 0, /* plain addresses */
    VMAPPLEKRW_PAC_IA   = 1,
    VMAPPLEKRW_PAC_IB   = 2,
    VMAPPLEKRW_PAC_DA   = 3,
    VMAPPLEKRW_PAC_DB   = 4
} vmapplekrw_pac_key_t;

/* A linear mapping of physical memory in the kernel's address space. */
typedef struct vmapplekrw_linear {
    uint64_t va;
    uint64_t pa;
    uint64_t size;
} vmapplekrw_linear_t;

/* What an attacker of the kernel has to know first: where everything is. */
typedef struct vmapplekrw_info {
    uint32_t abi_version;
    uint32_t page_size;
    uint64_t kernel_slide;
    uint64_t kernel_base; /* these three are signed with pac_key and pac_context */
    uint64_t kc_base;
    uint64_t kext_base;
    uint64_t pac_context;
    uint64_t ttbr1_el1;
    uint64_t tcr_el1;
    uint64_t mair_el1;
    uint8_t  kernel_uuid[16];
    uint32_t linear_count;
    uint32_t pac_key;     /* VMAPPLEKRW_PAC_NONE: not signed */
    vmapplekrw_linear_t linear[VMAPPLEKRW_LINEAR_RUNS]; /* [0] is the kernelcache */
} vmapplekrw_info_t;

#ifdef __cplusplus
static_assert(sizeof(vmapplekrw_info_t) == 480, "vmapplekrw_info_t must be 480 bytes");
#else
_Static_assert(sizeof(vmapplekrw_info_t) == 480, "vmapplekrw_info_t must be 480 bytes");
#endif

#endif /* VMAPPLEKRW_ABI_H */

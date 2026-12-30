/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_ANCHOR_H
#define VMAPPLEKRW_ANCHOR_H

#ifdef KERNEL
#include <stdint.h>
#else
#include <stdint.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#define VMAPPLEKRW_ANCHOR_MAGIC   0x57524B4E45504F4FULL
#define VMAPPLEKRW_ANCHOR_VERSION 1U

#define VMAPPLEKRW_ANCHOR_FLAG_POPULATED (1U << 0)
#define VMAPPLEKRW_ANCHOR_FLAG_HAS_UUID  (1U << 1)

/*
 * Static link anchor embedded in libvmapplekrw.kext (__TEXT,__const).
 *
 * When a kernelcache builder links VMAppleKRW into an MH_FILESET kernelcache, it
 * locates VMAPPLEKRW_ANCHOR_MAGIC and fills in the unslid virtual addresses and
 * kernel UUID. At runtime the kext computes:
 *   slide       = xpacd(&gVMAppleKRWAnchor) - unslid_self_va
 *   kernel_base = unslid_kernel_base + slide
 *   kc_base     = unslid_kc_base + slide
 *
 * If unslid_self_va is 0 (unpatched dynamic load), the kext falls back to a
 * bounded AT-checked downward scan from &copyin.
 *
 * Layout (56 bytes total):
 *   0x00: magic              (8 bytes)
 *   0x08: version            (4 bytes)
 *   0x0C: flags              (4 bytes)
 *   0x10: unslid_self_va     (8 bytes)
 *   0x18: unslid_kernel_base (8 bytes)
 *   0x20: unslid_kc_base     (8 bytes)
 *   0x28: kernel_uuid        (16 bytes)
 */
typedef struct vmapplekrw_link_anchor {
    uint64_t magic;
    uint32_t version;
    uint32_t flags;
    uint64_t unslid_self_va;
    uint64_t unslid_kernel_base;
    uint64_t unslid_kc_base;
    uint8_t  kernel_uuid[16];
} vmapplekrw_link_anchor_t;

#ifdef __cplusplus
static_assert(sizeof(vmapplekrw_link_anchor_t) == 56, "vmapplekrw_link_anchor_t must be 56 bytes");
#else
_Static_assert(sizeof(vmapplekrw_link_anchor_t) == 56, "vmapplekrw_link_anchor_t must be 56 bytes");
#endif

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEKRW_ANCHOR_H */

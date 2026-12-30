/* SPDX-License-Identifier: MIT */
#include <stdint.h>
#include <stddef.h>
#include <mach-o/loader.h>
#include <vmapplekrw/vmapplekrw_abi.h>
#include <vmapplekrw/vmapplekrw_anchor.h>
#include "Arch.h"
#include <vmapplekrw/vmapplekrw_core.h>

/* Already imported by C++ MetaClass structors in com.apple.kpi.libkern. */
extern void vmapplekrw_kernel_code_ref(void) __asm__("__ZN11OSMetaClassD2Ev");

/*
 * Local hidden bzero so compiler-synthesized aggregate zeroing never requires
 * an external _bzero kernel import. Volatile writes prevent -O2 loop-idiom
 * recognition from turning this body back into a recursive bzero/memset call.
 */
__attribute__((visibility("hidden")))
void bzero(void *dst, size_t len);
__attribute__((visibility("hidden")))
void bzero(void *dst, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)dst;
    for (size_t i = 0; i < len; i++) {
        p[i] = 0U;
    }
}

/*
 * Embedded link anchor in __TEXT,__const.
 *
 * A kernelcache builder locates VMAPPLEKRW_ANCHOR_MAGIC and fills in unslid
 * addresses and the kernel LC_UUID. If left zeroed (unpatched load), runtime
 * resolution falls back to a bounded AT-guarded downward scan from an
 * imported kernel text symbol.
 */
__attribute__((section("__TEXT,__const"), used))
const struct vmapplekrw_link_anchor gVMAppleKRWAnchor = {
    .magic = VMAPPLEKRW_ANCHOR_MAGIC,
    .version = VMAPPLEKRW_ANCHOR_VERSION,
    .flags = 0U,
    .unslid_self_va = 0ULL,
    .unslid_kernel_base = 0ULL,
    .unslid_kc_base = 0ULL,
    .kernel_uuid = { 0 }
};

static int vmapplekrw_anchor_va_readable(uint64_t va) {
    uint64_t par = vmapplekrw_arch_at_s1e1r(va);
    return !vmapplekrw_par_is_fault(par) && !vmapplekrw_par_is_device(par);
}

static int vmapplekrw_anchor_segname_eq_text(const char segname[16]) {
    return segname[0] == '_' && segname[1] == '_' &&
           segname[2] == 'T' && segname[3] == 'E' &&
           segname[4] == 'X' && segname[5] == 'T' &&
           segname[6] == '\0';
}

static void vmapplekrw_anchor_parse_macho(
    uint64_t base_va,
    uint64_t *out_unslid_text,
    uint8_t out_uuid[16],
    int *out_has_uuid)
{
    if (!vmapplekrw_anchor_va_readable(base_va)) {
        return;
    }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)(uintptr_t)base_va;
    uint32_t ncmds = mh->ncmds;
    uint32_t sizeofcmds = mh->sizeofcmds;
    if (ncmds == 0U || ncmds > 512U || sizeofcmds > 0x20000U) {
        return;
    }

    uint64_t cmd_va = base_va + sizeof(struct mach_header_64);
    uint64_t end_va = cmd_va + sizeofcmds;

    for (uint32_t i = 0U; i < ncmds && cmd_va + sizeof(struct load_command) <= end_va; i++) {
        if (!vmapplekrw_anchor_va_readable(cmd_va) ||
            !vmapplekrw_anchor_va_readable(cmd_va + sizeof(struct load_command) - 1ULL)) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)(uintptr_t)cmd_va;
        if (lc->cmdsize < sizeof(struct load_command) || cmd_va + lc->cmdsize > end_va) {
            break;
        }

        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            if (vmapplekrw_anchor_va_readable(cmd_va + sizeof(struct segment_command_64) - 1ULL)) {
                const struct segment_command_64 *seg =
                    (const struct segment_command_64 *)(uintptr_t)cmd_va;
                if (vmapplekrw_anchor_segname_eq_text(seg->segname) && *out_unslid_text == 0ULL) {
                    *out_unslid_text = seg->vmaddr;
                }
            }
        } else if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            if (vmapplekrw_anchor_va_readable(cmd_va + sizeof(struct uuid_command) - 1ULL)) {
                const struct uuid_command *uc =
                    (const struct uuid_command *)(uintptr_t)cmd_va;
                for (size_t b = 0; b < 16; b++) {
                    out_uuid[b] = uc->uuid[b];
                }
                *out_has_uuid = 1;
            }
        }
        cmd_va += lc->cmdsize;
    }
}

/* The Mach-O header of this kext; the linker makes the name. */
extern const struct mach_header_64 __dso_handle;

void vmapplekrw_resolve_bases(vmapplekrw_info_t *info);
void vmapplekrw_resolve_bases(vmapplekrw_info_t *info)
{
    uint64_t self_va = vmapplekrw_arch_xpacd((uint64_t)(uintptr_t)&gVMAppleKRWAnchor);
    info->kernel_base = 0ULL;
    info->kernel_slide = 0ULL;
    info->kc_base = 0ULL;
    info->kext_base = vmapplekrw_arch_xpacd((uint64_t)(uintptr_t)&__dso_handle);
    for (size_t i = 0; i < 16; i++) {
        info->kernel_uuid[i] = 0U;
    }

    /* Volatile read prevents the compiler from constant-folding zeroed fields. */
    const volatile struct vmapplekrw_link_anchor *anchor = &gVMAppleKRWAnchor;
    uint64_t magic = anchor->magic;
    uint64_t unslid_self = anchor->unslid_self_va;

    if (magic == VMAPPLEKRW_ANCHOR_MAGIC && unslid_self != 0ULL) {
        uint64_t slide = self_va - unslid_self;
        uint64_t unslid_kbase = anchor->unslid_kernel_base;
        uint64_t unslid_kc = anchor->unslid_kc_base;

        info->kernel_slide = slide;
        info->kernel_base = (unslid_kbase != 0ULL) ? (unslid_kbase + slide) : 0ULL;
        info->kc_base = (unslid_kc != 0ULL) ? (unslid_kc + slide) : info->kernel_base;
        for (size_t i = 0; i < 16; i++) {
            info->kernel_uuid[i] = anchor->kernel_uuid[i];
        }
        return;
    }

    /*
     * Fallback: bounded AT-guarded downward scan from an imported kernel text symbol.
     * Scans up to 128 MiB in page_size steps looking for MH_EXECUTE / MH_FILESET.
     */
    uint64_t step = info->page_size;
    uint64_t cursor = vmapplekrw_arch_xpaci((uint64_t)(uintptr_t)&vmapplekrw_kernel_code_ref) & ~(step - 1ULL);
    uint64_t max_pages = (128ULL * 1024ULL * 1024ULL) / step;
    uint64_t found_exec = 0ULL;
    uint64_t found_fileset = 0ULL;

    for (uint64_t i = 0; i < max_pages; i++) {
        if (vmapplekrw_anchor_va_readable(cursor)) {
            const struct mach_header_64 *mh = (const struct mach_header_64 *)(uintptr_t)cursor;
            if (mh->magic == MH_MAGIC_64 &&
                (mh->cputype == CPU_TYPE_ARM64 || mh->cputype == CPU_TYPE_ARM64_32)) {
                if (mh->filetype == MH_EXECUTE && found_exec == 0ULL) {
                    found_exec = cursor;
                } else if (mh->filetype == MH_FILESET && found_fileset == 0ULL) {
                    found_fileset = cursor;
                    break;
                }
            }
        }
        if (cursor < step) {
            break;
        }
        cursor -= step;
    }

    uint64_t kbase = (found_exec != 0ULL) ? found_exec : found_fileset;
    info->kernel_base = kbase;
    info->kc_base = (found_fileset != 0ULL) ? found_fileset : kbase;

    if (kbase != 0ULL) {
        uint64_t unslid_text = 0ULL;
        int has_uuid = 0;
        vmapplekrw_anchor_parse_macho(kbase, &unslid_text, info->kernel_uuid, &has_uuid);
        if (unslid_text != 0ULL && kbase >= unslid_text) {
            info->kernel_slide = kbase - unslid_text;
        }
    }
}

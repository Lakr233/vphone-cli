/* SPDX-License-Identifier: MIT */
#include <stdint.h>
#include <stddef.h>
#include <mach-o/loader.h>
#include <openkrw/openkrw_anchor.h>
#include "OpenKRWArch.h"
#include "OpenKRWCore.h"

/* Declared in <sys/systm.h> via com.apple.kpi.bsd. */
extern int copyin(const user_addr_t uaddr, void *kaddr, size_t len);

/*
 * Embedded link anchor in __TEXT,__const.
 *
 * A kernelcache builder locates OPENKRW_ANCHOR_MAGIC and fills in unslid
 * addresses and the kernel LC_UUID. If left zeroed (unpatched load), runtime
 * resolution falls back to a bounded AT-guarded downward scan from &copyin.
 */
__attribute__((section("__TEXT,__const"), used))
const struct openkrw_link_anchor gOpenKRWAnchor = {
    .magic = OPENKRW_ANCHOR_MAGIC,
    .version = OPENKRW_ANCHOR_VERSION,
    .flags = 0U,
    .unslid_self_va = 0ULL,
    .unslid_kernel_base = 0ULL,
    .unslid_kc_base = 0ULL,
    .kernel_uuid = { 0 }
};

static int openkrw_anchor_va_readable(uint64_t va) {
    uint64_t par = openkrw_arch_at_s1e1r(va);
    return !openkrw_par_is_fault(par) && !openkrw_par_is_device(par);
}

static int openkrw_anchor_segname_eq_text(const char segname[16]) {
    return segname[0] == '_' && segname[1] == '_' &&
           segname[2] == 'T' && segname[3] == 'E' &&
           segname[4] == 'X' && segname[5] == 'T' &&
           segname[6] == '\0';
}

static void openkrw_anchor_parse_macho(
    uint64_t base_va,
    uint64_t *out_unslid_text,
    uint8_t out_uuid[16],
    int *out_has_uuid)
{
    if (!openkrw_anchor_va_readable(base_va)) {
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
        if (!openkrw_anchor_va_readable(cmd_va) ||
            !openkrw_anchor_va_readable(cmd_va + sizeof(struct load_command) - 1ULL)) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)(uintptr_t)cmd_va;
        if (lc->cmdsize < sizeof(struct load_command) || cmd_va + lc->cmdsize > end_va) {
            break;
        }

        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            if (openkrw_anchor_va_readable(cmd_va + sizeof(struct segment_command_64) - 1ULL)) {
                const struct segment_command_64 *seg =
                    (const struct segment_command_64 *)(uintptr_t)cmd_va;
                if (openkrw_anchor_segname_eq_text(seg->segname) && *out_unslid_text == 0ULL) {
                    *out_unslid_text = seg->vmaddr;
                }
            }
        } else if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            if (openkrw_anchor_va_readable(cmd_va + sizeof(struct uuid_command) - 1ULL)) {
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

void openkrw_resolve_bases(
    uint32_t page_size,
    uint64_t *out_kernel_base,
    uint64_t *out_kernel_slide,
    uint64_t *out_kc_base,
    uint64_t *out_kext_base,
    uint8_t out_uuid[16],
    int *out_used_anchor)
{
    uint64_t self_va = openkrw_arch_xpacd((uint64_t)(uintptr_t)&gOpenKRWAnchor);
    *out_kernel_base = 0ULL;
    *out_kernel_slide = 0ULL;
    *out_kc_base = 0ULL;
    *out_kext_base = self_va;
    *out_used_anchor = 0;
    for (size_t i = 0; i < 16; i++) {
        out_uuid[i] = 0U;
    }

    /* Volatile read prevents the compiler from constant-folding zeroed fields. */
    const volatile struct openkrw_link_anchor *anchor = &gOpenKRWAnchor;
    uint64_t magic = anchor->magic;
    uint64_t unslid_self = anchor->unslid_self_va;

    if (magic == OPENKRW_ANCHOR_MAGIC && unslid_self != 0ULL) {
        uint64_t slide = self_va - unslid_self;
        uint64_t unslid_kbase = anchor->unslid_kernel_base;
        uint64_t unslid_kc = anchor->unslid_kc_base;

        *out_kernel_slide = slide;
        *out_kernel_base = (unslid_kbase != 0ULL) ? (unslid_kbase + slide) : 0ULL;
        *out_kc_base = (unslid_kc != 0ULL) ? (unslid_kc + slide) : *out_kernel_base;
        for (size_t i = 0; i < 16; i++) {
            out_uuid[i] = anchor->kernel_uuid[i];
        }
        *out_used_anchor = 1;
        return;
    }

    /*
     * Fallback: bounded AT-guarded downward scan from &copyin.
     * Scans up to 128 MiB in page_size steps looking for MH_EXECUTE / MH_FILESET.
     */
    uint64_t step = (page_size >= 0x1000U) ? (uint64_t)page_size : 0x4000ULL;
    uint64_t cursor = openkrw_arch_xpaci((uint64_t)(uintptr_t)&copyin) & ~(step - 1ULL);
    uint64_t max_pages = (128ULL * 1024ULL * 1024ULL) / step;
    uint64_t found_exec = 0ULL;
    uint64_t found_fileset = 0ULL;

    for (uint64_t i = 0; i < max_pages; i++) {
        if (openkrw_anchor_va_readable(cursor)) {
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
    *out_kernel_base = kbase;
    *out_kc_base = (found_fileset != 0ULL) ? found_fileset : kbase;

    if (kbase != 0ULL) {
        uint64_t unslid_text = 0ULL;
        int has_uuid = 0;
        openkrw_anchor_parse_macho(kbase, &unslid_text, out_uuid, &has_uuid);
        if (unslid_text != 0ULL && kbase >= unslid_text) {
            *out_kernel_slide = kbase - unslid_text;
        }
    }
}

/* SPDX-License-Identifier: MIT */
#include "OpenKRWSafeMem.h"
#include "OpenKRWArch.h"
#include "OpenKRWCore.h"

#include <IOKit/IOMemoryDescriptor.h>
#include <IOKit/IOLib.h>
#include <sys/systm.h>

namespace openkrw {

void copy_bytes(void *dst, const void *src, size_t len) {
    volatile uint8_t *d = static_cast<volatile uint8_t *>(dst);
    const volatile uint8_t *s = static_cast<const volatile uint8_t *>(src);
    for (size_t i = 0; i < len; i++) {
        d[i] = s[i];
    }
}

void zero_bytes(void *dst, size_t len) {
    volatile uint8_t *d = static_cast<volatile uint8_t *>(dst);
    for (size_t i = 0; i < len; i++) {
        d[i] = 0;
    }
}

uint32_t detect_page_size(void) {
    uint64_t tcr = 0;
    if (openkrw_arch_read_sysreg(OPENKRW_SYSREG_TCR_EL1, &tcr) != 0) {
        return 0x4000U;
    }
    return 1U << openkrw_tcr_tg1_page_shift(tcr);
}

static bool valid_mmio_width(uint32_t width) {
    return width == 0U || width == 1U || width == 2U || width == 4U || width == 8U;
}

IOReturn phys_read_buf(uint64_t pa, void *dst, size_t len, uint32_t width, uint32_t flags, size_t *out_read) {
    if (out_read) {
        *out_read = 0;
    }
    if (!dst && len > 0) {
        return kIOReturnBadArgument;
    }
    if (!valid_mmio_width(width)) {
        return kIOReturnBadArgument;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (width != 0U && ((pa & (width - 1U)) != 0ULL || (len & (width - 1U)) != 0U)) {
        return kIOReturnNotAligned;
    }
    if (pa + len < pa) {
        return kIOReturnBadArgument;
    }

    const uint64_t page_sz = detect_page_size();
    const uint64_t page_mask = page_sz - 1ULL;
    const IOOptionBits map_opts =
        (width != 0U || (flags & OPENKRW_FLAG_ALLOW_MMIO)) ? kIOMapInhibitCache : 0U;

    uint8_t *out_ptr = static_cast<uint8_t *>(dst);
    size_t done = 0;

    while (done < len) {
        uint64_t cur_pa = pa + done;
        uint64_t page_pa = cur_pa & ~page_mask;
        uint64_t page_off = cur_pa & page_mask;
        size_t chunk = static_cast<size_t>(page_sz - page_off);
        if (chunk > len - done) {
            chunk = len - done;
        }

        IOMemoryDescriptor *desc = IOMemoryDescriptor::withAddressRange(
            static_cast<mach_vm_address_t>(page_pa),
            static_cast<mach_vm_size_t>(page_sz),
            kIODirectionIn,
            nullptr);
        if (!desc) {
            if (out_read) {
                *out_read = done;
            }
            return kIOReturnNoMemory;
        }

        IOReturn pr = desc->prepare(kIODirectionIn);
        if (pr != kIOReturnSuccess) {
            desc->release();
            if (out_read) {
                *out_read = done;
            }
            return pr;
        }

        IOMemoryMap *map = desc->map(map_opts);
        if (!map) {
            desc->complete(kIODirectionIn);
            desc->release();
            if (out_read) {
                *out_read = done;
            }
            return kIOReturnVMError;
        }

        uint64_t va = static_cast<uint64_t>(map->getVirtualAddress()) + page_off;
        if (width == 1U) {
            for (size_t i = 0; i < chunk; i++) {
                out_ptr[done + i] = openkrw_arch_mmio_read8(reinterpret_cast<const volatile void *>(va + i));
            }
        } else if (width == 2U) {
            for (size_t i = 0; i < chunk; i += 2) {
                uint16_t v = openkrw_arch_mmio_read16(reinterpret_cast<const volatile void *>(va + i));
                copy_bytes(out_ptr + done + i, &v, sizeof(v));
            }
        } else if (width == 4U) {
            for (size_t i = 0; i < chunk; i += 4) {
                uint32_t v = openkrw_arch_mmio_read32(reinterpret_cast<const volatile void *>(va + i));
                copy_bytes(out_ptr + done + i, &v, sizeof(v));
            }
        } else if (width == 8U) {
            for (size_t i = 0; i < chunk; i += 8) {
                uint64_t v = openkrw_arch_mmio_read64(reinterpret_cast<const volatile void *>(va + i));
                copy_bytes(out_ptr + done + i, &v, sizeof(v));
            }
        } else {
            copy_bytes(out_ptr + done, reinterpret_cast<const void *>(va), chunk);
        }

        map->release();
        desc->complete(kIODirectionIn);
        desc->release();
        done += chunk;
    }

    if (out_read) {
        *out_read = done;
    }
    return kIOReturnSuccess;
}

IOReturn phys_write_buf(uint64_t pa, const void *src, size_t len, uint32_t width, uint32_t flags, size_t *out_written) {
    if (out_written) {
        *out_written = 0;
    }
    if (!src && len > 0) {
        return kIOReturnBadArgument;
    }
    if (!valid_mmio_width(width)) {
        return kIOReturnBadArgument;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (width != 0U && ((pa & (width - 1U)) != 0ULL || (len & (width - 1U)) != 0U)) {
        return kIOReturnNotAligned;
    }
    if (pa + len < pa) {
        return kIOReturnBadArgument;
    }

    const uint64_t page_sz = detect_page_size();
    const uint64_t page_mask = page_sz - 1ULL;
    const IOOptionBits map_opts =
        (width != 0U || (flags & OPENKRW_FLAG_ALLOW_MMIO)) ? kIOMapInhibitCache : 0U;

    const uint8_t *in_ptr = static_cast<const uint8_t *>(src);
    size_t done = 0;

    while (done < len) {
        uint64_t cur_pa = pa + done;
        uint64_t page_pa = cur_pa & ~page_mask;
        uint64_t page_off = cur_pa & page_mask;
        size_t chunk = static_cast<size_t>(page_sz - page_off);
        if (chunk > len - done) {
            chunk = len - done;
        }

        IOMemoryDescriptor *desc = IOMemoryDescriptor::withAddressRange(
            static_cast<mach_vm_address_t>(page_pa),
            static_cast<mach_vm_size_t>(page_sz),
            kIODirectionOut,
            nullptr);
        if (!desc) {
            if (out_written) {
                *out_written = done;
            }
            return kIOReturnNoMemory;
        }

        IOReturn pr = desc->prepare(kIODirectionOut);
        if (pr != kIOReturnSuccess) {
            desc->release();
            if (out_written) {
                *out_written = done;
            }
            return pr;
        }

        IOMemoryMap *map = desc->map(map_opts);
        if (!map) {
            desc->complete(kIODirectionOut);
            desc->release();
            if (out_written) {
                *out_written = done;
            }
            return kIOReturnVMError;
        }

        uint64_t va = static_cast<uint64_t>(map->getVirtualAddress()) + page_off;
        if (width == 1U) {
            for (size_t i = 0; i < chunk; i++) {
                openkrw_arch_mmio_write8(reinterpret_cast<volatile void *>(va + i), in_ptr[done + i]);
            }
        } else if (width == 2U) {
            for (size_t i = 0; i < chunk; i += 2) {
                uint16_t v = 0;
                copy_bytes(&v, in_ptr + done + i, sizeof(v));
                openkrw_arch_mmio_write16(reinterpret_cast<volatile void *>(va + i), v);
            }
        } else if (width == 4U) {
            for (size_t i = 0; i < chunk; i += 4) {
                uint32_t v = 0;
                copy_bytes(&v, in_ptr + done + i, sizeof(v));
                openkrw_arch_mmio_write32(reinterpret_cast<volatile void *>(va + i), v);
            }
        } else if (width == 8U) {
            for (size_t i = 0; i < chunk; i += 8) {
                uint64_t v = 0;
                copy_bytes(&v, in_ptr + done + i, sizeof(v));
                openkrw_arch_mmio_write64(reinterpret_cast<volatile void *>(va + i), v);
            }
        } else {
            copy_bytes(reinterpret_cast<void *>(va), in_ptr + done, chunk);
        }

        map->release();
        desc->complete(kIODirectionOut);
        desc->release();
        done += chunk;
    }

    if (out_written) {
        *out_written = done;
    }
    return kIOReturnSuccess;
}

static IOReturn check_va_readable(uint64_t va, uint32_t flags, uint64_t *out_par) {
    uint64_t par = openkrw_arch_at_s1e1r(va);
    if (out_par) {
        *out_par = par;
    }
    if (openkrw_par_is_fault(par)) {
        return kIOReturnNotReadable;
    }
    if (openkrw_par_is_device(par) && !(flags & OPENKRW_FLAG_ALLOW_MMIO)) {
        return kIOReturnNotPermitted;
    }
    return kIOReturnSuccess;
}

static IOReturn check_va_writable(uint64_t va, uint32_t flags, uint64_t *out_par) {
    uint64_t par = openkrw_arch_at_s1e1w(va);
    if (out_par) {
        *out_par = par;
    }
    if (openkrw_par_is_fault(par)) {
        return kIOReturnNotWritable;
    }
    if (openkrw_par_is_device(par) && !(flags & OPENKRW_FLAG_ALLOW_MMIO)) {
        return kIOReturnNotPermitted;
    }
    return kIOReturnSuccess;
}

IOReturn kread_to_buf(uint64_t kva, void *dst, size_t len, uint32_t flags, size_t *out_read) {
    if (out_read) {
        *out_read = 0;
    }
    if (!dst && len > 0) {
        return kIOReturnBadArgument;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (kva + len < kva) {
        return kIOReturnBadArgument;
    }

    const uint64_t page_sz = detect_page_size();
    const uint64_t page_mask = page_sz - 1ULL;
    uint8_t *out_ptr = static_cast<uint8_t *>(dst);
    size_t done = 0;

    while (done < len) {
        uint64_t cur_va = kva + done;
        uint64_t page_off = cur_va & page_mask;
        size_t chunk = static_cast<size_t>(page_sz - page_off);
        if (chunk > len - done) {
            chunk = len - done;
        }

        IOReturn kr = check_va_readable(cur_va, flags, nullptr);
        if (kr != kIOReturnSuccess) {
            if (out_read) {
                *out_read = done;
            }
            return kr;
        }

        copy_bytes(out_ptr + done, reinterpret_cast<const void *>(cur_va), chunk);
        done += chunk;
    }

    if (out_read) {
        *out_read = done;
    }
    return kIOReturnSuccess;
}

IOReturn kread_to_user(uint64_t kva, uint64_t user_dst, size_t len, uint32_t flags, size_t *out_read) {
    if (out_read) {
        *out_read = 0;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (kva + len < kva || user_dst + len < user_dst) {
        return kIOReturnBadArgument;
    }

    uint8_t staging[1024];
    size_t done = 0;
    while (done < len) {
        size_t chunk = len - done;
        if (chunk > sizeof(staging)) {
            chunk = sizeof(staging);
        }
        size_t got = 0;
        IOReturn kr = kread_to_buf(kva + done, staging, chunk, flags, &got);
        if (got > 0) {
            if (copyout(staging, static_cast<user_addr_t>(user_dst + done), got) != 0) {
                if (out_read) {
                    *out_read = done;
                }
                return kIOReturnVMError;
            }
            done += got;
        }
        if (kr != kIOReturnSuccess) {
            if (out_read) {
                *out_read = done;
            }
            return kr;
        }
    }

    if (out_read) {
        *out_read = done;
    }
    return kIOReturnSuccess;
}

IOReturn kwrite_from_buf(uint64_t kva, const void *src, size_t len, uint32_t flags, size_t *out_written) {
    if (out_written) {
        *out_written = 0;
    }
    if (!src && len > 0) {
        return kIOReturnBadArgument;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (kva + len < kva) {
        return kIOReturnBadArgument;
    }

    const uint64_t page_sz = detect_page_size();
    const uint64_t page_mask = page_sz - 1ULL;
    const uint8_t *in_ptr = static_cast<const uint8_t *>(src);
    size_t done = 0;

    while (done < len) {
        uint64_t cur_va = kva + done;
        uint64_t page_off = cur_va & page_mask;
        size_t chunk = static_cast<size_t>(page_sz - page_off);
        if (chunk > len - done) {
            chunk = len - done;
        }

        if (flags & OPENKRW_FLAG_FORCE_PHYS_RW) {
            uint64_t par = 0;
            IOReturn kr = check_va_readable(cur_va, flags, &par);
            if (kr != kIOReturnSuccess) {
                if (out_written) {
                    *out_written = done;
                }
                return kr;
            }
            uint64_t pa = openkrw_par_to_pa(par, cur_va);
            size_t pw = 0;
            kr = phys_write_buf(pa, in_ptr + done, chunk, 0U, flags, &pw);
            if (kr != kIOReturnSuccess) {
                if (out_written) {
                    *out_written = done + pw;
                }
                return kr;
            }
            openkrw_arch_cache_flush_exec(cur_va, chunk);
        } else {
            IOReturn kr = check_va_writable(cur_va, flags, nullptr);
            if (kr != kIOReturnSuccess) {
                if (out_written) {
                    *out_written = done;
                }
                return kr;
            }
            copy_bytes(reinterpret_cast<void *>(cur_va), in_ptr + done, chunk);
            if (flags & OPENKRW_FLAG_ICACHE_FLUSH) {
                openkrw_arch_cache_flush_exec(cur_va, chunk);
            }
        }
        done += chunk;
    }

    if (out_written) {
        *out_written = done;
    }
    return kIOReturnSuccess;
}

IOReturn kwrite_from_user(uint64_t kva, uint64_t user_src, size_t len, uint32_t flags, size_t *out_written) {
    if (out_written) {
        *out_written = 0;
    }
    if (len == 0) {
        return kIOReturnSuccess;
    }
    if (kva + len < kva || user_src + len < user_src) {
        return kIOReturnBadArgument;
    }

    uint8_t staging[1024];
    size_t done = 0;
    while (done < len) {
        size_t chunk = len - done;
        if (chunk > sizeof(staging)) {
            chunk = sizeof(staging);
        }
        if (copyin(static_cast<user_addr_t>(user_src + done), staging, chunk) != 0) {
            if (out_written) {
                *out_written = done;
            }
            return kIOReturnVMError;
        }
        size_t wrote = 0;
        IOReturn kr = kwrite_from_buf(kva + done, staging, chunk, flags, &wrote);
        done += wrote;
        if (kr != kIOReturnSuccess) {
            if (out_written) {
                *out_written = done;
            }
            return kr;
        }
    }

    if (out_written) {
        *out_written = done;
    }
    return kIOReturnSuccess;
}

static int ptwalk_phys_reader(void *ctx, uint64_t pa, uint64_t *out_val) {
    (void)ctx;
    size_t got = 0;
    IOReturn kr = phys_read_buf(pa, out_val, sizeof(uint64_t), 0U, 0U, &got);
    return (kr == kIOReturnSuccess && got == sizeof(uint64_t)) ? 0 : -1;
}

IOReturn walk_pt(uint64_t va, openkrw_ptwalk_t *out_walk) {
    if (!out_walk) {
        return kIOReturnBadArgument;
    }
    uint64_t tcr = 0;
    uint64_t ttbr1 = 0;
    uint64_t mair = 0;
    if (openkrw_arch_read_sysreg(OPENKRW_SYSREG_TCR_EL1, &tcr) != 0 ||
        openkrw_arch_read_sysreg(OPENKRW_SYSREG_TTBR1_EL1, &ttbr1) != 0 ||
        openkrw_arch_read_sysreg(OPENKRW_SYSREG_MAIR_EL1, &mair) != 0) {
        return kIOReturnUnsupported;
    }
    uint64_t ttbr0 = openkrw_arch_read_ttbr0_el1();
    openkrw_ptwalk_core(va, tcr, ttbr0, ttbr1, mair, ptwalk_phys_reader, nullptr, out_walk);
    return kIOReturnSuccess;
}

IOReturn scan_memory(
    const openkrw_scan_req_t *req,
    void *arena_base,
    size_t arena_size,
    uint64_t *out_hits,
    uint64_t *out_bytes_scanned,
    uint64_t *out_pages_skipped)
{
    if (!req || !arena_base || !out_hits || !out_bytes_scanned || !out_pages_skipped) {
        return kIOReturnBadArgument;
    }
    *out_hits = 0;
    *out_bytes_scanned = 0;
    *out_pages_skipped = 0;

    if (req->length == 0ULL || req->start_va + req->length < req->start_va) {
        return kIOReturnBadArgument;
    }
    if (req->arena_offset > arena_size) {
        return kIOReturnBadArgument;
    }

    uint32_t pat_len = req->pattern_len;
    uint32_t align = req->alignment;
    if (req->mode == OPENKRW_SCAN_U32) {
        pat_len = 4U;
        if (align < 4U) align = 4U;
    } else if (req->mode == OPENKRW_SCAN_U64 || req->mode == OPENKRW_SCAN_PAC_PTR) {
        pat_len = 8U;
        if (align < 8U) align = 8U;
    } else if (req->mode == OPENKRW_SCAN_BYTES) {
        if (pat_len == 0U || pat_len > OPENKRW_MAX_SCAN_PATTERN) {
            return kIOReturnBadArgument;
        }
        if (align == 0U) align = 1U;
    } else {
        return kIOReturnBadArgument;
    }

    size_t avail_bytes = arena_size - req->arena_offset;
    uint32_t max_arena_hits = static_cast<uint32_t>(avail_bytes / sizeof(openkrw_scan_hit_t));
    uint32_t max_hits = req->max_hits;
    if (max_hits == 0U || max_hits > max_arena_hits) {
        max_hits = max_arena_hits;
    }
    if (max_hits == 0U) {
        return kIOReturnNoSpace;
    }

    uint8_t eff_mask[OPENKRW_MAX_SCAN_PATTERN];
    bool any_mask = false;
    for (uint32_t i = 0; i < pat_len; i++) {
        if (req->mask[i] != 0U) {
            any_mask = true;
            break;
        }
    }
    for (uint32_t i = 0; i < pat_len; i++) {
        eff_mask[i] = any_mask ? req->mask[i] : 0xFFU;
    }

    uint64_t target_u64 = 0;
    uint64_t mask_u64 = ~0ULL;
    if (pat_len == 8U) {
        copy_bytes(&target_u64, req->pattern, 8U);
        copy_bytes(&mask_u64, eff_mask, 8U);
    }

    openkrw_scan_hit_t *hits_out = reinterpret_cast<openkrw_scan_hit_t *>(
        static_cast<uint8_t *>(arena_base) + req->arena_offset);

    const uint64_t page_sz = detect_page_size();
    const uint64_t page_mask = page_sz - 1ULL;
    const uint64_t end_va = req->start_va + req->length;
    uint64_t cur = req->start_va;
    uint64_t hit_count = 0;
    uint64_t bytes_scanned = 0;
    uint64_t pages_skipped = 0;

    while (cur < end_va && hit_count < max_hits) {
        uint64_t page_start = cur & ~page_mask;
        uint64_t page_end = page_start + page_sz;
        if (page_end > end_va || page_end < page_start) {
            page_end = end_va;
        }

        uint64_t par = 0;
        if (check_va_readable(cur, req->flags, &par) != kIOReturnSuccess) {
            pages_skipped++;
            cur = page_end;
            continue;
        }

        /* Align cur up to requested alignment. */
        uint64_t rem = cur % align;
        if (rem != 0ULL) {
            uint64_t next_aligned = cur + (align - rem);
            if (next_aligned >= page_end || next_aligned < cur) {
                cur = page_end;
                continue;
            }
            cur = next_aligned;
        }

        /* Check if patterns straddling page boundary can safely read next page. */
        bool next_page_ok = false;
        if (page_end < end_va && pat_len > 1U) {
            next_page_ok = (check_va_readable(page_end, req->flags, nullptr) == kIOReturnSuccess);
        }

        uint64_t scan_limit = page_end;
        if (!next_page_ok && pat_len > 1U) {
            if (page_end >= pat_len) {
                scan_limit = page_end - (pat_len - 1U);
            } else {
                cur = page_end;
                continue;
            }
        }
        if (end_va < pat_len) {
            break;
        }
        uint64_t global_limit = end_va - (pat_len - 1U);
        if (scan_limit > global_limit) {
            scan_limit = global_limit;
        }

        bytes_scanned += (page_end - cur);

        for (uint64_t addr = cur; addr < scan_limit && hit_count < max_hits; addr += align) {
            bool matched = false;
            uint64_t val_out = 0;

            if (req->mode == OPENKRW_SCAN_PAC_PTR) {
                uint64_t raw = 0;
                copy_bytes(&raw, reinterpret_cast<const void *>(addr), sizeof(raw));
                uint64_t stripped_i = openkrw_arch_xpaci(raw);
                uint64_t stripped_d = openkrw_arch_xpacd(raw);
                if (((stripped_i & mask_u64) == (target_u64 & mask_u64)) ||
                    ((stripped_d & mask_u64) == (target_u64 & mask_u64))) {
                    matched = true;
                    val_out = ((stripped_i & mask_u64) == (target_u64 & mask_u64)) ? stripped_i : stripped_d;
                }
            } else {
                const uint8_t *p = reinterpret_cast<const uint8_t *>(addr);
                if (openkrw_match_masked_bytes(p, req->pattern, eff_mask, pat_len)) {
                    matched = true;
                    size_t csz = (pat_len < sizeof(val_out)) ? pat_len : sizeof(val_out);
                    copy_bytes(&val_out, p, csz);
                }
            }

            if (matched) {
                hits_out[hit_count].va = addr;
                hits_out[hit_count].pa = openkrw_par_to_pa(par, addr);
                hits_out[hit_count].value = val_out;
                hit_count++;
            }
        }

        cur = page_end;
    }

    *out_hits = hit_count;
    *out_bytes_scanned = bytes_scanned;
    *out_pages_skipped = pages_skipped;
    return kIOReturnSuccess;
}

static bool safe_read_field_value(uint64_t base_va, const openkrw_walk_field_t *f, uint32_t rw_flags, uint64_t *out_val) {
    *out_val = 0;
    if (f->size != 1U && f->size != 2U && f->size != 4U && f->size != 8U) {
        return false;
    }
    uint64_t addr = base_va + f->offset;
    uint64_t raw = 0;
    size_t got = 0;
    if (kread_to_buf(addr, &raw, f->size, rw_flags, &got) != kIOReturnSuccess || got != f->size) {
        return false;
    }
    if ((f->flags & OPENKRW_FIELD_STRIP_PAC) && f->size == 8U) {
        raw = openkrw_arch_xpacd(raw);
    }
    if ((f->flags & OPENKRW_FIELD_DEREF_PTR) && f->size == 8U) {
        uint64_t deref_val = 0;
        if (kread_to_buf(raw, &deref_val, sizeof(deref_val), rw_flags, &got) != kIOReturnSuccess || got != sizeof(deref_val)) {
            return false;
        }
        raw = deref_val;
    }
    *out_val = raw;
    return true;
}

IOReturn walk_chain(
    const openkrw_walk_req_t *req,
    void *arena_base,
    size_t arena_size,
    uint64_t *out_nodes_written,
    uint64_t *out_stop_reason,
    uint64_t *out_final_va)
{
    if (!req || !arena_base || !out_nodes_written || !out_stop_reason || !out_final_va) {
        return kIOReturnBadArgument;
    }
    *out_nodes_written = 0;
    *out_stop_reason = OPENKRW_WALK_STOP_COMPLETE;
    *out_final_va = req->start_va;

    if (req->field_count > OPENKRW_MAX_WALK_FIELDS || req->chain_depth > OPENKRW_MAX_CHAIN_DEPTH) {
        return kIOReturnBadArgument;
    }
    if (req->arena_offset > arena_size) {
        return kIOReturnBadArgument;
    }

    size_t avail = arena_size - req->arena_offset;
    uint32_t max_arena_nodes = static_cast<uint32_t>(avail / sizeof(openkrw_walk_node_t));
    if (max_arena_nodes == 0U) {
        return kIOReturnNoSpace;
    }

    openkrw_walk_node_t *nodes_out = reinterpret_cast<openkrw_walk_node_t *>(
        static_cast<uint8_t *>(arena_base) + req->arena_offset);
    const uint32_t rw_flags = (req->flags & OPENKRW_WALK_ALLOW_MMIO) ? OPENKRW_FLAG_ALLOW_MMIO : 0U;

    if (req->mode == OPENKRW_WALK_CHAIN) {
        uint64_t cur = req->start_va;
        for (uint32_t step = 0; step < req->chain_depth; step++) {
            uint64_t ptr_addr = static_cast<uint64_t>(static_cast<int64_t>(cur) + static_cast<int64_t>(req->chain_offsets[step]));
            uint64_t next_ptr = 0;
            size_t got = 0;
            if (kread_to_buf(ptr_addr, &next_ptr, sizeof(next_ptr), rw_flags, &got) != kIOReturnSuccess || got != sizeof(next_ptr)) {
                *out_stop_reason = OPENKRW_WALK_STOP_FAULT;
                *out_final_va = cur;
                return kIOReturnSuccess;
            }
            if (req->flags & OPENKRW_WALK_STRIP_NEXT_PAC) {
                next_ptr = openkrw_arch_xpacd(next_ptr);
            }
            cur = next_ptr;
            if (cur == 0ULL && (req->flags & OPENKRW_WALK_STOP_ON_ZERO)) {
                *out_stop_reason = OPENKRW_WALK_STOP_ZERO;
                *out_final_va = 0ULL;
                return kIOReturnSuccess;
            }
        }

        openkrw_walk_node_t node;
        zero_bytes(&node, sizeof(node));
        node.node_va = cur;
        node.next_va = 0ULL;
        node.field_count = req->field_count;
        node.status = 0U;
        for (uint32_t f = 0; f < req->field_count; f++) {
            if (!safe_read_field_value(cur, &req->fields[f], rw_flags, &node.values[f])) {
                node.status = 1U;
            }
        }
        nodes_out[0] = node;
        *out_nodes_written = 1ULL;
        *out_stop_reason = (node.status == 0U) ? OPENKRW_WALK_STOP_COMPLETE : OPENKRW_WALK_STOP_FAULT;
        *out_final_va = cur;
        return kIOReturnSuccess;
    }

    if (req->mode != OPENKRW_WALK_LIST) {
        return kIOReturnBadArgument;
    }

    uint32_t limit = req->max_nodes;
    if (limit == 0U || limit > max_arena_nodes) {
        limit = max_arena_nodes;
    }
    if (limit > 256U) {
        limit = 256U;
    }

    /* Cycle detection table on stack (up to 256 visited addresses). */
    uint64_t visited[256];
    uint32_t visited_count = 0;

    uint64_t cur = req->start_va;
    uint32_t written = 0;
    uint64_t stop_reason = OPENKRW_WALK_STOP_COMPLETE;

    while (written < limit) {
        if (cur == 0ULL) {
            stop_reason = OPENKRW_WALK_STOP_ZERO;
            break;
        }

        bool is_cycle = false;
        for (uint32_t v = 0; v < visited_count; v++) {
            if (visited[v] == cur) {
                is_cycle = true;
                break;
            }
        }
        if (is_cycle) {
            stop_reason = OPENKRW_WALK_STOP_CYCLE;
            break;
        }
        visited[visited_count++] = cur;

        uint64_t next_va = 0;
        size_t got = 0;
        if (kread_to_buf(cur + req->next_offset, &next_va, sizeof(next_va), rw_flags, &got) != kIOReturnSuccess || got != sizeof(next_va)) {
            stop_reason = OPENKRW_WALK_STOP_FAULT;
            break;
        }
        if (req->flags & OPENKRW_WALK_STRIP_NEXT_PAC) {
            next_va = openkrw_arch_xpacd(next_va);
        }

        openkrw_walk_node_t node;
        zero_bytes(&node, sizeof(node));
        node.node_va = cur;
        node.next_va = next_va;
        node.field_count = req->field_count;
        node.status = 0U;

        for (uint32_t f = 0; f < req->field_count; f++) {
            if (!safe_read_field_value(cur, &req->fields[f], rw_flags, &node.values[f])) {
                node.status = 1U;
            }
        }

        nodes_out[written++] = node;
        cur = next_va;
        if (cur == 0ULL && (req->flags & OPENKRW_WALK_STOP_ON_ZERO)) {
            stop_reason = OPENKRW_WALK_STOP_ZERO;
            break;
        }
        if (written == limit && cur != 0ULL) {
            stop_reason = (limit == max_arena_nodes) ? OPENKRW_WALK_STOP_ARENA_FULL : OPENKRW_WALK_STOP_MAX_NODES;
        }
    }

    *out_nodes_written = written;
    *out_stop_reason = stop_reason;
    *out_final_va = cur;
    return kIOReturnSuccess;
}

IOReturn pac_execute(
    uint32_t op,
    uint64_t ptr,
    uint64_t context,
    bool allow_sign,
    uint64_t *out_result,
    uint64_t *out_verified)
{
    if (!out_result || !out_verified) {
        return kIOReturnBadArgument;
    }
    *out_result = 0;
    *out_verified = 0;

    switch (op) {
        case OPENKRW_PAC_STRIP_IA:
            *out_result = openkrw_arch_xpaci(ptr);
            return kIOReturnSuccess;
        case OPENKRW_PAC_STRIP_DA:
            *out_result = openkrw_arch_xpacd(ptr);
            return kIOReturnSuccess;
        case OPENKRW_PAC_SIGN_IA:
            if (!allow_sign) return kIOReturnNotPrivileged;
            *out_result = openkrw_arch_pacia(openkrw_arch_xpaci(ptr), context);
            return kIOReturnSuccess;
        case OPENKRW_PAC_SIGN_IB:
            if (!allow_sign) return kIOReturnNotPrivileged;
            *out_result = openkrw_arch_pacib(openkrw_arch_xpaci(ptr), context);
            return kIOReturnSuccess;
        case OPENKRW_PAC_SIGN_DA:
            if (!allow_sign) return kIOReturnNotPrivileged;
            *out_result = openkrw_arch_pacda(openkrw_arch_xpacd(ptr), context);
            return kIOReturnSuccess;
        case OPENKRW_PAC_SIGN_DB:
            if (!allow_sign) return kIOReturnNotPrivileged;
            *out_result = openkrw_arch_pacdb(openkrw_arch_xpacd(ptr), context);
            return kIOReturnSuccess;
        /* FPAC-safe verification: strip + re-sign + compare (never aut* on untrusted ptr). */
        case OPENKRW_PAC_VERIFY_IA: {
            uint64_t stripped = openkrw_arch_xpaci(ptr);
            uint64_t resigned = openkrw_arch_pacia(stripped, context);
            *out_result = stripped;
            *out_verified = (resigned == ptr) ? 1ULL : 0ULL;
            return kIOReturnSuccess;
        }
        case OPENKRW_PAC_VERIFY_IB: {
            uint64_t stripped = openkrw_arch_xpaci(ptr);
            uint64_t resigned = openkrw_arch_pacib(stripped, context);
            *out_result = stripped;
            *out_verified = (resigned == ptr) ? 1ULL : 0ULL;
            return kIOReturnSuccess;
        }
        case OPENKRW_PAC_VERIFY_DA: {
            uint64_t stripped = openkrw_arch_xpacd(ptr);
            uint64_t resigned = openkrw_arch_pacda(stripped, context);
            *out_result = stripped;
            *out_verified = (resigned == ptr) ? 1ULL : 0ULL;
            return kIOReturnSuccess;
        }
        case OPENKRW_PAC_VERIFY_DB: {
            uint64_t stripped = openkrw_arch_xpacd(ptr);
            uint64_t resigned = openkrw_arch_pacdb(stripped, context);
            *out_result = stripped;
            *out_verified = (resigned == ptr) ? 1ULL : 0ULL;
            return kIOReturnSuccess;
        }
        default:
            return kIOReturnBadArgument;
    }
}

IOReturn kcall_execute(
    uint64_t fn_va,
    const uint64_t args[8],
    uint64_t pac_context,
    uint32_t pac_mode,
    uint64_t *out_x0,
    uint64_t *out_x1)
{
    if (!args || !out_x0 || !out_x1) {
        return kIOReturnBadArgument;
    }
    if (pac_mode > OPENKRW_KCALL_BLRAB) {
        return kIOReturnBadArgument;
    }

    uint64_t stripped_fn = openkrw_arch_xpaci(fn_va);
    if (stripped_fn == 0ULL || (stripped_fn & 3ULL) != 0ULL) {
        return kIOReturnBadArgument;
    }

    /* Preflight 1: AT S1E1R must succeed and must not be Device memory. */
    IOReturn kr = check_va_readable(stripped_fn, 0U, nullptr);
    if (kr != kIOReturnSuccess) {
        return kr;
    }

    /* Preflight 2: WalkPT must prove page is valid and executable at EL1 (PXN == 0). */
    openkrw_ptwalk_t walk;
    kr = walk_pt(stripped_fn, &walk);
    if (kr != kIOReturnSuccess || walk.valid == 0U || walk.pxn != 0U) {
        return kIOReturnNotPermitted;
    }

    /* Preflight 3: FPAC-safe signature check before BLRAA / BLRAB. */
    uint64_t target = stripped_fn;
    if (pac_mode == OPENKRW_KCALL_BLRAA) {
        if (openkrw_arch_pacia(stripped_fn, pac_context) != fn_va) {
            return kIOReturnNotPermitted;
        }
        target = fn_va;
    } else if (pac_mode == OPENKRW_KCALL_BLRAB) {
        if (openkrw_arch_pacib(stripped_fn, pac_context) != fn_va) {
            return kIOReturnNotPermitted;
        }
        target = fn_va;
    }

    openkrw_kcall_ret_t ret = openkrw_arch_kcall(target, args, pac_context, pac_mode);
    *out_x0 = ret.x0;
    *out_x1 = ret.x1;
    return kIOReturnSuccess;
}

} /* namespace openkrw */

/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_SAFE_MEM_H
#define OPENKRW_SAFE_MEM_H

#include <stdint.h>
#include <stddef.h>
#include <IOKit/IOReturn.h>
#include <openkrw/openkrw_abi.h>

#ifdef __cplusplus
extern "C" {
#endif

void openkrw_resolve_bases(
    uint32_t page_size,
    uint64_t *out_kernel_base,
    uint64_t *out_kernel_slide,
    uint64_t *out_kc_base,
    uint64_t *out_kext_base,
    uint8_t out_uuid[16],
    int *out_used_anchor);

#ifdef __cplusplus
}

namespace openkrw {

void copy_bytes(void *dst, const void *src, size_t len);
void zero_bytes(void *dst, size_t len);

uint32_t detect_page_size(void);

IOReturn phys_read_buf(uint64_t pa, void *dst, size_t len, uint32_t width, uint32_t flags, size_t *out_read);
IOReturn phys_write_buf(uint64_t pa, const void *src, size_t len, uint32_t width, uint32_t flags, size_t *out_written);

IOReturn kread_to_buf(uint64_t kva, void *dst, size_t len, uint32_t flags, size_t *out_read);
IOReturn kread_to_user(uint64_t kva, uint64_t user_dst, size_t len, uint32_t flags, size_t *out_read);

IOReturn kwrite_from_buf(uint64_t kva, const void *src, size_t len, uint32_t flags, size_t *out_written);
IOReturn kwrite_from_user(uint64_t kva, uint64_t user_src, size_t len, uint32_t flags, size_t *out_written);

IOReturn walk_pt(uint64_t va, openkrw_ptwalk_t *out_walk);

IOReturn scan_memory(
    const openkrw_scan_req_t *req,
    void *arena_base,
    size_t arena_size,
    uint64_t *out_hits,
    uint64_t *out_bytes_scanned,
    uint64_t *out_pages_skipped);

IOReturn walk_chain(
    const openkrw_walk_req_t *req,
    void *arena_base,
    size_t arena_size,
    uint64_t *out_nodes_written,
    uint64_t *out_stop_reason,
    uint64_t *out_final_va);

IOReturn pac_execute(
    uint32_t op,
    uint64_t ptr,
    uint64_t context,
    bool allow_sign,
    uint64_t *out_result,
    uint64_t *out_verified);

IOReturn kcall_execute(
    uint64_t fn_va,
    const uint64_t args[8],
    uint64_t pac_context,
    uint32_t pac_mode,
    uint64_t *out_x0,
    uint64_t *out_x1);

} /* namespace openkrw */
#endif /* __cplusplus */

#endif /* OPENKRW_SAFE_MEM_H */

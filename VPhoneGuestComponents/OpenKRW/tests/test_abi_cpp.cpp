/* SPDX-License-Identifier: MIT */
#include <cassert>
#include <cstdio>

#include <openkrw/openkrw_anchor.h>
#include <openkrw/openkrw_abi.h>
#include <openkrw/openkrw.h>
#include "OpenKRWCore.h"

int main() {
    static_assert(sizeof(openkrw_link_anchor_t) == 56, "anchor size");
    static_assert(sizeof(openkrw_info_t) == 96, "info size");
    static_assert(sizeof(openkrw_ptwalk_t) == 112, "ptwalk size");
    static_assert(sizeof(openkrw_scan_req_t) == 112, "scan_req size");
    static_assert(sizeof(openkrw_scan_hit_t) == 24, "scan_hit size");
    static_assert(sizeof(openkrw_walk_field_t) == 16, "walk_field size");
    static_assert(sizeof(openkrw_walk_req_t) == 200, "walk_req size");
    static_assert(sizeof(openkrw_walk_node_t) == 88, "walk_node size");
    static_assert(sizeof(openkrw_kcall_args_t) == 96, "kcall_args size");
    static_assert(sizeof(openkrw_alloc_info_t) == 32, "alloc_info size");
    static_assert(sizeof(openkrw_batch_op_t) == 128, "batch_op size");

    assert(openkrw_tcr_tg1_page_shift(1ULL << 30) == 14U);
    assert(openkrw_tcr_tg1_page_shift(2ULL << 30) == 12U);
    assert(openkrw_tcr_tg1_page_shift(3ULL << 30) == 16U);
    assert(openkrw_tcr_tg0_page_shift(0ULL << 14) == 12U);
    assert(openkrw_tcr_tg0_page_shift(2ULL << 14) == 14U);
    assert(openkrw_tcr_tg0_page_shift(1ULL << 14) == 16U);

    std::printf("OpenKRW C++ ABI & header tests: ALL PASSED\n");
    return 0;
}

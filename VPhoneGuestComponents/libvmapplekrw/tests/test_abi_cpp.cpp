/* SPDX-License-Identifier: MIT */
#include <cassert>
#include <cstdio>

#include <vmapplekrw/vmapplekrw_anchor.h>
#include <vmapplekrw/vmapplekrw_abi.h>
#include <vmapplekrw/vmapplekrw.h>

int main() {
    static_assert(sizeof(vmapplekrw_link_anchor_t) == 56, "anchor size");
    static_assert(sizeof(vmapplekrw_info_t) == 480, "info size");

    assert(vmapplekrw_tcr_tg1_page_shift(1ULL << 30) == 14U);
    assert(vmapplekrw_tcr_tg1_page_shift(2ULL << 30) == 12U);
    assert(vmapplekrw_tcr_tg1_page_shift(3ULL << 30) == 16U);
    assert(vmapplekrw_tcr_tg0_page_shift(0ULL << 14) == 12U);
    assert(vmapplekrw_tcr_tg0_page_shift(2ULL << 14) == 14U);
    assert(vmapplekrw_tcr_tg0_page_shift(1ULL << 14) == 16U);

    std::printf("libvmapplekrw C++ ABI & header tests: ALL PASSED\n");
    return 0;
}

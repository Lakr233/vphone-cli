/* SPDX-License-Identifier: MIT */
#include <vmapplephyrw/vmapplephyrw.h>
#include <vmapplephyrw/vmapplephyrw_host.h>
#include "libkrw_plugin.h"

#include <cstdio>

static_assert(VMAPPLEPHYRW_HOST_PHYS_READ == 0xC6004B00ULL, "PHYS_READ ID mismatch");
static_assert(VMAPPLEPHYRW_HOST_PHYS_WRITE == 0xC6004B01ULL, "PHYS_WRITE ID mismatch");
static_assert(VMAPPLEPHYRW_HOST_PHYS_INFO == 0xC6004B02ULL, "PHYS_INFO ID mismatch");
static_assert(VMAPPLEPHYRW_INFO_ABI_VERSION == 1U, "INFO_ABI_VERSION mismatch");
static_assert(VMAPPLEPHYRW_HOST_INFO_ABI_VERSION == 0ULL, "INFO_ABI_VERSION key mismatch");
static_assert(VMAPPLEPHYRW_HOST_INFO_DRAM_SIZE == 13ULL, "INFO_DRAM_SIZE key mismatch");
static_assert(sizeof(vmapplephyrw_info_t) == 104, "vmapplephyrw_info_t size mismatch");
static_assert(VMAPPLEPHYRW_HOST_DONE == 0, "DONE mismatch");
static_assert(VMAPPLEPHYRW_HOST_UNSUPPORTED == -1, "UNSUPPORTED mismatch");
static_assert(VMAPPLEPHYRW_HOST_BAD_ACCESS == -3, "BAD_ACCESS mismatch");
static_assert(VMAPPLEPHYRW_HOST_NOTHING == -4, "NOTHING mismatch");

int main() {
    std::printf("libvmapplephyrw C++ ABI checks: ALL PASSED\n");
    return 0;
}

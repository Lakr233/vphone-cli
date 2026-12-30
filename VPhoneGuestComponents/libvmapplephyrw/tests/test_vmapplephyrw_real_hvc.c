/* SPDX-License-Identifier: MIT */
/*
 * Exercises the real ARM64 `hvc #0` instruction from arch.S on a macOS host.
 * Because EL0 HVC #0 raises SIGILL when not handled by a hypervisor,
 * vmapplephyrw_probe() and pr64() must catch SIGILL and return ENOTSUP cleanly.
 */
#include <vmapplephyrw/vmapplephyrw.h>

#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>

int main(void) {
#if defined(__aarch64__) || defined(__arm64__)
    uint64_t value = 0xdeadbeefULL;
    vmapplephyrw_info_t info;
    assert(vmapplephyrw_probe() == ENOTSUP);
    assert(vmapplephyrw_get_info(&info) == ENOTSUP);
    assert(pr64(0x800000000ULL, &value) == ENOTSUP);
    assert(value == 0xdeadbeefULL);
    assert(pw64(0x800000000ULL, 0ULL) == ENOTSUP);
    printf("libvmapplephyrw real HVC SIGILL probe test: PASSED\n");
#else
    printf("libvmapplephyrw real HVC SIGILL probe test: SKIPPED (non-arm64)\n");
#endif
    return 0;
}

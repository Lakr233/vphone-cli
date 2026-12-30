/* SPDX-License-Identifier: MIT */
#include <vmapplephyrw/vmapplephyrw.h>
#include <vmapplephyrw/vmapplephyrw_host.h>
#include "arch.h"
#include "cli_util.h"
#include "libkrw_plugin.h"

#include <assert.h>
#include <errno.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum mock_mode {
    MOCK_ON = 0,
    MOCK_OFF_UNSUPPORTED = 1,
    MOCK_OFF_SIGILL = 2,
    MOCK_NO_INFO_SIGILL = 3,
    MOCK_NO_INFO_UNSUPPORTED = 4,
    MOCK_PARTIAL_INFO = 5,
};

static enum mock_mode g_mode = MOCK_ON;
static uint8_t g_ram[24];
static uint64_t g_sizes;
static uint64_t g_calls;

static const uint8_t g_mock_uuid[16] = {
    0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef,
    0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10,
};

int64_t vmapplephyrw_host_call(uint64_t function, uint64_t pa, uint64_t size,
                               uint64_t value, uint64_t *out_value) {
    g_calls++;
    if (g_mode == MOCK_OFF_SIGILL) {
        raise(SIGILL);
        return VMAPPLEPHYRW_HOST_UNSUPPORTED;
    }
    if (g_mode == MOCK_OFF_UNSUPPORTED) {
        return VMAPPLEPHYRW_HOST_UNSUPPORTED;
    }
    if (function == VMAPPLEPHYRW_HOST_PHYS_INFO) {
        if (g_mode == MOCK_NO_INFO_SIGILL) {
            raise(SIGILL);
            return VMAPPLEPHYRW_HOST_UNSUPPORTED;
        }
        if (g_mode == MOCK_NO_INFO_UNSUPPORTED) {
            return VMAPPLEPHYRW_HOST_UNSUPPORTED;
        }
        uint64_t v = 0;
        switch (pa) {
            case VMAPPLEPHYRW_HOST_INFO_ABI_VERSION:
                v = VMAPPLEPHYRW_INFO_ABI_VERSION;
                break;
            case VMAPPLEPHYRW_HOST_INFO_PAGE_SIZE:
                v = 16384ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KERNEL_SLIDE:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                v = 0x12340000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KERNEL_BASE:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                v = 0xfffffe0019344000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KC_BASE:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                v = 0xfffffe0019340000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KERNEL_PA:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                v = 0x802004000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KC_PA:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                v = 0x802000000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_TTBR1_EL1:
                v = 0x0001000801000000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_TCR_EL1:
                v = 0x0000001259593519ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_MAIR_EL1:
                v = 0x0044ff0c080400ffULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_LO:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                memcpy(&v, g_mock_uuid, 8);
                break;
            case VMAPPLEPHYRW_HOST_INFO_KERNEL_UUID_HI:
                if (g_mode == MOCK_PARTIAL_INFO) return VMAPPLEPHYRW_HOST_NOTHING;
                memcpy(&v, g_mock_uuid + 8, 8);
                break;
            case VMAPPLEPHYRW_HOST_INFO_DRAM_BASE:
                v = 0x800000000ULL;
                break;
            case VMAPPLEPHYRW_HOST_INFO_DRAM_SIZE:
                v = 0x100000000ULL;
                break;
            default:
                return VMAPPLEPHYRW_HOST_BAD_ACCESS;
        }
        if (out_value) {
            *out_value = v;
        }
        return VMAPPLEPHYRW_HOST_DONE;
    }
    if (function != VMAPPLEPHYRW_HOST_PHYS_READ && function != VMAPPLEPHYRW_HOST_PHYS_WRITE) {
        return VMAPPLEPHYRW_HOST_UNSUPPORTED;
    }
    if ((size != 1ULL && size != 2ULL && size != 4ULL && size != 8ULL) ||
        (pa & (size - 1ULL)) != 0ULL) {
        return VMAPPLEPHYRW_HOST_BAD_ACCESS;
    }
    if (pa < 0x9000ULL || pa - 0x9000ULL > sizeof(g_ram) ||
        size > sizeof(g_ram) - (pa - 0x9000ULL)) {
        return VMAPPLEPHYRW_HOST_NOTHING;
    }
    g_sizes = g_sizes * 10ULL + size;
    if (function == VMAPPLEPHYRW_HOST_PHYS_READ) {
        uint64_t v = 0;
        memcpy(&v, g_ram + (pa - 0x9000ULL), (size_t)size);
        /* Deliberately populate upper bits to ensure callers mask narrow reads. */
        if (size < 8ULL) {
            v |= (~0ULL << (size * 8ULL));
        }
        if (out_value) {
            *out_value = v;
        }
    } else {
        memcpy(g_ram + (pa - 0x9000ULL), &value, (size_t)size);
    }
    return VMAPPLEPHYRW_HOST_DONE;
}

static void test_probe_modes(void) {
    uint64_t v = 0;

    g_mode = MOCK_OFF_SIGILL;
    assert(vmapplephyrw_probe() == ENOTSUP);
    assert(pr64(0x9000ULL, &v) == ENOTSUP);
    assert(pw64(0x9000ULL, 0x1234ULL) == ENOTSUP);

    g_mode = MOCK_OFF_UNSUPPORTED;
    assert(vmapplephyrw_probe() == ENOTSUP);
    assert(pr64(0x9000ULL, &v) == ENOTSUP);

    g_mode = MOCK_ON;
    assert(vmapplephyrw_probe() == 0);
}

static void test_loads_and_stores(void) {
    g_mode = MOCK_ON;
    assert(vmapplephyrw_probe() == 0);
    memset(g_ram, 0, sizeof(g_ram));

    uint64_t v64 = 0;
    uint32_t v32 = 0;
    assert(pw64(0x9008ULL, 0x1122334455667788ULL) == 0);
    assert(pr64(0x9008ULL, &v64) == 0 && v64 == 0x1122334455667788ULL);

    assert(pw32(0x900cULL, 0xaabbccddU) == 0);
    assert(pr32(0x900cULL, &v32) == 0 && v32 == 0xaabbccddU);
    assert(pr64(0x9008ULL, &v64) == 0 && v64 == 0xaabbccdd55667788ULL);

    /* Narrow loads must zero-extend even if upper bits are non-zero. */
    assert(vmapplephyrw_phys_store(0x9000ULL, 1U, 0x5aULL) == 0);
    assert(vmapplephyrw_phys_load(0x9000ULL, 1U, &v64) == 0 && v64 == 0x5aULL);
    assert(vmapplephyrw_phys_store(0x9002ULL, 2U, 0xbeafULL) == 0);
    assert(vmapplephyrw_phys_load(0x9002ULL, 2U, &v64) == 0 && v64 == 0xbeafULL);

    /* Validation & fault mapping. */
    assert(pr64(0x9000ULL, NULL) == EINVAL);
    assert(pr32(0x9000ULL, NULL) == EINVAL);
    assert(vmapplephyrw_phys_load(0x9001ULL, 2U, &v64) == EINVAL);
    assert(vmapplephyrw_phys_load(0x9000ULL, 3U, &v64) == EINVAL);
    assert(vmapplephyrw_phys_store(0x9004ULL, 8U, 0ULL) == EINVAL);
    assert(vmapplephyrw_phys_store(0x9000ULL, 0U, 0ULL) == EINVAL);
    assert(pr64(0x8000ULL, &v64) == EFAULT);
    assert(pw64(0x9018ULL, 0ULL) == EFAULT);
}

static void test_any_length(void) {
    g_mode = MOCK_ON;
    assert(vmapplephyrw_probe() == 0);
    memset(g_ram, 0, sizeof(g_ram));

    uint8_t bytes[24], got[24];
    for (unsigned i = 0; i < 24; i++) {
        bytes[i] = (uint8_t)(i + 1);
    }

    g_sizes = 0;
    assert(vmapplephyrw_physwrite(0x9000ULL, bytes, 24, 0) == 0 && g_sizes == 888ULL);
    assert(memcmp(g_ram, bytes, 24) == 0);

    /* Unaligned write splits naturally and leaves neighboring bytes untouched. */
    g_sizes = 0;
    assert(vmapplephyrw_physwrite(0x9003ULL, "ABCDEFGHIJKLMNO", 15, 0) == 0 && g_sizes == 1482ULL);
    memcpy(bytes + 3, "ABCDEFGHIJKLMNO", 15);
    assert(memcmp(g_ram, bytes, 24) == 0);

    g_sizes = 0;
    assert(vmapplephyrw_physread(0x9001ULL, got, 7, 0) == 0 && g_sizes == 124ULL);
    assert(memcmp(got, bytes + 1, 7) == 0);

    /* Explicit granule enforces alignment and width strictly. */
    g_sizes = 0;
    assert(vmapplephyrw_physread(0x9004ULL, got, 12, 4) == 0 && g_sizes == 444ULL);
    assert(memcmp(got, bytes + 4, 12) == 0);
    assert(vmapplephyrw_physread(0x9002ULL, got, 4, 4) == EINVAL);
    assert(vmapplephyrw_physread(0x9000ULL, got, 8, 3) == EINVAL);
    assert(vmapplephyrw_physwrite(0x9000ULL, got, 6, 4) == EINVAL);
    assert(vmapplephyrw_physread(0x9000ULL, got, 16, 16) == EINVAL);
    assert(vmapplephyrw_physread(0x9000ULL, NULL, 4, 4) == EINVAL);
    assert(vmapplephyrw_physread(UINT64_MAX - 3ULL, got, 8, 0) == EFAULT);
    assert(vmapplephyrw_physread(0x9000ULL, NULL, 0, 0) == 0);
}

static void test_libkrw_plugin(void) {
    krw_handlers_t h;
    memset(&h, 0, sizeof(h));

    assert(kcall_initializer(NULL) == EINVAL);

    g_mode = MOCK_OFF_SIGILL;
    assert(kcall_initializer(&h) == ENOTSUP);
    assert(h.physread == NULL && h.physwrite == NULL);

    g_mode = MOCK_ON;
    assert(kcall_initializer(&h) == 0);
    assert(h.kcall != NULL && h.physread != NULL && h.physwrite != NULL);

    uint64_t ret = 0;
    assert(h.kcall(0x1234ULL, 0, NULL, &ret) == ENOTSUP);

    uint64_t in = 0xfeedfacecafebeefULL, out = 0;
    assert(h.physwrite(&in, 0x9008ULL, sizeof(in), 0) == EINVAL);
    assert(h.physread(0x9008ULL, &out, sizeof(out), 0) == EINVAL);
    assert(h.physwrite(&in, 0x9008ULL, sizeof(in), 8) == 0);
    assert(h.physread(0x9008ULL, &out, sizeof(out), 8) == 0 && out == in);
}

static void test_cli_parse(void) {
    uint64_t v = 0;
    assert(vmapplephyrw_parse_u64("0x800000000", &v) == 0 && v == 0x800000000ULL);
    assert(vmapplephyrw_parse_u64("42", &v) == 0 && v == 42ULL);
    assert(vmapplephyrw_parse_u64("-1", &v) != 0);
    assert(vmapplephyrw_parse_u64("", &v) != 0);
    assert(vmapplephyrw_parse_u64("0x1z", &v) != 0);

    char uuid[37];
    vmapplephyrw_format_uuid(g_mock_uuid, uuid);
    assert(strcmp(uuid, "01234567-89AB-CDEF-FEDC-BA9876543210") == 0);
}

static void test_info(void) {
    vmapplephyrw_info_t info;
    uint8_t zero_uuid[16];
    memset(zero_uuid, 0, sizeof(zero_uuid));

    assert(vmapplephyrw_get_info(NULL) == EINVAL);

    /* Disabled modes match probe: ENOTSUP with zeroed struct. */
    g_mode = MOCK_OFF_SIGILL;
    assert(vmapplephyrw_probe() == ENOTSUP);
    memset(&info, 0xff, sizeof(info));
    assert(vmapplephyrw_get_info(&info) == ENOTSUP);
    assert(info.abi_version == 0 && info.kernel_base == 0);

    g_mode = MOCK_OFF_UNSUPPORTED;
    assert(vmapplephyrw_probe() == ENOTSUP);
    assert(vmapplephyrw_get_info(&info) == ENOTSUP);

    /* Older hypervisor supporting READ/WRITE but not INFO: returns ENOTSUP without crashing. */
    g_mode = MOCK_NO_INFO_SIGILL;
    assert(vmapplephyrw_probe() == 0);
    assert(vmapplephyrw_get_info(&info) == ENOTSUP);

    g_mode = MOCK_NO_INFO_UNSUPPORTED;
    assert(vmapplephyrw_probe() == 0);
    assert(vmapplephyrw_get_info(&info) == ENOTSUP);

    /* Full info available. */
    g_mode = MOCK_ON;
    assert(vmapplephyrw_probe() == 0);
    assert(vmapplephyrw_get_info(&info) == 0);
    assert(info.abi_version == VMAPPLEPHYRW_INFO_ABI_VERSION);
    assert(info.page_size == 16384U);
    assert(info.kernel_slide == 0x12340000ULL);
    assert(info.kernel_base == 0xfffffe0019344000ULL);
    assert(info.kc_base == 0xfffffe0019340000ULL);
    assert(info.kernel_pa == 0x802004000ULL);
    assert(info.kc_pa == 0x802000000ULL);
    assert(info.ttbr1_el1 == 0x0001000801000000ULL);
    assert(info.tcr_el1 == 0x0000001259593519ULL);
    assert(info.mair_el1 == 0x0044ff0c080400ffULL);
    assert(info.dram_base == 0x800000000ULL);
    assert(info.dram_size == 0x100000000ULL);
    assert(memcmp(info.kernel_uuid, g_mock_uuid, 16) == 0);

    /* Partial info (missing kernel/UUID fields stay zeroed while live regs succeed). */
    g_mode = MOCK_PARTIAL_INFO;
    assert(vmapplephyrw_get_info(&info) == 0);
    assert(info.abi_version == VMAPPLEPHYRW_INFO_ABI_VERSION);
    assert(info.page_size == 16384U);
    assert(info.kernel_slide == 0ULL);
    assert(info.kernel_base == 0ULL);
    assert(info.kc_base == 0ULL);
    assert(info.kernel_pa == 0ULL);
    assert(info.kc_pa == 0ULL);
    assert(info.ttbr1_el1 == 0x0001000801000000ULL);
    assert(info.tcr_el1 == 0x0000001259593519ULL);
    assert(info.mair_el1 == 0x0044ff0c080400ffULL);
    assert(info.dram_base == 0x800000000ULL);
    assert(info.dram_size == 0x100000000ULL);
    assert(memcmp(info.kernel_uuid, zero_uuid, 16) == 0);
}

int main(void) {
    test_probe_modes();
    test_loads_and_stores();
    test_any_length();
    test_info();
    test_libkrw_plugin();
    test_cli_parse();
    printf("libvmapplephyrw C unit tests: ALL PASSED\n");
    return 0;
}

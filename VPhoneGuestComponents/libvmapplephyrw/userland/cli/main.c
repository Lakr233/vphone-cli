/* SPDX-License-Identifier: MIT */
#include <vmapplephyrw/vmapplephyrw.h>
#include "cli_util.h"

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

static int g_json = 0;

static void print_usage(void) {
    fprintf(stderr,
        "Usage: vmapplephyrw [--json] <command> [args...]\n"
        "\n"
        "Reads and writes physical memory and device registers through the virtual\n"
        "machine, bypassing guest page tables, PPL, SPTM and KTRR.\n"
        "\n"
        "  probe                    Check whether the virtual machine offers physical memory\n"
        "  info                     Kernel base, KASLR slide, page-table registers and DRAM layout\n"
        "  pr64 | pr32 | pr16 | pr8 PA [COUNT]   Read physical words\n"
        "  pw64 | pw32 | pw16 | pw8 PA VALUE     Write a physical word\n");
}

static int fail(const char *what, int err) {
    const char *detail = strerror(err);
    if (g_json) {
        printf("{\"ok\":false,\"error\":");
        vmapplephyrw_print_json_string(stdout, what);
        printf(",\"errno\":%d,\"detail\":", err);
        vmapplephyrw_print_json_string(stdout, detail);
        printf("}\n");
    } else {
        fprintf(stderr, "vmapplephyrw: %s: %s\n", what, detail);
    }
    return 1;
}

static int cmd_probe(int argc, char **argv) {
    (void)argv;
    if (argc != 0) {
        return fail("probe takes no arguments", EINVAL);
    }
    int err = vmapplephyrw_probe();
    if (err != 0) {
        return fail("probe", err);
    }
    if (g_json) {
        printf("{\"ok\":true,\"available\":true}\n");
    } else {
        printf("available\n");
    }
    return 0;
}

static int cmd_info(int argc, char **argv) {
    (void)argv;
    if (argc != 0) {
        return fail("info takes no arguments", EINVAL);
    }
    vmapplephyrw_info_t info;
    int err = vmapplephyrw_get_info(&info);
    if (err != 0) {
        return fail("info", err);
    }
    char uuid[37];
    vmapplephyrw_format_uuid(info.kernel_uuid, uuid);

    if (g_json) {
        printf("{\"ok\":true,\"abi_version\":%u,\"page_size\":%u,"
               "\"kernel_slide\":\"0x%" PRIx64 "\","
               "\"kernel_base\":\"0x%016" PRIx64 "\","
               "\"kc_base\":\"0x%016" PRIx64 "\","
               "\"kernel_pa\":\"0x%016" PRIx64 "\","
               "\"kc_pa\":\"0x%016" PRIx64 "\","
               "\"ttbr1_el1\":\"0x%016" PRIx64 "\","
               "\"tcr_el1\":\"0x%016" PRIx64 "\","
               "\"mair_el1\":\"0x%016" PRIx64 "\","
               "\"dram_base\":\"0x%016" PRIx64 "\","
               "\"dram_size\":\"0x%" PRIx64 "\","
               "\"kernel_uuid\":\"%s\"}\n",
               info.abi_version, info.page_size, info.kernel_slide,
               info.kernel_base, info.kc_base, info.kernel_pa, info.kc_pa,
               info.ttbr1_el1, info.tcr_el1, info.mair_el1,
               info.dram_base, info.dram_size, uuid);
        return 0;
    }

    printf("Kernel slide:  0x%" PRIx64 "\n", info.kernel_slide);
    printf("Kernel base:   0x%016" PRIx64 "\n", info.kernel_base);
    printf("Kernel PA:     0x%016" PRIx64 "\n", info.kernel_pa);
    printf("Kernelcache:   0x%016" PRIx64 "\n", info.kc_base);
    printf("KC PA:         0x%016" PRIx64 "\n", info.kc_pa);
    printf("Kernel UUID:   %s\n", uuid);
    printf("Page size:     %u\n", info.page_size);
    printf("TTBR1_EL1:     0x%016" PRIx64 "\n", info.ttbr1_el1);
    printf("TCR_EL1:       0x%016" PRIx64 "\n", info.tcr_el1);
    printf("MAIR_EL1:      0x%016" PRIx64 "\n", info.mair_el1);
    printf("DRAM:          0x%016" PRIx64 ", size 0x%" PRIx64 "\n",
           info.dram_base, info.dram_size);
    return 0;
}

static int read_physical(int argc, char **argv, uint32_t size) {
    uint64_t pa = 0, count = 1;
    if (argc < 1 || argc > 2 || vmapplephyrw_parse_u64(argv[0], &pa) != 0 ||
        (argc == 2 && vmapplephyrw_parse_u64(argv[1], &count) != 0) || count == 0) {
        return fail("pr64/pr32/pr16/pr8 take PA [COUNT]", EINVAL);
    }
    int digits = (int)size * 2;
    for (uint64_t i = 0; i < count; i++) {
        uint64_t offset = 0;
        if (i > UINT64_MAX / size || (offset = size * i) > UINT64_MAX - pa) {
            if (g_json && i > 0) {
                printf("],\"ok\":false,\"error\":\"physical read\",\"errno\":%d}\n", EFAULT);
                return 1;
            }
            return fail("physical read", EFAULT);
        }
        uint64_t addr = pa + offset;
        uint64_t value = 0;
        int err = vmapplephyrw_phys_load(addr, size, &value);
        if (err != 0 && (i == 0 || !g_json)) {
            return fail("physical read", err);
        }
        if (g_json && i == 0) {
            printf("{\"pa\":\"0x%016" PRIx64 "\",\"values\":[", pa);
        }
        if (err != 0) {
            printf("],\"ok\":false,\"error\":\"physical read\",\"errno\":%d}\n", err);
            return 1;
        }
        if (g_json) {
            printf("%s\"0x%0*" PRIx64 "\"", i ? "," : "", digits, value);
        } else {
            printf("0x%016" PRIx64 ": 0x%0*" PRIx64 "\n", addr, digits, value);
        }
    }
    if (g_json) {
        printf("],\"ok\":true}\n");
    }
    return 0;
}

static int write_physical(int argc, char **argv, uint32_t size) {
    uint64_t pa = 0, value = 0;
    if (argc != 2 || vmapplephyrw_parse_u64(argv[0], &pa) != 0 ||
        vmapplephyrw_parse_u64(argv[1], &value) != 0 ||
        (size < 8U && (value >> (size * 8U)) != 0ULL)) {
        return fail("pw64/pw32/pw16/pw8 take PA VALUE", EINVAL);
    }
    int err = vmapplephyrw_phys_store(pa, size, value);
    if (err != 0) {
        return fail("physical write", err);
    }
    if (g_json) {
        printf("{\"ok\":true,\"pa\":\"0x%016" PRIx64 "\",\"value\":\"0x%0*" PRIx64 "\"}\n",
               pa, (int)size * 2, value);
    }
    return 0;
}

static int cmd_pr64(int argc, char **argv) { return read_physical(argc, argv, 8U); }
static int cmd_pr32(int argc, char **argv) { return read_physical(argc, argv, 4U); }
static int cmd_pr16(int argc, char **argv) { return read_physical(argc, argv, 2U); }
static int cmd_pr8(int argc, char **argv)  { return read_physical(argc, argv, 1U); }
static int cmd_pw64(int argc, char **argv) { return write_physical(argc, argv, 8U); }
static int cmd_pw32(int argc, char **argv) { return write_physical(argc, argv, 4U); }
static int cmd_pw16(int argc, char **argv) { return write_physical(argc, argv, 2U); }
static int cmd_pw8(int argc, char **argv)  { return write_physical(argc, argv, 1U); }

int main(int argc, char **argv) {
    char *args[32];
    int nargs = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            g_json = 1;
        } else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage();
            return 0;
        } else if (nargs < (int)(sizeof(args) / sizeof(args[0]))) {
            args[nargs++] = argv[i];
        } else {
            return fail("too many arguments", E2BIG);
        }
    }

    if (nargs < 1) {
        print_usage();
        return 2;
    }

    static const struct {
        const char *name;
        int (*run)(int, char **);
    } commands[] = {
        { "probe", cmd_probe },
        { "info",  cmd_info  },
        { "pr64",  cmd_pr64  },
        { "pr32",  cmd_pr32  },
        { "pr16",  cmd_pr16  },
        { "pr8",   cmd_pr8   },
        { "pw64",  cmd_pw64  },
        { "pw32",  cmd_pw32  },
        { "pw16",  cmd_pw16  },
        { "pw8",   cmd_pw8   },
    };

    for (size_t i = 0; i < sizeof(commands) / sizeof(commands[0]); i++) {
        if (strcmp(args[0], commands[i].name) == 0) {
            return commands[i].run(nargs - 1, args + 1);
        }
    }

    print_usage();
    return 2;
}

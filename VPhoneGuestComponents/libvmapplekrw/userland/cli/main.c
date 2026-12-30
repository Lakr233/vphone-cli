/* SPDX-License-Identifier: MIT */
#include <vmapplekrw/vmapplekrw.h>
#include "cli_util.h"

#include <inttypes.h>

static int g_json = 0;

static void print_usage(void) {
    fprintf(stderr,
        "Usage: vmapplekrw [--json] <command> [args...]\n"
        "\n"
        "Reads and writes the memory of the kernel, as an attacker could who has broken it.\n"
        "Every protection of the kernel stays on: an access that it forbids panics.\n"
        "\n"
        "  info [--pac ia|ib|da|db [--context N]]  Kernel base, slide and mappings; the bases signed if asked\n"
        "  kexts [--filter TEXT]                   Kernel extensions and where they are\n"
        "  kr64 VA [COUNT]                         Read 64-bit words\n"
        "  kw64 VA VALUE                           Write a 64-bit word\n"
        "  ptwalk VA                               Page table entries of an address, and where they are\n");
}

static int fail(const char *what, int err) {
    if (g_json) {
        printf("{\"ok\":false,\"error\":");
        vmapplekrw_print_json_string(stdout, what);
        printf(",\"errno\":%d,\"detail\":", err);
        vmapplekrw_print_json_string(stdout, strerror(err));
        printf("}\n");
    } else {
        fprintf(stderr, "vmapplekrw: %s: %s\n", what, strerror(err));
    }
    return 1;
}

static int cmd_info(vmapplekrw_client_t *c, int argc, char **argv) {
    static const char *const keys[] = { "none", "ia", "ib", "da", "db" };
    uint32_t key = VMAPPLEKRW_PAC_NONE;
    uint64_t context = 0;
    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "--pac") == 0 && i + 1 < argc) {
            i++;
            for (key = VMAPPLEKRW_PAC_DB; key > 0 && strcmp(argv[i], keys[key]) != 0; key--) {}
            if (key == VMAPPLEKRW_PAC_NONE) return fail("--pac takes ia, ib, da or db", EINVAL);
        } else if (strcmp(argv[i], "--context") == 0 && i + 1 < argc) {
            if (vmapplekrw_parse_u64(argv[++i], &context) != 0) return fail("--context takes a number", EINVAL);
        } else {
            return fail("unknown argument of info", EINVAL);
        }
    }
    vmapplekrw_info_t info;
    int err = vmapplekrw_get_info(c, (vmapplekrw_pac_key_t)key, context, &info);
    if (err != 0) return fail("info", err);
    char uuid[37];
    vmapplekrw_format_uuid(info.kernel_uuid, uuid);
    const char *signed_with = keys[info.pac_key <= VMAPPLEKRW_PAC_DB ? info.pac_key : 0];

    if (g_json) {
        printf("{\"ok\":true,\"abi_version\":%u,\"page_size\":%u,\"kernel_slide\":\"0x%" PRIx64 "\","
               "\"kernel_base\":\"0x%016" PRIx64 "\",\"kc_base\":\"0x%016" PRIx64 "\",\"kext_base\":\"0x%016" PRIx64 "\","
               "\"pac\":\"%s\",\"pac_context\":\"0x%" PRIx64 "\",\"ttbr1_el1\":\"0x%016" PRIx64 "\",\"tcr_el1\":\"0x%016" PRIx64 "\","
               "\"mair_el1\":\"0x%016" PRIx64 "\",\"kernel_uuid\":\"%s\",\"linear\":[",
               info.abi_version, info.page_size, info.kernel_slide, info.kernel_base, info.kc_base, info.kext_base,
               signed_with, info.pac_context, info.ttbr1_el1, info.tcr_el1, info.mair_el1, uuid);
        for (uint32_t i = 0; i < info.linear_count; i++) {
            printf("%s{\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"size\":\"0x%" PRIx64 "\"}",
                   i ? "," : "", info.linear[i].va, info.linear[i].pa, info.linear[i].size);
        }
        printf("]}\n");
        return 0;
    }
    printf("Kernel slide:  0x%" PRIx64 "\n", info.kernel_slide);
    printf("Kernel base:   0x%016" PRIx64 "\n", info.kernel_base);
    printf("Kernelcache:   0x%016" PRIx64 "\n", info.kc_base);
    printf("This kext:     0x%016" PRIx64 "\n", info.kext_base);
    printf("Signed:        %s\n", signed_with);
    printf("Kernel UUID:   %s\n", uuid);
    printf("TTBR1_EL1:     0x%016" PRIx64 "\n", info.ttbr1_el1);
    for (uint32_t i = 0; i < info.linear_count; i++) {
        printf("%s 0x%016" PRIx64 " is physical 0x%016" PRIx64 ", size 0x%" PRIx64 "\n",
               i ? "              " : "Mapped:       ", info.linear[i].va, info.linear[i].pa, info.linear[i].size);
    }
    return 0;
}

static int cmd_kexts(vmapplekrw_client_t *c, int argc, char **argv) {
    const char *filter = argc == 2 && strcmp(argv[0], "--filter") == 0 ? argv[1] : NULL;
    if (argc != 0 && !filter) return fail("kexts takes only --filter TEXT", EINVAL);

    vmapplekrw_info_t info;
    int err = vmapplekrw_get_info(c, VMAPPLEKRW_PAC_NONE, 0, &info);
    if (err != 0) return fail("info", err);

    struct mach_header_64 mh;
    err = info.kc_base ? vmapplekrw_kread(c, info.kc_base, &mh, sizeof(mh)) : ENOENT;
    if (err != 0) return fail("the kernelcache's header", err);
    if (mh.magic != MH_MAGIC_64 || mh.filetype != MH_FILESET || mh.sizeofcmds > 4U * 1024U * 1024U) {
        return fail("this kernelcache is no MH_FILESET and has no list of kexts", ENOTSUP);
    }
    uint8_t *cmds = malloc(mh.sizeofcmds);
    if (!cmds) return fail("the load commands", ENOMEM);
    err = vmapplekrw_kread(c, info.kc_base + sizeof(mh), cmds, mh.sizeofcmds);
    if (err != 0) {
        free(cmds);
        return fail("the load commands", err);
    }

    uint64_t header_slide = vmapplekrw_header_slide(cmds, mh.ncmds, mh.sizeofcmds, info.kc_base, info.kernel_slide);
    uint32_t off = 0;
    int first = 1;
    if (g_json) printf("{\"ok\":true,\"kexts\":[");
    vmapplekrw_kext_entry_t kext;
    while (vmapplekrw_next_kext(cmds, mh.sizeofcmds, &off, &kext)) {
        if (filter && !strstr(kext.bundle_id, filter)) continue;
        uint64_t va = kext.vmaddr + header_slide;
        if (g_json) {
            printf("%s{\"bundle_id\":", first ? "" : ",");
            vmapplekrw_print_json_string(stdout, kext.bundle_id);
            printf(",\"va\":\"0x%016" PRIx64 "\",\"unslid_va\":\"0x%016" PRIx64 "\"}", va, va - info.kernel_slide);
        } else {
            printf("0x%016" PRIx64 "  (unslid 0x%016" PRIx64 ")  %s\n", va, va - info.kernel_slide, kext.bundle_id);
        }
        first = 0;
    }
    if (g_json) printf("]}\n");
    free(cmds);
    return 0;
}

static int cmd_kr64(vmapplekrw_client_t *c, int argc, char **argv) {
    uint64_t va = 0, count = 1;
    if (argc < 1 || argc > 2 || vmapplekrw_parse_u64(argv[0], &va) != 0 ||
        (argc == 2 && vmapplekrw_parse_u64(argv[1], &count) != 0) || count == 0) {
        return fail("kr64 takes VA [COUNT]", EINVAL);
    }
    if (g_json) printf("{\"ok\":true,\"va\":\"0x%016" PRIx64 "\",\"values\":[", va);
    for (uint64_t i = 0; i < count; i++) {
        uint64_t value = 0;
        int err = kr64(c, va + 8 * i, &value);
        if (err != 0) {
            if (g_json) printf("],\"errno\":%d}\n", err);
            return g_json ? 1 : fail("kr64", err);
        }
        if (g_json) printf("%s\"0x%016" PRIx64 "\"", i ? "," : "", value);
        else printf("0x%016" PRIx64 ": 0x%016" PRIx64 "\n", va + 8 * i, value);
    }
    if (g_json) printf("]}\n");
    return 0;
}

static int cmd_kw64(vmapplekrw_client_t *c, int argc, char **argv) {
    uint64_t va = 0, value = 0;
    if (argc != 2 || vmapplekrw_parse_u64(argv[0], &va) != 0 || vmapplekrw_parse_u64(argv[1], &value) != 0) {
        return fail("kw64 takes VA VALUE", EINVAL);
    }
    int err = kw64(c, va, value);
    if (err != 0) return fail("kw64", err);
    if (g_json) printf("{\"ok\":true,\"va\":\"0x%016" PRIx64 "\",\"value\":\"0x%016" PRIx64 "\"}\n", va, value);
    return 0;
}

static int cmd_ptwalk(vmapplekrw_client_t *c, int argc, char **argv) {
    uint64_t va = 0;
    vmapplekrw_info_t info;
    vmapplekrw_ptwalk_t w;
    if (argc != 1 || vmapplekrw_parse_u64(argv[0], &va) != 0) return fail("ptwalk takes VA", EINVAL);
    int err = vmapplekrw_get_info(c, VMAPPLEKRW_PAC_NONE, 0, &info);
    if (err != 0) return fail("info", err);
    err = vmapplekrw_walk(c, &info, va, &w);
    if (err != 0) return fail("ptwalk takes an address of the kernel", err);

    if (g_json) {
        printf("{\"ok\":true,\"va\":\"0x%016" PRIx64 "\",\"valid\":%s,\"status\":%u,\"pa\":\"0x%016" PRIx64 "\","
               "\"ap\":%u,\"pxn\":%u,\"uxn\":%u,\"attr_index\":%u,\"entries\":[",
               va, w.valid ? "true" : "false", w.status, w.pa, w.ap, w.pxn, w.uxn, w.attr_index);
    } else if (w.valid) {
        printf("0x%016" PRIx64 " is physical 0x%016" PRIx64 ", AP %u, PXN %u, UXN %u\n", va, w.pa, w.ap, w.pxn, w.uxn);
    } else {
        printf("0x%016" PRIx64 " is not mapped (status %u)\n", va, w.status);
    }
    const char *comma = "";
    for (unsigned level = 0; level < 4; level++) {
        if (w.tte_pa[level] == 0) continue;
        uint64_t entry = vmapplekrw_phystokv(info.linear, info.linear_count, w.tte_pa[level]);
        if (g_json) {
            printf("%s{\"level\":%u,\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"value\":\"0x%016" PRIx64 "\"}",
                   comma, level, entry, w.tte_pa[level], w.tte[level]);
        } else {
            printf("  level %u: 0x%016" PRIx64 " at 0x%016" PRIx64 ", physical 0x%016" PRIx64 "\n",
                   level, w.tte[level], entry, w.tte_pa[level]);
        }
        comma = ",";
    }
    if (g_json) printf("]}\n");
    return w.valid ? 0 : 2;
}

int main(int argc, char **argv) {
    char *args[64];
    int count = 0;
    for (int i = 1; i < argc && count < 64; i++) {
        if (strcmp(argv[i], "--json") == 0) g_json = 1;
        else args[count++] = argv[i];
    }
    if (count < 1 || strcmp(args[0], "-h") == 0 || strcmp(args[0], "--help") == 0) {
        print_usage();
        return count < 1;
    }
    static const struct {
        const char *name;
        int (*run)(vmapplekrw_client_t *, int, char **);
    } commands[] = {
        { "info", cmd_info }, { "kexts", cmd_kexts }, { "kr64", cmd_kr64 }, { "kw64", cmd_kw64 }, { "ptwalk", cmd_ptwalk },
    };
    for (size_t i = 0; i < sizeof(commands) / sizeof(commands[0]); i++) {
        if (strcmp(args[0], commands[i].name) != 0) continue;
        vmapplekrw_client_t *client = NULL;
        int err = vmapplekrw_open(&client);
        if (err != 0) return fail("cannot open " VMAPPLEKRW_SERVICE_NAME, err);
        int rc = commands[i].run(client, count - 1, args + 1);
        vmapplekrw_close(client);
        return rc;
    }
    print_usage();
    return fail("unknown command", EINVAL);
}

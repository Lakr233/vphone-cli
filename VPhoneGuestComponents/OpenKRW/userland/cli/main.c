/* SPDX-License-Identifier: MIT */
#include <openkrw/openkrw.h>
#include "openkrw_cli_util.h"

#include <errno.h>
#include <inttypes.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef LC_FILESET_ENTRY
#define LC_FILESET_ENTRY (0x35 | LC_REQ_DYLD)
struct fileset_entry_command {
    uint32_t     cmd;
    uint32_t     cmdsize;
    uint64_t     vmaddr;
    uint64_t     fileoff;
    union lc_str entry_id;
    uint32_t     reserved;
};
#endif

static int g_json = 0;

static void print_usage(void) {
    fprintf(stderr,
        "Usage: openkrw [--json] <command> [args...]\n"
        "\n"
        "Commands:\n"
        "  info                                      Show kernel base, slide, capabilities, UUID\n"
        "  kexts [--filter <substr>]                 List loaded MH_FILESET / __PRELINK_INFO kexts\n"
        "  read <va> <len> [--raw|--hex|--u32|--u64|--cstr] [--mmio]\n"
        "  write <va> (<hex>|--u32 <v>|--u64 <v>) [--mmio] [--icache] [--phys-rw]\n"
        "  pread <pa> <len> [--width 0|1|2|4|8] [--mmio] [--raw|--hex|--u32|--u64]\n"
        "  pwrite <pa> (<hex>|--u32 <v>|--u64 <v>) [--width 0|1|2|4|8] [--mmio]\n"
        "  vtop <va> [--write]                       AT S1E1R / S1E1W translation\n"
        "  ptwalk <va>                               Full L0..L3 page-table walk\n"
        "  scan <va> <len> (--bytes <hex> [--mask <hex>] | --u32 <v> | --u64 <v> | --pac-ptr <v>)\n"
        "       [--align N] [--max N] [--mmio]\n"
        "  walk <va> --next <off> [--max N] [--strip-pac] [--mmio] [--field off:size[:strip|deref]]...\n"
        "  deref <va> <off0> [off1 ...] [--strip-pac] [--mmio] [--field off:size[:strip|deref]]...\n"
        "  pac <strip-ia|strip-da|sign-ia|sign-ib|sign-da|sign-db|verify-ia|verify-ib|verify-da|verify-db> <ptr> [ctx]\n"
        "  sysreg <name|all>                         Read whitelisted EL1 system register(s)\n"
        "  kalloc <size> [--contiguous] [--persistent]\n"
        "  kfree (<kva> | --handle <id>)\n"
        "  kcall <fn_va> [a0..a7] [--pac blr|blraa|blrab] [--context <ctx>]\n"
        "  batch                                     Execute JSONL commands from stdin -> stdout\n");
}

static void print_error(const char *msg, int err) {
    if (g_json) {
        printf("{\"ok\":false,\"error\":");
        openkrw_print_json_string(stdout, msg);
        printf(",\"errno\":%d,\"detail\":", err);
        openkrw_print_json_string(stdout, strerror(err));
        printf("}\n");
    } else {
        fprintf(stderr, "error: %s: %s (%d)\n", msg, strerror(err), err);
    }
}

static void print_hex_bytes(const uint8_t *buf, size_t len) {
    for (size_t i = 0; i < len; i++) {
        printf("%02x", buf[i]);
    }
}

static void print_hexdump(uint64_t base, const uint8_t *buf, size_t len) {
    for (size_t off = 0; off < len; off += 16) {
        printf("0x%016" PRIx64 ": ", base + off);
        for (size_t i = 0; i < 16; i++) {
            if (off + i < len) printf("%02x ", buf[off + i]);
            else printf("   ");
        }
        printf(" |");
        for (size_t i = 0; i < 16 && off + i < len; i++) {
            uint8_t c = buf[off + i];
            putchar((c >= 0x20 && c < 0x7f) ? (int)c : '.');
        }
        printf("|\n");
    }
}

static int parse_field_spec(const char *spec, openkrw_walk_field_t *out) {
    memset(out, 0, sizeof(*out));
    char copy[128];
    if (strlen(spec) >= sizeof(copy)) return -1;
    strcpy(copy, spec);

    char *p1 = strchr(copy, ':');
    if (!p1) return -1;
    *p1++ = '\0';
    char *p2 = strchr(p1, ':');
    if (p2) *p2++ = '\0';

    uint64_t off = 0, sz = 0;
    if (openkrw_parse_u64(copy, &off) != 0 || openkrw_parse_u64(p1, &sz) != 0) {
        return -1;
    }
    if (sz != 1 && sz != 2 && sz != 4 && sz != 8) {
        return -1;
    }
    out->offset = (uint32_t)off;
    out->size = (uint32_t)sz;
    if (p2) {
        if (strstr(p2, "strip")) out->flags |= OPENKRW_FIELD_STRIP_PAC;
        if (strstr(p2, "deref")) out->flags |= OPENKRW_FIELD_DEREF_PTR;
    }
    return 0;
}

static int cmd_info(openkrw_client_t *c) {
    openkrw_info_t info;
    int err = openkrw_get_info(c, &info);
    if (err != 0) {
        print_error("openkrw_get_info", err);
        return 1;
    }
    char uuid_str[37];
    openkrw_format_uuid(info.kernel_uuid, uuid_str);

    if (g_json) {
        printf("{\"ok\":true,\"abi_version\":%u,\"page_size\":%u,\"capabilities\":\"0x%" PRIx64 "\","
               "\"kernel_base\":\"0x%016" PRIx64 "\",\"kernel_slide\":\"0x%" PRIx64 "\","
               "\"kc_base\":\"0x%016" PRIx64 "\",\"kext_base\":\"0x%016" PRIx64 "\","
               "\"arena_size\":%" PRIu64 ",\"tcr_el1\":\"0x%016" PRIx64 "\","
               "\"ttbr1_el1\":\"0x%016" PRIx64 "\",\"kernel_uuid\":\"%s\"}\n",
               info.abi_version, info.page_size, info.capabilities,
               info.kernel_base, info.kernel_slide, info.kc_base, info.kext_base,
               info.arena_size, info.tcr_el1, info.ttbr1_el1, uuid_str);
    } else {
        printf("ABI Version:  %u\n", info.abi_version);
        printf("Page Size:    %u\n", info.page_size);
        printf("Capabilities: 0x%" PRIx64 "\n", info.capabilities);
        printf("Kernel Base:  0x%016" PRIx64 "\n", info.kernel_base);
        printf("Kernel Slide: 0x%" PRIx64 "\n", info.kernel_slide);
        printf("KC Base:      0x%016" PRIx64 "\n", info.kc_base);
        printf("Kext Base:    0x%016" PRIx64 "\n", info.kext_base);
        printf("Arena Size:   %" PRIu64 "\n", info.arena_size);
        printf("TCR_EL1:      0x%016" PRIx64 "\n", info.tcr_el1);
        printf("TTBR1_EL1:    0x%016" PRIx64 "\n", info.ttbr1_el1);
        printf("Kernel UUID:  %s\n", uuid_str);
    }
    return 0;
}

static int cmd_kexts(openkrw_client_t *c, int argc, char **argv) {
    const char *filter = NULL;
    for (int i = 0; i < argc; i++) {
        if (strcmp(argv[i], "--filter") == 0 && i + 1 < argc) {
            filter = argv[++i];
        }
    }

    openkrw_info_t info;
    int err = openkrw_get_info(c, &info);
    if (err != 0) {
        print_error("openkrw_get_info", err);
        return 1;
    }

    uint64_t hdr_va = (info.kc_base != 0) ? info.kc_base : info.kernel_base;
    if (hdr_va == 0) {
        print_error("kernelcache base unavailable", ENOENT);
        return 1;
    }

    struct mach_header_64 mh;
    err = openkrw_kread(c, hdr_va, &mh, sizeof(mh), 0U);
    if (err != 0 || mh.magic != MH_MAGIC_64) {
        print_error("failed to read Mach-O header", err ? err : EINVAL);
        return 1;
    }

    if (mh.sizeofcmds > 4U * 1024U * 1024U) {
        print_error("sizeofcmds out of range", EINVAL);
        return 1;
    }
    uint8_t *cmds = (uint8_t *)malloc(mh.sizeofcmds);
    if (!cmds) {
        print_error("malloc", ENOMEM);
        return 1;
    }
    err = openkrw_kread(c, hdr_va + sizeof(mh), cmds, mh.sizeofcmds, 0U);
    if (err != 0) {
        free(cmds);
        print_error("failed to read load commands", err);
        return 1;
    }

    size_t max_entries = 1024;
    openkrw_kext_entry_t *entries = (openkrw_kext_entry_t *)calloc(max_entries, sizeof(*entries));
    if (!entries) {
        free(cmds);
        print_error("calloc", ENOMEM);
        return 1;
    }

    size_t count = 0;
    uint64_t prelink_info_va = 0;
    uint64_t prelink_info_sz = 0;
    uint32_t off = 0;

    for (uint32_t i = 0; i < mh.ncmds && off + sizeof(struct load_command) <= mh.sizeofcmds; i++) {
        const struct load_command *lc = (const struct load_command *)(cmds + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > mh.sizeofcmds) {
            break;
        }
        if (lc->cmd == LC_FILESET_ENTRY && lc->cmdsize >= sizeof(struct fileset_entry_command) && count < max_entries) {
            const struct fileset_entry_command *fe = (const struct fileset_entry_command *)lc;
            uint32_t str_off = fe->entry_id.offset;
            if (str_off < lc->cmdsize) {
                const char *name = (const char *)lc + str_off;
                size_t max_len = lc->cmdsize - str_off;
                size_t len = strnlen(name, max_len);
                if (len >= sizeof(entries[count].bundle_id)) {
                    len = sizeof(entries[count].bundle_id) - 1;
                }
                memcpy(entries[count].bundle_id, name, len);
                entries[count].bundle_id[len] = '\0';
                entries[count].vmaddr = fe->vmaddr;
                entries[count].slid_va = fe->vmaddr + info.kernel_slide;
                entries[count].size = 0;
                count++;
            }
        } else if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__PRELINK_INFO", 16) == 0 && seg->vmsize > 0) {
                prelink_info_va = seg->vmaddr + info.kernel_slide;
                prelink_info_sz = seg->vmsize;
            }
        }
        off += lc->cmdsize;
    }

    /* Fallback to __PRELINK_INFO XML if no LC_FILESET_ENTRY commands exist. */
    if (count == 0 && prelink_info_va != 0 && prelink_info_sz > 0 && prelink_info_sz <= 16ULL * 1024ULL * 1024ULL) {
        char *xml = (char *)malloc((size_t)prelink_info_sz + 1);
        if (xml) {
            if (openkrw_kread(c, prelink_info_va, xml, (size_t)prelink_info_sz, 0U) == 0) {
                xml[prelink_info_sz] = '\0';
                count = openkrw_parse_prelink_xml(xml, (size_t)prelink_info_sz, info.kernel_slide, entries, max_entries);
            }
            free(xml);
        }
    }

    if (g_json) {
        printf("{\"ok\":true,\"kc_base\":\"0x%016" PRIx64 "\",\"slide\":\"0x%" PRIx64 "\",\"kexts\":[",
               hdr_va, info.kernel_slide);
        int first = 1;
        for (size_t i = 0; i < count; i++) {
            if (filter && !strstr(entries[i].bundle_id, filter)) continue;
            if (!first) putchar(',');
            first = 0;
            printf("{\"bundle_id\":");
            openkrw_print_json_string(stdout, entries[i].bundle_id);
            printf(",\"unslid_va\":\"0x%016" PRIx64 "\",\"slid_va\":\"0x%016" PRIx64 "\"}",
                   entries[i].vmaddr, entries[i].slid_va);
        }
        printf("]}\n");
    } else {
        for (size_t i = 0; i < count; i++) {
            if (filter && !strstr(entries[i].bundle_id, filter)) continue;
            printf("0x%016" PRIx64 "  (unslid 0x%016" PRIx64 ")  %s\n",
                   entries[i].slid_va, entries[i].vmaddr, entries[i].bundle_id);
        }
    }

    free(entries);
    free(cmds);
    return 0;
}

static int cmd_read_common(openkrw_client_t *c, int is_phys, int argc, char **argv) {
    if (argc < 2) {
        print_usage();
        return 1;
    }
    uint64_t addr = 0, len = 0;
    if (openkrw_parse_u64(argv[0], &addr) != 0 || openkrw_parse_u64(argv[1], &len) != 0 || len == 0 || len > 16ULL * 1024ULL * 1024ULL) {
        print_error("invalid address or length", EINVAL);
        return 1;
    }
    enum { FMT_DUMP = 0, FMT_RAW, FMT_HEX, FMT_U32, FMT_U64, FMT_CSTR } fmt = FMT_DUMP;
    uint32_t flags = 0;
    uint32_t width = 0;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--raw") == 0) fmt = FMT_RAW;
        else if (strcmp(argv[i], "--hex") == 0) fmt = FMT_HEX;
        else if (strcmp(argv[i], "--u32") == 0) fmt = FMT_U32;
        else if (strcmp(argv[i], "--u64") == 0) fmt = FMT_U64;
        else if (strcmp(argv[i], "--cstr") == 0) fmt = FMT_CSTR;
        else if (strcmp(argv[i], "--mmio") == 0) flags |= OPENKRW_FLAG_ALLOW_MMIO;
        else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) {
            uint64_t w = 0;
            if (openkrw_parse_u64(argv[++i], &w) != 0) {
                print_error("invalid width", EINVAL);
                return 1;
            }
            width = (uint32_t)w;
        }
    }

    uint8_t *buf = (uint8_t *)calloc(1, (size_t)len + 1);
    if (!buf) {
        print_error("calloc", ENOMEM);
        return 1;
    }
    int err = is_phys ? openkrw_phys_read(c, addr, buf, (size_t)len, width, flags)
                      : openkrw_kread(c, addr, buf, (size_t)len, flags);
    if (err != 0) {
        free(buf);
        print_error(is_phys ? "phys_read" : "kread", err);
        return 1;
    }

    if (g_json) {
        printf("{\"ok\":true,\"address\":\"0x%016" PRIx64 "\",\"length\":%" PRIu64 ",\"hex\":\"", addr, len);
        print_hex_bytes(buf, (size_t)len);
        printf("\"");
        if (fmt == FMT_U32 && len >= 4) {
            uint32_t v = 0;
            memcpy(&v, buf, sizeof(v));
            printf(",\"u32\":\"0x%08x\"", v);
        } else if (fmt == FMT_U64 && len >= 8) {
            uint64_t v = 0;
            memcpy(&v, buf, sizeof(v));
            printf(",\"u64\":\"0x%016" PRIx64 "\"", v);
        } else if (fmt == FMT_CSTR) {
            buf[len] = '\0';
            printf(",\"cstr\":");
            openkrw_print_json_string(stdout, (const char *)buf);
        }
        printf("}\n");
    } else if (fmt == FMT_RAW) {
        fwrite(buf, 1, (size_t)len, stdout);
    } else if (fmt == FMT_HEX) {
        print_hex_bytes(buf, (size_t)len);
        putchar('\n');
    } else if (fmt == FMT_U32 && len >= 4) {
        uint32_t v = 0;
        memcpy(&v, buf, sizeof(v));
        printf("0x%08x\n", v);
    } else if (fmt == FMT_U64 && len >= 8) {
        uint64_t v = 0;
        memcpy(&v, buf, sizeof(v));
        printf("0x%016" PRIx64 "\n", v);
    } else if (fmt == FMT_CSTR) {
        buf[len] = '\0';
        printf("%s\n", (const char *)buf);
    } else {
        print_hexdump(addr, buf, (size_t)len);
    }

    free(buf);
    return 0;
}

static int cmd_write_common(openkrw_client_t *c, int is_phys, int argc, char **argv) {
    if (argc < 2) {
        print_usage();
        return 1;
    }
    uint64_t addr = 0;
    if (openkrw_parse_u64(argv[0], &addr) != 0) {
        print_error("invalid address", EINVAL);
        return 1;
    }
    uint8_t data[4096];
    size_t data_len = 0;
    uint32_t flags = 0;
    uint32_t width = 0;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--u32") == 0 && i + 1 < argc) {
            uint64_t v = 0;
            if (openkrw_parse_u64(argv[++i], &v) != 0) { print_error("invalid u32", EINVAL); return 1; }
            uint32_t v32 = (uint32_t)v;
            memcpy(data, &v32, sizeof(v32));
            data_len = sizeof(v32);
        } else if (strcmp(argv[i], "--u64") == 0 && i + 1 < argc) {
            uint64_t v = 0;
            if (openkrw_parse_u64(argv[++i], &v) != 0) { print_error("invalid u64", EINVAL); return 1; }
            memcpy(data, &v, sizeof(v));
            data_len = sizeof(v);
        } else if (strcmp(argv[i], "--mmio") == 0) {
            flags |= OPENKRW_FLAG_ALLOW_MMIO;
        } else if (strcmp(argv[i], "--icache") == 0) {
            flags |= OPENKRW_FLAG_ICACHE_FLUSH;
        } else if (strcmp(argv[i], "--phys-rw") == 0) {
            flags |= OPENKRW_FLAG_FORCE_PHYS_RW;
        } else if (strcmp(argv[i], "--width") == 0 && i + 1 < argc) {
            uint64_t w = 0;
            if (openkrw_parse_u64(argv[++i], &w) != 0) { print_error("invalid width", EINVAL); return 1; }
            width = (uint32_t)w;
        } else if (argv[i][0] != '-' && data_len == 0) {
            int n = openkrw_parse_hex(argv[i], data, sizeof(data));
            if (n <= 0) { print_error("invalid hex bytes", EINVAL); return 1; }
            data_len = (size_t)n;
        }
    }

    if (data_len == 0) {
        print_error("no data specified", EINVAL);
        return 1;
    }

    int err = is_phys ? openkrw_phys_write(c, addr, data, data_len, width, flags)
                      : openkrw_kwrite(c, addr, data, data_len, flags);
    if (err != 0) {
        print_error(is_phys ? "phys_write" : "kwrite", err);
        return 1;
    }

    if (g_json) {
        printf("{\"ok\":true,\"address\":\"0x%016" PRIx64 "\",\"written\":%zu}\n", addr, data_len);
    } else {
        printf("Wrote %zu bytes to 0x%016" PRIx64 "\n", data_len, addr);
    }
    return 0;
}

static int cmd_vtop(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    uint64_t va = 0;
    if (openkrw_parse_u64(argv[0], &va) != 0) { print_error("invalid va", EINVAL); return 1; }
    int write_chk = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--write") == 0) write_chk = 1;
    }
    uint64_t pa = 0, par = 0;
    int fault = 0;
    int err = openkrw_kvtophys(c, va, write_chk, &pa, &par, &fault);
    if (err != 0) { print_error("kvtophys", err); return 1; }
    uint8_t attr = (uint8_t)((par >> 56) & 0xFFU);
    int is_dev = ((attr & 0xF0U) == 0U);

    if (g_json) {
        printf("{\"ok\":true,\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"par_el1\":\"0x%016" PRIx64 "\","
               "\"fault\":%s,\"attr\":\"0x%02x\",\"device\":%s}\n",
               va, pa, par, fault ? "true" : "false", attr, is_dev ? "true" : "false");
    } else {
        if (fault) printf("FAULT (PAR_EL1=0x%016" PRIx64 ")\n", par);
        else printf("VA 0x%016" PRIx64 " -> PA 0x%016" PRIx64 " (PAR_EL1=0x%016" PRIx64 ", attr=0x%02x%s)\n",
                    va, pa, par, attr, is_dev ? " DEVICE" : " NORMAL");
    }
    return fault ? 2 : 0;
}

static int cmd_ptwalk(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    uint64_t va = 0;
    if (openkrw_parse_u64(argv[0], &va) != 0) { print_error("invalid va", EINVAL); return 1; }
    openkrw_ptwalk_t w;
    int err = openkrw_walk_pt(c, va, &w);
    if (err != 0) { print_error("walk_pt", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"valid\":%s,\"status\":%u,"
               "\"leaf_level\":%u,\"is_block\":%s,\"granule_size\":%u,\"ttbr\":\"0x%016" PRIx64 "\","
               "\"ap\":%u,\"sh\":%u,\"attr_index\":%u,\"mair_attr\":\"0x%02x\",\"pxn\":%u,\"uxn\":%u,"
               "\"tte\":[\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\"],"
               "\"tte_pa\":[\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\",\"0x%016" PRIx64 "\"]}\n",
               w.va, w.pa, w.valid ? "true" : "false", w.status,
               w.leaf_level, w.is_block ? "true" : "false", w.granule_size, w.ttbr,
               w.ap, w.sh, w.attr_index, w.mair_attr, w.pxn, w.uxn,
               w.tte[0], w.tte[1], w.tte[2], w.tte[3],
               w.tte_pa[0], w.tte_pa[1], w.tte_pa[2], w.tte_pa[3]);
    } else {
        printf("VA:     0x%016" PRIx64 "\n", w.va);
        printf("Valid:  %s (status=%u, granule=%u, leaf=L%u%s)\n",
               w.valid ? "yes" : "no", w.status, w.granule_size, w.leaf_level, w.is_block ? " block" : "");
        if (w.valid) {
            printf("PA:     0x%016" PRIx64 "\n", w.pa);
            printf("Attrs:  AP=%u SH=%u AttrIdx=%u MAIR=0x%02x PXN=%u UXN=%u\n",
                   w.ap, w.sh, w.attr_index, w.mair_attr, w.pxn, w.uxn);
        }
        for (int i = 0; i < 4; i++) {
            if (w.tte_pa[i] != 0) {
                printf("  L%d @ PA 0x%016" PRIx64 " = 0x%016" PRIx64 "\n", i, w.tte_pa[i], w.tte[i]);
            }
        }
    }
    return w.valid ? 0 : 2;
}

static int cmd_scan(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 3) { print_usage(); return 1; }
    openkrw_scan_req_t req;
    memset(&req, 0, sizeof(req));
    if (openkrw_parse_u64(argv[0], &req.start_va) != 0 || openkrw_parse_u64(argv[1], &req.length) != 0) {
        print_error("invalid start_va or length", EINVAL);
        return 1;
    }
    req.max_hits = 256;
    int has_pattern = 0;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--bytes") == 0 && i + 1 < argc) {
            int n = openkrw_parse_hex(argv[++i], req.pattern, OPENKRW_MAX_SCAN_PATTERN);
            if (n <= 0) { print_error("invalid --bytes hex", EINVAL); return 1; }
            req.mode = OPENKRW_SCAN_BYTES;
            req.pattern_len = (uint32_t)n;
            has_pattern = 1;
        } else if (strcmp(argv[i], "--mask") == 0 && i + 1 < argc) {
            int n = openkrw_parse_hex(argv[++i], req.mask, OPENKRW_MAX_SCAN_PATTERN);
            if (n <= 0) { print_error("invalid --mask hex", EINVAL); return 1; }
        } else if (strcmp(argv[i], "--u32") == 0 && i + 1 < argc) {
            uint64_t v = 0;
            if (openkrw_parse_u64(argv[++i], &v) != 0) { print_error("invalid --u32", EINVAL); return 1; }
            uint32_t v32 = (uint32_t)v;
            memcpy(req.pattern, &v32, 4);
            req.mode = OPENKRW_SCAN_U32;
            req.pattern_len = 4;
            has_pattern = 1;
        } else if (strcmp(argv[i], "--u64") == 0 && i + 1 < argc) {
            uint64_t v = 0;
            if (openkrw_parse_u64(argv[++i], &v) != 0) { print_error("invalid --u64", EINVAL); return 1; }
            memcpy(req.pattern, &v, 8);
            req.mode = OPENKRW_SCAN_U64;
            req.pattern_len = 8;
            has_pattern = 1;
        } else if (strcmp(argv[i], "--pac-ptr") == 0 && i + 1 < argc) {
            uint64_t v = 0;
            if (openkrw_parse_u64(argv[++i], &v) != 0) { print_error("invalid --pac-ptr", EINVAL); return 1; }
            memcpy(req.pattern, &v, 8);
            req.mode = OPENKRW_SCAN_PAC_PTR;
            req.pattern_len = 8;
            has_pattern = 1;
        } else if (strcmp(argv[i], "--align") == 0 && i + 1 < argc) {
            uint64_t a = 0;
            if (openkrw_parse_u64(argv[++i], &a) != 0) { print_error("invalid --align", EINVAL); return 1; }
            req.alignment = (uint32_t)a;
        } else if (strcmp(argv[i], "--max") == 0 && i + 1 < argc) {
            uint64_t m = 0;
            if (openkrw_parse_u64(argv[++i], &m) != 0 || m == 0 || m > 4096) { print_error("invalid --max", EINVAL); return 1; }
            req.max_hits = (uint32_t)m;
        } else if (strcmp(argv[i], "--mmio") == 0) {
            req.flags |= OPENKRW_FLAG_ALLOW_MMIO;
        }
    }

    if (!has_pattern) {
        print_error("missing scan pattern", EINVAL);
        return 1;
    }

    openkrw_scan_hit_t *hits = (openkrw_scan_hit_t *)calloc(req.max_hits, sizeof(*hits));
    if (!hits) { print_error("calloc", ENOMEM); return 1; }

    uint32_t hit_cnt = 0;
    uint64_t bytes_scanned = 0, pages_skipped = 0;
    int err = openkrw_scan(c, &req, hits, req.max_hits, &hit_cnt, &bytes_scanned, &pages_skipped);
    if (err != 0) {
        free(hits);
        print_error("scan", err);
        return 1;
    }

    if (g_json) {
        printf("{\"ok\":true,\"hit_count\":%u,\"bytes_scanned\":%" PRIu64 ",\"pages_skipped\":%" PRIu64 ",\"hits\":[",
               hit_cnt, bytes_scanned, pages_skipped);
        for (uint32_t i = 0; i < hit_cnt; i++) {
            if (i > 0) putchar(',');
            printf("{\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"value\":\"0x%016" PRIx64 "\"}",
                   hits[i].va, hits[i].pa, hits[i].value);
        }
        printf("]}\n");
    } else {
        printf("Found %u hits (scanned %" PRIu64 " bytes, skipped %" PRIu64 " pages)\n",
               hit_cnt, bytes_scanned, pages_skipped);
        for (uint32_t i = 0; i < hit_cnt; i++) {
            printf("  [%u] VA=0x%016" PRIx64 " PA=0x%016" PRIx64 " val=0x%016" PRIx64 "\n",
                   i, hits[i].va, hits[i].pa, hits[i].value);
        }
    }
    free(hits);
    return 0;
}

static int cmd_walk_or_deref(openkrw_client_t *c, int is_deref, int argc, char **argv) {
    if (argc < 2) { print_usage(); return 1; }
    openkrw_walk_req_t req;
    memset(&req, 0, sizeof(req));
    if (openkrw_parse_u64(argv[0], &req.start_va) != 0) {
        print_error("invalid start_va", EINVAL);
        return 1;
    }
    req.mode = is_deref ? OPENKRW_WALK_CHAIN : OPENKRW_WALK_LIST;
    req.max_nodes = is_deref ? 1U : 64U;
    req.flags = OPENKRW_WALK_STOP_ON_ZERO;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--next") == 0 && i + 1 < argc) {
            uint64_t off = 0;
            if (openkrw_parse_u64(argv[++i], &off) != 0) { print_error("invalid --next", EINVAL); return 1; }
            req.next_offset = (uint32_t)off;
        } else if (strcmp(argv[i], "--max") == 0 && i + 1 < argc) {
            uint64_t m = 0;
            if (openkrw_parse_u64(argv[++i], &m) != 0 || m == 0 || m > 512) { print_error("invalid --max", EINVAL); return 1; }
            req.max_nodes = (uint32_t)m;
        } else if (strcmp(argv[i], "--strip-pac") == 0) {
            req.flags |= OPENKRW_WALK_STRIP_NEXT_PAC;
        } else if (strcmp(argv[i], "--mmio") == 0) {
            req.flags |= OPENKRW_WALK_ALLOW_MMIO;
        } else if (strcmp(argv[i], "--field") == 0 && i + 1 < argc) {
            if (req.field_count >= OPENKRW_MAX_WALK_FIELDS) { print_error("too many fields", EINVAL); return 1; }
            if (parse_field_spec(argv[++i], &req.fields[req.field_count]) != 0) {
                print_error("invalid --field spec (expected off:size[:strip|deref])", EINVAL);
                return 1;
            }
            req.field_count++;
        } else if (is_deref && argv[i][0] != '-') {
            if (req.chain_depth >= OPENKRW_MAX_CHAIN_DEPTH) { print_error("chain depth > 8", EINVAL); return 1; }
            if (openkrw_parse_i32(argv[i], &req.chain_offsets[req.chain_depth]) != 0) {
                print_error("invalid chain offset", EINVAL);
                return 1;
            }
            req.chain_depth++;
        }
    }

    openkrw_walk_node_t *nodes = (openkrw_walk_node_t *)calloc(req.max_nodes, sizeof(*nodes));
    if (!nodes) { print_error("calloc", ENOMEM); return 1; }

    uint32_t count = 0, stop_reason = 0;
    uint64_t final_va = 0;
    int err = openkrw_walk_chain(c, &req, nodes, req.max_nodes, &count, &stop_reason, &final_va);
    if (err != 0) {
        free(nodes);
        print_error("walk_chain", err);
        return 1;
    }

    if (g_json) {
        printf("{\"ok\":true,\"node_count\":%u,\"stop_reason\":%u,\"final_va\":\"0x%016" PRIx64 "\",\"nodes\":[",
               count, stop_reason, final_va);
        for (uint32_t i = 0; i < count; i++) {
            if (i > 0) putchar(',');
            printf("{\"va\":\"0x%016" PRIx64 "\",\"next\":\"0x%016" PRIx64 "\",\"status\":%u,\"fields\":[",
                   nodes[i].node_va, nodes[i].next_va, nodes[i].status);
            for (uint32_t f = 0; f < nodes[i].field_count; f++) {
                if (f > 0) putchar(',');
                printf("\"0x%" PRIx64 "\"", nodes[i].values[f]);
            }
            printf("]}");
        }
        printf("]}\n");
    } else {
        printf("Nodes: %u (stop_reason=%u, final_va=0x%016" PRIx64 ")\n", count, stop_reason, final_va);
        for (uint32_t i = 0; i < count; i++) {
            printf("  [%u] VA=0x%016" PRIx64 " next=0x%016" PRIx64 " status=%u",
                   i, nodes[i].node_va, nodes[i].next_va, nodes[i].status);
            for (uint32_t f = 0; f < nodes[i].field_count; f++) {
                printf(" f%u=0x%" PRIx64, f, nodes[i].values[f]);
            }
            putchar('\n');
        }
    }
    free(nodes);
    return 0;
}

static int cmd_pac(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 2) { print_usage(); return 1; }
    openkrw_pac_op_t op;
    if (openkrw_pac_op_from_name(argv[0], &op) != 0) {
        print_error("unknown pac op", EINVAL);
        return 1;
    }
    uint64_t ptr = 0, ctx = 0;
    if (openkrw_parse_u64(argv[1], &ptr) != 0) { print_error("invalid ptr", EINVAL); return 1; }
    if (argc >= 3 && openkrw_parse_u64(argv[2], &ctx) != 0) { print_error("invalid context", EINVAL); return 1; }

    uint64_t res = 0;
    int verified = 0;
    int err = openkrw_pac_op(c, op, ptr, ctx, &res, &verified);
    if (err != 0) { print_error("pac_op", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"op\":\"%s\",\"input\":\"0x%016" PRIx64 "\",\"context\":\"0x%016" PRIx64 "\","
               "\"result\":\"0x%016" PRIx64 "\",\"verified\":%s}\n",
               openkrw_pac_op_name(op), ptr, ctx, res, verified ? "true" : "false");
    } else {
        if (op >= OPENKRW_PAC_VERIFY_IA) {
            printf("result=0x%016" PRIx64 " verified=%s\n", res, verified ? "true" : "false");
        } else {
            printf("0x%016" PRIx64 "\n", res);
        }
    }
    return 0;
}

static int cmd_sysreg(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    if (strcasecmp(argv[0], "all") == 0) {
        if (g_json) printf("{\"ok\":true,\"sysregs\":{");
        for (uint32_t i = 0; i < OPENKRW_SYSREG_COUNT; i++) {
            uint64_t v = 0;
            int err = openkrw_read_sysreg(c, (openkrw_sysreg_id_t)i, &v);
            const char *name = openkrw_sysreg_name((openkrw_sysreg_id_t)i);
            if (g_json) {
                if (i > 0) putchar(',');
                if (err == 0) printf("\"%s\":\"0x%016" PRIx64 "\"", name, v);
                else printf("\"%s\":null", name);
            } else {
                if (err == 0) printf("%-18s 0x%016" PRIx64 "\n", name, v);
                else printf("%-18s <error %d>\n", name, err);
            }
        }
        if (g_json) printf("}}\n");
        return 0;
    }

    openkrw_sysreg_id_t id;
    if (openkrw_sysreg_from_name(argv[0], &id) != 0) {
        print_error("unknown sysreg name", EINVAL);
        return 1;
    }
    uint64_t val = 0;
    int err = openkrw_read_sysreg(c, id, &val);
    if (err != 0) { print_error("read_sysreg", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"name\":\"%s\",\"value\":\"0x%016" PRIx64 "\"}\n", openkrw_sysreg_name(id), val);
    } else {
        printf("%s = 0x%016" PRIx64 "\n", openkrw_sysreg_name(id), val);
    }
    return 0;
}

static int cmd_kalloc(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    uint64_t size = 0;
    if (openkrw_parse_u64(argv[0], &size) != 0 || size == 0) { print_error("invalid size", EINVAL); return 1; }
    uint32_t flags = OPENKRW_ALLOC_ZERO;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--contiguous") == 0) flags |= OPENKRW_ALLOC_CONTIGUOUS;
        else if (strcmp(argv[i], "--persistent") == 0) flags |= OPENKRW_ALLOC_PERSISTENT;
    }
    openkrw_alloc_info_t info;
    int err = openkrw_kalloc(c, (size_t)size, flags, &info);
    if (err != 0) { print_error("kalloc", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"kva\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"size\":%" PRIu64 ",\"handle\":%u,\"flags\":%u}\n",
               info.kva, info.pa, info.size, info.handle, info.flags);
    } else {
        printf("KVA=0x%016" PRIx64 " PA=0x%016" PRIx64 " size=%" PRIu64 " handle=%u\n",
               info.kva, info.pa, info.size, info.handle);
    }
    return 0;
}

static int cmd_kfree(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    uint64_t val = 0;
    int by_handle = 0;
    if (strcmp(argv[0], "--handle") == 0 && argc >= 2) {
        by_handle = 1;
        if (openkrw_parse_u64(argv[1], &val) != 0) { print_error("invalid handle", EINVAL); return 1; }
    } else {
        if (openkrw_parse_u64(argv[0], &val) != 0) { print_error("invalid kva", EINVAL); return 1; }
    }
    int err = openkrw_kfree(c, val, by_handle);
    if (err != 0) { print_error("kfree", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"freed\":\"0x%" PRIx64 "\",\"by_handle\":%s}\n", val, by_handle ? "true" : "false");
    } else {
        printf("Freed %s 0x%" PRIx64 "\n", by_handle ? "handle" : "KVA", val);
    }
    return 0;
}

static int cmd_kcall(openkrw_client_t *c, int argc, char **argv) {
    if (argc < 1) { print_usage(); return 1; }
    openkrw_kcall_args_t ka;
    memset(&ka, 0, sizeof(ka));
    if (openkrw_parse_u64(argv[0], &ka.fn_va) != 0) { print_error("invalid fn_va", EINVAL); return 1; }

    size_t narg = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--pac") == 0 && i + 1 < argc) {
            const char *m = argv[++i];
            if (strcasecmp(m, "blr") == 0) ka.pac_mode = OPENKRW_KCALL_BLR;
            else if (strcasecmp(m, "blraa") == 0) ka.pac_mode = OPENKRW_KCALL_BLRAA;
            else if (strcasecmp(m, "blrab") == 0) ka.pac_mode = OPENKRW_KCALL_BLRAB;
            else { print_error("invalid --pac mode", EINVAL); return 1; }
        } else if (strcmp(argv[i], "--context") == 0 && i + 1 < argc) {
            if (openkrw_parse_u64(argv[++i], &ka.pac_context) != 0) { print_error("invalid --context", EINVAL); return 1; }
        } else if (narg < OPENKRW_MAX_KCALL_ARGS) {
            if (openkrw_parse_u64(argv[i], &ka.args[narg++]) != 0) { print_error("invalid kcall arg", EINVAL); return 1; }
        }
    }

    uint64_t x0 = 0, x1 = 0;
    int err = openkrw_kcall(c, &ka, &x0, &x1);
    if (err != 0) { print_error("kcall", err); return 1; }

    if (g_json) {
        printf("{\"ok\":true,\"fn\":\"0x%016" PRIx64 "\",\"ret_x0\":\"0x%016" PRIx64 "\",\"ret_x1\":\"0x%016" PRIx64 "\"}\n",
               ka.fn_va, x0, x1);
    } else {
        printf("ret_x0=0x%016" PRIx64 " ret_x1=0x%016" PRIx64 "\n", x0, x1);
    }
    return 0;
}

static int cmd_batch(openkrw_client_t *c) {
    char line[8192];
    while (fgets(line, sizeof(line), stdin) != NULL) {
        char *p = line;
        while (*p && isspace((unsigned char)*p)) p++;
        if (*p == '\0') continue;

        char op_name[32] = { 0 };
        if (openkrw_json_get_string(p, "op", op_name, sizeof(op_name)) != 0) {
            printf("{\"ok\":false,\"error\":\"missing op\"}\n");
            fflush(stdout);
            continue;
        }

        if (strcasecmp(op_name, "kread") == 0 || strcasecmp(op_name, "pread") == 0) {
            int is_phys = (strcasecmp(op_name, "pread") == 0);
            uint64_t addr = 0, size = 0, width = 0;
            int mmio = 0;
            openkrw_json_get_bool(p, "mmio", &mmio);
            openkrw_json_get_u64(p, "width", &width);
            if (openkrw_json_get_u64(p, "addr", &addr) != 0 || openkrw_json_get_u64(p, "size", &size) != 0 || size > 65536) {
                printf("{\"ok\":false,\"op\":\"%s\",\"error\":\"invalid addr/size\"}\n", op_name);
            } else {
                uint8_t *buf = (uint8_t *)malloc((size_t)size ? (size_t)size : 1);
                int err = buf ? (is_phys ? openkrw_phys_read(c, addr, buf, (size_t)size, (uint32_t)width, mmio ? OPENKRW_FLAG_ALLOW_MMIO : 0U)
                                         : openkrw_kread(c, addr, buf, (size_t)size, mmio ? OPENKRW_FLAG_ALLOW_MMIO : 0U))
                              : ENOMEM;
                if (err != 0) {
                    printf("{\"ok\":false,\"op\":\"%s\",\"errno\":%d}\n", op_name, err);
                } else {
                    printf("{\"ok\":true,\"op\":\"%s\",\"addr\":\"0x%016" PRIx64 "\",\"hex\":\"", op_name, addr);
                    print_hex_bytes(buf, (size_t)size);
                    printf("\"}\n");
                }
                free(buf);
            }
        } else if (strcasecmp(op_name, "kwrite") == 0 || strcasecmp(op_name, "pwrite") == 0) {
            int is_phys = (strcasecmp(op_name, "pwrite") == 0);
            uint64_t addr = 0, width = 0;
            int mmio = 0, icache = 0, phys_rw = 0;
            char hex[4096] = { 0 };
            uint8_t bytes[2048];
            openkrw_json_get_bool(p, "mmio", &mmio);
            openkrw_json_get_bool(p, "icache", &icache);
            openkrw_json_get_bool(p, "phys_rw", &phys_rw);
            openkrw_json_get_u64(p, "width", &width);
            int n = (openkrw_json_get_u64(p, "addr", &addr) == 0 &&
                     openkrw_json_get_string(p, "hex", hex, sizeof(hex)) == 0)
                    ? openkrw_parse_hex(hex, bytes, sizeof(bytes)) : -1;
            if (n <= 0) {
                printf("{\"ok\":false,\"op\":\"%s\",\"error\":\"invalid addr/hex\"}\n", op_name);
            } else {
                uint32_t flags = (mmio ? OPENKRW_FLAG_ALLOW_MMIO : 0U) |
                                 (icache ? OPENKRW_FLAG_ICACHE_FLUSH : 0U) |
                                 (phys_rw ? OPENKRW_FLAG_FORCE_PHYS_RW : 0U);
                int err = is_phys ? openkrw_phys_write(c, addr, bytes, (size_t)n, (uint32_t)width, flags)
                                  : openkrw_kwrite(c, addr, bytes, (size_t)n, flags);
                if (err != 0) printf("{\"ok\":false,\"op\":\"%s\",\"errno\":%d}\n", op_name, err);
                else printf("{\"ok\":true,\"op\":\"%s\",\"addr\":\"0x%016" PRIx64 "\",\"written\":%d}\n", op_name, addr, n);
            }
        } else if (strcasecmp(op_name, "vtop") == 0) {
            uint64_t addr = 0, pa = 0, par = 0;
            int wchk = 0, fault = 0;
            openkrw_json_get_bool(p, "write", &wchk);
            if (openkrw_json_get_u64(p, "addr", &addr) != 0) {
                printf("{\"ok\":false,\"op\":\"vtop\",\"error\":\"missing addr\"}\n");
            } else {
                int err = openkrw_kvtophys(c, addr, wchk, &pa, &par, &fault);
                if (err != 0) printf("{\"ok\":false,\"op\":\"vtop\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"vtop\",\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"par_el1\":\"0x%016" PRIx64 "\",\"fault\":%s}\n",
                            addr, pa, par, fault ? "true" : "false");
            }
        } else if (strcasecmp(op_name, "ptwalk") == 0) {
            uint64_t addr = 0;
            openkrw_ptwalk_t w;
            if (openkrw_json_get_u64(p, "addr", &addr) != 0) {
                printf("{\"ok\":false,\"op\":\"ptwalk\",\"error\":\"missing addr\"}\n");
            } else {
                int err = openkrw_walk_pt(c, addr, &w);
                if (err != 0) printf("{\"ok\":false,\"op\":\"ptwalk\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"ptwalk\",\"va\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"valid\":%s,\"pxn\":%u,\"uxn\":%u,\"ap\":%u}\n",
                            w.va, w.pa, w.valid ? "true" : "false", w.pxn, w.uxn, w.ap);
            }
        } else if (strcasecmp(op_name, "pac") == 0) {
            char mode[32] = { 0 };
            uint64_t ptr = 0, ctx = 0, res = 0;
            int ver = 0;
            openkrw_pac_op_t pop;
            openkrw_json_get_u64(p, "context", &ctx);
            if (openkrw_json_get_string(p, "mode", mode, sizeof(mode)) != 0 ||
                openkrw_pac_op_from_name(mode, &pop) != 0 ||
                openkrw_json_get_u64(p, "ptr", &ptr) != 0) {
                printf("{\"ok\":false,\"op\":\"pac\",\"error\":\"invalid mode/ptr\"}\n");
            } else {
                int err = openkrw_pac_op(c, pop, ptr, ctx, &res, &ver);
                if (err != 0) printf("{\"ok\":false,\"op\":\"pac\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"pac\",\"result\":\"0x%016" PRIx64 "\",\"verified\":%s}\n", res, ver ? "true" : "false");
            }
        } else if (strcasecmp(op_name, "sysreg") == 0) {
            char name[64] = { 0 };
            openkrw_sysreg_id_t rid;
            uint64_t val = 0;
            if (openkrw_json_get_string(p, "name", name, sizeof(name)) != 0 ||
                openkrw_sysreg_from_name(name, &rid) != 0) {
                printf("{\"ok\":false,\"op\":\"sysreg\",\"error\":\"invalid sysreg\"}\n");
            } else {
                int err = openkrw_read_sysreg(c, rid, &val);
                if (err != 0) printf("{\"ok\":false,\"op\":\"sysreg\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"sysreg\",\"name\":\"%s\",\"value\":\"0x%016" PRIx64 "\"}\n",
                            openkrw_sysreg_name(rid), val);
            }
        } else if (strcasecmp(op_name, "kalloc") == 0) {
            uint64_t sz = 0;
            int contig = 0, persist = 0;
            openkrw_json_get_bool(p, "contiguous", &contig);
            openkrw_json_get_bool(p, "persistent", &persist);
            if (openkrw_json_get_u64(p, "size", &sz) != 0 || sz == 0) {
                printf("{\"ok\":false,\"op\":\"kalloc\",\"error\":\"invalid size\"}\n");
            } else {
                openkrw_alloc_info_t info;
                uint32_t flags = OPENKRW_ALLOC_ZERO | (contig ? OPENKRW_ALLOC_CONTIGUOUS : 0U) | (persist ? OPENKRW_ALLOC_PERSISTENT : 0U);
                int err = openkrw_kalloc(c, (size_t)sz, flags, &info);
                if (err != 0) printf("{\"ok\":false,\"op\":\"kalloc\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"kalloc\",\"kva\":\"0x%016" PRIx64 "\",\"pa\":\"0x%016" PRIx64 "\",\"handle\":%u}\n",
                            info.kva, info.pa, info.handle);
            }
        } else if (strcasecmp(op_name, "kfree") == 0) {
            uint64_t target = 0;
            int by_handle = 0;
            if (openkrw_json_get_u64(p, "handle", &target) == 0) {
                by_handle = 1;
            } else if (openkrw_json_get_u64(p, "kva", &target) != 0) {
                printf("{\"ok\":false,\"op\":\"kfree\",\"error\":\"missing kva/handle\"}\n");
                fflush(stdout);
                continue;
            }
            int err = openkrw_kfree(c, target, by_handle);
            if (err != 0) printf("{\"ok\":false,\"op\":\"kfree\",\"errno\":%d}\n", err);
            else printf("{\"ok\":true,\"op\":\"kfree\"}\n");
        } else if (strcasecmp(op_name, "kcall") == 0) {
            openkrw_kcall_args_t ka;
            memset(&ka, 0, sizeof(ka));
            char pac_str[16] = { 0 };
            size_t nargs = 0;
            openkrw_json_get_u64_array(p, "args", ka.args, OPENKRW_MAX_KCALL_ARGS, &nargs);
            openkrw_json_get_u64(p, "context", &ka.pac_context);
            if (openkrw_json_get_string(p, "pac", pac_str, sizeof(pac_str)) == 0) {
                if (strcasecmp(pac_str, "blraa") == 0) ka.pac_mode = OPENKRW_KCALL_BLRAA;
                else if (strcasecmp(pac_str, "blrab") == 0) ka.pac_mode = OPENKRW_KCALL_BLRAB;
            }
            if (openkrw_json_get_u64(p, "fn", &ka.fn_va) != 0) {
                printf("{\"ok\":false,\"op\":\"kcall\",\"error\":\"missing fn\"}\n");
            } else {
                uint64_t x0 = 0, x1 = 0;
                int err = openkrw_kcall(c, &ka, &x0, &x1);
                if (err != 0) printf("{\"ok\":false,\"op\":\"kcall\",\"errno\":%d}\n", err);
                else printf("{\"ok\":true,\"op\":\"kcall\",\"ret_x0\":\"0x%016" PRIx64 "\",\"ret_x1\":\"0x%016" PRIx64 "\"}\n", x0, x1);
            }
        } else {
            printf("{\"ok\":false,\"error\":\"unknown op\"}\n");
        }
        fflush(stdout);
    }
    return 0;
}

int main(int argc, char **argv) {
    /* Accept --json anywhere on the command line. */
    char *filtered[128];
    int fargc = 0;
    for (int i = 1; i < argc && fargc < 127; i++) {
        if (strcmp(argv[i], "--json") == 0) {
            g_json = 1;
        } else {
            filtered[fargc++] = argv[i];
        }
    }

    if (fargc < 1 || strcmp(filtered[0], "-h") == 0 || strcmp(filtered[0], "--help") == 0) {
        print_usage();
        return (fargc < 1) ? 1 : 0;
    }

    openkrw_client_t *client = NULL;
    int err = openkrw_open(&client);
    if (err != 0) {
        print_error("failed to open OpenKRWService", err);
        return 1;
    }

    const char *cmd = filtered[0];
    int sub_argc = fargc - 1;
    char **sub_argv = filtered + 1;
    int rc = 1;

    if (strcmp(cmd, "info") == 0) rc = cmd_info(client);
    else if (strcmp(cmd, "kexts") == 0) rc = cmd_kexts(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "read") == 0) rc = cmd_read_common(client, 0, sub_argc, sub_argv);
    else if (strcmp(cmd, "write") == 0) rc = cmd_write_common(client, 0, sub_argc, sub_argv);
    else if (strcmp(cmd, "pread") == 0) rc = cmd_read_common(client, 1, sub_argc, sub_argv);
    else if (strcmp(cmd, "pwrite") == 0) rc = cmd_write_common(client, 1, sub_argc, sub_argv);
    else if (strcmp(cmd, "vtop") == 0) rc = cmd_vtop(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "ptwalk") == 0) rc = cmd_ptwalk(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "scan") == 0) rc = cmd_scan(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "walk") == 0) rc = cmd_walk_or_deref(client, 0, sub_argc, sub_argv);
    else if (strcmp(cmd, "deref") == 0) rc = cmd_walk_or_deref(client, 1, sub_argc, sub_argv);
    else if (strcmp(cmd, "pac") == 0) rc = cmd_pac(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "sysreg") == 0) rc = cmd_sysreg(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "kalloc") == 0) rc = cmd_kalloc(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "kfree") == 0) rc = cmd_kfree(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "kcall") == 0) rc = cmd_kcall(client, sub_argc, sub_argv);
    else if (strcmp(cmd, "batch") == 0) rc = cmd_batch(client);
    else {
        print_error("unknown command", EINVAL);
        print_usage();
        rc = 1;
    }

    openkrw_close(client);
    return rc;
}

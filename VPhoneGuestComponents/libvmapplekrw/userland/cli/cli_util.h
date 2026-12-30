/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_CLI_UTIL_H
#define VMAPPLEKRW_CLI_UTIL_H

#include <errno.h>
#include <mach-o/loader.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static inline int vmapplekrw_parse_u64(const char *s, uint64_t *out) {
    if (!s || !*s || !out) {
        return -1;
    }
    while (*s == ' ' || *s == '\t') s++;
    if (*s == '-') {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    unsigned long long v = strtoull(s, &end, 0);
    if (errno != 0 || end == s || *end != '\0') {
        return -1;
    }
    *out = (uint64_t)v;
    return 0;
}

static inline void vmapplekrw_print_json_string(FILE *fp, const char *s) {
    fputc('"', fp);
    for (const unsigned char *p = (const unsigned char *)s; p && *p; p++) {
        switch (*p) {
            case '"':  fputs("\\\"", fp); break;
            case '\\': fputs("\\\\", fp); break;
            case '\b': fputs("\\b", fp); break;
            case '\f': fputs("\\f", fp); break;
            case '\n': fputs("\\n", fp); break;
            case '\r': fputs("\\r", fp); break;
            case '\t': fputs("\\t", fp); break;
            default:
                if (*p < 0x20U) {
                    fprintf(fp, "\\u%04x", *p);
                } else {
                    fputc(*p, fp);
                }
                break;
        }
    }
    fputc('"', fp);
}

static inline void vmapplekrw_format_uuid(const uint8_t uuid[16], char out[37]) {
    snprintf(out, 37,
        "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
        uuid[0], uuid[1], uuid[2], uuid[3],
        uuid[4], uuid[5],
        uuid[6], uuid[7],
        uuid[8], uuid[9],
        uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]);
}

typedef struct vmapplekrw_kext_entry {
    char     bundle_id[128];
    uint64_t vmaddr; /* as in the load command */
} vmapplekrw_kext_entry_t;

/*
 * What to add to an address in the load commands to get the one in memory. A running
 * kernel may have rewritten its header with the addresses it was moved to, and its
 * own __TEXT tells: there it is 0, in an untouched header it is the slide.
 */
static inline uint64_t vmapplekrw_header_slide(const uint8_t *cmds, uint32_t ncmds, uint32_t size, uint64_t header_va, uint64_t slide) {
    uint32_t off = 0;
    for (uint32_t i = 0; i < ncmds && off + sizeof(struct load_command) <= size; i++) {
        const struct load_command *lc = (const struct load_command *)(const void *)(cmds + off);
        if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > size - off) {
            break;
        }
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
            if (strncmp(seg->segname, "__TEXT", 16) == 0) {
                return header_va - seg->vmaddr;
            }
        }
        off += lc->cmdsize;
    }
    return slide;
}

/* The next kext in the load commands from `*off` on. Returns 0 after the last. */
static inline int vmapplekrw_next_kext(const uint8_t *cmds, uint32_t size, uint32_t *off, vmapplekrw_kext_entry_t *out) {
    while (size - *off >= sizeof(struct load_command)) {
        const struct load_command *lc = (const struct load_command *)(const void *)(cmds + *off);
        if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > size - *off) {
            return 0;
        }
        *off += lc->cmdsize;
        if (lc->cmd != LC_FILESET_ENTRY || lc->cmdsize < sizeof(struct fileset_entry_command)) {
            continue;
        }
        const struct fileset_entry_command *entry = (const struct fileset_entry_command *)lc;
        if (entry->entry_id.offset >= lc->cmdsize) {
            continue;
        }
        size_t len = strnlen((const char *)lc + entry->entry_id.offset, lc->cmdsize - entry->entry_id.offset);
        if (len >= sizeof(out->bundle_id)) {
            len = sizeof(out->bundle_id) - 1;
        }
        memcpy(out->bundle_id, (const char *)lc + entry->entry_id.offset, len);
        out->bundle_id[len] = '\0';
        out->vmaddr = entry->vmaddr;
        return 1;
    }
    return 0;
}

#endif /* VMAPPLEKRW_CLI_UTIL_H */

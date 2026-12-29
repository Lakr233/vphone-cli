/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_CLI_UTIL_H
#define OPENKRW_CLI_UTIL_H

#include <ctype.h>
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static inline int openkrw_parse_u64(const char *s, uint64_t *out) {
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

static inline int openkrw_parse_i32(const char *s, int32_t *out) {
    if (!s || !*s || !out) {
        return -1;
    }
    char *end = NULL;
    errno = 0;
    long long v = strtoll(s, &end, 0);
    if (errno != 0 || end == s || *end != '\0' || v < INT32_MIN || v > INT32_MAX) {
        return -1;
    }
    *out = (int32_t)v;
    return 0;
}

static inline int openkrw_hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/* Parse hex string (optional 0x prefix, optional spaces) into bytes. Returns byte count or -1. */
static inline int openkrw_parse_hex(const char *hex, uint8_t *out, size_t max_out) {
    if (!hex || !out) {
        return -1;
    }
    if (hex[0] == '0' && (hex[1] == 'x' || hex[1] == 'X')) {
        hex += 2;
    }
    size_t n = 0;
    while (*hex) {
        while (*hex == ' ' || *hex == '\t' || *hex == ':') hex++;
        if (!*hex) break;
        int hi = openkrw_hex_nibble(hex[0]);
        int lo = (hex[1] != '\0') ? openkrw_hex_nibble(hex[1]) : -1;
        if (hi < 0 || lo < 0 || n >= max_out) {
            return -1;
        }
        out[n++] = (uint8_t)((hi << 4) | lo);
        hex += 2;
    }
    return (int)n;
}

static inline void openkrw_print_json_string(FILE *fp, const char *s) {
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

static inline void openkrw_format_uuid(const uint8_t uuid[16], char out[37]) {
    snprintf(out, 37,
        "%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
        uuid[0], uuid[1], uuid[2], uuid[3],
        uuid[4], uuid[5],
        uuid[6], uuid[7],
        uuid[8], uuid[9],
        uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]);
}

/*
 * Minimal zero-dependency flat JSON object helpers for JSONL batch input.
 */
static inline const char *openkrw_json_find_value(const char *json, const char *key) {
    if (!json || !key) return NULL;
    size_t klen = strlen(key);
    const char *p = json;
    while (*p) {
        if (*p == '"') {
            p++;
            const char *start = p;
            while (*p && *p != '"') {
                if (*p == '\\' && p[1]) p += 2;
                else p++;
            }
            size_t len = (size_t)(p - start);
            if (*p == '"') p++;
            const char *q = p;
            while (*q && isspace((unsigned char)*q)) q++;
            if (*q == ':') {
                q++;
                while (*q && isspace((unsigned char)*q)) q++;
                if (len == klen && memcmp(start, key, klen) == 0) {
                    return q;
                }
            }
            continue;
        }
        p++;
    }
    return NULL;
}

static inline int openkrw_json_get_string(const char *json, const char *key, char *out, size_t cap) {
    const char *v = openkrw_json_find_value(json, key);
    if (!v || *v != '"' || !out || cap == 0) return -1;
    v++;
    size_t n = 0;
    while (*v && *v != '"') {
        char c = *v++;
        if (c == '\\' && *v) {
            c = *v++;
            if (c == 'n') c = '\n';
            else if (c == 'r') c = '\r';
            else if (c == 't') c = '\t';
        }
        if (n + 1 >= cap) return -1;
        out[n++] = c;
    }
    if (*v != '"') return -1;
    out[n] = '\0';
    return 0;
}

static inline int openkrw_json_get_u64(const char *json, const char *key, uint64_t *out) {
    const char *v = openkrw_json_find_value(json, key);
    if (!v || !out) return -1;
    if (*v == '"') {
        char tmp[64];
        if (openkrw_json_get_string(json, key, tmp, sizeof(tmp)) != 0) return -1;
        return openkrw_parse_u64(tmp, out);
    }
    char *end = NULL;
    errno = 0;
    unsigned long long val = strtoull(v, &end, 0);
    if (errno != 0 || end == v) return -1;
    *out = (uint64_t)val;
    return 0;
}

static inline int openkrw_json_get_bool(const char *json, const char *key, int *out) {
    const char *v = openkrw_json_find_value(json, key);
    if (!v || !out) return -1;
    if (strncmp(v, "true", 4) == 0) {
        *out = 1;
        return 0;
    }
    if (strncmp(v, "false", 5) == 0) {
        *out = 0;
        return 0;
    }
    return -1;
}

static inline int openkrw_json_get_u64_array(const char *json, const char *key, uint64_t *out, size_t max_elems, size_t *out_count) {
    const char *v = openkrw_json_find_value(json, key);
    if (!v || *v != '[' || !out || !out_count) return -1;
    v++;
    size_t n = 0;
    while (*v) {
        while (*v && (isspace((unsigned char)*v) || *v == ',')) v++;
        if (*v == ']') {
            *out_count = n;
            return 0;
        }
        if (n >= max_elems) return -1;
        if (*v == '"') {
            v++;
            const char *s = v;
            while (*v && *v != '"') v++;
            if (*v != '"') return -1;
            char tmp[64];
            size_t slen = (size_t)(v - s);
            if (slen >= sizeof(tmp)) return -1;
            memcpy(tmp, s, slen);
            tmp[slen] = '\0';
            if (openkrw_parse_u64(tmp, &out[n]) != 0) return -1;
            v++;
        } else {
            char *end = NULL;
            errno = 0;
            unsigned long long val = strtoull(v, &end, 0);
            if (errno != 0 || end == v) return -1;
            out[n] = (uint64_t)val;
            v = end;
        }
        n++;
    }
    return -1;
}

/*
 * Parsed kext entry (from MH_FILESET LC_FILESET_ENTRY or __PRELINK_INFO XML).
 */
typedef struct openkrw_kext_entry {
    char     bundle_id[128];
    uint64_t vmaddr;
    uint64_t slid_va;
    uint64_t size;
} openkrw_kext_entry_t;

/*
 * Parse __PRELINK_INFO XML plist buffer for kext entries.
 */
static inline size_t openkrw_parse_prelink_xml(
    const char *xml,
    size_t xml_len,
    uint64_t slide,
    openkrw_kext_entry_t *out,
    size_t max_entries)
{
    if (!xml || xml_len == 0 || !out || max_entries == 0) {
        return 0;
    }
    size_t count = 0;
    const char *p = xml;
    const char *end = xml + xml_len;

    while (p < end && count < max_entries) {
        const char *dict = strstr(p, "<dict>");
        if (!dict || dict >= end) break;
        const char *dict_end = strstr(dict, "</dict>");
        if (!dict_end || dict_end > end) break;

        char bid[128] = { 0 };
        uint64_t load_addr = 0;
        uint64_t load_size = 0;

        const char *k_id = strstr(dict, "<key>CFBundleIdentifier</key>");
        if (k_id && k_id < dict_end) {
            const char *s = strstr(k_id, "<string>");
            const char *se = s ? strstr(s + 8, "</string>") : NULL;
            if (s && se && se < dict_end) {
                size_t l = (size_t)(se - (s + 8));
                if (l >= sizeof(bid)) l = sizeof(bid) - 1;
                memcpy(bid, s + 8, l);
                bid[l] = '\0';
            }
        }

        const char *k_addr = strstr(dict, "<key>_PrelinkExecutableLoadAddr</key>");
        if (k_addr && k_addr < dict_end) {
            const char *iv = strstr(k_addr, "<integer");
            const char *gt = iv ? strchr(iv, '>') : NULL;
            const char *ie = gt ? strstr(gt + 1, "</integer>") : NULL;
            if (gt && ie && ie < dict_end) {
                char num[64];
                size_t l = (size_t)(ie - (gt + 1));
                if (l < sizeof(num)) {
                    memcpy(num, gt + 1, l);
                    num[l] = '\0';
                    openkrw_parse_u64(num, &load_addr);
                }
            }
        }

        const char *k_sz = strstr(dict, "<key>_PrelinkExecutableSize</key>");
        if (k_sz && k_sz < dict_end) {
            const char *iv = strstr(k_sz, "<integer");
            const char *gt = iv ? strchr(iv, '>') : NULL;
            const char *ie = gt ? strstr(gt + 1, "</integer>") : NULL;
            if (gt && ie && ie < dict_end) {
                char num[64];
                size_t l = (size_t)(ie - (gt + 1));
                if (l < sizeof(num)) {
                    memcpy(num, gt + 1, l);
                    num[l] = '\0';
                    openkrw_parse_u64(num, &load_size);
                }
            }
        }

        if (bid[0] != '\0' && load_addr != 0ULL) {
            memcpy(out[count].bundle_id, bid, sizeof(out[count].bundle_id));
            out[count].vmaddr = load_addr;
            out[count].slid_va = load_addr + slide;
            out[count].size = load_size;
            count++;
        }

        p = dict_end + 7;
    }

    return count;
}

#endif /* OPENKRW_CLI_UTIL_H */

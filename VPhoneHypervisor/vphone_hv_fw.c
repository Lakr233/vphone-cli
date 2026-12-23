#define _DARWIN_C_SOURCE
#include "vphone_hv.h"

#include <compression.h>
#include <mach-o/loader.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct { uint8_t tag; size_t hdr_off, val_off, val_len, end_off; } der_tlv_t;

static bool parse_tlv(const uint8_t *b, size_t len, size_t off, der_tlv_t *out) {
    if (off + 2 > len) return false;
    out->tag = b[off];
    out->hdr_off = off;
    uint8_t l0 = b[off + 1];
    size_t hdr = 2, vlen = l0;
    if (l0 & 0x80u) {
        size_t nb = l0 & 0x7fu;
        if (nb == 0 || nb > 4 || off + 2 + nb > len) return false;
        vlen = 0;
        for (size_t i = 0; i < nb; i++) vlen = (vlen << 8) | b[off + 2 + i];
        hdr = 2 + nb;
    }
    if (off + hdr + vlen > len) return false;
    out->val_off = off + hdr;
    out->val_len = vlen;
    out->end_off = off + hdr + vlen;
    return true;
}

static size_t decompress_lzss(uint8_t *dst, size_t dst_cap, const uint8_t *src, size_t src_len) {
    enum { N = 4096, F = 18, THRESHOLD = 2 };
    uint8_t ring[N + F - 1];
    memset(ring, ' ', N - F);
    size_t r = N - F, si = 0, di = 0;
    uint32_t flags = 0;
    for (;;) {
        if (((flags >>= 1) & 0x100u) == 0) {
            if (si >= src_len) break;
            flags = (uint32_t)src[si++] | 0xff00u;
        }
        if (flags & 1u) {
            if (si >= src_len || di >= dst_cap) break;
            uint8_t c = src[si++];
            dst[di++] = c; ring[r++] = c; r &= (N - 1);
        } else {
            if (si + 1 >= src_len) break;
            uint32_t i = src[si++], j = src[si++];
            i |= ((j & 0xf0u) << 4);
            j = (j & 0x0fu) + THRESHOLD;
            for (uint32_t k = 0; k <= j && di < dst_cap; k++) {
                uint8_t c = ring[(i + k) & (N - 1)];
                dst[di++] = c; ring[r++] = c; r &= (N - 1);
            }
        }
    }
    return di;
}

uint8_t *vphone_fw_load_raw_or_im4p(const char *path, size_t *out_len) {
    if (!path || !out_len) return NULL;
    *out_len = 0;
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long lsz = ftell(f);
    if (lsz < 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    size_t len = (size_t)lsz;
    uint8_t *buf = malloc(len ? len : 1);
    if (!buf || (len && fread(buf, 1, len, f) != len)) { fclose(f); free(buf); return NULL; }
    fclose(f);

    der_tlv_t top, t0;
    if (len < 16 || buf[0] != 0x30 || !parse_tlv(buf, len, 0, &top) || top.tag != 0x30 ||
        !parse_tlv(buf, top.end_off, top.val_off, &t0) || t0.tag != 0x16 || t0.val_len != 4) {
        *out_len = len;
        return buf;
    }

    const uint8_t *im4p = buf;
    size_t im4p_len = top.end_off;
    if (memcmp(buf + t0.val_off, "IMG4", 4) == 0) {
        der_tlv_t seq;
        if (!parse_tlv(buf, top.end_off, t0.end_off, &seq) || seq.tag != 0x30) {
            *out_len = len;
            return buf;
        }
        im4p = buf + seq.hdr_off;
        im4p_len = seq.end_off - seq.hdr_off;
    } else if (memcmp(buf + t0.val_off, "IM4P", 4) != 0) {
        *out_len = len;
        return buf;
    }

    der_tlv_t s, mg, ty, ds, dt;
    if (!parse_tlv(im4p, im4p_len, 0, &s) || !parse_tlv(im4p, s.end_off, s.val_off, &mg) ||
        !parse_tlv(im4p, s.end_off, mg.end_off, &ty) || !parse_tlv(im4p, s.end_off, ty.end_off, &ds) ||
        !parse_tlv(im4p, s.end_off, ds.end_off, &dt) || dt.tag != 0x04) {
        free(buf);
        return NULL;
    }

    const uint8_t *pay = im4p + dt.val_off;
    size_t plen = dt.val_len, dlen = 0;
    uint8_t *out = NULL;
    if (plen >= 4 && (!memcmp(pay, "bvx2", 4) || !memcmp(pay, "bvx1", 4) || !memcmp(pay, "bvxn", 4))) {
        size_t cap = plen * 4 < (64ULL << 20) ? (64ULL << 20) : plen * 4;
        for (; cap <= (512ULL << 20); cap *= 2) {
            out = malloc(cap);
            if (!out) { free(buf); return NULL; }
            dlen = compression_decode_buffer(out, cap, pay, plen, NULL, COMPRESSION_LZFSE);
            if (dlen > 0 && dlen < cap) break;
            free(out); out = NULL;
        }
        if (!out) { free(buf); return NULL; }
        uint8_t *shrunk = realloc(out, dlen);
        if (shrunk) out = shrunk;
    } else if (plen >= 0x180 && memcmp(pay, "complzss", 8) == 0) {
        uint32_t usz = ((uint32_t)pay[12]<<24)|((uint32_t)pay[13]<<16)|((uint32_t)pay[14]<<8)|pay[15];
        uint32_t csz = ((uint32_t)pay[16]<<24)|((uint32_t)pay[17]<<16)|((uint32_t)pay[18]<<8)|pay[19];
        size_t cap = usz ? usz : (64ULL << 20);
        out = malloc(cap);
        if (!out) { free(buf); return NULL; }
        dlen = decompress_lzss(out, cap, pay + 0x180, (0x180 + csz <= plen) ? csz : (plen - 0x180));
    } else {
        out = malloc(plen ? plen : 1);
        if (!out) { free(buf); return NULL; }
        if (plen) memcpy(out, pay, plen);
        dlen = plen;
    }
    free(buf);
    *out_len = dlen;
    return out;
}

static void merge_range(uint64_t *off, uint64_t *sz, uint64_t soff, uint64_t ssz) {
    if (!ssz) return;
    if (!*sz) { *off = soff; *sz = VPHONE_ALIGN16K(ssz); return; }
    uint64_t lo = (*off < soff) ? *off : soff;
    uint64_t hi1 = *off + *sz, hi2 = soff + VPHONE_ALIGN16K(ssz);
    *off = lo;
    *sz = (hi1 > hi2 ? hi1 : hi2) - lo;
}

bool vphone_fw_parse_macho(const uint8_t *raw, size_t len, vphone_macho_layout_t *out) {
    if (!raw || !out || len < sizeof(struct mach_header_64)) return false;
    memset(out, 0, sizeof(*out));
    const struct mach_header_64 *mh = (const struct mach_header_64 *)raw;
    if (mh->magic != MH_MAGIC_64) return false;
    size_t off = sizeof(struct mach_header_64);
    bool seen_rx = false;
    for (uint32_t i = 0; i < mh->ncmds && off + sizeof(struct load_command) <= len; i++) {
        const struct load_command *lc = (const struct load_command *)(raw + off);
        if (lc->cmdsize < sizeof(struct load_command) || off + lc->cmdsize > len) break;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof(struct segment_command_64)) {
            const struct segment_command_64 *sc = (const struct segment_command_64 *)lc;
            if (strcmp(sc->segname, "__PAGEZERO") && (sc->vmsize || sc->filesize)) {
                uint64_t span = VPHONE_ALIGN16K(sc->filesize > sc->vmsize ? sc->filesize : sc->vmsize);
                if (!strcmp(sc->segname, "__TEXT") && !out->virt_base) out->virt_base = sc->vmaddr;
                if (!strcmp(sc->segname, "__TEXT_EXEC")) { out->rx_off = sc->fileoff; out->rx_sz = span; seen_rx = true; }
                else if (!strcmp(sc->segname, "__TEXT_BOOT_EXEC")) { out->bx_off = sc->fileoff; out->bx_sz = span; }
                else if (!strcmp(sc->segname, "__DATA_SPTM")) { out->rs_off = sc->fileoff; out->rs_sz = span; }
                else if (!strcmp(sc->segname, "__LINKEDIT")) { out->le_off = sc->fileoff; out->le_sz = span; }
                else if (!seen_rx) merge_range(&out->ro_off, &out->ro_sz, sc->fileoff, span);
                else merge_range(&out->rw_off, &out->rw_sz, sc->fileoff, span);
            }
        } else if (lc->cmd == LC_UNIXTHREAD && lc->cmdsize >= 16 + 33 * 8) {
            uint32_t flavor = 0;
            memcpy(&flavor, raw + off + 8, 4);
            if (flavor == 6) memcpy(&out->entry_va, raw + off + 16 + 32 * 8, 8);
        }
        off += lc->cmdsize;
    }
    return out->rx_sz > 0 && out->virt_base != 0;
}

static inline uint32_t rd32(const uint8_t *p, size_t off) {
    uint32_t w = 0;
    memcpy(&w, p + off, 4);
    return w;
}

uint32_t vphone_fw_find_saved_q0(const uint8_t *kc_rx, size_t kc_rx_sz) {
    uint32_t found = 0;
    for (size_t o = 0; o + 68 <= kc_rx_sz; o += 4) {
        if (rd32(kc_rx, o) != 0xf9007c1eU) continue; /* str x30, [x0, #0xf8] */
        uint32_t first = (rd32(kc_rx, o + 4) >> 15) & 0x7fU, q = 0; /* imm7, in units of 16 bytes */
        if (first == 0U || first > 63U - 30U) continue;
        while (q < 32U && rd32(kc_rx, o + 4 + 2U * q) == /* stp q, q+1, [x0, #imm] */
                              (0xad000000U | ((first + q) << 15) | ((q + 1U) << 10) | q)) q += 2U;
        if (q < 32U) continue;
        if (found && found != first * 16U) return 0;
        found = first * 16U;
    }
    return found;
}

void vphone_fw_find_hooks(const uint8_t *kc_rx, size_t kc_rx_sz, uint64_t kc_rx_va,
                          const uint8_t *sptm_rx, size_t sptm_rx_sz, uint64_t sptm_ro_pa,
                          uint64_t dram_base, vphone_dyn_hooks_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    (void)sptm_ro_pa; (void)dram_base;

    if (kc_rx && kc_rx_sz >= 16) {
        size_t hook_off = 0, fb_hook = 0;
        for (size_t o = 48; o + 16 <= kc_rx_sz; o += 4) {
            uint32_t w0 = rd32(kc_rx, o), w1 = rd32(kc_rx, o + 4);
            uint32_t w2 = rd32(kc_rx, o + 8), w3 = rd32(kc_rx, o + 12);
            if (!out->tlbi_stub_va && (w0 == 0xd508871fU || w0 == 0xd508831fU) &&
                (w1 == 0xd5033b9fU || w1 == 0xd5033f9fU) && w2 == 0xd5033fdfU && w3 == 0xd65f03c0U) {
                out->tlbi_stub_va = kc_rx_va + o;
            }
            if (!out->serial_putc_off && o + 80 <= kc_rx_sz && w0 == 0xd503237fU &&
                w1 == 0xa9be4ff4U && w2 == 0xa9017bfdU && w3 == 0x910043fdU && rd32(kc_rx, o + 16) == 0xaa0003f3U) {
                for (size_t j = 20; j <= 80 && o + j + 4 <= kc_rx_sz; j += 4) {
                    if (rd32(kc_rx, o + j) == 0x39000153U) { out->serial_putc_off = o; break; }
                }
            }
            if (!hook_off && (w0 & 0xfc000000U) == 0x94000000U && w1 == 0xd4200020U) {
                bool m6 = false, m2 = false, m2c = false;
                for (size_t k = 4; k <= 64 && k <= o; k += 4) {
                    uint32_t pk = rd32(kc_rx, o - k);
                    if (pk == 0x528000c0U) m6 = true;
                    if (pk == 0x52800040U) m2 = true;
                    if (pk == 0x52800042U) m2c = true;
                }
                if (m6 && m2 && m2c) hook_off = o;
                else if (!fb_hook && m2 && m2c) fb_hook = o;
            }
        }
        if (!out->tlbi_stub_va) {
            for (size_t o = 0; o + 8 <= kc_rx_sz; o += 4) {
                uint32_t w0 = rd32(kc_rx, o), w1 = rd32(kc_rx, o + 4);
                if ((w0 == 0xd508831fU || w0 == 0xd508871fU) && w1 == 0xd65f03c0U) {
                    out->tlbi_stub_va = kc_rx_va + o; break;
                }
            }
        }
        if (!hook_off) hook_off = fb_hook;
        if (hook_off) {
            out->el0_ec0_hook_va = kc_rx_va + hook_off;
            size_t lo = (hook_off > 0x400) ? (hook_off - 0x400) : 0;
            for (size_t o = hook_off; o >= lo + 12; o -= 4) {
                uint32_t w0 = rd32(kc_rx, o - 12), w1 = rd32(kc_rx, o - 8), w2 = rd32(kc_rx, o - 4);
                if (w0 == 0x91001021U && (w1 & 0xffc003ffU) == 0xf9000001U && (w2 & 0xfc000000U) == 0x94000000U) {
                    size_t sbo = o - 4;
                    int32_t simm = (int32_t)(w2 << 6) >> 6;
                    out->ml_sign_state_va = (uint64_t)((int64_t)(kc_rx_va + sbo) + (int64_t)simm * 4);
                    for (size_t ep = sbo + 4; ep < hook_off && ep <= sbo + 0x80; ep += 4) {
                        uint32_t rw = rd32(kc_rx, ep);
                        if (rw == 0xd65f0fffU || rw == 0xd65f03c0U) {
                            for (size_t k = ep; k > sbo + 4 && ep - k <= 64; k -= 4) {
                                if ((rd32(kc_rx, k - 4) & 0xfc000000U) == 0x94000000U) {
                                    out->el0_ec0_ret_va = kc_rx_va + k; break;
                                }
                            }
                            if (!out->el0_ec0_ret_va) out->el0_ec0_ret_va = kc_rx_va + ep;
                            break;
                        }
                    }
                    break;
                }
            }
        }
    }
    if (sptm_rx && sptm_rx_sz >= 24) {
        for (size_t o = 0; o + 20 <= sptm_rx_sz; o += 4) {
            uint32_t w0 = rd32(sptm_rx, o), w1 = rd32(sptm_rx, o + 4);
            uint32_t w2 = rd32(sptm_rx, o + 8), w3 = rd32(sptm_rx, o + 12);
            if ((w0 & 0x9f00001fU) == 0x90000008U && (w1 & 0xffc003ffU) == 0x39400108U &&
                (w2 & 0xfff8001fU) == 0x36000008U && (w3 & 0xfffffc00U) == 0x39404000U) {
                int64_t imm21 = ((int64_t)((w0 >> 5) & 0x7ffffU) << 2) | ((w0 >> 29) & 0x3U);
                if (imm21 & (1LL << 20)) imm21 -= (1LL << 21);
                out->sptm_printf_off = o;
                out->sptm_printf_adrp_val = (o & ~0xfffULL) + (uint64_t)(imm21 << 12);
                break;
            }
        }
    }
}

typedef struct { char name[32]; uint32_t len; bool is_tpl; uint8_t *val; } dt_prop_t;
struct vphone_dt_node { uint32_t nprops, nchildren; dt_prop_t *props; struct vphone_dt_node *children; };

static void set_prop_bytes(dt_prop_t *p, const void *val, uint32_t len, bool tpl) {
    p->len = 0; p->is_tpl = tpl; p->val = NULL;
    if (len == UINT32_MAX) return;
    p->val = malloc((size_t)len + 1);
    if (p->val) { p->len = len; if (len && val) memcpy(p->val, val, len); p->val[len] = 0; }
}

static vphone_dt_node_t *parse_dt_rec(const uint8_t *buf, size_t len, size_t *off, unsigned depth) {
    if (depth > 64U || *off + 8 > len) return NULL;
    vphone_dt_node_t *n = calloc(1, sizeof(*n));
    if (!n) return NULL;
    uint32_t np = 0, nc = 0;
    memcpy(&np, buf + *off, 4); memcpy(&nc, buf + *off + 4, 4); *off += 8;
    if (np) {
        n->props = calloc(np, sizeof(dt_prop_t));
        if (!n->props) { free(n); return NULL; }
        n->nprops = np;
    }
    for (uint32_t i = 0; i < n->nprops; i++) {
        uint32_t plen = 0;
        if (*off + 36 > len) { vphone_dt_free(n); return NULL; }
        memcpy(n->props[i].name, buf + *off, 32);
        n->props[i].name[31] = '\0';
        memcpy(&plen, buf + *off + 32, 4);
        *off += 36;
        uint32_t rl = plen & 0x7fffffffU;
        size_t pad = (size_t)VPHONE_ALIGN4(rl);
        if (pad > len - *off) { vphone_dt_free(n); return NULL; }
        set_prop_bytes(&n->props[i], buf + *off, rl, (plen & 0x80000000U) != 0);
        if (!n->props[i].val) { vphone_dt_free(n); return NULL; }
        *off += pad;
    }
    if (nc) {
        n->children = calloc(nc, sizeof(vphone_dt_node_t));
        if (!n->children) { vphone_dt_free(n); return NULL; }
        n->nchildren = nc;
    }
    for (uint32_t i = 0; i < n->nchildren; i++) {
        vphone_dt_node_t *ch = parse_dt_rec(buf, len, off, depth + 1U);
        if (!ch) { n->nchildren = i; vphone_dt_free(n); return NULL; }
        n->children[i] = *ch; free(ch);
    }
    return n;
}

vphone_dt_node_t *vphone_dt_parse(const uint8_t *buf, size_t len) {
    if (!buf || len < 8) return NULL;
    size_t off = 0;
    return parse_dt_rec(buf, len, &off, 0U);
}

static void free_dt_contents(vphone_dt_node_t *n) {
    if (n->props) {
        for (uint32_t i = 0; i < n->nprops; i++) free(n->props[i].val);
        free(n->props);
    }
    if (n->children) {
        for (uint32_t i = 0; i < n->nchildren; i++) free_dt_contents(&n->children[i]);
        free(n->children);
    }
}

void vphone_dt_free(vphone_dt_node_t *root) { if (root) { free_dt_contents(root); free(root); } }

void vphone_dt_remove_child(vphone_dt_node_t *parent, const char *name) {
    if (!parent || !name) return;
    for (uint32_t i = 0; i < parent->nchildren; i++) {
        vphone_dt_node_t *ch = &parent->children[i];
        for (uint32_t p = 0; p < ch->nprops; p++) {
            if (ch->props[p].val && !strcmp(ch->props[p].name, "name") && !strcmp((const char *)ch->props[p].val, name)) {
                free_dt_contents(ch);
                if (i + 1 < parent->nchildren) memmove(&parent->children[i], &parent->children[i + 1], (parent->nchildren - i - 1) * sizeof(vphone_dt_node_t));
                parent->nchildren--;
                return;
            }
        }
    }
}

vphone_dt_node_t *vphone_dt_find(vphone_dt_node_t *node, const char *name) {
    if (!node || !name) return NULL;
    for (uint32_t i = 0; i < node->nchildren; i++) {
        vphone_dt_node_t *ch = &node->children[i];
        for (uint32_t p = 0; p < ch->nprops; p++) {
            if (ch->props[p].val && !strcmp(ch->props[p].name, "name") && !strcmp((const char *)ch->props[p].val, name)) return ch;
        }
    }
    for (uint32_t i = 0; i < node->nchildren; i++) {
        vphone_dt_node_t *hit = vphone_dt_find(&node->children[i], name);
        if (hit) return hit;
    }
    return NULL;
}

void vphone_dt_set_prop(vphone_dt_node_t *node, const char *name, const void *val, uint32_t len) {
    if (!node || !name) return;
    for (uint32_t i = 0; i < node->nprops; i++) {
        if (!strcmp(node->props[i].name, name)) {
            free(node->props[i].val);
            set_prop_bytes(&node->props[i], val, len, false);
            return;
        }
    }
    dt_prop_t *np = realloc(node->props, (node->nprops + 1) * sizeof(dt_prop_t));
    if (!np) return;
    node->props = np;
    dt_prop_t *p = &node->props[node->nprops++];
    memset(p, 0, sizeof(*p));
    strncpy(p->name, name, 31);
    set_prop_bytes(p, val, len, false);
}

uint32_t vphone_dt_prop_len(const vphone_dt_node_t *node, const char *name) {
    if (!node || !name) return 0;
    for (uint32_t i = 0; i < node->nprops; i++)
        if (!strcmp(node->props[i].name, name)) return node->props[i].len;
    return 0;
}

void vphone_dt_set_range(vphone_dt_node_t *node, const char *name, uint64_t a, uint64_t b) {
    uint64_t v[2] = {a, b};
    vphone_dt_set_prop(node, name, v, 16);
}

void vphone_dt_remove_prop(vphone_dt_node_t *node, const char *name) {
    if (!node || !name) return;
    for (uint32_t i = 0; i < node->nprops; i++) {
        if (!strcmp(node->props[i].name, name)) {
            free(node->props[i].val);
            if (i + 1 < node->nprops)
                memmove(&node->props[i], &node->props[i + 1], (node->nprops - i - 1) * sizeof(dt_prop_t));
            node->nprops--;
            return;
        }
    }
}

void vphone_dt_trim_cpus(vphone_dt_node_t *root, uint32_t max_cpus) {
    vphone_dt_node_t *cpus = vphone_dt_find(root, "cpus");
    if (!cpus || cpus->nchildren <= max_cpus) return;
    for (uint32_t i = max_cpus; i < cpus->nchildren; i++) free_dt_contents(&cpus->children[i]);
    cpus->nchildren = max_cpus;
}

void vphone_dt_relocate_gic(vphone_dt_node_t *root, uint64_t gicd_base, uint64_t gicr_base) {
    if (!root) return;
    bool is_gic = false;
    for (uint32_t i = 0; i < root->nprops; i++) {
        if (!strcmp(root->props[i].name, "compatible") && root->props[i].len >= 5) {
            for (uint32_t j = 0; j + 5 <= root->props[i].len; j++)
                if (!memcmp(root->props[i].val + j, "gicv3", 5)) { is_gic = true; break; }
        }
    }
    if (is_gic) {
        for (uint32_t i = 0; i < root->nprops; i++) {
            if (!strcmp(root->props[i].name, "reg") && root->props[i].len >= 32) {
                uint64_t *r = (uint64_t *)root->props[i].val;
                r[0] += (gicd_base - VPHONE_GICD_BASE);
                r[2] += (gicr_base - VPHONE_GICR_BASE);
                return;
            }
        }
    }
    for (uint32_t i = 0; i < root->nchildren; i++) vphone_dt_relocate_gic(&root->children[i], gicd_base, gicr_base);
}

void vphone_dt_sanitize_templates(vphone_dt_node_t *node) {
    if (!node) return;
    for (uint32_t i = 0; i < node->nprops; i++) {
        if (node->props[i].is_tpl && node->props[i].len == 12) node->props[i].name[0] = 0x5f;
    }
    for (uint32_t i = 0; i < node->nchildren; i++) vphone_dt_sanitize_templates(&node->children[i]);
}

static void chrp_part(uint8_t *h, uint16_t blocks, const char *name) {
    h[0] = 0x5a; h[2] = (uint8_t)(blocks & 0xffU); h[3] = (uint8_t)(blocks >> 8);
    memcpy(h + 4, name, strlen(name));
    uint32_t s = 0;
    for (int i = 0; i < 16; i++) if (i != 1) s += h[i];
    while (s > 0xffU) s = (s >> 8) + (s & 0xffU);
    h[1] = (uint8_t)s;
}

/* AppleVirtualPlatform keeps how far the guest's clock is from the virtual RTC
 * in this variable and reads it back at boot. The bank below is all the NVRAM a
 * boot starts with, and what the guest writes to it is not kept, so the offset
 * was missing on every boot. timed takes an RTC without an offset for one that
 * was reset: it throws its state away and sets the clock to the last time it
 * saved that state, hours back. The RTC follows the Mac's clock over a restart,
 * so the saved state does fit, and any offset but zero lets timed use it. */
static const char k_rtc_offset[] = "com.apple.System.rtc-offset=0x1";

void vphone_dt_populate_nvram(vphone_dt_node_t *chosen) {
    if (!chosen) return;
    uint32_t bsz = 0x2000U, bcnt = 1U, bcur = 0U, gen = 1U, s1 = 1U, s2 = 0U;
    uint8_t *nv = calloc(1, bsz);
    if (!nv) return;
    chrp_part(nv, 2U, "nvram");
    memcpy(nv + 0x14, &gen, 4);
    chrp_part(nv + 0x20, 0x80U, "system");
    chrp_part(nv + 0x820, (uint16_t)((bsz - 0x820U) / 16U), "common");
    memcpy(nv + 0x830, k_rtc_offset, sizeof(k_rtc_offset));
    for (uint32_t i = 0x14; i < bsz; i++) { s1 = (s1 + nv[i]) % 65521U; s2 = (s2 + s1) % 65521U; }
    uint32_t adler = (s2 << 16) | s1;
    memcpy(nv + 0x10, &adler, 4);
    vphone_dt_set_prop(chosen, "nvram-bank-size", &bsz, 4);
    vphone_dt_set_prop(chosen, "nvram-bank-count", &bcnt, 4);
    vphone_dt_set_prop(chosen, "nvram-current-bank", &bcur, 4);
    vphone_dt_set_prop(chosen, "nvram-proxy-data", nv, bsz);
    free(nv);
}

static void serialize_dt_rec(const vphone_dt_node_t *n, uint8_t *out, size_t *off) {
    if (out) { memcpy(out + *off, &n->nprops, 4); memcpy(out + *off + 4, &n->nchildren, 4); }
    *off += 8;
    for (uint32_t i = 0; i < n->nprops; i++) {
        size_t al = (size_t)VPHONE_ALIGN4(n->props[i].len);
        if (out) {
            memcpy(out + *off, n->props[i].name, 32);
            memcpy(out + *off + 32, &n->props[i].len, 4);
            if (n->props[i].len) memcpy(out + *off + 36, n->props[i].val, n->props[i].len);
            if (al > n->props[i].len) memset(out + *off + 36 + n->props[i].len, 0, al - n->props[i].len);
        }
        *off += 36 + al;
    }
    for (uint32_t i = 0; i < n->nchildren; i++) serialize_dt_rec(&n->children[i], out, off);
}

size_t vphone_dt_serialize(const vphone_dt_node_t *root, uint8_t *out) {
    if (!root) return 0;
    size_t off = 0;
    serialize_dt_rec(root, out, &off);
    return off;
}

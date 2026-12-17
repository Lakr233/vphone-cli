#include "vphone_hv.h"

#include <errno.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define SEP_ROM_IPA        0x02000000ULL
#define SEP_ROM_SIZE       0x00050000ULL
#define SEP_RAM_IPA        0x04020000ULL
#define SEP_RAM_SIZE       0x00030000ULL
#define SEP_TZ0_IPA        0x06000000ULL
#define SEP_TZ0_SIZE       0x04000000ULL
#define SEP_MBOX_SIZE      0x00001000ULL
#define SEP_DART_IPA       0x25d2c0000ULL
#define SEP_PLAT_IPA       0x30400000ULL
#define SEP_CFG_SINK_IPA   0x30600000ULL
#define SEP_MPIDR          0x80000100ULL
#define SEP_STORAGE_SIZE   (512u * 1024u)
#define MBOX_Q_CAP         64
#define MAX_MMIO_PAGES     64
#define MAX_SYSREG_SLOTS   128

static uint8_t *read_bin(const char *path, size_t *out_len) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    if (sz <= 0) { fclose(f); return NULL; }
    fseek(f, 0, SEEK_SET);
    uint8_t *buf = malloc((size_t)sz);
    if (!buf || fread(buf, 1, (size_t)sz, f) != (size_t)sz) { free(buf); fclose(f); return NULL; }
    fclose(f);
    *out_len = (size_t)sz;
    return buf;
}

static bool der_peek(const uint8_t *b, size_t n, size_t off, uint8_t *tag, size_t *vo, size_t *vl) {
    if (off + 2 > n) return false;
    *tag = b[off];
    uint8_t l0 = b[off + 1];
    size_t hdr = 2, vlen = l0;
    if (l0 & 0x80u) {
        size_t nb = l0 & 0x7fu;
        if (!nb || nb > 4 || off + 2 + nb > n) return false;
        vlen = 0;
        for (size_t i = 0; i < nb; i++) vlen = (vlen << 8) | b[off + 2 + i];
        hdr = 2 + nb;
    }
    if (off + hdr + vlen > n) return false;
    *vo = off + hdr; *vl = vlen;
    return true;
}

/* Wrap a DER IM4P in a manifestless DER IMG4 SEQUENCE { IA5String "IMG4", IM4P }. */
static uint8_t *wrap_im4p_as_img4(const char *path, size_t *out_len) {
    size_t n = 0;
    uint8_t *raw = read_bin(path, &n);
    if (!raw) return NULL;
    uint8_t tag = 0, t0 = 0;
    size_t vo = 0, vl = 0, t0o = 0, t0l = 0;
    if (!der_peek(raw, n, 0, &tag, &vo, &vl) || tag != 0x30 ||
        !der_peek(raw, n, vo, &t0, &t0o, &t0l) || t0 != 0x16 || t0l != 4) {
        free(raw); return NULL;
    }
    if (memcmp(raw + t0o, "IMG4", 4) == 0) { *out_len = n; return raw; }
    if (memcmp(raw + t0o, "IM4P", 4) != 0) { free(raw); return NULL; }

    static const uint8_t magic[6] = { 0x16, 0x04, 'I', 'M', 'G', '4' };
    size_t clen = sizeof(magic) + n, tmp = clen, nb = 0;
    uint8_t hdr[8] = { 0x30 };
    size_t hlen = 2;
    if (clen < 0x80u) {
        hdr[1] = (uint8_t)clen;
    } else {
        while (tmp) { nb++; tmp >>= 8; }
        hdr[1] = (uint8_t)(0x80u | nb);
        for (size_t i = 0; i < nb; i++) hdr[2 + i] = (uint8_t)((clen >> ((nb - 1 - i) * 8)) & 0xffu);
        hlen = 2 + nb;
    }
    uint8_t *out = malloc(hlen + clen);
    if (!out) { free(raw); return NULL; }
    memcpy(out, hdr, hlen);
    memcpy(out + hlen, magic, sizeof(magic));
    memcpy(out + hlen + sizeof(magic), raw, n);
    free(raw);
    *out_len = hlen + clen;
    return out;
}

typedef struct {
    uint64_t q[MBOX_Q_CAP][2];
    int head, tail, count;
    uint32_t ctrl, raw_status, irq_en;
    uint64_t rx_lo, rx_hi, tx_lo, tx_hi;
} mbox_side_t;

typedef struct { uint64_t page; uint8_t data[0x4000]; bool used; } mmio_pg_t;
typedef struct { uint32_t key; uint64_t val; bool used; } sysreg_t;

struct vphone_sep {
    uint8_t *ap_ram;
    uint64_t ap_base, ap_size;
    uint8_t *rom, *ram, *tz0, *img4, *storage;
    size_t img4_len;
    char *storage_path;
    bool rom_map, ram_map, tz0_map;

    vphone_spi_fn spi_cb;
    void *spi_ctx;

    pthread_mutex_t lock, spi_lock;
    pthread_cond_t ready_cv, rx_sep_cv, rx_ap_cv;
    mbox_side_t mbox[2]; /* 0 = AP inbox (from SEP), 1 = SEP inbox (from AP) */
    bool spi52, spi53;

    pthread_t th;
    bool th_on, started, vcpu_ok, in_tz0, phase2_done;
    int start_err;
    atomic_int stop;
    hv_vcpu_t vcpu;
    uint64_t last_pc;
    atomic_ullong r_cnt, w_cnt, isv0_cnt, msgs;

    uint32_t cfg_sink[0x400], plat_regs[0x400];
    mmio_pg_t pages[MAX_MMIO_PAGES];
    sysreg_t sregs[MAX_SYSREG_SLOTS];
};

static inline uint64_t get_g(hv_vcpu_t v, int r) {
    uint64_t x = 0; if ((unsigned)r < 31u) hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + r), &x); return x;
}
static inline void set_g(hv_vcpu_t v, int r, uint64_t x) {
    if ((unsigned)r < 31u) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), x);
}

static uint8_t *sep_ipa_ptr(vphone_sep_t *s, uint64_t ipa) {
    if (ipa >= SEP_ROM_IPA && ipa < SEP_ROM_IPA + SEP_ROM_SIZE) return s->rom + (ipa - SEP_ROM_IPA);
    if (ipa >= SEP_RAM_IPA && ipa < SEP_RAM_IPA + SEP_RAM_SIZE) return s->ram + (ipa - SEP_RAM_IPA);
    if (ipa >= SEP_TZ0_IPA && ipa < SEP_TZ0_IPA + SEP_TZ0_SIZE) return s->tz0 + (ipa - SEP_TZ0_IPA);
    if (s->ap_ram && ipa >= s->ap_base && ipa < s->ap_base + s->ap_size) return s->ap_ram + (ipa - s->ap_base);
    return NULL;
}

static bool sep_va_to_ipa(vphone_sep_t *s, hv_vcpu_t v, uint64_t va, uint64_t *out) {
    uint64_t sctlr = 0, tcr = 0, ttbr = 0;
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCTLR_EL1, &sctlr);
    if (!(sctlr & 1ULL)) { *out = va; return true; }
    hv_vcpu_get_sys_reg(v, HV_SYS_REG_TCR_EL1, &tcr);
    bool up = ((va >> 55) & 1ULL) != 0;
    hv_vcpu_get_sys_reg(v, up ? HV_SYS_REG_TTBR1_EL1 : HV_SYS_REG_TTBR0_EL1, &ttbr);
    uint64_t tg = up ? ((tcr >> 30) & 3ULL) : ((tcr >> 14) & 3ULL);
    int gbits = ((up && tg == 1) || (!up && tg == 2)) ? 14 : 12;
    int stride = gbits - 3, vabits = 64 - (int)(up ? ((tcr >> 16) & 0x3fULL) : (tcr & 0x3fULL));
    int start = 3 - ((vabits - gbits + stride - 1) / stride) + 1;
    if (start < 0) start = 0;
    uint64_t tbl = ttbr & (gbits == 14 ? 0x0000ffffffffc000ULL : 0x0000fffffffff000ULL);
    for (int lvl = start; lvl <= 3; lvl++) {
        int shift = gbits + (3 - lvl) * stride;
        int bits = (lvl == start) ? (vabits - shift) : stride;
        uint8_t *ep = sep_ipa_ptr(s, tbl + (((va >> shift) & ((1ULL << bits) - 1)) << 3));
        if (!ep) return false;
        uint64_t d = 0; memcpy(&d, ep, 8);
        if (!(d & 1ULL)) return false;
        if (lvl == 3 || !(d & 2ULL)) {
            uint64_t mask = (1ULL << shift) - 1;
            *out = (d & 0x0000fffffffff000ULL & ~mask) | (va & mask);
            return true;
        }
        tbl = d & (gbits == 14 ? 0x0000ffffffffc000ULL : 0x0000fffffffff000ULL);
    }
    return false;
}

static void sep_set_spi(vphone_sep_t *s, bool h52, bool v52, bool h53, bool v53) {
    if (!s->spi_cb) return;
    pthread_mutex_lock(&s->spi_lock);
    if (h52 && v52 != s->spi52) { s->spi52 = v52; s->spi_cb(VPHONE_SPI_SEP_RX, v52, s->spi_ctx); }
    if (h53 && v53 != s->spi53) { s->spi53 = v53; s->spi_cb(VPHONE_SPI_SEP_TX, v53, s->spi_ctx); }
    pthread_mutex_unlock(&s->spi_lock);
}

static void mbox_push(vphone_sep_t *s, int dst, uint64_t lo, uint64_t hi) {
    if (dst == 1 && (lo & 0xffu) == 0xffu && ((lo >> 16) & 0xffu) == 0x06u && s->img4 && s->img4_len) {
        uint8_t *p = sep_ipa_ptr(s, (uint64_t)(lo >> 32) << 12);
        if (p && memcmp(p, s->img4, s->img4_len) != 0) {
            memcpy(p, s->img4, s->img4_len);
            atomic_thread_fence(memory_order_seq_cst);
        }
    }
    bool kick_sep = false;
    hv_vcpu_t sv = 0;
    bool assert52 = false;
    pthread_mutex_lock(&s->lock);
    mbox_side_t *d = &s->mbox[dst];
    if (d->count < MBOX_Q_CAP) {
        d->q[d->tail][0] = lo; d->q[d->tail][1] = hi;
        d->tail = (d->tail + 1) % MBOX_Q_CAP;
        d->count++;
        d->raw_status |= (1u << 4);
    }
    atomic_fetch_add(&s->msgs, 1);
    if (dst == 0) { assert52 = ((d->irq_en & (1u << 4)) != 0); pthread_cond_broadcast(&s->rx_ap_cv); }
    else { pthread_cond_signal(&s->rx_sep_cv); if (s->vcpu_ok) { kick_sep = true; sv = s->vcpu; } }
    pthread_mutex_unlock(&s->lock);
    if (assert52) sep_set_spi(s, true, true, false, false);
    if (kick_sep) hv_vcpus_exit(&sv, 1);
}

static bool mbox_pop(vphone_sep_t *s, int side, uint64_t *lo, uint64_t *hi) {
    bool clr = false, ok = false;
    pthread_mutex_lock(&s->lock);
    mbox_side_t *m = &s->mbox[side];
    if (m->count > 0) {
        *lo = m->q[m->head][0]; *hi = m->q[m->head][1];
        m->head = (m->head + 1) % MBOX_Q_CAP;
        if (--m->count == 0) { m->raw_status &= ~(1u << 4); if (side == 0) clr = true; }
        ok = true;
    } else { *lo = 0; *hi = 0; }
    pthread_mutex_unlock(&s->lock);
    if (clr) sep_set_spi(s, true, false, false, false);
    return ok;
}

static uint64_t mbox_slot_r(vphone_sep_t *s, int side, uint64_t off, uint32_t sz) {
    mbox_side_t *m = &s->mbox[side];
    uint64_t lo = 0, hi = 0, v = 0;
    if (sz == 4) {
        if (off == 0x100) {
            pthread_mutex_lock(&s->lock);
            if (m->count > 0) { lo = m->q[m->head][0]; hi = m->q[m->head][1]; }
            m->rx_lo = lo; m->rx_hi = hi;
            pthread_mutex_unlock(&s->lock);
            return (uint32_t)lo;
        }
        pthread_mutex_lock(&s->lock);
        if (off == 0x104) v = (uint32_t)(m->rx_lo >> 32);
        else if (off == 0x108) v = (uint32_t)m->rx_hi;
        else if (off == 0x10c) v = (uint32_t)(m->rx_hi >> 32);
        pthread_mutex_unlock(&s->lock);
        if (off == 0x10c) mbox_pop(s, side, &lo, &hi);
        return v;
    }
    if (off == 0x100) {
        mbox_pop(s, side, &lo, &hi);
        pthread_mutex_lock(&s->lock); m->rx_lo = lo; m->rx_hi = hi; pthread_mutex_unlock(&s->lock);
        return lo;
    }
    if (off == 0x108) { pthread_mutex_lock(&s->lock); v = m->rx_hi; pthread_mutex_unlock(&s->lock); }
    return v;
}

static void mbox_slot_w(vphone_sep_t *s, int side, uint64_t off, uint32_t sz, uint64_t val) {
    mbox_side_t *m = &s->mbox[side];
    bool push = false;
    uint64_t lo = 0, hi = 0;
    pthread_mutex_lock(&s->lock);
    if (sz == 4) {
        if (off == 0x200) m->tx_lo = (m->tx_lo & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x204) m->tx_lo = (m->tx_lo & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32);
        else if (off == 0x208) m->tx_hi = (m->tx_hi & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x20c) { m->tx_hi = (m->tx_hi & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32); lo = m->tx_lo; hi = m->tx_hi; push = true; }
    } else {
        if (off == 0x200) { m->tx_lo = val; m->tx_hi = 0; }
        else if (off == 0x208) { m->tx_hi = val; lo = m->tx_lo; hi = val; push = true; }
    }
    pthread_mutex_unlock(&s->lock);
    if (push) mbox_push(s, side ^ 1, lo, hi);
}

static uint32_t mbox_reg_r(vphone_sep_t *s, int side, uint64_t off) {
    pthread_mutex_lock(&s->lock);
    mbox_side_t *m = &s->mbox[side], *p = &s->mbox[side ^ 1];
    uint32_t v = 0;
    if (off == 0x10) v = m->ctrl;
    else if (off == 0x14) v = m->raw_status;
    else if (off == 0x18) v = m->irq_en;
    else if (off == 0x1c) {
        if (side == 1 && s->in_tz0 && m->count == 0 && !atomic_load(&s->stop)) {
            struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_nsec += 1000000L;
            if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
            pthread_cond_timedwait(&s->rx_sep_cv, &s->lock, &ts);
        }
        v = (m->count == 0) ? (1u << 17) : ((uint32_t)(m->count < 15 ? m->count : 15) << 20);
    } else if (off == 0x20) {
        v = (p->count >= MBOX_Q_CAP) ? (1u << 16) : (1u << 17);
    }
    pthread_mutex_unlock(&s->lock);
    return v;
}

static void mbox_reg_w(vphone_sep_t *s, int side, uint64_t off, uint32_t val) {
    bool h52 = false, v52 = false, h53 = false, v53 = false;
    pthread_mutex_lock(&s->lock);
    mbox_side_t *m = &s->mbox[side], *p = &s->mbox[side ^ 1];
    if (off == 0x10) { m->ctrl = val; if (val & 1u) m->raw_status |= (1u << 31); }
    else if (off == 0x14) {
        if (val & (1u << 31)) m->raw_status |= (1u << 31);
        if ((val & (1u << 4)) && m->count == 0) { m->raw_status &= ~(1u << 4); if (side == 0) { h52 = true; v52 = false; } }
        if (val & (1u << 5)) { m->raw_status &= ~(1u << 5); if (side == 0) { h53 = true; v53 = false; } }
    } else if (off == 0x18) {
        m->irq_en = val;
        if (side == 0) {
            h52 = true; v52 = ((val & (1u << 4)) != 0) && (m->count > 0);
            h53 = true; v53 = ((val & (1u << 5)) != 0) && (p->count == 0);
        }
    }
    pthread_mutex_unlock(&s->lock);
    if (h52 || h53) sep_set_spi(s, h52, v52, h53, v53);
}

typedef struct { bool pair, load; uint32_t sz; int rt1, rt2, rn; int64_t wb; } isv0_t;

static bool decode_isv0(uint32_t w, isv0_t *o) {
    memset(o, 0, sizeof(*o));
    if ((w & 0x7e000000u) == 0x28000000u) {
        uint32_t opc = (w >> 30) & 3u, mode = (w >> 23) & 3u;
        if (opc != 0 && opc != 2) return false;
        o->pair = true; o->load = ((w >> 22) & 1u) != 0; o->sz = (opc == 2) ? 8u : 4u;
        o->rt1 = (int)(w & 31u); o->rt2 = (int)((w >> 10) & 31u); o->rn = (int)((w >> 5) & 31u);
        if (mode == 1 || mode == 3) o->wb = (int64_t)((int32_t)(w << 10) >> 25) * (int64_t)o->sz;
        return true;
    }
    if ((w & 0x3b200000u) == 0x38000000u) {
        o->load = (((w >> 22) & 3u) != 0); o->sz = 1u << ((w >> 30) & 3u);
        o->rt1 = (int)(w & 31u); o->rn = (int)((w >> 5) & 31u);
        if (!((w >> 24) & 1u) && (((w >> 10) & 3u) == 1 || ((w >> 10) & 3u) == 3))
            o->wb = (int64_t)((int32_t)(w << 11) >> 23);
        return true;
    }
    if ((w & 0x3f000000u) == 0x08000000u && ((w >> 23) & 1u)) {
        o->load = ((w >> 22) & 1u) != 0; o->sz = 1u << ((w >> 30) & 3u);
        o->rt1 = (int)(w & 31u); o->rn = (int)((w >> 5) & 31u);
        return true;
    }
    return false;
}

static mmio_pg_t *find_pg(vphone_sep_t *s, uint64_t page) {
    mmio_pg_t *empty = NULL;
    for (int i = 0; i < MAX_MMIO_PAGES; i++) {
        if (s->pages[i].used && s->pages[i].page == page) return &s->pages[i];
        if (!s->pages[i].used && !empty) empty = &s->pages[i];
    }
    if (empty) { empty->used = true; empty->page = page; memset(empty->data, 0, sizeof(empty->data)); }
    return empty;
}

static uint64_t scratch_r(vphone_sep_t *s, uint64_t ipa, uint32_t sz) {
    uint64_t v = 0;
    if (ipa >= SEP_CFG_SINK_IPA && ipa + sz <= SEP_CFG_SINK_IPA + 0x1000ULL)
        memcpy(&v, (uint8_t *)s->cfg_sink + (ipa - SEP_CFG_SINK_IPA), sz);
    else if (ipa >= SEP_PLAT_IPA && ipa + sz <= SEP_PLAT_IPA + 0x1000ULL)
        memcpy(&v, (uint8_t *)s->plat_regs + (ipa - SEP_PLAT_IPA), sz);
    else if (ipa >= SEP_DART_IPA && ipa < SEP_DART_IPA + 0x4000ULL)
        v = ((ipa - SEP_DART_IPA) == 0x1000ULL) ? 2ULL : 0ULL;
    else {
        mmio_pg_t *pg = find_pg(s, ipa & ~0x3fffULL);
        if (pg && (ipa & 0x3fffULL) + sz <= sizeof(pg->data)) memcpy(&v, pg->data + (ipa & 0x3fffULL), sz);
    }
    return v;
}

static void scratch_w(vphone_sep_t *s, uint64_t ipa, uint32_t sz, uint64_t v) {
    if (ipa >= SEP_CFG_SINK_IPA && ipa + sz <= SEP_CFG_SINK_IPA + 0x1000ULL)
        memcpy((uint8_t *)s->cfg_sink + (ipa - SEP_CFG_SINK_IPA), &v, sz);
    else if (ipa >= SEP_PLAT_IPA && ipa + sz <= SEP_PLAT_IPA + 0x1000ULL)
        memcpy((uint8_t *)s->plat_regs + (ipa - SEP_PLAT_IPA), &v, sz);
    else {
        mmio_pg_t *pg = find_pg(s, ipa & ~0x3fffULL);
        if (pg && (ipa & 0x3fffULL) + sz <= sizeof(pg->data)) memcpy(pg->data + (ipa & 0x3fffULL), &v, sz);
    }
}

static sysreg_t *find_sr(vphone_sep_t *s, uint32_t key) {
    sysreg_t *empty = NULL;
    for (int i = 0; i < MAX_SYSREG_SLOTS; i++) {
        if (s->sregs[i].used && s->sregs[i].key == key) return &s->sregs[i];
        if (!s->sregs[i].used && !empty) empty = &s->sregs[i];
    }
    if (empty) { empty->used = true; empty->key = key; empty->val = 0; }
    return empty;
}

static void *sep_thread(void *arg) {
    vphone_sep_t *s = (vphone_sep_t *)arg;
    hv_vcpu_t v = 0;
    hv_vcpu_exit_t *ex = NULL;
    hv_vcpu_config_t cfg = hv_vcpu_config_create();
    hv_return_t r = hv_vcpu_create(&v, &ex, cfg);
    os_release(cfg);
    if (r != HV_SUCCESS) {
        pthread_mutex_lock(&s->lock); s->start_err = (int)r; s->started = true;
        pthread_cond_broadcast(&s->ready_cv); pthread_mutex_unlock(&s->lock);
        return NULL;
    }
    hv_vcpu_set_sys_reg(v, HV_SYS_REG_MPIDR_EL1, SEP_MPIDR);
    hv_ipa_t rb = 0; (void)hv_gic_get_redistributor_base(v, &rb);
    hv_vcpu_set_reg(v, HV_REG_PC, SEP_ROM_IPA);
    hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);

    pthread_mutex_lock(&s->lock);
    s->vcpu = v; s->vcpu_ok = true; s->started = true;
    pthread_cond_broadcast(&s->ready_cv);
    pthread_mutex_unlock(&s->lock);

    while (!atomic_load(&s->stop)) {
        if (hv_vcpu_run(v) != HV_SUCCESS) break;
        uint64_t pc = 0; hv_vcpu_get_reg(v, HV_REG_PC, &pc);
        s->last_pc = pc;
        if (!s->in_tz0 && ((pc >= SEP_TZ0_IPA && pc < SEP_TZ0_IPA + SEP_TZ0_SIZE) || pc >= 0xffffffff00000000ULL)) {
            s->in_tz0 = true;
            printf("[SEPOS] Entered TZ0 pc=0x%llx\n", (unsigned long long)pc);
        }
        if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) { hv_vcpu_set_vtimer_mask(v, true); continue; }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) break;

        uint64_t syn = ex->exception.syndrome;
        uint32_t ec = (uint32_t)((syn >> 26) & 0x3fULL);
        if (ec == 0x01) {
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
            pthread_mutex_lock(&s->lock);
            if (!atomic_load(&s->stop) && s->mbox[1].count == 0) {
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 2000000L;
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&s->rx_sep_cv, &s->lock, &ts);
            }
            pthread_mutex_unlock(&s->lock);
        } else if (ec == 0x16) {
            set_g(v, 0, 0);
        } else if (ec == 0x17) {
            set_g(v, 0, 0); hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else if (ec == 0x18) {
            uint32_t rt = (uint32_t)((syn >> 5) & 31ULL);
            uint32_t key = (uint32_t)((((syn >> 20) & 3) << 14) | (((syn >> 14) & 7) << 11) |
                                      (((syn >> 10) & 15) << 7) | (((syn >> 1) & 15) << 3) | ((syn >> 17) & 7));
            sysreg_t *sr = find_sr(s, key);
            if (syn & 1ULL) set_g(v, (int)rt, sr ? sr->val : 0ULL);
            else if (sr) sr->val = get_g(v, (int)rt);
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else if (ec == 0x24) {
            uint64_t ipa = ex->exception.physical_address;
            bool is_mb = (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE);
            uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
            if (!((syn >> 24) & 1ULL)) {
                uint64_t pc_ipa = 0; uint32_t insn = 0;
                if (sep_va_to_ipa(s, v, pc, &pc_ipa)) {
                    uint8_t *p = sep_ipa_ptr(s, pc_ipa); if (p) memcpy(&insn, p, 4);
                }
                isv0_t op;
                if (decode_isv0(insn, &op)) {
                    if (is_mb) {
                        if (op.pair && op.sz == 8 && op.load && off == 0x100) {
                            uint64_t lo = 0, hi = 0; mbox_pop(s, 1, &lo, &hi);
                            set_g(v, op.rt1, lo); set_g(v, op.rt2, hi);
                        } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
                            mbox_push(s, 0, get_g(v, op.rt1), get_g(v, op.rt2));
                        } else if (!op.pair && op.load) {
                            set_g(v, op.rt1, (off >= 0x100 && off <= 0x10c) ? mbox_slot_r(s, 1, off, op.sz) : mbox_reg_r(s, 1, off));
                        } else if (!op.pair) {
                            uint64_t wv = get_g(v, op.rt1);
                            if (off >= 0x200 && off <= 0x20c) mbox_slot_w(s, 1, off, op.sz, wv);
                            else mbox_reg_w(s, 1, off, (uint32_t)wv);
                        }
                    } else if (op.pair) {
                        if (op.load) { set_g(v, op.rt1, scratch_r(s, ipa, op.sz)); set_g(v, op.rt2, scratch_r(s, ipa + op.sz, op.sz)); }
                        else { scratch_w(s, ipa, op.sz, get_g(v, op.rt1)); scratch_w(s, ipa + op.sz, op.sz, get_g(v, op.rt2)); }
                    } else {
                        if (op.load) set_g(v, op.rt1, scratch_r(s, ipa, op.sz));
                        else scratch_w(s, ipa, op.sz, get_g(v, op.rt1));
                    }
                    if (op.wb && op.rn < 31) set_g(v, op.rn, (uint64_t)((int64_t)get_g(v, op.rn) + op.wb));
                }
            } else {
                uint32_t sz = 1u << ((syn >> 22) & 3ULL), wnr = (uint32_t)((syn >> 6) & 1ULL);
                int srt = (int)((syn >> 16) & 31ULL);
                if (is_mb) {
                    if (wnr) { uint64_t wv = get_g(v, srt); if (off >= 0x200 && off <= 0x20c) mbox_slot_w(s, 1, off, sz, wv); else mbox_reg_w(s, 1, off, (uint32_t)wv); }
                    else set_g(v, srt, (off >= 0x100 && off <= 0x10c) ? mbox_slot_r(s, 1, off, sz) : mbox_reg_r(s, 1, off));
                } else {
                    if (wnr) scratch_w(s, ipa, sz, get_g(v, srt));
                    else set_g(v, srt, scratch_r(s, ipa, sz));
                }
            }
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else {
            break;
        }
    }
    pthread_mutex_lock(&s->lock); s->vcpu_ok = false; pthread_mutex_unlock(&s->lock);
    hv_vcpu_destroy(v);
    return NULL;
}

static bool host_wait_ap(vphone_sep_t *s, uint64_t *lo, uint64_t *hi, uint32_t ms) {
    struct timespec dl; clock_gettime(CLOCK_REALTIME, &dl);
    dl.tv_sec += ms / 1000u; dl.tv_nsec += (long)(ms % 1000u) * 1000000L;
    if (dl.tv_nsec >= 1000000000L) { dl.tv_sec++; dl.tv_nsec -= 1000000000L; }
    pthread_mutex_lock(&s->lock);
    while (s->mbox[0].count == 0) {
        if (atomic_load(&s->stop) || pthread_cond_timedwait(&s->rx_ap_cv, &s->lock, &dl) == ETIMEDOUT) {
            if (s->mbox[0].count == 0) { pthread_mutex_unlock(&s->lock); return false; }
        }
    }
    pthread_mutex_unlock(&s->lock);
    return mbox_pop(s, 0, lo, hi);
}

static int host_rpc(vphone_sep_t *s, uint8_t seq, uint8_t op, uint8_t arg, uint32_t pay, uint8_t tag, uint64_t *out) {
    uint64_t req = 0xffULL | ((uint64_t)seq << 8) | ((uint64_t)op << 16) | ((uint64_t)arg << 24) | ((uint64_t)pay << 32);
    mbox_push(s, 1, req, 0);
    uint64_t lo = 0, hi = 0;
    if (!host_wait_ap(s, &lo, &hi, 2000) || (lo & 0xffu) != 0xffu || ((lo >> 8) & 0xffu) != seq || ((lo >> 16) & 0xffu) != tag)
        return -1;
    if (out) *out = lo;
    return 0;
}

static int sep_start_raw(vphone_sep_t *s) {
    if (!s) return -1;
    if (s->th_on) return 0;
    atomic_store(&s->stop, 0);
    s->started = false; s->start_err = 0;
    if (pthread_create(&s->th, NULL, sep_thread, s) != 0) return -1;
    s->th_on = true;
    pthread_mutex_lock(&s->lock);
    while (!s->started) pthread_cond_wait(&s->ready_cv, &s->lock);
    int err = s->start_err;
    pthread_mutex_unlock(&s->lock);
    if (err) { pthread_join(s->th, NULL); s->th_on = false; return -1; }
    return 0;
}

static int sep_phase1_handshake(vphone_sep_t *s, uint8_t *seq_out, uint64_t *d2_out) {
    mbox_reg_w(s, 0, 0x10, 1u);
    mbox_reg_w(s, 0, 0x14, 1u << 31);
    uint64_t lo = 0, hi = 0, rep = 0;
    if (!host_wait_ap(s, &lo, &hi, 2000) || (lo & 0x00ff00ffULL) != 0x00d200ffULL || (uint32_t)(lo >> 32) != 1u) return -1;
    if (d2_out) *d2_out = lo;
    uint8_t seq = 1;
    if (host_rpc(s, seq++, 0x01, 0, 0, 0x65, &rep) || host_rpc(s, seq++, 0x02, 0, 0, 0x66, &rep) ||
        host_rpc(s, seq++, 0x03, 0, 0, 0x67, &rep) || (uint32_t)(rep >> 32) != 160u) return -1;
    for (uint8_t w = 0; w < 5; w++) if (host_rpc(s, seq++, 0x04, w, 0, 0x68, &rep)) return -1;
    if (host_rpc(s, seq++, 0x11, 0, 0x8000u, 0x75, &rep)) return -1;
    if (seq_out) *seq_out = seq;
    return 0;
}

vphone_sep_t *vphone_sep_create(uint8_t *ap_ram, uint64_t dram_base, uint64_t dram_size,
                                const char *opensep_path, const char *sepfw_im4p_path,
                                const char *storage_path, vphone_spi_fn spi_cb, void *spi_ctx) {
    if (!opensep_path) return NULL;
    vphone_sep_t *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->ap_ram = ap_ram; s->ap_base = dram_base; s->ap_size = dram_size;
    s->spi_cb = spi_cb; s->spi_ctx = spi_ctx;
    pthread_mutex_init(&s->lock, NULL); pthread_mutex_init(&s->spi_lock, NULL);
    pthread_cond_init(&s->ready_cv, NULL); pthread_cond_init(&s->rx_sep_cv, NULL); pthread_cond_init(&s->rx_ap_cv, NULL);

    size_t rlen = 0; uint8_t *rdata = read_bin(opensep_path, &rlen);
    if (!rdata || rlen > SEP_ROM_SIZE) { free(rdata); vphone_sep_destroy(s); return NULL; }
    s->rom = mmap(NULL, SEP_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    s->ram = mmap(NULL, SEP_RAM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    s->tz0 = mmap(NULL, SEP_TZ0_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (s->rom == MAP_FAILED || s->ram == MAP_FAILED || s->tz0 == MAP_FAILED) { free(rdata); vphone_sep_destroy(s); return NULL; }
    memcpy(s->rom, rdata, rlen); free(rdata);

    if (hv_vm_map(s->rom, SEP_ROM_IPA, SEP_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) { vphone_sep_destroy(s); return NULL; }
    s->rom_map = true;
    if (hv_vm_map(s->ram, SEP_RAM_IPA, SEP_RAM_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) { vphone_sep_destroy(s); return NULL; }
    s->ram_map = true;
    if (hv_vm_map(s->tz0, SEP_TZ0_IPA, SEP_TZ0_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) { vphone_sep_destroy(s); return NULL; }
    s->tz0_map = true;

    if (sepfw_im4p_path) s->img4 = wrap_im4p_as_img4(sepfw_im4p_path, &s->img4_len);
    if (storage_path) {
        s->storage_path = strdup(storage_path);
        s->storage = calloc(1, SEP_STORAGE_SIZE);
        FILE *f = fopen(storage_path, "rb");
        if (f && s->storage) { (void)fread(s->storage, 1, SEP_STORAGE_SIZE, f); fclose(f); }
    }
    return s;
}

int vphone_sep_start(vphone_sep_t *s) {
    if (sep_start_raw(s) != 0) return -1;
    if (!s->phase2_done) {
        s->phase2_done = true;
        uint64_t d2 = 0;
        if (sep_phase1_handshake(s, NULL, &d2) == 0) mbox_push(s, 0, d2, 0);
    }
    return 0;
}

int vphone_sep_bootstrap_sepos(vphone_sep_t *s, uint64_t staging_pa) {
    if (!s || !s->img4 || (staging_pa & 0x3fffULL) || (staging_pa >> 32)) return -1;
    uint8_t *dst = sep_ipa_ptr(s, staging_pa);
    if (!dst) return -1;
    sep_set_spi(s, true, false, true, false);
    s->spi_cb = NULL;
    memcpy(dst, s->img4, s->img4_len);
    atomic_thread_fence(memory_order_seq_cst);
    if (sep_start_raw(s) != 0) return -1;
    s->phase2_done = true;
    uint8_t seq = 1; uint64_t rep = 0, lo = 0, hi = 0, d2 = 0;
    if (sep_phase1_handshake(s, &seq, &d2) != 0 || host_rpc(s, seq++, 0x05, 0, 0, 0x69, &rep) != 0) return -1;
    if (!host_wait_ap(s, &lo, &hi, 3000) || (lo & 0x00ff00ffULL) != 0x00d200ffULL || (uint32_t)(lo >> 32) != 2u) return -1;
    if (host_rpc(s, seq++, 0x06, 0, (uint32_t)(staging_pa >> 12), 0x6a, &rep) != 0) return -1;
    for (int i = 0; i < 200 && !s->in_tz0; i++) usleep(5000);
    if (s->in_tz0 && d2) mbox_push(s, 0, d2, 0);
    return s->in_tz0 ? 0 : -1;
}

void vphone_sep_stop(vphone_sep_t *s) {
    if (!s || !s->th_on) return;
    atomic_store(&s->stop, 1);
    pthread_mutex_lock(&s->lock);
    pthread_cond_broadcast(&s->rx_sep_cv); pthread_cond_broadcast(&s->rx_ap_cv);
    hv_vcpu_t v = s->vcpu; bool ok = s->vcpu_ok;
    pthread_mutex_unlock(&s->lock);
    if (ok) hv_vcpus_exit(&v, 1);
    pthread_join(s->th, NULL);
    s->th_on = false;
}

void vphone_sep_destroy(vphone_sep_t *s) {
    if (!s) return;
    vphone_sep_stop(s);
    if (s->storage && s->storage_path) {
        FILE *f = fopen(s->storage_path, "wb");
        if (f) { fwrite(s->storage, 1, SEP_STORAGE_SIZE, f); fclose(f); }
    }
    if (s->tz0_map) hv_vm_unmap(SEP_TZ0_IPA, SEP_TZ0_SIZE);
    if (s->ram_map) hv_vm_unmap(SEP_RAM_IPA, SEP_RAM_SIZE);
    if (s->rom_map) hv_vm_unmap(SEP_ROM_IPA, SEP_ROM_SIZE);
    if (s->tz0 && s->tz0 != MAP_FAILED) munmap(s->tz0, SEP_TZ0_SIZE);
    if (s->ram && s->ram != MAP_FAILED) munmap(s->ram, SEP_RAM_SIZE);
    if (s->rom && s->rom != MAP_FAILED) munmap(s->rom, SEP_ROM_SIZE);
    free(s->img4); free(s->storage); free(s->storage_path);
    pthread_cond_destroy(&s->rx_ap_cv); pthread_cond_destroy(&s->rx_sep_cv); pthread_cond_destroy(&s->ready_cv);
    pthread_mutex_destroy(&s->spi_lock); pthread_mutex_destroy(&s->lock);
    free(s);
}

uint64_t vphone_sep_mmio_read(vphone_sep_t *s, uint64_t ipa, uint32_t sz) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return 0;
    atomic_fetch_add(&s->r_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    return (off >= 0x100 && off <= 0x10c) ? mbox_slot_r(s, 0, off, sz ? sz : 8u) : mbox_reg_r(s, 0, off);
}

void vphone_sep_mmio_write(vphone_sep_t *s, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return;
    atomic_fetch_add(&s->w_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (off >= 0x200 && off <= 0x20c) mbox_slot_w(s, 0, off, sz ? sz : 8u, val);
    else mbox_reg_w(s, 0, off, (uint32_t)val);
}

bool vphone_sep_handle_isv0(vphone_sep_t *s, hv_vcpu_t ap, uint64_t ipa, uint32_t insn) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return false;
    isv0_t op;
    if (!decode_isv0(insn, &op)) return false;
    atomic_fetch_add(&s->isv0_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (op.pair && op.sz == 8 && op.load && off == 0x100) {
        uint64_t lo = 0, hi = 0; mbox_pop(s, 0, &lo, &hi); set_g(ap, op.rt1, lo); set_g(ap, op.rt2, hi);
    } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
        mbox_push(s, 1, get_g(ap, op.rt1), get_g(ap, op.rt2));
    } else if (!op.pair) {
        if (op.load) set_g(ap, op.rt1, vphone_sep_mmio_read(s, ipa, op.sz));
        else vphone_sep_mmio_write(s, ipa, op.sz, get_g(ap, op.rt1));
    } else {
        return false;
    }
    if (op.wb && op.rn < 31) set_g(ap, op.rn, (uint64_t)((int64_t)get_g(ap, op.rn) + op.wb));
    return true;
}

void vphone_sep_repulse_irq(vphone_sep_t *s) {
    if (!s || !s->spi_cb) return;
    pthread_mutex_lock(&s->lock);
    bool pending = (s->mbox[0].count > 0) && ((s->mbox[0].irq_en & (1u << 4)) != 0);
    pthread_mutex_unlock(&s->lock);
    if (pending) {
        pthread_mutex_lock(&s->spi_lock);
        s->spi_cb(VPHONE_SPI_SEP_RX, false, s->spi_ctx);
        s->spi_cb(VPHONE_SPI_SEP_RX, true, s->spi_ctx);
        s->spi52 = true;
        pthread_mutex_unlock(&s->spi_lock);
    }
}

void vphone_sep_get_stats(const vphone_sep_t *s, uint64_t *r_cnt, uint64_t *w_cnt,
                          uint64_t *isv0_cnt, uint64_t *msgs, bool *in_tz0, uint64_t *last_pc) {
    if (!s) return;
    if (r_cnt) *r_cnt = atomic_load(&s->r_cnt);
    if (w_cnt) *w_cnt = atomic_load(&s->w_cnt);
    if (isv0_cnt) *isv0_cnt = atomic_load(&s->isv0_cnt);
    if (msgs) *msgs = atomic_load(&s->msgs);
    if (in_tz0) *in_tz0 = s->in_tz0;
    if (last_pc) *last_pc = s->last_pc;
}

/* ==================== Part 2: Multi-vCPU SMP & PSCI Manager ==================== */

enum { SMP_OFF = 0, SMP_PENDING = 1, SMP_ON = 2 };

typedef struct {
    vphone_smp_t *smp;
    uint32_t id;
    uint64_t mpidr, gicr, entry_pa, ctx_id;
    hv_vcpu_t vcpu;
    hv_vcpu_exit_t *ex;
    int state;
    bool created, th_on;
    pthread_t th;
} smp_cpu_t;

struct vphone_smp {
    uint32_t ncpus, ready;
    vphone_smp_run_fn run_fn;
    void *user_ctx;
    smp_cpu_t c[VPHONE_MAX_AP_CPUS];
    pthread_mutex_t lock;
    pthread_cond_t ready_cv, wake_cv;
    int err;
    atomic_int stop;
};

static void *smp_worker(void *arg) {
    smp_cpu_t *c = (smp_cpu_t *)arg;
    vphone_smp_t *smp = c->smp;
    hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
    hv_vcpu_config_t cfg = hv_vcpu_config_create();
    hv_return_t r = hv_vcpu_create(&v, &ex, cfg);
    os_release(cfg);
    if (r != HV_SUCCESS) {
        pthread_mutex_lock(&smp->lock);
        if (!smp->err) smp->err = (int)r;
        smp->ready++; pthread_cond_broadcast(&smp->ready_cv);
        pthread_mutex_unlock(&smp->lock);
        return NULL;
    }
    hv_vcpu_set_sys_reg(v, HV_SYS_REG_MPIDR_EL1, c->mpidr);
    hv_ipa_t rb = 0;
    if (hv_gic_get_redistributor_base(v, &rb) == HV_SUCCESS) c->gicr = rb;

    pthread_mutex_lock(&smp->lock);
    c->vcpu = v; c->ex = ex; c->created = true;
    smp->ready++; pthread_cond_broadcast(&smp->ready_cv);
    while (!atomic_load(&smp->stop)) {
        while (!atomic_load(&smp->stop) && c->state != SMP_PENDING)
            pthread_cond_wait(&smp->wake_cv, &smp->lock);
        if (atomic_load(&smp->stop)) break;
        uint64_t entry = c->entry_pa, cid = c->ctx_id;
        c->state = SMP_ON;
        pthread_cond_broadcast(&smp->wake_cv);
        pthread_mutex_unlock(&smp->lock);

        for (int i = 1; i < 31; i++) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + i), 0ULL);
        hv_vcpu_set_reg(v, HV_REG_X0, cid);
        hv_vcpu_set_reg(v, HV_REG_PC, entry);
        hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
        if (smp->run_fn) smp->run_fn(c->id, v, ex, entry, cid, smp->user_ctx);

        pthread_mutex_lock(&smp->lock);
        c->state = SMP_OFF;
        pthread_cond_broadcast(&smp->wake_cv);
    }
    c->created = false;
    pthread_mutex_unlock(&smp->lock);
    hv_vcpu_destroy(v);
    return NULL;
}

vphone_smp_t *vphone_smp_create(uint32_t num_cpus, vphone_smp_run_fn run_fn, void *user_ctx) {
    if (!num_cpus || num_cpus > VPHONE_MAX_AP_CPUS) return NULL;
    vphone_smp_t *smp = calloc(1, sizeof(*smp));
    if (!smp) return NULL;
    smp->ncpus = num_cpus; smp->run_fn = run_fn; smp->user_ctx = user_ctx;
    pthread_mutex_init(&smp->lock, NULL);
    pthread_cond_init(&smp->ready_cv, NULL);
    pthread_cond_init(&smp->wake_cv, NULL);
    smp->c[0].smp = smp; smp->c[0].id = 0; smp->c[0].mpidr = 0x80000000ULL; smp->c[0].state = SMP_ON;
    for (uint32_t i = 1; i < num_cpus; i++) {
        smp->c[i].smp = smp; smp->c[i].id = i; smp->c[i].mpidr = 0x80000000ULL | i;
        if (pthread_create(&smp->c[i].th, NULL, smp_worker, &smp->c[i]) != 0) { vphone_smp_destroy(smp); return NULL; }
        smp->c[i].th_on = true;
    }
    pthread_mutex_lock(&smp->lock);
    while (smp->ready < num_cpus - 1) pthread_cond_wait(&smp->ready_cv, &smp->lock);
    int err = smp->err;
    pthread_mutex_unlock(&smp->lock);
    if (err) { vphone_smp_destroy(smp); return NULL; }
    return smp;
}

void vphone_smp_register_cpu0(vphone_smp_t *smp, hv_vcpu_t vcpu, uint64_t gicr_base) {
    if (!smp) return;
    pthread_mutex_lock(&smp->lock);
    smp->c[0].vcpu = vcpu; smp->c[0].gicr = gicr_base; smp->c[0].created = true;
    pthread_mutex_unlock(&smp->lock);
}

uint64_t vphone_smp_get_gicr(const vphone_smp_t *smp, uint32_t id) {
    return (smp && id < smp->ncpus) ? smp->c[id].gicr : 0ULL;
}

void vphone_smp_kick_all(vphone_smp_t *smp) {
    if (!smp) return;
    hv_vcpu_t list[VPHONE_MAX_AP_CPUS]; uint32_t n = 0;
    pthread_mutex_lock(&smp->lock);
    pthread_cond_broadcast(&smp->wake_cv);
    for (uint32_t i = 0; i < smp->ncpus; i++) if (smp->c[i].created) list[n++] = smp->c[i].vcpu;
    pthread_mutex_unlock(&smp->lock);
    if (n) hv_vcpus_exit(list, n);
}

void vphone_smp_destroy(vphone_smp_t *smp) {
    if (!smp) return;
    atomic_store(&smp->stop, 1);
    vphone_smp_kick_all(smp);
    for (uint32_t i = 1; i < smp->ncpus; i++) if (smp->c[i].th_on) { pthread_join(smp->c[i].th, NULL); smp->c[i].th_on = false; }
    pthread_cond_destroy(&smp->wake_cv); pthread_cond_destroy(&smp->ready_cv); pthread_mutex_destroy(&smp->lock);
    free(smp);
}

static int smp_find(vphone_smp_t *smp, uint64_t mpidr) {
    uint64_t aff = mpidr & 0xff00ffffffULL;
    for (uint32_t i = 0; i < smp->ncpus; i++) if ((smp->c[i].mpidr & 0xff00ffffffULL) == aff) return (int)i;
    return -1;
}

uint64_t vphone_smp_handle_psci(vphone_smp_t *smp, uint32_t caller_cpu,
                                uint64_t fn, uint64_t x1, uint64_t x2, uint64_t x3, bool *out_shutdown) {
    if (out_shutdown) *out_shutdown = false;
    switch (fn) {
    case 0x80000000ULL: return 0x00010002ULL; /* SMCCC_VERSION v1.2 */
    case 0x84000000ULL: return 0x00010001ULL; /* PSCI_VERSION v1.1 */
    case 0x8400000aULL: /* PSCI_FEATURES */
        switch (x1) {
        case 0x84000000ULL: case 0x84000002ULL: case 0x84000003ULL: case 0xc4000003ULL:
        case 0x84000004ULL: case 0xc4000004ULL: case 0x84000008ULL: case 0x84000009ULL: case 0x8400000aULL:
            return 0ULL;
        default: return (uint64_t)-1LL;
        }
    case 0x84000003ULL: case 0xc4000003ULL: { /* PSCI_CPU_ON */
        if (!smp) return (uint64_t)-2LL;
        pthread_mutex_lock(&smp->lock);
        int idx = smp_find(smp, x1);
        uint64_t ret = (uint64_t)-2LL;
        if (idx >= 0 && smp->c[idx].created) {
            if (smp->c[idx].state == SMP_ON) ret = (uint64_t)-4LL;
            else if (smp->c[idx].state == SMP_PENDING) ret = (uint64_t)-5LL;
            else { smp->c[idx].entry_pa = x2; smp->c[idx].ctx_id = x3; smp->c[idx].state = SMP_PENDING;
                   pthread_cond_broadcast(&smp->wake_cv); ret = 0ULL; }
        }
        pthread_mutex_unlock(&smp->lock);
        return ret;
    }
    case 0x84000002ULL: /* PSCI_CPU_OFF */
        if (!smp || !caller_cpu || caller_cpu >= smp->ncpus) return (uint64_t)-3LL;
        pthread_mutex_lock(&smp->lock); smp->c[caller_cpu].state = SMP_OFF;
        pthread_cond_broadcast(&smp->wake_cv); pthread_mutex_unlock(&smp->lock);
        return 0ULL;
    case 0x84000004ULL: case 0xc4000004ULL: { /* PSCI_AFFINITY_INFO */
        if (!smp) return (uint64_t)-2LL;
        pthread_mutex_lock(&smp->lock);
        int idx = smp_find(smp, x1);
        int st = (idx >= 0) ? smp->c[idx].state : -1;
        pthread_mutex_unlock(&smp->lock);
        return (st < 0) ? (uint64_t)-2LL : (st == SMP_ON ? 0ULL : (st == SMP_PENDING ? 2ULL : 1ULL));
    }
    case 0x84000008ULL: case 0x84000009ULL:
        if (out_shutdown) *out_shutdown = true;
        return 0ULL;
    default: return (uint64_t)-1LL;
    }
}

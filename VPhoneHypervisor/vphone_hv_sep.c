#define _DARWIN_C_SOURCE
#include "vphone_hv.h"
#include "vphone_hv_embed.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <sched.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

#define SEP_ROM_IPA        0x02000000ULL
#define SEP_ROM_SIZE       0x00050000ULL
#define SEP_RAM_IPA        0x04020000ULL
#define SEP_RAM_SIZE       0x00030000ULL
#define SEP_TZ0_IPA        0x06000000ULL
#define SEP_TZ0_SIZE       0x04000000ULL
#define SEP_MBOX_SIZE      0x00001000ULL
#define SEP_ACFG_IPA       0x00400000ULL
#define SEP_AES_IPA        0x00600000ULL
#define SEP_VSTR_IPA       0x30020000ULL
#define SEP_DART_IPA       0x25d2c0000ULL
#define SEP_PLAT_IPA       0x30400000ULL
#define SEP_CFG_SINK_IPA   0x30600000ULL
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

typedef struct {
    atomic_flag lock;
    mbox_side_t mbox[2]; /* 0 = AP inbox (from SEP), 1 = SEP inbox (from AP) */
    atomic_int stop, in_tz0, started, start_rc, preboot_done, preboot_rc, paused_req, paused_ack;
    atomic_ullong r_cnt, w_cnt, isv0_cnt, msgs, last_pc;
    uint64_t preboot_stage_pa, ecid;
} sep_shm_t;

static inline void shm_lock(sep_shm_t *shm) {
    while (atomic_flag_test_and_set_explicit(&shm->lock, memory_order_acquire)) {
        sched_yield();
    }
}
static inline void shm_unlock(sep_shm_t *shm) {
    atomic_flag_clear_explicit(&shm->lock, memory_order_release);
}

typedef struct { uint64_t page; uint8_t data[0x4000]; bool used; } mmio_pg_t;
typedef struct { uint32_t key; uint64_t val; bool used; } sysreg_t;

typedef struct {
    sep_shm_t *shm;
    uint8_t *ap_ram, *rom, *ram, *tz0, *img4, *storage;
    uint64_t ap_base, ap_size;
    size_t img4_len;
    char *storage_path;
    int cmd_rd, evt_wr;
    pthread_mutex_t wake_lock, spi_lock;
    pthread_cond_t rx_sep_cv, rx_ap_cv;
    hv_vcpu_t vcpu;
    bool vcpu_ok, th_on, phase2_done, sep_spi52, sep_spi53;
    pthread_t th;
    uint32_t cfg_sink[0x400], plat_regs[0x400], vstr_en, vstr_done;
    mmio_pg_t pages[MAX_MMIO_PAGES];
    sysreg_t sregs[MAX_SYSREG_SLOTS];
} sep_child_t;

struct vphone_sep {
    sep_shm_t *shm;
    uint8_t *ap_ram;
    uint64_t ap_base, ap_size;
    uint8_t *img4;
    size_t img4_len;
    vphone_spi_fn spi_cb;
    void *spi_ctx;
    pthread_mutex_t spi_lock;
    bool spi52, spi53, evt_on;
    pid_t child_pid;
    int cmd_wr, evt_rd;
    pthread_t evt_th;
};

static inline uint64_t get_g(hv_vcpu_t v, int r) {
    uint64_t x = 0; if ((unsigned)r < 31u) hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + r), &x); return x;
}
static inline void set_g(hv_vcpu_t v, int r, uint64_t x) {
    if ((unsigned)r < 31u) hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), x);
}

static inline void poke_fd(int fd, char c) {
    if (fd >= 0) { ssize_t r = write(fd, &c, 1); (void)r; }
}

static void ap_sync_spi(vphone_sep_t *s) {
    if (!s || !s->spi_cb) return;
    shm_lock(s->shm);
    bool v52 = ((s->shm->mbox[0].irq_en & (1u << 4)) != 0) && (s->shm->mbox[0].count > 0);
    bool v53 = ((s->shm->mbox[0].irq_en & (1u << 5)) != 0) && (s->shm->mbox[1].count == 0);
    shm_unlock(s->shm);
    pthread_mutex_lock(&s->spi_lock);
    if (v52 != s->spi52) { s->spi52 = v52; s->spi_cb(VPHONE_SPI_SEP_RX, v52, s->spi_ctx); }
    if (v53 != s->spi53) { s->spi53 = v53; s->spi_cb(VPHONE_SPI_SEP_TX, v53, s->spi_ctx); }
    pthread_mutex_unlock(&s->spi_lock);
}

static void child_sync_spi(sep_child_t *c) {
    if (!atomic_load(&c->shm->in_tz0)) return;
    shm_lock(c->shm);
    bool v52 = ((c->shm->mbox[1].irq_en & (1u << 4)) != 0) && (c->shm->mbox[1].count > 0);
    bool v53 = ((c->shm->mbox[1].irq_en & (1u << 5)) != 0) && (c->shm->mbox[0].count == 0);
    shm_unlock(c->shm);
    pthread_mutex_lock(&c->spi_lock);
    if (v52 != c->sep_spi52) { c->sep_spi52 = v52; hv_gic_set_spi(VPHONE_SPI_SEP_RX, v52); }
    if (v53 != c->sep_spi53) { c->sep_spi53 = v53; hv_gic_set_spi(VPHONE_SPI_SEP_TX, v53); }
    pthread_mutex_unlock(&c->spi_lock);
}

static uint8_t *child_ipa_range(sep_child_t *c, uint64_t ipa, size_t len, bool writable) {
    if (!writable && ipa >= SEP_ROM_IPA && len <= SEP_ROM_SIZE && (ipa - SEP_ROM_IPA) <= SEP_ROM_SIZE - len)
        return c->rom + (ipa - SEP_ROM_IPA);
    if (ipa >= SEP_RAM_IPA && len <= SEP_RAM_SIZE && (ipa - SEP_RAM_IPA) <= SEP_RAM_SIZE - len)
        return c->ram + (ipa - SEP_RAM_IPA);
    if (ipa >= SEP_TZ0_IPA && len <= SEP_TZ0_SIZE && (ipa - SEP_TZ0_IPA) <= SEP_TZ0_SIZE - len)
        return c->tz0 + (ipa - SEP_TZ0_IPA);
    if (c->ap_ram && ipa >= c->ap_base && len <= c->ap_size && (ipa - c->ap_base) <= c->ap_size - len)
        return c->ap_ram + (ipa - c->ap_base);
    return NULL;
}

static uint8_t *child_ipa_ptr(sep_child_t *c, uint64_t ipa) {
    return child_ipa_range(c, ipa, 1, false);
}

static bool sep_va_to_ipa(sep_child_t *c, hv_vcpu_t v, uint64_t va, uint64_t *out) {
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
        uint8_t *ep = child_ipa_ptr(c, tbl + (((va >> shift) & ((1ULL << bits) - 1)) << 3));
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

static void shm_mbox_push(sep_shm_t *shm, int dst, uint64_t lo, uint64_t hi) {
    shm_lock(shm);
    mbox_side_t *d = &shm->mbox[dst];
    if (d->count < MBOX_Q_CAP) {
        d->q[d->tail][0] = lo; d->q[d->tail][1] = hi;
        d->tail = (d->tail + 1) % MBOX_Q_CAP;
        d->count++;
        d->raw_status |= (1u << 4);
    }
    shm_unlock(shm);
    atomic_fetch_add(&shm->msgs, 1);
}

static bool shm_mbox_pop(sep_shm_t *shm, int side, uint64_t *lo, uint64_t *hi) {
    bool ok = false;
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (m->count > 0) {
        *lo = m->q[m->head][0]; *hi = m->q[m->head][1];
        m->head = (m->head + 1) % MBOX_Q_CAP;
        if (--m->count == 0) m->raw_status &= ~(1u << 4);
        ok = true;
    } else { *lo = 0; *hi = 0; }
    shm_unlock(shm);
    return ok;
}

static uint64_t shm_slot_r(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, bool *popped) {
    uint64_t lo = 0, hi = 0, v = 0;
    *popped = false;
    if (sz == 4) {
        if (off == 0x100) {
            shm_lock(shm);
            mbox_side_t *m = &shm->mbox[side];
            if (m->count > 0) { lo = m->q[m->head][0]; hi = m->q[m->head][1]; }
            m->rx_lo = lo; m->rx_hi = hi;
            shm_unlock(shm);
            return (uint32_t)lo;
        }
        shm_lock(shm);
        mbox_side_t *m = &shm->mbox[side];
        if (off == 0x104) v = (uint32_t)(m->rx_lo >> 32);
        else if (off == 0x108) v = (uint32_t)m->rx_hi;
        else if (off == 0x10c) v = (uint32_t)(m->rx_hi >> 32);
        shm_unlock(shm);
        if (off == 0x10c) { shm_mbox_pop(shm, side, &lo, &hi); *popped = true; }
        return v;
    }
    if (off == 0x100) {
        shm_mbox_pop(shm, side, &lo, &hi); *popped = true;
        shm_lock(shm); shm->mbox[side].rx_lo = lo; shm->mbox[side].rx_hi = hi; shm_unlock(shm);
        return lo;
    }
    if (off == 0x108) { shm_lock(shm); v = shm->mbox[side].rx_hi; shm_unlock(shm); }
    return v;
}

static bool shm_slot_w(sep_shm_t *shm, int side, uint64_t off, uint32_t sz, uint64_t val, uint64_t *out_lo, uint64_t *out_hi) {
    bool push = false;
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (sz == 4) {
        if (off == 0x200) m->tx_lo = (m->tx_lo & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x204) m->tx_lo = (m->tx_lo & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32);
        else if (off == 0x208) m->tx_hi = (m->tx_hi & ~0xffffffffULL) | (uint32_t)val;
        else if (off == 0x20c) { m->tx_hi = (m->tx_hi & 0xffffffffULL) | ((uint64_t)(uint32_t)val << 32); *out_lo = m->tx_lo; *out_hi = m->tx_hi; push = true; }
    } else {
        if (off == 0x200) { m->tx_lo = val; m->tx_hi = 0; }
        else if (off == 0x208) { m->tx_hi = val; *out_lo = m->tx_lo; *out_hi = val; push = true; }
    }
    shm_unlock(shm);
    return push;
}

static uint32_t shm_reg_r(sep_shm_t *shm, int side, uint64_t off) {
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side], *p = &shm->mbox[side ^ 1];
    uint32_t v = 0;
    if (off == 0x10) v = m->ctrl;
    else if (off == 0x14) v = m->raw_status;
    else if (off == 0x18) v = m->irq_en;
    else if (off == 0x1c) v = (m->count == 0) ? (1u << 17) : ((uint32_t)(m->count < 15 ? m->count : 15) << 20);
    else if (off == 0x20) v = (p->count >= MBOX_Q_CAP) ? (1u << 16) : (1u << 17);
    shm_unlock(shm);
    return v;
}

static void shm_reg_w(sep_shm_t *shm, int side, uint64_t off, uint32_t val) {
    shm_lock(shm);
    mbox_side_t *m = &shm->mbox[side];
    if (off == 0x10) { m->ctrl = val; if (val & 1u) m->raw_status |= (1u << 31); }
    else if (off == 0x14) {
        if (val & (1u << 31)) m->raw_status |= (1u << 31);
        if ((val & (1u << 4)) && m->count == 0) m->raw_status &= ~(1u << 4);
        if (val & (1u << 5)) m->raw_status &= ~(1u << 5);
    } else if (off == 0x18) {
        m->irq_en = val;
    }
    shm_unlock(shm);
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

static mmio_pg_t *find_pg(sep_child_t *c, uint64_t page) {
    mmio_pg_t *empty = NULL;
    for (int i = 0; i < MAX_MMIO_PAGES; i++) {
        if (c->pages[i].used && c->pages[i].page == page) return &c->pages[i];
        if (!c->pages[i].used && !empty) empty = &c->pages[i];
    }
    if (empty) { empty->used = true; empty->page = page; memset(empty->data, 0, sizeof(empty->data)); }
    return empty;
}

static void vstr_exec(sep_child_t *c, uint64_t ring_pa) {
    typedef struct __attribute__((packed)) { uint64_t addr; uint32_t len; uint16_t cnt; uint16_t flags; } vd_t;
    uint8_t *rp = child_ipa_range(c, ring_pa, sizeof(vd_t) * 3, false);
    if (!rp || !c->storage) { c->vstr_done = 1; return; }
    vd_t d[3]; memcpy(d, rp, sizeof(d));
    uint8_t *hdr = (d[0].len >= 16U) ? child_ipa_range(c, d[0].addr, 16U, false) : NULL;
    uint8_t *buf = child_ipa_range(c, d[1].addr, d[1].len, true);
    uint8_t *st  = (d[2].len >= 1U)  ? child_ipa_range(c, d[2].addr, 1U, true) : NULL;
    uint8_t rc = 1;
    if (hdr && buf) {
        uint32_t op = 0; uint64_t sec = 0;
        memcpy(&op, hdr, 4); memcpy(&sec, hdr + 8, 8);
        if (sec <= SEP_STORAGE_SIZE / 512ULL) {
            uint64_t off = sec * 512ULL;
            if (d[1].len <= SEP_STORAGE_SIZE - off) {
                if (op == 0) memcpy(buf, c->storage + off, d[1].len);
                else memcpy(c->storage + off, buf, d[1].len);
                rc = 0;
            }
        }
    }
    if (st) *st = rc;
    c->vstr_done = 1;
}

static uint64_t scratch_r(sep_child_t *c, uint64_t ipa, uint32_t sz) {
    uint64_t v = 0;
    if (ipa >= SEP_ACFG_IPA && ipa < SEP_ACFG_IPA + 0x100000ULL) {
        uint64_t o = ipa - SEP_ACFG_IPA, ecid = c->shm->ecid ? c->shm->ecid : 12984840477621954626ULL;
        if (o == 0x00) v = 0x32b3ULL;
        else if (o == 0x08 || o == 0x0c) v = 1ULL;
        else if (o == 0x10) v = 0xfe01ULL;
        else if (o == 0x14) v = 0x90ULL;
        else if (o == 0x18) v = ecid & 0xffffffffULL;
        else if (o == 0x1c) v = ecid >> 32;
        else if (o == 0x2c || o == 0x38) v = (uint64_t)arc4random();
    } else if (ipa >= SEP_VSTR_IPA && ipa < SEP_VSTR_IPA + 0x4000ULL) {
        uint64_t o = ipa - SEP_VSTR_IPA;
        if (o == 0x00) v = 1ULL;
        else if (o == 0x04) v = 2ULL;
        else if (o == 0x08) v = 0x100ULL;
        else if (o == 0x10) v = c->vstr_done;
        else if (o == 0x100) v = SEP_STORAGE_SIZE / 512ULL;
        else if (o == 0x114) v = 512ULL;
        else if (o == 0x400) v = c->vstr_en;
    } else if (ipa >= SEP_CFG_SINK_IPA && ipa + sz <= SEP_CFG_SINK_IPA + 0x1000ULL) {
        memcpy(&v, (uint8_t *)c->cfg_sink + (ipa - SEP_CFG_SINK_IPA), sz);
    } else if (ipa >= SEP_PLAT_IPA && ipa + sz <= SEP_PLAT_IPA + 0x1000ULL) {
        memcpy(&v, (uint8_t *)c->plat_regs + (ipa - SEP_PLAT_IPA), sz);
    } else if (ipa >= SEP_DART_IPA && ipa < SEP_DART_IPA + 0x4000ULL) {
        v = ((ipa - SEP_DART_IPA) == 0x1000ULL) ? 2ULL : 0ULL;
    } else {
        mmio_pg_t *pg = find_pg(c, ipa & ~0x3fffULL);
        if (pg && (ipa & 0x3fffULL) + sz <= sizeof(pg->data)) memcpy(&v, pg->data + (ipa & 0x3fffULL), sz);
    }
    return v;
}

static void scratch_w(sep_child_t *c, uint64_t ipa, uint32_t sz, uint64_t v) {
    if (ipa >= SEP_VSTR_IPA && ipa < SEP_VSTR_IPA + 0x4000ULL) {
        uint64_t o = ipa - SEP_VSTR_IPA;
        if (o == 0x400) c->vstr_en = (uint32_t)v;
        else if (o == 0x408) vstr_exec(c, v);
        return;
    }
    if (ipa >= SEP_CFG_SINK_IPA && ipa + sz <= SEP_CFG_SINK_IPA + 0x1000ULL) {
        memcpy((uint8_t *)c->cfg_sink + (ipa - SEP_CFG_SINK_IPA), &v, sz);
    } else if (ipa >= SEP_PLAT_IPA && ipa + sz <= SEP_PLAT_IPA + 0x1000ULL) {
        memcpy((uint8_t *)c->plat_regs + (ipa - SEP_PLAT_IPA), &v, sz);
    } else {
        mmio_pg_t *pg = find_pg(c, ipa & ~0x3fffULL);
        if (pg && (ipa & 0x3fffULL) + sz <= sizeof(pg->data)) memcpy(pg->data + (ipa & 0x3fffULL), &v, sz);
    }
}

static sysreg_t *find_sr(sep_child_t *c, uint32_t key) {
    sysreg_t *empty = NULL;
    for (int i = 0; i < MAX_SYSREG_SLOTS; i++) {
        if (c->sregs[i].used && c->sregs[i].key == key) return &c->sregs[i];
        if (!c->sregs[i].used && !empty) empty = &c->sregs[i];
    }
    if (empty) { empty->used = true; empty->key = key; empty->val = 0; }
    return empty;
}

static void child_push_to_ap(sep_child_t *c, uint64_t lo, uint64_t hi) {
    shm_mbox_push(c->shm, 0, lo, hi);
    pthread_mutex_lock(&c->wake_lock);
    pthread_cond_broadcast(&c->rx_ap_cv);
    pthread_mutex_unlock(&c->wake_lock);
    child_sync_spi(c);
    poke_fd(c->evt_wr, 'I');
}

static void *sep_vcpu_thread(void *arg) {
    sep_child_t *c = (sep_child_t *)arg;
    hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
    hv_vcpu_config_t cfg = hv_vcpu_config_create();
    hv_return_t r = hv_vcpu_create(&v, &ex, cfg);
    os_release(cfg);
    if (r != HV_SUCCESS) {
        atomic_store(&c->shm->start_rc, (int)r);
        atomic_store(&c->shm->started, 1);
        return NULL;
    }
    hv_vcpu_set_sys_reg(v, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
    hv_ipa_t rb = 0; (void)hv_gic_get_redistributor_base(v, &rb);
    hv_vcpu_set_reg(v, HV_REG_PC, SEP_ROM_IPA);
    hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);

    pthread_mutex_lock(&c->wake_lock);
    c->vcpu = v; c->vcpu_ok = true;
    pthread_mutex_unlock(&c->wake_lock);
    atomic_store(&c->shm->start_rc, 0);
    atomic_store(&c->shm->started, 1);

    while (!atomic_load(&c->shm->stop)) {
        if (atomic_load_explicit(&c->shm->paused_req, memory_order_acquire)) {
            atomic_store_explicit(&c->shm->paused_ack, 1, memory_order_release);
            pthread_mutex_lock(&c->wake_lock);
            while (atomic_load_explicit(&c->shm->paused_req, memory_order_acquire) &&
                   !atomic_load_explicit(&c->shm->stop, memory_order_acquire)) {
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 50000000L;
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&c->rx_sep_cv, &c->wake_lock, &ts);
            }
            pthread_mutex_unlock(&c->wake_lock);
            atomic_store_explicit(&c->shm->paused_ack, 0, memory_order_release);
            continue;
        }
        if (hv_vcpu_run(v) != HV_SUCCESS) break;
        uint64_t pc = 0; hv_vcpu_get_reg(v, HV_REG_PC, &pc);
        atomic_store(&c->shm->last_pc, pc);
        if (!atomic_load(&c->shm->in_tz0) && ((pc >= SEP_TZ0_IPA && pc < SEP_TZ0_IPA + SEP_TZ0_SIZE) || pc >= 0xffffffff00000000ULL)) {
            atomic_store(&c->shm->in_tz0, 1);
            printf("[SEPOS] Entered TZ0 pc=0x%llx\n", (unsigned long long)pc);
            child_sync_spi(c);
        }
        if (ex->reason == HV_EXIT_REASON_CANCELED) continue;
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) { hv_vcpu_set_vtimer_mask(v, true); continue; }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) break;

        uint64_t syn = ex->exception.syndrome;
        uint32_t ec = (uint32_t)((syn >> 26) & 0x3fULL);
        if (ec == 0x01) {
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
            child_sync_spi(c);
            pthread_mutex_lock(&c->wake_lock);
            shm_lock(c->shm);
            int cnt = c->shm->mbox[1].count;
            shm_unlock(c->shm);
            if (!atomic_load(&c->shm->stop) && cnt == 0) {
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 2000000L;
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&c->rx_sep_cv, &c->wake_lock, &ts);
            }
            pthread_mutex_unlock(&c->wake_lock);
            child_sync_spi(c);
        } else if (ec == 0x16) {
            set_g(v, 0, 0);
        } else if (ec == 0x17) {
            set_g(v, 0, 0); hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else if (ec == 0x18) {
            uint32_t rt = (uint32_t)((syn >> 5) & 31ULL);
            uint32_t key = (uint32_t)((((syn >> 20) & 3) << 14) | (((syn >> 14) & 7) << 11) |
                                      (((syn >> 10) & 15) << 7) | (((syn >> 1) & 15) << 3) | ((syn >> 17) & 7));
            sysreg_t *sr = find_sr(c, key);
            if (syn & 1ULL) set_g(v, (int)rt, sr ? sr->val : 0ULL);
            else if (sr) sr->val = get_g(v, (int)rt);
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else if (ec == 0x24) {
            uint64_t ipa = ex->exception.physical_address;
            bool is_mb = (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE);
            uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
            if (!((syn >> 24) & 1ULL)) {
                uint64_t pc_ipa = 0; uint32_t insn = 0;
                if (sep_va_to_ipa(c, v, pc, &pc_ipa)) {
                    uint8_t *p = child_ipa_ptr(c, pc_ipa); if (p) memcpy(&insn, p, 4);
                }
                isv0_t op;
                if (decode_isv0(insn, &op)) {
                    if (is_mb) {
                        if (op.pair && op.sz == 8 && op.load && off == 0x100) {
                            uint64_t lo = 0, hi = 0; shm_mbox_pop(c->shm, 1, &lo, &hi);
                            set_g(v, op.rt1, lo); set_g(v, op.rt2, hi);
                            child_sync_spi(c); poke_fd(c->evt_wr, 'I');
                        } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
                            child_push_to_ap(c, get_g(v, op.rt1), get_g(v, op.rt2));
                        } else if (!op.pair && op.load) {
                            if (off >= 0x100 && off <= 0x10c) {
                                bool pop = false; set_g(v, op.rt1, shm_slot_r(c->shm, 1, off, op.sz, &pop));
                                if (pop) { child_sync_spi(c); poke_fd(c->evt_wr, 'I'); }
                            } else {
                                set_g(v, op.rt1, shm_reg_r(c->shm, 1, off));
                            }
                        } else if (!op.pair) {
                            uint64_t wv = get_g(v, op.rt1);
                            if (off >= 0x200 && off <= 0x20c) {
                                uint64_t lo = 0, hi = 0;
                                if (shm_slot_w(c->shm, 1, off, op.sz, wv, &lo, &hi)) child_push_to_ap(c, lo, hi);
                            } else { shm_reg_w(c->shm, 1, off, (uint32_t)wv); child_sync_spi(c); }
                        }
                    } else if (op.pair) {
                        if (op.load) { set_g(v, op.rt1, scratch_r(c, ipa, op.sz)); set_g(v, op.rt2, scratch_r(c, ipa + op.sz, op.sz)); }
                        else { scratch_w(c, ipa, op.sz, get_g(v, op.rt1)); scratch_w(c, ipa + op.sz, op.sz, get_g(v, op.rt2)); }
                    } else {
                        if (op.load) set_g(v, op.rt1, scratch_r(c, ipa, op.sz));
                        else scratch_w(c, ipa, op.sz, get_g(v, op.rt1));
                    }
                    if (op.wb && op.rn < 31) set_g(v, op.rn, (uint64_t)((int64_t)get_g(v, op.rn) + op.wb));
                }
            } else {
                uint32_t sz = 1u << ((syn >> 22) & 3ULL), wnr = (uint32_t)((syn >> 6) & 1ULL);
                int srt = (int)((syn >> 16) & 31ULL);
                if (is_mb) {
                    if (wnr) {
                        uint64_t wv = get_g(v, srt);
                        if (off >= 0x200 && off <= 0x20c) {
                            uint64_t lo = 0, hi = 0;
                            if (shm_slot_w(c->shm, 1, off, sz, wv, &lo, &hi)) child_push_to_ap(c, lo, hi);
                        } else { shm_reg_w(c->shm, 1, off, (uint32_t)wv); child_sync_spi(c); }
                    } else if (off >= 0x100 && off <= 0x10c) {
                        bool pop = false; set_g(v, srt, shm_slot_r(c->shm, 1, off, sz, &pop));
                        if (pop) { child_sync_spi(c); poke_fd(c->evt_wr, 'I'); }
                    } else {
                        set_g(v, srt, shm_reg_r(c->shm, 1, off));
                    }
                } else {
                    if (wnr) scratch_w(c, ipa, sz, get_g(v, srt));
                    else set_g(v, srt, scratch_r(c, ipa, sz));
                }
            }
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
        } else {
            break;
        }
    }
    pthread_mutex_lock(&c->wake_lock); c->vcpu_ok = false; pthread_mutex_unlock(&c->wake_lock);
    hv_vcpu_destroy(v);
    return NULL;
}

static bool child_wait_ap(sep_child_t *c, uint64_t *lo, uint64_t *hi, uint32_t ms) {
    struct timespec dl; clock_gettime(CLOCK_REALTIME, &dl);
    dl.tv_sec += ms / 1000u; dl.tv_nsec += (long)(ms % 1000u) * 1000000L;
    if (dl.tv_nsec >= 1000000000L) { dl.tv_sec++; dl.tv_nsec -= 1000000000L; }
    pthread_mutex_lock(&c->wake_lock);
    for (;;) {
        if (shm_mbox_pop(c->shm, 0, lo, hi)) { pthread_mutex_unlock(&c->wake_lock); return true; }
        if (atomic_load(&c->shm->stop) || pthread_cond_timedwait(&c->rx_ap_cv, &c->wake_lock, &dl) == ETIMEDOUT) {
            bool ok = shm_mbox_pop(c->shm, 0, lo, hi);
            pthread_mutex_unlock(&c->wake_lock);
            return ok;
        }
    }
}

static int child_rpc(sep_child_t *c, uint8_t seq, uint8_t op, uint8_t arg, uint32_t pay, uint8_t tag, uint64_t *out) {
    uint64_t req = 0xffULL | ((uint64_t)seq << 8) | ((uint64_t)op << 16) | ((uint64_t)arg << 24) | ((uint64_t)pay << 32);
    shm_mbox_push(c->shm, 1, req, 0);
    pthread_mutex_lock(&c->wake_lock);
    pthread_cond_signal(&c->rx_sep_cv);
    hv_vcpu_t sv = c->vcpu; bool ok = c->vcpu_ok;
    pthread_mutex_unlock(&c->wake_lock);
    if (ok) hv_vcpus_exit(&sv, 1);
    uint64_t lo = 0, hi = 0;
    if (!child_wait_ap(c, &lo, &hi, 2000) || (lo & 0xffu) != 0xffu || ((lo >> 8) & 0xffu) != seq || ((lo >> 16) & 0xffu) != tag)
        return -1;
    if (out) *out = lo;
    return 0;
}

static int child_phase1(sep_child_t *c, uint8_t *seq_out, uint64_t *d2_out) {
    shm_reg_w(c->shm, 0, 0x10, 1u);
    shm_reg_w(c->shm, 0, 0x14, 1u << 31);
    uint64_t lo = 0, hi = 0, rep = 0;
    if (!child_wait_ap(c, &lo, &hi, 2000) || (lo & 0x00ff00ffULL) != 0x00d200ffULL || (uint32_t)(lo >> 32) != 1u) return -1;
    if (d2_out) *d2_out = lo;
    uint8_t seq = 1;
    if (child_rpc(c, seq++, 0x01, 0, 0, 0x65, &rep) || child_rpc(c, seq++, 0x02, 0, 0, 0x66, &rep) ||
        child_rpc(c, seq++, 0x03, 0, 0, 0x67, &rep) || (uint32_t)(rep >> 32) != 160u) return -1;
    for (uint8_t w = 0; w < 5; w++) if (child_rpc(c, seq++, 0x04, w, 0, 0x68, &rep)) return -1;
    if (child_rpc(c, seq++, 0x11, 0, 0x8000u, 0x75, &rep)) return -1;
    if (seq_out) *seq_out = seq;
    return 0;
}

static void child_start_vcpu(sep_child_t *c) {
    if (c->th_on) return;
    atomic_store(&c->shm->started, 0);
    if (pthread_create(&c->th, NULL, sep_vcpu_thread, c) != 0) {
        atomic_store(&c->shm->start_rc, -1); atomic_store(&c->shm->started, 1); return;
    }
    c->th_on = true;
    while (!atomic_load(&c->shm->started) && !atomic_load(&c->shm->stop)) usleep(1000);
}

static void sep_child_main(sep_shm_t *shm, uint8_t *ap_ram, uint64_t ap_base, uint64_t ap_size,
                           const char *opensep_path, const char *sepfw_path, const char *storage_path,
                           int cmd_rd, int evt_wr) {
    signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN); signal(SIGPIPE, SIG_IGN);
    sep_child_t c; memset(&c, 0, sizeof(c));
    c.shm = shm; c.ap_ram = ap_ram; c.ap_base = ap_base; c.ap_size = ap_size;
    c.cmd_rd = cmd_rd; c.evt_wr = evt_wr;
    pthread_mutex_init(&c.wake_lock, NULL); pthread_mutex_init(&c.spi_lock, NULL);
    pthread_cond_init(&c.rx_sep_cv, NULL); pthread_cond_init(&c.rx_ap_cv, NULL);

    size_t rlen = 0; uint8_t *rdata = read_bin(opensep_path, &rlen);
    if (!rdata || rlen > SEP_ROM_SIZE) _exit(1);
    c.rom = mmap(NULL, SEP_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    c.ram = mmap(NULL, SEP_RAM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    c.tz0 = mmap(NULL, SEP_TZ0_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (c.rom == MAP_FAILED || c.ram == MAP_FAILED || c.tz0 == MAP_FAILED) _exit(1);
    memcpy(c.rom, rdata, rlen); free(rdata);
    if (sepfw_path) c.img4 = wrap_im4p_as_img4(sepfw_path, &c.img4_len);
    if (storage_path) {
        c.storage_path = strdup(storage_path);
        c.storage = calloc(1, SEP_STORAGE_SIZE);
        FILE *f = fopen(storage_path, "rb");
        if (f && c.storage) { (void)fread(c.storage, 1, SEP_STORAGE_SIZE, f); fclose(f); }
    }

    if (hv_vm_create(NULL) != HV_SUCCESS) _exit(1);
    hv_gic_config_t gcfg = hv_gic_config_create();
    hv_gic_config_set_distributor_base(gcfg, VPHONE_GICD_BASE);
    hv_gic_config_set_redistributor_base(gcfg, VPHONE_GICR_BASE);
    if (hv_gic_create(gcfg) != HV_SUCCESS) _exit(1);
    if (hv_vm_map(c.rom, SEP_ROM_IPA, SEP_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) _exit(1);
    if (hv_vm_map(c.ram, SEP_RAM_IPA, SEP_RAM_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) _exit(1);
    if (hv_vm_map(c.tz0, SEP_TZ0_IPA, SEP_TZ0_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) _exit(1);
    if (c.ap_ram && hv_vm_map(c.ap_ram, c.ap_base, c.ap_size, HV_MEMORY_READ | HV_MEMORY_WRITE) != HV_SUCCESS) _exit(1);

    char cmd = 0;
    while (read(cmd_rd, &cmd, 1) == 1) {
        if (cmd == 'Q') break;
        if (cmd == 'S') {
            child_start_vcpu(&c);
            if (!c.phase2_done && atomic_load(&c.shm->start_rc) == 0) {
                c.phase2_done = true;
                uint64_t d2 = 0;
                if (child_phase1(&c, NULL, &d2) == 0) child_push_to_ap(&c, d2, 0);
            }
            atomic_store(&c.shm->preboot_rc, atomic_load(&c.shm->start_rc));
            atomic_store(&c.shm->preboot_done, 1);
        } else if (cmd == 'P') {
            int rc = -1;
            uint64_t sp = c.shm->preboot_stage_pa;
            uint8_t *dst = (c.img4 && c.img4_len) ? child_ipa_range(&c, sp, c.img4_len, true) : NULL;
            if (c.img4 && dst && !(sp & 0x3fffULL) && !(sp >> 32)) {
                memcpy(dst, c.img4, c.img4_len);
                atomic_thread_fence(memory_order_seq_cst);
                child_start_vcpu(&c);
                c.phase2_done = true;
                uint8_t seq = 1; uint64_t rep = 0, lo = 0, hi = 0, d2 = 0;
                if (atomic_load(&c.shm->start_rc) == 0 && child_phase1(&c, &seq, &d2) == 0 &&
                    child_rpc(&c, seq++, 0x05, 0, 0, 0x69, &rep) == 0 &&
                    child_wait_ap(&c, &lo, &hi, 3000) && (lo & 0x00ff00ffULL) == 0x00d200ffULL && (uint32_t)(lo >> 32) == 2u &&
                    child_rpc(&c, seq++, 0x06, 0, (uint32_t)(sp >> 12), 0x6a, &rep) == 0) {
                    for (int i = 0; i < 200 && !atomic_load(&c.shm->in_tz0); i++) usleep(5000);
                    if (atomic_load(&c.shm->in_tz0)) {
                        if (d2) child_push_to_ap(&c, d2, 0);
                        rc = 0;
                    }
                }
            }
            atomic_store(&c.shm->preboot_rc, rc);
            atomic_store(&c.shm->preboot_done, 1);
        } else if (cmd == 'K') {
            child_sync_spi(&c);
            pthread_mutex_lock(&c.wake_lock);
            pthread_cond_signal(&c.rx_sep_cv);
            hv_vcpu_t sv = c.vcpu; bool ok = c.vcpu_ok;
            pthread_mutex_unlock(&c.wake_lock);
            if (ok) hv_vcpus_exit(&sv, 1);
        } else if (cmd == 'H') {
            atomic_store_explicit(&c.shm->paused_req, 1, memory_order_release);
            pthread_mutex_lock(&c.wake_lock);
            pthread_cond_broadcast(&c.rx_sep_cv);
            hv_vcpu_t sv = c.vcpu; bool ok = c.vcpu_ok;
            pthread_mutex_unlock(&c.wake_lock);
            if (ok) hv_vcpus_exit(&sv, 1);
            else atomic_store_explicit(&c.shm->paused_ack, 1, memory_order_release);
        } else if (cmd == 'R') {
            atomic_store_explicit(&c.shm->paused_req, 0, memory_order_release);
            atomic_store_explicit(&c.shm->paused_ack, 0, memory_order_release);
            pthread_mutex_lock(&c.wake_lock);
            pthread_cond_broadcast(&c.rx_sep_cv);
            pthread_mutex_unlock(&c.wake_lock);
        }
    }

    atomic_store(&c.shm->stop, 1);
    pthread_mutex_lock(&c.wake_lock);
    pthread_cond_broadcast(&c.rx_sep_cv); pthread_cond_broadcast(&c.rx_ap_cv);
    hv_vcpu_t sv = c.vcpu; bool ok = c.vcpu_ok;
    pthread_mutex_unlock(&c.wake_lock);
    if (ok) hv_vcpus_exit(&sv, 1);
    if (c.th_on) pthread_join(c.th, NULL);
    if (c.storage && c.storage_path) {
        size_t plen = strlen(c.storage_path);
        char *tmp = malloc(plen + 5);
        if (tmp) {
            snprintf(tmp, plen + 5, "%s.tmp", c.storage_path);
            FILE *f = fopen(tmp, "wb");
            if (f) {
                bool ok = (fwrite(c.storage, 1, SEP_STORAGE_SIZE, f) == SEP_STORAGE_SIZE) &&
                          (fflush(f) == 0) && (fsync(fileno(f)) == 0);
                if (fclose(f) != 0) ok = false;
                if (ok) {
                    (void)chmod(tmp, 0666);
                    if (rename(tmp, c.storage_path) != 0) unlink(tmp);
                } else {
                    unlink(tmp);
                }
            }
            free(tmp);
        }
    }
    hv_vm_destroy();
    _exit(0);
}

static void *ap_evt_thread(void *arg) {
    vphone_sep_t *s = (vphone_sep_t *)arg;
    char ch = 0;
    while (read(s->evt_rd, &ch, 1) == 1) {
        if (atomic_load(&s->shm->stop)) break;
        ap_sync_spi(s);
    }
    return NULL;
}

static void ap_ensure_evt_thread(vphone_sep_t *s) {
    if (s->evt_on) return;
    s->evt_on = true;
    pthread_create(&s->evt_th, NULL, ap_evt_thread, s);
}

int vphone_hv_sep_worker_main(int argc, char **argv) {
    int shm_fd = -1, ram_fd = -1, cmd_fd = -1, evt_fd = -1;
    uint64_t dram_base = VPHONE_DRAM_BASE, dram_size = 0;
    const char *opensep_path = NULL, *sepfw_path = NULL, *storage_path = NULL;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = (i + 1 < argc) ? argv[i + 1] : NULL;
        if (!strcmp(a, "--sep-worker")) continue;
        if (!v) continue;
        if (!strcmp(a, "--shm-fd")) shm_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--ram-fd")) ram_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--dram-base")) dram_base = strtoull(argv[++i], NULL, 0);
        else if (!strcmp(a, "--dram-size")) dram_size = strtoull(argv[++i], NULL, 0);
        else if (!strcmp(a, "--cmd-fd")) cmd_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--evt-fd")) evt_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--opensep")) opensep_path = argv[++i];
        else if (!strcmp(a, "--sepfw")) sepfw_path = argv[++i];
        else if (!strcmp(a, "--storage")) storage_path = argv[++i];
    }
    if (shm_fd < 0 || cmd_fd < 0 || evt_fd < 0 || !opensep_path) return 1;
    sep_shm_t *shm = mmap(NULL, sizeof(sep_shm_t), PROT_READ | PROT_WRITE, MAP_SHARED, shm_fd, 0);
    close(shm_fd);
    if (shm == MAP_FAILED) return 1;
    uint8_t *ap_ram = NULL;
    if (ram_fd >= 0 && dram_size > 0ULL) {
        ap_ram = mmap(NULL, (size_t)dram_size, PROT_READ | PROT_WRITE, MAP_SHARED, ram_fd, 0);
        close(ram_fd);
        if (ap_ram == MAP_FAILED) { munmap(shm, sizeof(sep_shm_t)); return 1; }
    } else if (ram_fd >= 0) {
        close(ram_fd);
    }
    sep_child_main(shm, ap_ram, dram_base, dram_size, opensep_path, sepfw_path, storage_path, cmd_fd, evt_fd);
    return 0;
}

static int sep_create_shm(sep_shm_t **out_shm) {
    static atomic_uint g_shm_seq = 0;
    for (int attempt = 0; attempt < 16; attempt++) {
        char name[32];
        unsigned seq = atomic_fetch_add_explicit(&g_shm_seq, 1U, memory_order_relaxed);
        snprintf(name, sizeof(name), "/vps_%u_%u_%u", (unsigned)getpid() & 0xffffU, seq & 0xffU, arc4random() & 0xfffU);
        int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
        if (fd < 0) {
            if (errno == EEXIST) continue;
            return -1;
        }
        (void)shm_unlink(name);
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        if (ftruncate(fd, (off_t)sizeof(sep_shm_t)) != 0) {
            close(fd);
            return -1;
        }
        sep_shm_t *shm = mmap(NULL, sizeof(sep_shm_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (shm == MAP_FAILED) {
            close(fd);
            return -1;
        }
        memset(shm, 0, sizeof(*shm));
        atomic_flag_clear(&shm->lock);
        *out_shm = shm;
        return fd;
    }
    return -1;
}

vphone_sep_t *vphone_sep_create_ex(uint8_t *ap_ram, int ap_ram_fd, uint64_t dram_base, uint64_t dram_size,
                                   const char *opensep_path, const char *sepfw_im4p_path,
                                   const char *storage_path, vphone_spi_fn spi_cb, void *spi_ctx) {
    if (!opensep_path || access(opensep_path, R_OK) != 0) return NULL;
    sep_shm_t *shm = NULL;
    int shm_fd = sep_create_shm(&shm);
    if (shm_fd < 0 || !shm) return NULL;

    int cp[2] = {-1, -1}, ep[2] = {-1, -1};
    if (pipe(cp) != 0) { close(shm_fd); munmap(shm, sizeof(*shm)); return NULL; }
    if (pipe(ep) != 0) { close(cp[0]); close(cp[1]); close(shm_fd); munmap(shm, sizeof(*shm)); return NULL; }
    (void)fcntl(cp[0], F_SETFD, FD_CLOEXEC); (void)fcntl(cp[1], F_SETFD, FD_CLOEXEC);
    (void)fcntl(ep[0], F_SETFD, FD_CLOEXEC); (void)fcntl(ep[1], F_SETFD, FD_CLOEXEC);

    char raw_exe[PATH_MAX], real_exe[PATH_MAX];
    uint32_t exe_sz = (uint32_t)sizeof(raw_exe);
    if (_NSGetExecutablePath(raw_exe, &exe_sz) != 0) {
        close(cp[0]); close(cp[1]); close(ep[0]); close(ep[1]); close(shm_fd); munmap(shm, sizeof(*shm));
        return NULL;
    }
    const char *exe_path = realpath(raw_exe, real_exe) ? real_exe : raw_exe;

    /* Move source FDs >= 20 so adddup2 targets (3, 4, 5, 6) never collide. */
    int t_shm = fcntl(shm_fd, F_DUPFD_CLOEXEC, 20);
    int t_ram = (ap_ram_fd >= 0) ? fcntl(ap_ram_fd, F_DUPFD_CLOEXEC, 20) : -1;
    int t_cmd = fcntl(cp[0], F_DUPFD_CLOEXEC, 20);
    int t_evt = fcntl(ep[1], F_DUPFD_CLOEXEC, 20);
    if (t_shm < 0 || (ap_ram_fd >= 0 && t_ram < 0) || t_cmd < 0 || t_evt < 0) {
        if (t_shm >= 0) close(t_shm);
        if (t_ram >= 0) close(t_ram);
        if (t_cmd >= 0) close(t_cmd);
        if (t_evt >= 0) close(t_evt);
        close(cp[0]); close(cp[1]); close(ep[0]); close(ep[1]); close(shm_fd); munmap(shm, sizeof(*shm));
        return NULL;
    }

    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&fa);
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_addinherit_np(&fa, STDIN_FILENO);
    posix_spawn_file_actions_addinherit_np(&fa, STDOUT_FILENO);
    posix_spawn_file_actions_addinherit_np(&fa, STDERR_FILENO);
    posix_spawn_file_actions_adddup2(&fa, t_shm, 3);
    if (t_ram >= 0) posix_spawn_file_actions_adddup2(&fa, t_ram, 4);
    posix_spawn_file_actions_adddup2(&fa, t_cmd, 5);
    posix_spawn_file_actions_adddup2(&fa, t_evt, 6);

    char base_s[32], size_s[32];
    snprintf(base_s, sizeof(base_s), "0x%llx", (unsigned long long)dram_base);
    snprintf(size_s, sizeof(size_s), "0x%llx", (unsigned long long)dram_size);

    char *cargv[24];
    int narg = 0;
    cargv[narg++] = (char *)(uintptr_t)exe_path;
    cargv[narg++] = "--sep-worker";
    cargv[narg++] = "--shm-fd";    cargv[narg++] = "3";
    cargv[narg++] = "--ram-fd";    cargv[narg++] = (t_ram >= 0) ? "4" : "-1";
    cargv[narg++] = "--dram-base"; cargv[narg++] = base_s;
    cargv[narg++] = "--dram-size"; cargv[narg++] = size_s;
    cargv[narg++] = "--cmd-fd";    cargv[narg++] = "5";
    cargv[narg++] = "--evt-fd";    cargv[narg++] = "6";
    cargv[narg++] = "--opensep";   cargv[narg++] = (char *)(uintptr_t)opensep_path;
    if (sepfw_im4p_path && sepfw_im4p_path[0]) {
        cargv[narg++] = "--sepfw"; cargv[narg++] = (char *)(uintptr_t)sepfw_im4p_path;
    }
    if (storage_path && storage_path[0]) {
        cargv[narg++] = "--storage"; cargv[narg++] = (char *)(uintptr_t)storage_path;
    }
    cargv[narg] = NULL;

    pid_t pid = 0;
    int sprc = posix_spawn(&pid, exe_path, &fa, &attr, cargv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);

    close(t_shm);
    if (t_ram >= 0) close(t_ram);
    close(t_cmd);
    close(t_evt);
    close(shm_fd);
    close(cp[0]);
    close(ep[1]);

    if (sprc != 0 || pid <= 0) {
        fprintf(stderr, "[SEP] posix_spawn(%s) failed: %s\n", exe_path, strerror(sprc));
        close(cp[1]); close(ep[0]); munmap(shm, sizeof(*shm));
        return NULL;
    }

    vphone_sep_t *s = calloc(1, sizeof(*s));
    if (!s) { close(cp[1]); close(ep[0]); kill(pid, SIGKILL); waitpid(pid, NULL, 0); munmap(shm, sizeof(*shm)); return NULL; }
    s->shm = shm; s->ap_ram = ap_ram; s->ap_base = dram_base; s->ap_size = dram_size;
    s->spi_cb = spi_cb; s->spi_ctx = spi_ctx;
    s->child_pid = pid; s->cmd_wr = cp[1]; s->evt_rd = ep[0];
    pthread_mutex_init(&s->spi_lock, NULL);
    if (sepfw_im4p_path) s->img4 = wrap_im4p_as_img4(sepfw_im4p_path, &s->img4_len);
    return s;
}

vphone_sep_t *vphone_sep_create(uint8_t *ap_ram, uint64_t dram_base, uint64_t dram_size,
                                const char *opensep_path, const char *sepfw_im4p_path,
                                const char *storage_path, vphone_spi_fn spi_cb, void *spi_ctx) {
    return vphone_sep_create_ex(ap_ram, -1, dram_base, dram_size,
                                opensep_path, sepfw_im4p_path, storage_path, spi_cb, spi_ctx);
}

int vphone_sep_pause(vphone_sep_t *s) {
    if (!s || !s->shm) return -1;
    atomic_store_explicit(&s->shm->paused_req, 1, memory_order_release);
    poke_fd(s->cmd_wr, 'H');
    if (!atomic_load_explicit(&s->shm->started, memory_order_acquire)) return 0;
    for (int i = 0; i < 100 && !atomic_load_explicit(&s->shm->paused_ack, memory_order_acquire) &&
                    !atomic_load_explicit(&s->shm->stop, memory_order_acquire); i++) {
        usleep(5000);
    }
    return 0;
}

int vphone_sep_resume(vphone_sep_t *s) {
    if (!s || !s->shm) return -1;
    atomic_store_explicit(&s->shm->paused_req, 0, memory_order_release);
    poke_fd(s->cmd_wr, 'R');
    return 0;
}

int vphone_sep_start(vphone_sep_t *s) {
    if (!s) return -1;
    ap_ensure_evt_thread(s);
    atomic_store(&s->shm->preboot_done, 0);
    poke_fd(s->cmd_wr, 'S');
    for (int i = 0; i < 400 && !atomic_load(&s->shm->preboot_done) && !atomic_load(&s->shm->stop); i++) usleep(5000);
    return atomic_load(&s->shm->preboot_rc);
}

int vphone_sep_bootstrap_sepos(vphone_sep_t *s, uint64_t staging_pa) {
    if (!s) return -1;
    ap_ensure_evt_thread(s);
    s->shm->preboot_stage_pa = staging_pa;
    atomic_store(&s->shm->preboot_done, 0);
    poke_fd(s->cmd_wr, 'P');
    for (int i = 0; i < 1000 && !atomic_load(&s->shm->preboot_done) && !atomic_load(&s->shm->stop); i++) usleep(5000);
    return atomic_load(&s->shm->preboot_rc);
}

void vphone_sep_stop(vphone_sep_t *s) {
    if (!s) return;
    atomic_store(&s->shm->stop, 1);
    if (s->cmd_wr >= 0) { poke_fd(s->cmd_wr, 'Q'); close(s->cmd_wr); s->cmd_wr = -1; }
    if (s->child_pid > 0) {
        for (int i = 0; i < 40; i++) {
            if (waitpid(s->child_pid, NULL, WNOHANG) == s->child_pid) { s->child_pid = 0; break; }
            usleep(25000);
        }
        if (s->child_pid > 0) { kill(s->child_pid, SIGKILL); waitpid(s->child_pid, NULL, 0); s->child_pid = 0; }
    }
    if (s->evt_rd >= 0) { close(s->evt_rd); s->evt_rd = -1; }
    if (s->evt_on) { pthread_join(s->evt_th, NULL); s->evt_on = false; }
}

void vphone_sep_set_ecid(vphone_sep_t *sep, uint64_t ecid) {
    if (sep && sep->shm && ecid) sep->shm->ecid = ecid;
}

void vphone_sep_destroy(vphone_sep_t *s) {
    if (!s) return;
    vphone_sep_stop(s);
    free(s->img4);
    pthread_mutex_destroy(&s->spi_lock);
    munmap(s->shm, sizeof(sep_shm_t));
    free(s);
}

static void ap_push_to_sep(vphone_sep_t *s, uint64_t lo, uint64_t hi) {
    if ((lo & 0xffu) == 0xffu && ((lo >> 16) & 0xffu) == 0x06u && s->img4 && s->img4_len && s->ap_ram) {
        uint64_t ipa = (uint64_t)(lo >> 32) << 12;
        if (ipa >= s->ap_base && s->img4_len <= s->ap_size && (ipa - s->ap_base) <= s->ap_size - s->img4_len) {
            uint8_t *p = s->ap_ram + (ipa - s->ap_base);
            bool has_img4 = (p[0] == 0x30 && (memcmp(p + 6, "IMG4", 4) == 0 || memcmp(p + 7, "IMG4", 4) == 0 || memcmp(p + 8, "IMG4", 4) == 0));
            if (!has_img4 && memcmp(p, s->img4, s->img4_len) != 0) {
                memcpy(p, s->img4, s->img4_len);
                atomic_thread_fence(memory_order_seq_cst);
            }
        }
    }
    shm_mbox_push(s->shm, 1, lo, hi);
    ap_sync_spi(s);
    poke_fd(s->cmd_wr, 'K');
}

uint64_t vphone_sep_mmio_read(vphone_sep_t *s, uint64_t ipa, uint32_t sz) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return 0;
    atomic_fetch_add(&s->shm->r_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (off >= 0x100 && off <= 0x10c) {
        bool pop = false;
        uint64_t v = shm_slot_r(s->shm, 0, off, sz ? sz : 8u, &pop);
        if (pop) { ap_sync_spi(s); poke_fd(s->cmd_wr, 'K'); }
        return v;
    }
    return shm_reg_r(s->shm, 0, off);
}

void vphone_sep_mmio_write(vphone_sep_t *s, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return;
    atomic_fetch_add(&s->shm->w_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (off >= 0x200 && off <= 0x20c) {
        uint64_t lo = 0, hi = 0;
        if (shm_slot_w(s->shm, 0, off, sz ? sz : 8u, val, &lo, &hi)) ap_push_to_sep(s, lo, hi);
    } else {
        shm_reg_w(s->shm, 0, off, (uint32_t)val);
        ap_sync_spi(s);
    }
}

bool vphone_sep_handle_isv0(vphone_sep_t *s, hv_vcpu_t ap, uint64_t ipa, uint32_t insn) {
    if (!s || ipa < VPHONE_SEP_MBOX_BASE || ipa >= VPHONE_SEP_MBOX_BASE + SEP_MBOX_SIZE) return false;
    isv0_t op;
    if (!decode_isv0(insn, &op)) return false;
    atomic_fetch_add(&s->shm->isv0_cnt, 1);
    uint64_t off = ipa - VPHONE_SEP_MBOX_BASE;
    if (op.pair && op.sz == 8 && op.load && off == 0x100) {
        uint64_t lo = 0, hi = 0; shm_mbox_pop(s->shm, 0, &lo, &hi);
        set_g(ap, op.rt1, lo); set_g(ap, op.rt2, hi);
        ap_sync_spi(s); poke_fd(s->cmd_wr, 'K');
    } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
        ap_push_to_sep(s, get_g(ap, op.rt1), get_g(ap, op.rt2));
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
    shm_lock(s->shm);
    bool pending = (s->shm->mbox[0].count > 0) && ((s->shm->mbox[0].irq_en & (1u << 4)) != 0);
    shm_unlock(s->shm);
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
    if (r_cnt) *r_cnt = atomic_load(&s->shm->r_cnt);
    if (w_cnt) *w_cnt = atomic_load(&s->shm->w_cnt);
    if (isv0_cnt) *isv0_cnt = atomic_load(&s->shm->isv0_cnt);
    if (msgs) *msgs = atomic_load(&s->shm->msgs);
    if (in_tz0) *in_tz0 = (atomic_load(&s->shm->in_tz0) != 0);
    if (last_pc) *last_pc = atomic_load(&s->shm->last_pc);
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

uint64_t vphone_smp_handle_psci(vphone_smp_t *smp, uint32_t caller, uint64_t fn,
                                uint64_t x1, uint64_t x2, uint64_t x3, bool *out_sd) {
    if (out_sd) *out_sd = false;
    switch (fn) {
    case 0x84000000ULL: return 0x00010000ULL;
    case 0x8400000aULL: return (x1 == 0x84000000ULL || x1 == 0x84000002ULL || x1 == 0x84000003ULL ||
                                x1 == 0xc4000003ULL || x1 == 0x84000004ULL || x1 == 0xc4000004ULL ||
                                x1 == 0x84000008ULL || x1 == 0x84000009ULL) ? 0ULL : (uint64_t)-1LL;
    case 0x84000001ULL: case 0xc4000001ULL: return 0ULL;
    case 0x84000002ULL:
        if (smp && caller < smp->ncpus) { pthread_mutex_lock(&smp->lock); smp->c[caller].state = SMP_OFF; pthread_mutex_unlock(&smp->lock); }
        return 0ULL;
    case 0x84000003ULL: case 0xc4000003ULL: {
        if (!smp) return (uint64_t)-2LL;
        uint32_t tgt = (uint32_t)(x1 & 0xffULL);
        if (tgt >= smp->ncpus || (x1 & ~0xffULL) != 0ULL) return (uint64_t)-2LL;
        pthread_mutex_lock(&smp->lock);
        if (smp->c[tgt].state != SMP_OFF) { pthread_mutex_unlock(&smp->lock); return (uint64_t)-4LL; }
        smp->c[tgt].entry_pa = x2; smp->c[tgt].ctx_id = x3; smp->c[tgt].state = SMP_PENDING;
        pthread_cond_broadcast(&smp->wake_cv);
        pthread_mutex_unlock(&smp->lock);
        return 0ULL;
    }
    case 0x84000004ULL: case 0xc4000004ULL: {
        if (!smp) return (uint64_t)-2LL;
        uint32_t tgt = (uint32_t)(x1 & 0xffULL);
        if (tgt >= smp->ncpus || (x1 & ~0xffULL) != 0ULL) return (uint64_t)-2LL;
        pthread_mutex_lock(&smp->lock);
        uint64_t res = (smp->c[tgt].state == SMP_ON) ? 0ULL : (smp->c[tgt].state == SMP_PENDING) ? 2ULL : 1ULL;
        pthread_mutex_unlock(&smp->lock);
        return res;
    }
    case 0x84000008ULL: case 0x84000009ULL:
        if (out_sd) *out_sd = true;
        return 0ULL;
    default: return (uint64_t)-1LL;
    }
}

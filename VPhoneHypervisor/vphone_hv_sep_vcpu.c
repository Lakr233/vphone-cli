#define _DARWIN_C_SOURCE
#include "vphone_hv_embed.h"
#include "vphone_hv_sep_internal.h"
#include "vphone_hv_snap.h"
#include "vphone_hv_vm.h"
#include <os/object.h>

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/mach_vm.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define SEP_ROM_IPA        0x02000000ULL
#define SEP_ROM_SIZE       0x00050000ULL
#define SEP_RAM_IPA        0x04020000ULL
#define SEP_RAM_SIZE       0x00030000ULL
#define SEP_TZ0_IPA        0x06000000ULL
#define SEP_TZ0_SIZE       0x04000000ULL
#define SEP_ACFG_IPA       0x00400000ULL
#define SEP_AES_IPA        0x00600000ULL
#define SEP_VSTR_IPA       0x30020000ULL
#define SEP_DART_IPA       0x25d2c0000ULL
#define SEP_PLAT_IPA       0x30400000ULL
#define SEP_CFG_SINK_IPA   0x30600000ULL
#define SEP_STORAGE_SIZE   (512u * 1024u)
#define MAX_MMIO_PAGES     64
#define MAX_SYSREG_SLOTS   128

typedef struct { uint64_t page; uint8_t data[0x4000]; bool used; } mmio_pg_t;
typedef struct { uint32_t key; uint64_t val; bool used; } sysreg_t;

typedef struct {
    sep_shm_t *shm;
    uint8_t *ap_ram, *rom, *ram, *tz0, *img4, *storage;
    uint64_t ap_base, ap_size;
    size_t img4_len;
    int storage_fd;
    int cmd_rd, evt_wr;
    pthread_mutex_t wake_lock, spi_lock;
    pthread_cond_t rx_sep_cv, rx_ap_cv;
    atomic_uint_fast64_t kick_gen;
    hv_vcpu_t vcpu;
    bool vcpu_ok, th_on, phase2_done, sep_spi52, sep_spi53, paused, quit;
    pthread_t th;
    uint32_t cfg_sink[0x400], plat_regs[0x400], vstr_en, vstr_done;
    mmio_pg_t pages[MAX_MMIO_PAGES];
    sysreg_t sregs[MAX_SYSREG_SLOTS];
    bool snap_load_mode;
    bool parked; /* Written under wake_lock and spi_lock. Read under either lock. */
    uint64_t park_timer_at; /* wake_lock, host nanoseconds. */
    uint32_t idle_probes; /* wake_lock: consecutive active probes without parking. */
    bool allow_park; /* Immutable after vCPU thread start. */
    bool checking_idle; /* wake_lock: this cancel was requested by the idle timer. */
    bool reported_park;
    bool has_paused_cntvct;
    bool reanchor_cntvct_on_resume;
    uint64_t paused_cntvct;
    uint64_t loaded_cntvct;
} sep_child_t;

static mach_timebase_info_data_t g_sep_tb_info;
static pthread_once_t g_sep_tb_once = PTHREAD_ONCE_INIT;

static void sep_init_timebase_once(void) {
    if (mach_timebase_info(&g_sep_tb_info) != KERN_SUCCESS || g_sep_tb_info.denom == 0U) {
        g_sep_tb_info.numer = 125U;
        g_sep_tb_info.denom = 3U;
    }
}

static inline uint64_t sep_ticks_to_ns_capped(uint64_t ticks, uint64_t cap_ns) {
    pthread_once(&g_sep_tb_once, sep_init_timebase_once);
    if (ticks > 0x0000ffffffffffffULL) return cap_ns;
    uint64_t ns = (ticks * (uint64_t)g_sep_tb_info.numer) / (uint64_t)g_sep_tb_info.denom;
    return (ns < cap_ns) ? ns : cap_ns;
}

static bool sep_vcpu_has_pending_irq(sep_child_t *c, hv_vcpu_t v) {
    uint64_t cntv_ctl = 0ULL, cntp_ctl = 0ULL, pend = 0ULL, en = 0ULL;
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTV_CTL_EL0, &cntv_ctl) == HV_SUCCESS &&
        (cntv_ctl & 7ULL) == 5ULL)
        return true;
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTP_CTL_EL0, &cntp_ctl) == HV_SUCCESS &&
        (cntp_ctl & 7ULL) == 5ULL)
        return true;
    if (hv_gic_get_redistributor_reg(v, HV_GIC_REDISTRIBUTOR_REG_GICR_ISPENDR0, &pend) == HV_SUCCESS &&
        pend != 0ULL &&
        hv_gic_get_redistributor_reg(v, HV_GIC_REDISTRIBUTOR_REG_GICR_ISENABLER0, &en) == HV_SUCCESS &&
        (pend & en) != 0ULL)
        return true;
    pend = 0ULL; en = 0ULL;
    if (hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISPENDR1, &pend) == HV_SUCCESS &&
        pend != 0ULL &&
        hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &en) == HV_SUCCESS &&
        (pend & en) != 0ULL)
        return true;
    (void)c;
    return false;
}

static uint64_t sep_compute_wfi_ns(hv_vcpu_t v, uint64_t vtimer_off, uint64_t syn,
                                   uint64_t k_max_idle_ns) {
    uint64_t wait_ns = k_max_idle_ns;
    uint64_t host_mat = mach_absolute_time();
    uint64_t now_cnt = (host_mat >= vtimer_off) ? (host_mat - vtimer_off) : 0ULL;

    uint64_t cntv_ctl = 0ULL;
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTV_CTL_EL0, &cntv_ctl) == HV_SUCCESS &&
        (cntv_ctl & 3ULL) == 1ULL) {
        if ((cntv_ctl & 4ULL) != 0ULL) return 0ULL;
        uint64_t cntv_cval = 0ULL;
        if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTV_CVAL_EL0, &cntv_cval) == HV_SUCCESS) {
            if (cntv_cval <= now_cnt) return 0ULL;
            wait_ns = sep_ticks_to_ns_capped(cntv_cval - now_cnt, wait_ns);
        }
    }

    uint64_t cntp_ctl = 0ULL;
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTP_CTL_EL0, &cntp_ctl) == HV_SUCCESS &&
        (cntp_ctl & 3ULL) == 1ULL) {
        if ((cntp_ctl & 4ULL) != 0ULL) return 0ULL;
        uint64_t cntp_cval = 0ULL;
        if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_CNTP_CVAL_EL0, &cntp_cval) == HV_SUCCESS) {
            if (cntp_cval <= now_cnt) return 0ULL;
            wait_ns = sep_ticks_to_ns_capped(cntp_cval - now_cnt, wait_ns);
        }
    }

    if ((syn & 3ULL) == 2ULL) {
        uint64_t wfit_cval = get_g(v, (int)((syn >> 5) & 0x1fULL));
        if (wfit_cval <= now_cnt) return 0ULL;
        wait_ns = sep_ticks_to_ns_capped(wfit_cval - now_cnt, wait_ns);
    }

    return wait_ns;
}

static void child_sync_spi(sep_child_t *c) {
    if (!atomic_load(&c->shm->in_tz0)) return;
    shm_lock(c->shm);
    bool v52 = ((c->shm->mbox[1].irq_en & (1u << 4)) != 0) && (c->shm->mbox[1].count > 0);
    bool v53 = ((c->shm->mbox[1].irq_en & (1u << 5)) != 0) && (c->shm->mbox[0].count == 0);
    shm_unlock(c->shm);
    pthread_mutex_lock(&c->spi_lock);
    if (c->parked) {
        pthread_mutex_unlock(&c->spi_lock);
        return;
    }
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

static bool sep_va_to_ipa(sep_child_t *c, hv_vcpu_t v, uint64_t va, uint64_t *out) {
    uint64_t sctlr = 0, tcr = 0, ttbr = 0;
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_SCTLR_EL1, &sctlr) != HV_SUCCESS) return false;
    if (!(sctlr & 1ULL)) { *out = va; return true; }
    if (hv_vcpu_get_sys_reg(v, HV_SYS_REG_TCR_EL1, &tcr) != HV_SUCCESS) return false;
    bool up = ((va >> 55) & 1ULL) != 0;
    if (hv_vcpu_get_sys_reg(v, up ? HV_SYS_REG_TTBR1_EL1 : HV_SYS_REG_TTBR0_EL1, &ttbr) != HV_SUCCESS) return false;
    uint64_t tg = up ? ((tcr >> 30) & 3ULL) : ((tcr >> 14) & 3ULL);
    int gbits = ((up && tg == 1) || (!up && tg == 2)) ? 14 : 12;
    int stride = gbits - 3, vabits = 64 - (int)(up ? ((tcr >> 16) & 0x3fULL) : (tcr & 0x3fULL));
    int start = 3 - ((vabits - gbits + stride - 1) / stride) + 1;
    if (start < 0) start = 0;
    uint64_t tbl = ttbr & (gbits == 14 ? 0x0000ffffffffc000ULL : 0x0000fffffffff000ULL);
    for (int lvl = start; lvl <= 3; lvl++) {
        int shift = gbits + (3 - lvl) * stride;
        int bits = (lvl == start) ? (vabits - shift) : stride;
        if (bits < 1 || bits > stride) return false;
        uint64_t entry = tbl + (((va >> shift) & ((1ULL << bits) - 1)) << 3);
        uint8_t *ep = child_ipa_range(c, entry, sizeof(uint64_t), false);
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

static mmio_pg_t *find_pg(sep_child_t *c, uint64_t page) {
    mmio_pg_t *empty = NULL;
    for (int i = 0; i < MAX_MMIO_PAGES; i++) {
        if (c->pages[i].used && c->pages[i].page == page) return &c->pages[i];
        if (!c->pages[i].used && !empty) empty = &c->pages[i];
    }
    if (empty) { empty->used = true; empty->page = page; memset(empty->data, 0, sizeof(empty->data)); }
    return empty;
}

/* The guest's disk refers to what SEPOS stores here (xART). If the process is killed or the host loses
 * power while the file is behind the disk, sks panics on every later boot, so a write completes only
 * once it is on the medium. */
static bool storage_write(sep_child_t *c, uint64_t off, const uint8_t *data, uint32_t len) {
    if (c->storage_fd >= 0) {
        for (uint32_t done = 0; done < len;) {
            ssize_t n = pwrite(c->storage_fd, data + done, len - done, (off_t)(off + done));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) { fprintf(stderr, "[SEP] storage write failed: %s\n", strerror(errno)); return false; }
            done += (uint32_t)n;
        }
        if (fcntl(c->storage_fd, F_FULLFSYNC) != 0 && fsync(c->storage_fd) != 0) {
            fprintf(stderr, "[SEP] storage flush failed: %s\n", strerror(errno));
            return false;
        }
    }
    memcpy(c->storage + off, data, len);
    return true;
}

static void storage_open(sep_child_t *c, const char *path) {
    c->storage = calloc(1, SEP_STORAGE_SIZE);
    if (!c->storage) return;
    bool created = access(path, F_OK) != 0;
    c->storage_fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0666);
    if (c->storage_fd < 0) {
        fprintf(stderr, "[SEP] cannot open %s for writing, changes will be lost: %s\n", path, strerror(errno));
        int rd = open(path, O_RDONLY | O_CLOEXEC);
        if (rd >= 0) { (void)pread(rd, c->storage, SEP_STORAGE_SIZE, 0); close(rd); }
        return;
    }
    if (created) (void)fchmod(c->storage_fd, 0666);
    (void)pread(c->storage_fd, c->storage, SEP_STORAGE_SIZE, 0);
    struct stat st;
    if (fstat(c->storage_fd, &st) == 0 && st.st_size < (off_t)SEP_STORAGE_SIZE) (void)ftruncate(c->storage_fd, SEP_STORAGE_SIZE);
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
                if (op == 0 || storage_write(c, off, buf, d[1].len)) rc = 0;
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
    vphone_sep_int_shm_mbox_push(c->shm, 0, lo, hi);
    pthread_mutex_lock(&c->wake_lock);
    pthread_cond_broadcast(&c->rx_ap_cv);
    pthread_mutex_unlock(&c->wake_lock);
    child_sync_spi(c);
    poke_fd(c->evt_wr, 'I');
}

typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t in_tz0;
    uint32_t phase2_done;
    uint32_t sep_spi52;
    uint32_t sep_spi53;
    uint32_t vstr_en;
    uint32_t vstr_done;
    uint32_t gic_size;
    mbox_side_t mbox[2];
    uint32_t cfg_sink[0x400];
    uint32_t plat_regs[0x400];
    mmio_pg_t pages[MAX_MMIO_PAGES];
    sysreg_t sregs[MAX_SYSREG_SLOTS];
    bool snap_load_mode;
    vphone_hv_vcpu_arch_snap_t vcpu;
} sep_snap_hdr_t;

static void sep_capture_vcpu_regs(const sep_child_t *c, hv_vcpu_t v, vphone_hv_vcpu_arch_snap_t *out) {
    memset(out, 0, sizeof(*out));
    out->active = 1U;
    for (uint32_t r = 0; r < 31U; r++)
        (void)hv_vcpu_get_reg(v, (hv_reg_t)(HV_REG_X0 + r), &out->gprs[r]);
    (void)hv_vcpu_get_reg(v, HV_REG_PC, &out->pc);
    (void)hv_vcpu_get_reg(v, HV_REG_CPSR, &out->cpsr);
    (void)hv_vcpu_get_reg(v, HV_REG_FPCR, &out->fpcr);
    (void)hv_vcpu_get_reg(v, HV_REG_FPSR, &out->fpsr);
    for (uint32_t q = 0; q < 32U; q++)
        (void)hv_vcpu_get_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + q), &out->simd[q]);
    for (uint32_t i = 0; i < VPHONE_SNAP_SYSREG_COUNT; i++) {
        if (hv_vcpu_get_sys_reg(v, k_vphone_snap_sysregs[i], &out->sysregs[i]) == HV_SUCCESS)
            out->sysreg_valid[i] = 1U;
    }
    for (uint32_t i = 0; i < VPHONE_SNAP_ICCREG_COUNT; i++) {
        if (hv_gic_get_icc_reg(v, k_vphone_snap_iccregs[i], &out->icc_regs[i]) == HV_SUCCESS)
            out->icc_valid[i] = 1U;
    }
    if (c && c->has_paused_cntvct) {
        out->saved_cntvct = c->paused_cntvct;
    } else {
        uint64_t voff = 0;
        (void)hv_vcpu_get_vtimer_offset(v, &voff);
        out->saved_cntvct = mach_absolute_time() - voff;
    }
    bool vmask = false;
    (void)hv_vcpu_get_vtimer_mask(v, &vmask);
    out->vtimer_masked = vmask ? 1U : 0U;
}

static void sep_restore_vcpu_regs(hv_vcpu_t v, const vphone_hv_vcpu_arch_snap_t *in) {
    for (uint32_t r = 0; r < 31U; r++)
        (void)hv_vcpu_set_reg(v, (hv_reg_t)(HV_REG_X0 + r), in->gprs[r]);
    (void)hv_vcpu_set_reg(v, HV_REG_PC, in->pc);
    (void)hv_vcpu_set_reg(v, HV_REG_CPSR, in->cpsr);
    (void)hv_vcpu_set_reg(v, HV_REG_FPCR, in->fpcr);
    (void)hv_vcpu_set_reg(v, HV_REG_FPSR, in->fpsr);
    for (uint32_t q = 0; q < 32U; q++)
        (void)hv_vcpu_set_simd_fp_reg(v, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + q), in->simd[q]);
    uint64_t new_off = mach_absolute_time() - in->saved_cntvct;
    (void)hv_vcpu_set_vtimer_offset(v, new_off);
    for (uint32_t i = 0; i < VPHONE_SNAP_SYSREG_COUNT; i++) {
        if (in->sysreg_valid[i])
            (void)hv_vcpu_set_sys_reg(v, k_vphone_snap_sysregs[i], in->sysregs[i]);
    }
    for (uint32_t i = 0; i < VPHONE_SNAP_ICCREG_COUNT; i++) {
        if (in->icc_valid[i])
            (void)hv_gic_set_icc_reg(v, k_vphone_snap_iccregs[i], in->icc_regs[i]);
    }
    (void)hv_vcpu_set_vtimer_mask(v, in->vtimer_masked != 0U);
}

int vphone_sep_validate_snapshot_file(const char *path) {
    if (!path || !path[0]) return -1;
    struct stat st;
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) ||
        (size_t)st.st_size < sizeof(sep_snap_hdr_t)) {
        return -1;
    }
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    sep_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return -1; }
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              hdr->magic == VPHONE_SNAP_MAGIC &&
              hdr->version == VPHONE_SNAP_VERSION &&
              hdr->gic_size > 0U;
    uint64_t expected_sz = (uint64_t)sizeof(*hdr) + (uint64_t)hdr->gic_size +
                           (uint64_t)SEP_RAM_SIZE + (uint64_t)SEP_TZ0_SIZE;
    if (ok && (uint64_t)st.st_size != expected_sz) ok = false;
    fclose(f);
    free(hdr);
    return ok ? 0 : -1;
}

static int sep_wait_relative(sep_child_t *c, uint64_t ns) {
    struct timespec rel = {
        .tv_sec = (time_t)(ns / 1000000000ULL),
        .tv_nsec = (long)(ns % 1000000000ULL),
    };
    return pthread_cond_timedwait_relative_np(&c->rx_sep_cv, &c->wake_lock, &rel);
}

/* During wake this runs under wake_lock with vcpu_ok false. Waiting on
 * the condition releases the lock so EOF, stop, and pause are still serviced. */
static bool sep_create_domain(sep_child_t *c, bool waking) {
    hv_return_t status;
    do {
        status = waking ? hv_vm_create(NULL) :
                          vphone_hv_create_initial_vm(hv_vm_create, vphone_hv_sep_park_enabled());
        if (status == HV_SUCCESS) break;
        if (!waking || status != HV_NO_RESOURCES) {
            fprintf(stderr, "[SEP] hv_vm_create failed: 0x%x\n", (unsigned)status);
            return false;
        }
        /* Other VMs may be starting. Keep the saved state and pending
         * interrupt until an address space is available. */
        if (c->quit || atomic_load_explicit(&c->shm->stop, memory_order_acquire)) _exit(0);
        /* We are waking, even though no vCPU can be published yet. Do not
         * let the command thread go back to its parked interval during a
         * retry. It must probe promptly after we get a slot again. */
        c->park_timer_at = 0;
        (void)sep_wait_relative(c, 2000000ULL);
    } while (true);
    hv_gic_config_t gcfg = hv_gic_config_create();
    if (!gcfg) goto fail;
    hv_return_t gic_rc = hv_gic_config_set_distributor_base(gcfg, VPHONE_GICD_BASE);
    if (gic_rc == HV_SUCCESS) gic_rc = hv_gic_config_set_redistributor_base(gcfg, VPHONE_GICR_BASE);
    if (gic_rc == HV_SUCCESS) gic_rc = hv_gic_create(gcfg);
    os_release(gcfg);
    if (gic_rc != HV_SUCCESS) goto fail;
    if (hv_vm_map(c->rom, SEP_ROM_IPA, SEP_ROM_SIZE, HV_MEMORY_READ | HV_MEMORY_EXEC) != HV_SUCCESS) goto fail;
    if (hv_vm_map(c->ram, SEP_RAM_IPA, SEP_RAM_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) goto fail;
    if (hv_vm_map(c->tz0, SEP_TZ0_IPA, SEP_TZ0_SIZE, HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC) != HV_SUCCESS) goto fail;
    if (c->ap_ram && hv_vm_map(c->ap_ram, c->ap_base, c->ap_size, HV_MEMORY_READ | HV_MEMORY_WRITE) != HV_SUCCESS) goto fail;
    return true;
fail:
    hv_vm_destroy();
    return false;
}

static void *sep_capture_gic(size_t *size) {
    hv_gic_state_t gs = hv_gic_state_create();
    if (!gs) return NULL;
    void *buf = NULL;
    if (hv_gic_state_get_size(gs, size) == HV_SUCCESS && *size) {
        buf = malloc(*size);
        if (buf && hv_gic_state_get_data(gs, buf) != HV_SUCCESS) {
            free(buf);
            buf = NULL;
        }
    }
    os_release(gs);
    return buf;
}

static int sep_write_snapshot_file(sep_child_t *c, const vphone_hv_vcpu_arch_snap_t *vcpu_snap,
                                   const void *gic_buf, size_t gic_sz) {
    if (!c || !vcpu_snap || !gic_buf || gic_sz == 0) return -1;
    char sep_path[1280];
    snprintf(sep_path, sizeof(sep_path), "%s/sep.bin", c->shm->snap_dir);

    sep_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) return -1;
    hdr->magic = VPHONE_SNAP_MAGIC;
    hdr->version = VPHONE_SNAP_VERSION;
    hdr->in_tz0 = (uint32_t)atomic_load(&c->shm->in_tz0);
    hdr->phase2_done = c->phase2_done ? 1U : 0U;
    hdr->sep_spi52 = c->sep_spi52 ? 1U : 0U;
    hdr->sep_spi53 = c->sep_spi53 ? 1U : 0U;
    hdr->vstr_en = c->vstr_en;
    hdr->vstr_done = c->vstr_done;
    shm_lock(c->shm);
    memcpy(hdr->mbox, c->shm->mbox, sizeof(hdr->mbox));
    shm_unlock(c->shm);
    memcpy(hdr->cfg_sink, c->cfg_sink, sizeof(hdr->cfg_sink));
    memcpy(hdr->plat_regs, c->plat_regs, sizeof(hdr->plat_regs));
    memcpy(hdr->pages, c->pages, sizeof(hdr->pages));
    memcpy(hdr->sregs, c->sregs, sizeof(hdr->sregs));
    hdr->vcpu = *vcpu_snap;
    hdr->gic_size = (uint32_t)gic_sz;

    int sfd = open(sep_path, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY, 0600);
    FILE *f = (sfd >= 0) ? fdopen(sfd, "wb") : NULL;
    if (!f) {
        if (sfd >= 0) close(sfd);
        free(hdr); return -1;
    }
    const uint64_t tz0_off = sizeof(*hdr) + gic_sz + SEP_RAM_SIZE;
    bool ok = (fwrite(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              (fwrite(gic_buf, 1, gic_sz, f) == gic_sz) &&
              (fwrite(c->ram, 1, SEP_RAM_SIZE, f) == SEP_RAM_SIZE) &&
              (fflush(f) == 0) &&
              (ftruncate(sfd, (off_t)(tz0_off + SEP_TZ0_SIZE)) == 0) &&
              vphone_snap_write_sparse_ram(sfd, tz0_off, c->tz0, SEP_TZ0_SIZE) &&
              (fsync(fileno(f)) == 0);
    if (fclose(f) != 0) ok = false;
    if (!ok) (void)unlink(sep_path);
    free(hdr);
    return ok ? 0 : -1;
}

static int sep_do_save_snapshot(sep_child_t *c, hv_vcpu_t v) {
    vphone_hv_vcpu_arch_snap_t vcpu_snap;
    sep_capture_vcpu_regs(c, v, &vcpu_snap);
    size_t gic_sz = 0;
    void *gic_buf = sep_capture_gic(&gic_sz);
    if (!gic_buf) return -1;
    int rc = sep_write_snapshot_file(c, &vcpu_snap, gic_buf, gic_sz);
    free(gic_buf);
    return rc;
}

static int sep_do_load_snapshot(sep_child_t *c, hv_vcpu_t v) {
    char sep_path[1024];
    snprintf(sep_path, sizeof(sep_path), "%s/sep.bin", c->shm->snap_dir);
    FILE *f = fopen(sep_path, "rb");
    if (!f) return -1;
    sep_snap_hdr_t *hdr = calloc(1, sizeof(*hdr));
    if (!hdr) { fclose(f); return -1; }
    bool ok = (fread(hdr, 1, sizeof(*hdr), f) == sizeof(*hdr)) &&
              hdr->magic == VPHONE_SNAP_MAGIC && hdr->version == VPHONE_SNAP_VERSION;
    void *gic_buf = NULL;
    if (ok && hdr->gic_size > 0) {
        gic_buf = malloc(hdr->gic_size);
        if (!gic_buf || fread(gic_buf, 1, hdr->gic_size, f) != hdr->gic_size) ok = false;
    }
    if (ok) ok = (fread(c->ram, 1, SEP_RAM_SIZE, f) == SEP_RAM_SIZE);
    /* Restore runs once at worker startup, before the vCPU touches its anonymous mapping. */
    if (ok) ok = vphone_snap_read_fresh_ram(f, c->tz0, SEP_TZ0_SIZE);
    fclose(f);
    if (!ok) { free(gic_buf); free(hdr); return -1; }

    shm_lock(c->shm);
    memcpy(c->shm->mbox, hdr->mbox, sizeof(hdr->mbox));
    shm_unlock(c->shm);
    atomic_store(&c->shm->in_tz0, (int)hdr->in_tz0);
    c->phase2_done = (hdr->phase2_done != 0U);
    c->sep_spi52 = (hdr->sep_spi52 != 0U);
    c->sep_spi53 = (hdr->sep_spi53 != 0U);
    c->vstr_en = hdr->vstr_en;
    c->vstr_done = hdr->vstr_done;
    memcpy(c->cfg_sink, hdr->cfg_sink, sizeof(c->cfg_sink));
    memcpy(c->plat_regs, hdr->plat_regs, sizeof(c->plat_regs));
    memcpy(c->pages, hdr->pages, sizeof(c->pages));
    memcpy(c->sregs, hdr->sregs, sizeof(c->sregs));

    if (gic_buf && hdr->gic_size > 0) {
        if (hv_gic_set_state(gic_buf, hdr->gic_size) != HV_SUCCESS) { free(gic_buf); free(hdr); return -1; }
    }
    sep_restore_vcpu_regs(v, &hdr->vcpu);
    c->loaded_cntvct = hdr->vcpu.saved_cntvct;
    c->reanchor_cntvct_on_resume = true;
    c->sep_spi52 = false; c->sep_spi53 = false;
    child_sync_spi(c);
    free(gic_buf);
    free(hdr);
    return 0;
}

/* Called with wake_lock held. All wake commands change kick_gen and
 * signal rx_sep_cv, including pause for a snapshot. */
static bool sep_can_wait(sep_child_t *c, uint64_t generation) {
    if (c->quit || c->paused || atomic_load_explicit(&c->shm->stop, memory_order_acquire) ||
        atomic_load_explicit(&c->shm->paused_req, memory_order_acquire) ||
        atomic_load_explicit(&c->kick_gen, memory_order_relaxed) != generation)
        return false;
    /* A contended mailbox is not idle. Never wait for the AP while
     * holding wake_lock during this optional scheduling decision. */
    if (!shm_try_lock(c->shm)) return false;
    bool empty = c->shm->mbox[1].count == 0;
    shm_unlock(c->shm);
    return empty;
}

/* On systems where HVF implements WFI internally, a poll-triggered cancel
 * reports the instruction after WFI. Leave PC exactly as returned by HVF.
 * If translation or the instruction is ambiguous, keep the domain resident. */
static bool sep_after_wfi(sep_child_t *c, hv_vcpu_t v, uint64_t pc) {
    uint64_t ipa;
    if (pc < 4 || (pc & 3) || !sep_va_to_ipa(c, v, pc - 4, &ipa)) return false;
    const uint8_t *ptr = child_ipa_range(c, ipa, sizeof(uint32_t), false);
    uint32_t op;
    if (!ptr) return false;
    memcpy(&op, ptr, sizeof(op));
    return op == 0xd503207fU;
}

/* A vPhone normally uses two HVF address spaces. A restored worker can
 * return its slot across a long WFI. The mailbox, memory and storage stay
 * in this process. Preserve the original virtual timer offset, including
 * elapsed time, unlike a disk snapshot which freezes guest time. */
static void sep_try_park(sep_child_t *c, hv_vcpu_t *v, hv_vcpu_exit_t **ex,
                         uint64_t vtimer_off, uint64_t generation, uint64_t pc) {
    if (!c->allow_park || !sep_can_wait(c, generation) || !sep_after_wfi(c, *v, pc)) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t ns = sep_compute_wfi_ns(*v, vtimer_off, 0, 60000000000ULL);
    if (ns < 35000000ULL) return;
    /* Leave time to restore the CPU and GIC before a timer interrupt. */
    uint64_t deadline = now + ns - 12000000ULL;
    pthread_mutex_lock(&c->spi_lock);
    if (sep_vcpu_has_pending_irq(c, *v) || !sep_can_wait(c, generation)) {
        pthread_mutex_unlock(&c->spi_lock);
        return;
    }
    vphone_hv_vcpu_arch_snap_t regs;
    sep_capture_vcpu_regs(c, *v, &regs);
    size_t gic_size = 0;
    void *gic = sep_capture_gic(&gic_size);
    if (!gic || hv_vcpu_destroy(*v) != HV_SUCCESS) {
        free(gic);
        pthread_mutex_unlock(&c->spi_lock);
        return;
    }
    if (hv_vm_destroy() != HV_SUCCESS) {
        fprintf(stderr, "[SEP] Failed to release idle VM\n");
        _exit(1);
    }
    /* Serialize SPI updates with domain teardown. The worker's command
     * thread acquires wake_lock before referencing the vCPU, so it cannot
     * cancel the old ID between destroy and publishing the replacement. */
    c->park_timer_at = now + ns;
    c->idle_probes = 0;
    c->parked = true;
    c->vcpu_ok = false;
    pthread_mutex_unlock(&c->spi_lock);
    if (!c->reported_park) {
        fprintf(stderr, "[SEP] Released idle HVF address space\n");
        c->reported_park = true;
    }
    while (sep_can_wait(c, generation)) {
        now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (deadline <= now) break;
        uint64_t remain = deadline - now;
        /* K/H/Q signal immediately. Recheck shared state as a fallback. */
        const uint64_t quantum = 300000000ULL;
        if (sep_wait_relative(c, remain < quantum ? remain : quantum) != ETIMEDOUT) break;
    }
    /* Service pause ('H') and snapshot save ('D') directly from the captured
     * in-memory regs/GIC while parked so pause/snapshot never blocks on
     * hv_vm_create() under HVF address-space saturation. Re-acquire the HVF
     * domain only when 'R' resumes or an active mailbox/timer wake occurs. */
    if (!c->quit && !atomic_load_explicit(&c->shm->stop, memory_order_acquire) &&
        (c->paused || atomic_load_explicit(&c->shm->paused_req, memory_order_acquire))) {
        uint64_t paused_cntvct = mach_absolute_time() - vtimer_off;
        atomic_store_explicit(&c->shm->paused_ack, 1, memory_order_release);
        while (!c->quit &&
               !atomic_load_explicit(&c->shm->stop, memory_order_acquire) &&
               (c->paused || atomic_load_explicit(&c->shm->paused_req, memory_order_acquire))) {
            if (atomic_exchange_explicit(&c->shm->snap_save_req, 0, memory_order_acq_rel) != 0) {
                vphone_hv_vcpu_arch_snap_t snap_regs = regs;
                snap_regs.saved_cntvct = paused_cntvct;
                pthread_mutex_unlock(&c->wake_lock);
                int src_rc = sep_write_snapshot_file(c, &snap_regs, gic, gic_size);
                atomic_store_explicit(&c->shm->snap_rc, src_rc, memory_order_release);
                atomic_store_explicit(&c->shm->snap_done, 1, memory_order_release);
                pthread_mutex_lock(&c->wake_lock);
                continue;
            }
            (void)sep_wait_relative(c, 50000000ULL);
        }
        atomic_store_explicit(&c->shm->paused_ack, 0, memory_order_release);
    }
    if (c->quit || atomic_load_explicit(&c->shm->stop, memory_order_acquire)) _exit(0);
    if (!sep_create_domain(c, true) ||
        hv_vcpu_create(v, ex, NULL) != HV_SUCCESS ||
        hv_vcpu_set_sys_reg(*v, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL) != HV_SUCCESS ||
        hv_gic_set_state(gic, gic_size) != HV_SUCCESS) {
        fprintf(stderr, "[SEP] Failed to restore idle VM\n");
        _exit(1);
    }
    free(gic);
    regs.saved_cntvct = mach_absolute_time() - vtimer_off;
    sep_restore_vcpu_regs(*v, &regs);
    if (hv_vcpu_set_vtimer_offset(*v, vtimer_off) != HV_SUCCESS ||
        hv_vcpu_set_vtimer_mask(*v, regs.vtimer_masked != 0U) != HV_SUCCESS) {
        fprintf(stderr, "[SEP] Failed to restore idle timer state\n");
        _exit(1);
    }
    pthread_mutex_lock(&c->spi_lock);
    c->parked = false;
    c->sep_spi52 = false;
    c->sep_spi53 = false;
    c->vcpu = *v;
    c->vcpu_ok = true;
    pthread_mutex_unlock(&c->spi_lock);
}

static void sep_fail_start(sep_child_t *c, int rc) {
    atomic_store(&c->shm->start_rc, rc);
    atomic_store(&c->shm->started, 1);
    if (c->snap_load_mode) {
        atomic_store_explicit(&c->shm->snap_rc, -1, memory_order_release);
        atomic_store_explicit(&c->shm->snap_done, 1, memory_order_release);
    }
}

static void *sep_vcpu_thread(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    sep_child_t *c = (sep_child_t *)arg;
    hv_vcpu_t v = 0; hv_vcpu_exit_t *ex = NULL;
    hv_vcpu_config_t cfg = hv_vcpu_config_create();
    hv_return_t r = hv_vcpu_create(&v, &ex, cfg);
    if (cfg) os_release(cfg);
    if (r != HV_SUCCESS) {
        sep_fail_start(c, (int)r);
        return NULL;
    }
    uint64_t boot_cntvct = c->shm->boot_cntvct ? c->shm->boot_cntvct : mach_absolute_time();
    (void)hv_vcpu_set_vtimer_offset(v, boot_cntvct);
    hv_vcpu_set_sys_reg(v, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
    hv_ipa_t rb = 0; (void)hv_gic_get_redistributor_base(v, &rb);
    uint64_t vtimer_off = 0ULL;
    if (c->snap_load_mode) {
        /* Restore blocks the AP. A parking worker also holds a shared HVF
         * slot until it handles the mailbox and reaches WFI. At utility QoS
         * it can wait behind the very guests that need it to free a slot. */
        vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
        int lrc = sep_do_load_snapshot(c, v);
        if (!c->allow_park) vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
        atomic_store(&c->shm->snap_rc, lrc);
        atomic_store(&c->shm->snap_done, 1);
        if (lrc != 0) {
            hv_vcpu_destroy(v);
            atomic_store(&c->shm->start_rc, -1);
            atomic_store(&c->shm->started, 1);
            return NULL;
        }
    } else {
        hv_vcpu_set_reg(v, HV_REG_PC, SEP_ROM_IPA);
        hv_vcpu_set_reg(v, HV_REG_CPSR, 0x3c5ULL);
    }
    (void)hv_vcpu_get_vtimer_offset(v, &vtimer_off);

    pthread_mutex_lock(&c->wake_lock);
    c->vcpu = v; c->vcpu_ok = true;
    pthread_mutex_unlock(&c->wake_lock);
    atomic_store(&c->shm->start_rc, 0);
    atomic_store(&c->shm->started, 1);

    bool idle_armed = false;
    uint64_t idle_pc = 0ULL;
    while (!atomic_load_explicit(&c->shm->stop, memory_order_acquire)) {
        if (atomic_load_explicit(&c->shm->paused_req, memory_order_acquire)) {
            if (c->reanchor_cntvct_on_resume) {
                c->paused_cntvct = c->loaded_cntvct;
                c->has_paused_cntvct = true;
            } else {
                uint64_t cur_voff = 0ULL;
                (void)hv_vcpu_get_vtimer_offset(v, &cur_voff);
                c->paused_cntvct = mach_absolute_time() - cur_voff;
                c->has_paused_cntvct = true;
            }
            pthread_mutex_lock(&c->wake_lock);
            atomic_store_explicit(&c->shm->paused_ack, 1, memory_order_release);
            while (!c->quit &&
                   !atomic_load_explicit(&c->shm->stop, memory_order_acquire) &&
                   (c->paused || atomic_load_explicit(&c->shm->paused_req, memory_order_acquire))) {
                if (atomic_exchange_explicit(&c->shm->snap_save_req, 0, memory_order_acq_rel) != 0) {
                    pthread_mutex_unlock(&c->wake_lock);
                    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
                    int src_rc = sep_do_save_snapshot(c, v);
                    if (!c->allow_park) vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
                    atomic_store_explicit(&c->shm->snap_rc, src_rc, memory_order_release);
                    atomic_store_explicit(&c->shm->snap_done, 1, memory_order_release);
                    pthread_mutex_lock(&c->wake_lock);
                    continue;
                }
                struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
                ts.tv_nsec += 50000000L;
                if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
                pthread_cond_timedwait(&c->rx_sep_cv, &c->wake_lock, &ts);
            }
            bool exited = c->quit || atomic_load_explicit(&c->shm->stop, memory_order_acquire);
            atomic_store_explicit(&c->shm->paused_ack, 0, memory_order_release);
            pthread_mutex_unlock(&c->wake_lock);
            c->has_paused_cntvct = false;
            if (exited) break;
            if (c->reanchor_cntvct_on_resume) {
                vtimer_off = mach_absolute_time() - c->loaded_cntvct;
                (void)hv_vcpu_set_vtimer_offset(v, vtimer_off);
                c->reanchor_cntvct_on_resume = false;
            }
            idle_armed = false;
            continue;
        }
        uint64_t pre_kick_gen = atomic_load_explicit(&c->kick_gen, memory_order_acquire);
        if (hv_vcpu_run(v) != HV_SUCCESS) break;
        /* Consume checking_idle unconditionally on every exit so a probe that
         * raced with EXCEPTION/VTIMER cannot leak into a later CANCELED exit. */
        bool due = false;
        if (c->allow_park) {
            pthread_mutex_lock(&c->wake_lock);
            due = c->checking_idle;
            c->checking_idle = false;
            pthread_mutex_unlock(&c->wake_lock);
        }
        uint64_t pc = 0; hv_vcpu_get_reg(v, HV_REG_PC, &pc);
        atomic_store(&c->shm->last_pc, pc);
        if (!atomic_load(&c->shm->in_tz0) && ((pc >= SEP_TZ0_IPA && pc < SEP_TZ0_IPA + SEP_TZ0_SIZE) || pc >= 0xffffffff00000000ULL)) {
            atomic_store(&c->shm->in_tz0, 1);
            printf("[SEPOS] Entered TZ0 pc=0x%llx\n", (unsigned long long)pc);
            child_sync_spi(c);
        }
        if (ex->reason == HV_EXIT_REASON_CANCELED) {
            if (c->allow_park) {
                /* Require two consecutive idle probes at the same WFI+4 PC with
                 * no intervening exits to close the single-instruction post-ISR
                 * ERET window. */
                if (!due) {
                    idle_armed = false;
                } else if (sep_after_wfi(c, v, pc)) {
                    if (idle_armed && idle_pc == pc) {
                        idle_armed = false;
                        pthread_mutex_lock(&c->wake_lock);
                        sep_try_park(c, &v, &ex, vtimer_off, pre_kick_gen, pc);
                        pthread_mutex_unlock(&c->wake_lock);
                        child_sync_spi(c);
                    } else {
                        idle_armed = true;
                        idle_pc = pc;
                    }
                } else {
                    idle_armed = false;
                }
            }
            continue;
        }
        idle_armed = false;
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) { hv_vcpu_set_vtimer_mask(v, true); continue; }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) break;

        uint64_t syn = ex->exception.syndrome;
        uint32_t ec = (uint32_t)((syn >> 26) & 0x3fULL);
        if (ec == 0x01) {
            hv_vcpu_set_reg(v, HV_REG_PC, pc + 4);
            if ((syn & 1ULL) != 0ULL) {
                if (!atomic_load_explicit(&c->shm->stop, memory_order_acquire) &&
                    !atomic_load_explicit(&c->shm->paused_req, memory_order_acquire)) {
                    sched_yield();
                }
            } else {
                child_sync_spi(c);
                uint64_t wait_ns = sep_vcpu_has_pending_irq(c, v) ? 0ULL : sep_compute_wfi_ns(
                    v, vtimer_off, syn, 50000000ULL);
                if (wait_ns > 0ULL) {
                    pthread_mutex_lock(&c->wake_lock);
                    if (sep_can_wait(c, pre_kick_gen)) {
                        (void)sep_wait_relative(c, wait_ns);
                    }
                    pthread_mutex_unlock(&c->wake_lock);
                    child_sync_spi(c);
                }
            }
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
                    uint8_t *p = child_ipa_range(c, pc_ipa, sizeof(insn), false); if (p) memcpy(&insn, p, 4);
                }
                isv0_t op;
                if (vphone_sep_int_decode_isv0(insn, &op)) {
                    if (is_mb) {
                        if (op.pair && op.sz == 8 && op.load && off == 0x100) {
                            uint64_t lo = 0, hi = 0; vphone_sep_int_shm_mbox_pop(c->shm, 1, &lo, &hi);
                            set_g(v, op.rt1, lo); set_g(v, op.rt2, hi);
                            child_sync_spi(c); poke_fd(c->evt_wr, 'I');
                        } else if (op.pair && op.sz == 8 && !op.load && off == 0x200) {
                            child_push_to_ap(c, get_g(v, op.rt1), get_g(v, op.rt2));
                        } else if (!op.pair && op.load) {
                            if (off >= 0x100 && off <= 0x10c) {
                                bool pop = false; set_g(v, op.rt1, vphone_sep_int_shm_slot_r(c->shm, 1, off, op.sz, &pop));
                                if (pop) { child_sync_spi(c); poke_fd(c->evt_wr, 'I'); }
                            } else {
                                set_g(v, op.rt1, vphone_sep_int_shm_reg_r(c->shm, 1, off));
                            }
                        } else if (!op.pair) {
                            uint64_t wv = get_g(v, op.rt1);
                            if (off >= 0x200 && off <= 0x20c) {
                                uint64_t lo = 0, hi = 0;
                                if (vphone_sep_int_shm_slot_w(c->shm, 1, off, op.sz, wv, &lo, &hi)) child_push_to_ap(c, lo, hi);
                            } else { vphone_sep_int_shm_reg_w(c->shm, 1, off, (uint32_t)wv); child_sync_spi(c); }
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
                            if (vphone_sep_int_shm_slot_w(c->shm, 1, off, sz, wv, &lo, &hi)) child_push_to_ap(c, lo, hi);
                        } else { vphone_sep_int_shm_reg_w(c->shm, 1, off, (uint32_t)wv); child_sync_spi(c); }
                    } else if (off >= 0x100 && off <= 0x10c) {
                        bool pop = false; set_g(v, srt, vphone_sep_int_shm_slot_r(c->shm, 1, off, sz, &pop));
                        if (pop) { child_sync_spi(c); poke_fd(c->evt_wr, 'I'); }
                    } else {
                        set_g(v, srt, vphone_sep_int_shm_reg_r(c->shm, 1, off));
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
        if (vphone_sep_int_shm_mbox_pop(c->shm, 0, lo, hi)) { pthread_mutex_unlock(&c->wake_lock); return true; }
        if (atomic_load(&c->shm->stop) || pthread_cond_timedwait(&c->rx_ap_cv, &c->wake_lock, &dl) == ETIMEDOUT) {
            bool ok = vphone_sep_int_shm_mbox_pop(c->shm, 0, lo, hi);
            pthread_mutex_unlock(&c->wake_lock);
            return ok;
        }
    }
}

static int child_rpc(sep_child_t *c, uint8_t seq, uint8_t op, uint8_t arg, uint32_t pay, uint8_t tag, uint64_t *out) {
    uint64_t req = 0xffULL | ((uint64_t)seq << 8) | ((uint64_t)op << 16) | ((uint64_t)arg << 24) | ((uint64_t)pay << 32);
    vphone_sep_int_shm_mbox_push(c->shm, 1, req, 0);
    pthread_mutex_lock(&c->wake_lock);
    atomic_fetch_add_explicit(&c->kick_gen, 1ULL, memory_order_release);
    pthread_cond_broadcast(&c->rx_sep_cv);
    if (c->vcpu_ok) hv_vcpus_exit(&c->vcpu, 1);
    pthread_mutex_unlock(&c->wake_lock);
    uint64_t lo = 0, hi = 0;
    if (!child_wait_ap(c, &lo, &hi, 2000) || (lo & 0xffu) != 0xffu || ((lo >> 8) & 0xffu) != seq || ((lo >> 16) & 0xffu) != tag)
        return -1;
    if (out) *out = lo;
    return 0;
}

static int child_phase1(sep_child_t *c, uint8_t *seq_out, uint64_t *d2_out) {
    vphone_sep_int_shm_reg_w(c->shm, 0, 0x10, 1u);
    vphone_sep_int_shm_reg_w(c->shm, 0, 0x14, 1u << 31);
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

/* Run active probes in 1 ms pairs so consecutive WFI detection stays fast.
 * When active probes do not lead to parking (busy SEP or timer < 35 ms),
 * back off exponentially between pairs (4 -> 16 -> 64 -> 160 ms cap).
 * Once parked, wake on pipe traffic or just after the guest timer. */
static int sep_idle_poll_ms(const sep_child_t *c, char previous, uint64_t now) {
    const int probe_ms = 1;
    if (c->paused) return 250;
    if (previous == 'K' || previous == 'R') return probe_ms;
    if (!c->parked) {
        if (c->idle_probes < 2U || (c->idle_probes & 1U)) return probe_ms;
        uint32_t pair = (c->idle_probes / 2U) - 1U;
        int backoff = pair >= 3U ? 160 : (4 << (pair * 2U));
        return backoff > 160 ? 160 : backoff;
    }
    if (!c->park_timer_at) return 2;
    if (c->park_timer_at <= now) return probe_ms;
    uint64_t until = (c->park_timer_at - now) / 1000000ULL;
    return until >= 250 ? 250 : (int)until + probe_ms;
}

static void sep_idle_note_probe(sep_child_t *c) {
    /* Alternate 8 <-> 9 at the 160 ms cap so active probes stay paired (160, 1). */
    c->idle_probes = c->idle_probes < 9U ? c->idle_probes + 1U : 8U;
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

    size_t rlen = 0; uint8_t *rdata = vphone_sep_int_read_bin(opensep_path, &rlen);
    if (!rdata || rlen > SEP_ROM_SIZE) _exit(1);
    c.rom = mmap(NULL, SEP_ROM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    c.ram = mmap(NULL, SEP_RAM_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    c.tz0 = mmap(NULL, SEP_TZ0_SIZE, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (c.rom == MAP_FAILED || c.ram == MAP_FAILED || c.tz0 == MAP_FAILED) _exit(1);
    memcpy(c.rom, rdata, rlen); free(rdata);
    if (sepfw_path) c.img4 = vphone_sep_int_wrap_im4p_as_img4(sepfw_path, &c.img4_len);
    c.storage_fd = -1;
    if (storage_path) storage_open(&c, storage_path);

    if (!sep_create_domain(&c, false)) _exit(1);

    char cmd = 0;
    for (;;) {
        if (c.allow_park) {
            struct pollfd p = {.fd = cmd_rd, .events = POLLIN};
            pthread_mutex_lock(&c.wake_lock);
            int quiet_ms = sep_idle_poll_ms(&c, cmd, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
            pthread_mutex_unlock(&c.wake_lock);
            int rc = poll(&p, 1, quiet_ms);
            if (rc < 0 && errno == EINTR) continue;
            if (rc < 0) break;
            if (rc == 0) {
                cmd = 0;
                pthread_mutex_lock(&c.wake_lock);
                if (c.vcpu_ok && !c.paused && !atomic_load(&c.shm->paused_req)) {
                    c.checking_idle = hv_vcpus_exit(&c.vcpu, 1) == HV_SUCCESS;
                    if (c.checking_idle) sep_idle_note_probe(&c);
                }
                pthread_mutex_unlock(&c.wake_lock);
                continue;
            }
        }
        ssize_t rr = read(cmd_rd, &cmd, 1);
        if (rr < 0 && errno == EINTR) continue;
        if (rr != 1) break;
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
            c.idle_probes = 0;
            atomic_fetch_add_explicit(&c.kick_gen, 1ULL, memory_order_release);
            pthread_cond_broadcast(&c.rx_sep_cv);
            if (c.vcpu_ok) hv_vcpus_exit(&c.vcpu, 1);
            pthread_mutex_unlock(&c.wake_lock);
        } else if (cmd == 'H') {
            pthread_mutex_lock(&c.wake_lock);
            c.paused = true;
            atomic_store_explicit(&c.shm->paused_req, 1, memory_order_release);
            if (!c.th_on) atomic_store_explicit(&c.shm->paused_ack, 1, memory_order_release);
            atomic_fetch_add_explicit(&c.kick_gen, 1ULL, memory_order_release);
            pthread_cond_broadcast(&c.rx_sep_cv);
            if (c.vcpu_ok) hv_vcpus_exit(&c.vcpu, 1);
            pthread_mutex_unlock(&c.wake_lock);
        } else if (cmd == 'R') {
            pthread_mutex_lock(&c.wake_lock);
            c.idle_probes = 0;
            c.paused = false;
            atomic_store_explicit(&c.shm->paused_req, 0, memory_order_release);
            atomic_store_explicit(&c.shm->paused_ack, 0, memory_order_release);
            atomic_fetch_add_explicit(&c.kick_gen, 1ULL, memory_order_release);
            pthread_cond_broadcast(&c.rx_sep_cv);
            pthread_mutex_unlock(&c.wake_lock);
        } else if (cmd == 'D') {
            atomic_store_explicit(&c.shm->snap_done, 0, memory_order_release);
            atomic_store_explicit(&c.shm->snap_save_req, 1, memory_order_release);
            pthread_mutex_lock(&c.wake_lock);
            pthread_cond_broadcast(&c.rx_sep_cv);
            pthread_mutex_unlock(&c.wake_lock);
        } else if (cmd == 'L') {
            atomic_store_explicit(&c.shm->paused_req, 1, memory_order_release);
            atomic_store_explicit(&c.shm->snap_done, 0, memory_order_release);
            if (!c.th_on) {
                c.snap_load_mode = true;
                c.allow_park = vphone_hv_sep_park_enabled();
                if (c.allow_park) vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
                int rc = pthread_create(&c.th, NULL, sep_vcpu_thread, &c);
                if (rc == 0) c.th_on = true;
                else sep_fail_start(&c, rc);
            }
        }
    }

    pthread_mutex_lock(&c.wake_lock);
    c.quit = true;
    c.paused = false;
    atomic_store_explicit(&c.shm->stop, 1, memory_order_release);
    atomic_fetch_add_explicit(&c.kick_gen, 1ULL, memory_order_release);
    pthread_cond_broadcast(&c.rx_sep_cv); pthread_cond_broadcast(&c.rx_ap_cv);
    if (c.vcpu_ok) hv_vcpus_exit(&c.vcpu, 1);
    pthread_mutex_unlock(&c.wake_lock);
    if (c.th_on) pthread_join(c.th, NULL);
    hv_vm_destroy();
    _exit(0);
}

int vphone_hv_sep_worker_main(int argc, char **argv) {
    vphone_sep_int_parent_pid = getppid();
    if (vphone_sep_int_parent_pid <= 1) return 1;
    int shm_fd = -1, cmd_fd = -1, evt_fd = -1;
    const char *ram_port = NULL;
    uint64_t dram_base = VPHONE_DRAM_BASE, dram_size = 0;
    const char *opensep_path = NULL, *sepfw_path = NULL, *storage_path = NULL;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = (i + 1 < argc) ? argv[i + 1] : NULL;
        if (!strcmp(a, "--sep-worker")) continue;
        if (!v) continue;
        if (!strcmp(a, "--shm-fd")) shm_fd = atoi(argv[++i]);
        else if (!strcmp(a, "--ram-port")) ram_port = argv[++i];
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
    if (ram_port && dram_size > 0ULL && !(ap_ram = vphone_sep_int_map_port(ram_port, dram_size))) {
        munmap(shm, sizeof(sep_shm_t));
        return 1;
    }
    sep_child_main(shm, ap_ram, dram_base, dram_size, opensep_path, sepfw_path, storage_path, cmd_fd, evt_fd);
    return 0;
}

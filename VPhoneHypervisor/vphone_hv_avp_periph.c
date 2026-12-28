#define _DARWIN_C_SOURCE
#include "vphone_hv_mmio_internal.h"
#include "vphone_hv_snap.h"

#include <CommonCrypto/CommonCryptor.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>

static pthread_mutex_t g_aes_lock = PTHREAD_MUTEX_INITIALIZER, g_sep_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_t g_sep_boot_th;
static bool g_sep_boot_th_on;
static struct {
    bool enabled;
    uint32_t ctrl, irq_st, irq_en, water, key_cmd, cmd_buf[8], cmd_idx, cmd_need, fval, hw_flag, spi_id;
    uint64_t flag_pa; uint8_t iv[16];
} g_aes;
static uint32_t g_sio_aes_disable = 0U;
static struct {
    uint64_t lower;
    uint64_t upper;
    uint64_t ctrl;
} g_avp_ctrr[16];
static struct {
    bool initialized;
    uint32_t mr;
    uint32_t lr;
    int64_t offset_sec;
    uint32_t cr;
    uint32_t imsc;
    uint32_t ris;
} g_pl031 = { .cr = 1U };
static struct {
    bool initialized;
    uint64_t boot_wall_us;
    uint64_t boot_mono_us;
    uint64_t load_reg;
    uint64_t time_offset_us;
    uint64_t imsc;
    uint64_t ris;
    uint64_t ctrl;
} g_avp_rtc;

/* A device asserted its line or sent a message. */
static void irq_raised(void) {
    atomic_fetch_add_explicit(&vphone_hv_g_irq_raised_cnt, 1ULL, memory_order_relaxed);
    vphone_hv_vcpu_notify_irq();
}

static uint64_t avp_rtc_mono_us(void) {
    struct timespec ts = {0, 0};
    (void)clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)ts.tv_nsec / 1000ULL;
}

static void avp_rtc_ensure_init_locked(void) {
    if (g_avp_rtc.initialized) return;
    struct timeval tv = {0, 0};
    (void)gettimeofday(&tv, NULL);
    g_avp_rtc.boot_wall_us = (uint64_t)tv.tv_sec * 1000000ULL + (uint64_t)tv.tv_usec;
    g_avp_rtc.boot_mono_us = avp_rtc_mono_us();
    g_avp_rtc.load_reg = 0ULL;
    g_avp_rtc.time_offset_us = 0ULL;
    g_avp_rtc.imsc = 0ULL;
    g_avp_rtc.ris = 0ULL;
    g_avp_rtc.ctrl = 1ULL;
    g_avp_rtc.initialized = true;
}

static void avp_rtc_update_irq_locked(void) {
    bool lvl = (g_avp_rtc.imsc & g_avp_rtc.ris) != 0ULL;
    hv_gic_set_spi(VPHONE_SPI_AVP_RTC, lvl);
    if (lvl) irq_raised();
}

uint64_t vphone_avp_rtc_read_locked(uint64_t off) {
    avp_rtc_ensure_init_locked();
    if ((off & 7ULL) != 0ULL) return 0ULL;
    switch (off) {
    case 0x00ULL: /* RTCDR: microseconds since Unix epoch */
        return g_avp_rtc.boot_wall_us + (avp_rtc_mono_us() - g_avp_rtc.boot_mono_us) + g_avp_rtc.time_offset_us;
    case 0x08ULL: /* RTCMR */
        return 0ULL;
    case 0x10ULL: /* RTCLR */
        return g_avp_rtc.load_reg;
    case 0x18ULL: /* RTCCR */
        return g_avp_rtc.ctrl;
    case 0x20ULL: /* RTCIMSC */
        return g_avp_rtc.imsc;
    case 0x28ULL: /* RTCRIS */
        return g_avp_rtc.ris;
    case 0x30ULL: /* RTCMIS */
        return g_avp_rtc.imsc & g_avp_rtc.ris;
    case 0x38ULL: /* RTCICR (write-only) */
        return 0ULL;
    case 0x40ULL: /* AVP_RTC_VERSION */
        return 0xf001ULL;
    default:
        return 0ULL;
    }
}

void vphone_avp_rtc_write_locked(uint64_t off, uint64_t val) {
    avp_rtc_ensure_init_locked();
    if ((off & 7ULL) != 0ULL) return;
    switch (off) {
    case 0x08ULL: /* RTCMR */
        break;
    case 0x10ULL: { /* RTCLR */
        uint64_t base_us = g_avp_rtc.boot_wall_us + (avp_rtc_mono_us() - g_avp_rtc.boot_mono_us);
        g_avp_rtc.load_reg = val;
        g_avp_rtc.time_offset_us = val - base_us;
        break;
    }
    case 0x20ULL: /* RTCIMSC */
        g_avp_rtc.imsc = (g_avp_rtc.imsc & ~7ULL) | (val & 7ULL);
        avp_rtc_update_irq_locked();
        break;
    case 0x38ULL: /* RTCICR */
        if ((val & 7ULL) != 0ULL) {
            g_avp_rtc.ris &= ~(val & 7ULL);
            avp_rtc_update_irq_locked();
        }
        break;
    default:
        break;
    }
}

static const uint8_t k_pl031_id[8] = {
    0x31U, 0x10U, 0x04U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U,
};

static void pl031_ensure_init_locked(void) {
    if (g_pl031.initialized) return;
    g_pl031.mr = 0U;
    g_pl031.lr = 0U;
    g_pl031.offset_sec = 0LL;
    g_pl031.cr = 1U;
    g_pl031.imsc = 0U;
    g_pl031.ris = 0U;
    g_pl031.initialized = true;
}

uint64_t vphone_pl031_read_locked(uint64_t off) {
    pl031_ensure_init_locked();
    if (off >= 0xfe0ULL && off < 0x1000ULL && ((off & 3ULL) == 0ULL)) {
        return k_pl031_id[(off - 0xfe0ULL) >> 2];
    }
    switch (off) {
    case 0x000ULL: /* RTCDR */
        return (g_pl031.cr & 1U) ? (uint32_t)((int64_t)time(NULL) + g_pl031.offset_sec) : g_pl031.lr;
    case 0x004ULL: /* RTCMR */
        return g_pl031.mr;
    case 0x008ULL: /* RTCLR */
        return g_pl031.lr;
    case 0x00cULL: /* RTCCR */
        return g_pl031.cr;
    case 0x010ULL: /* RTCIMSC */
        return g_pl031.imsc;
    case 0x014ULL: /* RTCRIS */
        return g_pl031.ris;
    case 0x018ULL: /* RTCMIS */
        return g_pl031.ris & g_pl031.imsc;
    case 0x01cULL: /* RTCICR (write-only) */
    default:
        return 0ULL;
    }
}

void vphone_pl031_write_locked(uint64_t off, uint64_t val) {
    pl031_ensure_init_locked();
    switch (off) {
    case 0x004ULL: /* RTCMR */
        g_pl031.mr = (uint32_t)val;
        break;
    case 0x008ULL: /* RTCLR */
        g_pl031.lr = (uint32_t)val;
        g_pl031.offset_sec = (int64_t)(uint32_t)val - (int64_t)time(NULL);
        break;
    case 0x00cULL: /* RTCCR */
        g_pl031.cr = (uint32_t)(val & 1ULL);
        break;
    case 0x010ULL: /* RTCIMSC */
        g_pl031.imsc = (uint32_t)(val & 1ULL);
        break;
    case 0x01cULL: /* RTCICR */
        g_pl031.ris &= ~(uint32_t)(val & 1ULL);
        break;
    default:
        break;
    }
}

uint64_t vphone_avp_ctrr_read_locked(uint64_t off) {
    if (off >= 0x40ULL && off < 0x240ULL) {
        uint32_t slot = (uint32_t)((off - 0x40ULL) >> 5);
        uint32_t foff = (uint32_t)(off & 0x1fULL);
        if (foff == 0x00U) return g_avp_ctrr[slot].lower;
        if (foff == 0x08U) return g_avp_ctrr[slot].upper;
        if (foff == 0x10U) return g_avp_ctrr[slot].ctrl;
        return 0ULL;
    }
    switch (off) {
    case 0x00ULL:
        return 0x63747272ULL; /* 'ctrr' */
    case 0x04ULL:
        return 1ULL;
    case 0x08ULL:
        return (vphone_hv_g_smp_cpus >= 32U) ? 0xffffffffULL : ((1ULL << vphone_hv_g_smp_cpus) - 1ULL);
    case 0x0cULL:
        return 16ULL;
    case 0x10ULL:
        return 14ULL;
    case 0x20ULL:
        return vphone_hv_g_dram_base;
    case 0x28ULL:
        return (vphone_hv_g_dram_size >= 0x4000ULL)
            ? (vphone_hv_g_dram_base + vphone_hv_g_dram_size - 0x4000ULL)
            : vphone_hv_g_dram_base;
    default:
        return 0ULL;
    }
}

void vphone_avp_ctrr_write_locked(uint64_t off, uint64_t val) {
    if (off < 0x40ULL || off >= 0x240ULL) return;
    uint32_t slot = (uint32_t)((off - 0x40ULL) >> 5);
    uint32_t foff = (uint32_t)(off & 0x1fULL);
    if ((g_avp_ctrr[slot].ctrl & 1ULL) != 0ULL) return;
    if (foff == 0x00U) {
        if ((g_avp_ctrr[slot].ctrl & 2ULL) == 0ULL) g_avp_ctrr[slot].lower = val;
    } else if (foff == 0x08U) {
        if ((g_avp_ctrr[slot].ctrl & 2ULL) == 0ULL) g_avp_ctrr[slot].upper = val;
    } else if (foff == 0x10U) {
        if (val < 8ULL) g_avp_ctrr[slot].ctrl = val;
    }
}

bool vphone_avp_cfg_byte_writable(uint64_t off) {
    return (off >= 0x028ULL && off <= 0x02bULL) ||
           (off >= 0x034ULL && off <= 0x037ULL) ||
           (off >= 0x064ULL && off <= 0x073ULL) ||
           (off >= 0x300ULL && off <= 0x4ffULL) ||
           (off >= 0x60cULL && off <= 0x64fULL);
}

void vphone_avp_cfg_dma_write_locked(uint64_t req_gpa) {
    if (!vphone_hv_boot_ensure_ram_writable(req_gpa, 0x18U)) return;
    uint8_t *req_p = vphone_hv_gpa_to_host(req_gpa, 0x18U);
    if (!req_p) return;
    atomic_thread_fence(memory_order_acquire);
    uint16_t ver = 0U;
    uint8_t dir = 0U;
    uint32_t target = 0U;
    uint64_t buf_gpa = 0ULL, buf_len = 0ULL;
    memcpy(&ver, req_p + 0x00, 2);
    memcpy(&dir, req_p + 0x02, 1);
    memcpy(&target, req_p + 0x04, 4);
    memcpy(&buf_gpa, req_p + 0x08, 8);
    memcpy(&buf_len, req_p + 0x10, 8);
    if (ver != 1U || dir < 1U || dir > 3U) return;

    const uint64_t done_hdr = ((uint64_t)0x100U << 16) | 1ULL; /* 0x01000001U */
    uint8_t *buf_p = NULL;
    if (buf_len > 0ULL) {
        if (buf_len <= (uint64_t)SIZE_MAX) {
            buf_p = vphone_hv_gpa_to_host(buf_gpa, (size_t)buf_len);
        }
        if (!buf_p) {
            uint64_t err = 14ULL; /* EFAULT */
            uint64_t zero = 0ULL;
            memcpy(req_p + 0x08, &err, 8);
            memcpy(req_p + 0x10, &zero, 8);
            atomic_thread_fence(memory_order_release);
            memcpy(req_p + 0x00, &done_hdr, 8);
            return;
        }
    }

    uint64_t err = 0ULL;
    uint64_t actual_len = 0ULL;
    if (target == 3U) {
        uint32_t feats[2];
        uint32_t nfeats = 0U;
        /* Do not advertise FEAT_CSV2_2 (0x90e0111dU): when csv2_2 or scxtnum0 is active,
         * SCXTNUM_EL0 backs SPRR_PERM_EL0 and is not free for guest CSV2_2 use. */
        feats[nfeats++] = 0x5f8c73e6U;
        feats[nfeats++] = 0xb49fa878U;
        uint64_t feat_bytes = (uint64_t)nfeats * sizeof(uint32_t);
        if (dir == 1U) {
            actual_len = feat_bytes;
            if (buf_len < feat_bytes) {
                err = 12ULL; /* ENOMEM */
            } else if (buf_p) {
                if (!vphone_hv_boot_ensure_ram_writable(buf_gpa, (size_t)feat_bytes)) {
                    err = 14ULL; /* EFAULT */
                    actual_len = 0ULL;
                } else {
                    memcpy(buf_p, feats, (size_t)feat_bytes);
                }
            }
        } else {
            err = 22ULL; /* EINVAL */
        }
    } else if (target == 1U) {
        err = (dir == 1U) ? 2ULL /* ENOENT */ : 22ULL /* EINVAL */;
    } else {
        err = 45ULL; /* ENOTSUP */
    }

    memcpy(req_p + 0x08, &err, 8);
    memcpy(req_p + 0x10, &actual_len, 8);
    atomic_thread_fence(memory_order_release);
    memcpy(req_p + 0x00, &done_hdr, 8);
}

void vphone_hv_pci_msi_cb(uint64_t a, uint32_t d, uint32_t fb, void *ctx) {
    (void)ctx;
    if (a && hv_gic_send_msi(a, d) == HV_SUCCESS) {
        irq_raised();
        return;
    }
    if (fb >= 32U && fb < 1020U) {
        hv_gic_set_spi(fb, true);
        irq_raised();
    }
}

void vphone_hv_spi_cb(uint32_t spi, bool lvl, void *ctx) {
    (void)ctx;
    hv_gic_set_spi(spi, lvl);
    if (lvl) irq_raised();
}

static uint32_t aes_resolve_spi_locked(void) {
    uint64_t en1 = 0ULL, en2 = 0ULL;
    if (hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &en1) == HV_SUCCESS &&
        (en1 & (1ULL << 18)) != 0ULL) {
        if (g_aes.spi_id && g_aes.spi_id != VPHONE_SPI_AES) hv_gic_set_spi(g_aes.spi_id, false);
        g_aes.spi_id = VPHONE_SPI_AES;
        return g_aes.spi_id;
    }
    if (!g_aes.spi_id &&
        hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER2, &en2) == HV_SUCCESS &&
        (en2 & (1ULL << 18)) != 0ULL) {
        g_aes.spi_id = 82U;
    }
    return g_aes.spi_id;
}

static void aes_sync_irq_locked(bool allow_resolve) {
    uint32_t spi = allow_resolve ? aes_resolve_spi_locked() : g_aes.spi_id;
    if (!spi) return;
    uint32_t st = __atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE);
    uint32_t en = __atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE);
    bool lvl = (st & en) != 0U;
    hv_gic_set_spi(spi, lvl);
    if (lvl) irq_raised();
}

void vphone_aes_write(uint64_t off, uint64_t val) {
    pthread_mutex_lock(&g_aes_lock);
    if (off == 0x08) {
        g_aes.ctrl = (uint32_t)val;
        if (val & 1ULL) g_aes.enabled = true;
        if (val & 2ULL) g_aes.enabled = false;
    } else if (off == 0x18) {
        (void)__atomic_and_fetch(&g_aes.irq_st, ~(uint32_t)val, __ATOMIC_ACQ_REL);
        aes_sync_irq_locked(false);
    } else if (off == 0x1c) {
        __atomic_store_n(&g_aes.irq_en, (uint32_t)val, __ATOMIC_RELEASE);
        aes_sync_irq_locked(false);
    } else if (off == 0x20) {
        g_aes.water = (uint32_t)val;
    } else if (off == 0x200) {
        uint32_t w = (uint32_t)val;
        if (!g_aes.cmd_need) { uint32_t op = (w >> 28) & 0xfU; g_aes.cmd_buf[0] = w; g_aes.cmd_idx = 1;
            g_aes.cmd_need = (op == 2) ? 5 : (op == 5) ? 4 : (op == 6) ? 2 : 1; }
        else g_aes.cmd_buf[g_aes.cmd_idx++] = w;
        if (g_aes.cmd_idx >= g_aes.cmd_need) {
            uint32_t c0 = g_aes.cmd_buf[0], op = (c0 >> 28) & 0xfU;
            if (op == 1) g_aes.key_cmd = c0;
            else if (op == 2) memcpy(g_aes.iv, &g_aes.cmd_buf[1], 16);
            else if (op == 5) {
                uint32_t len = c0 & 0xffffffU, hi = g_aes.cmd_buf[1];
                uint64_t spa = ((uint64_t)(hi & 0xfU) << 32) | g_aes.cmd_buf[2],
                         dpa = ((uint64_t)((hi >> 16) & 0xfU) << 32) | g_aes.cmd_buf[3];
                const uint8_t *sp = vphone_hv_gpa_to_host_const(spa, len);
                uint8_t *dp = (len > 0U && vphone_hv_boot_ensure_ram_writable(dpa, len))
                    ? vphone_hv_gpa_to_host(dpa, len)
                    : NULL;
                if (sp && dp) {
                    uint8_t key[16] = {0x56,0x50,0x48,0x4f,0x4e,0x45,0x41,0x45,0x53,0x4b,0x45,0x59,0,0,0,0};
                    uint32_t kt = g_aes.key_cmd & ~0x00010000U; memcpy(key + 12, &kt, 4); size_t ol = 0;
                    CCCrypt((g_aes.key_cmd & 0x00010000U) ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0,
                            key, 16, g_aes.iv, sp, len, dp, len, &ol);
                }
            } else if (op == 6) {
                g_aes.flag_pa = ((uint64_t)(c0 & 0xfU) << 32) | g_aes.cmd_buf[1];
                g_aes.fval = c0 & 0x3ffU;
            }
            else if (op == 8 && (c0 & 0xff000000U) == 0x88000000U) {
                /* Complete synchronously under g_aes_lock so DMA flag writes, hw_flag
                 * updates, and level-triggered SPI assertions are strictly ordered with
                 * guest IRQ ACKs (off=0x18) under SMP. */
                uint8_t *fp = vphone_hv_boot_ensure_ram_writable(g_aes.flag_pa, 4U)
                    ? vphone_hv_gpa_to_host(g_aes.flag_pa, 4U)
                    : NULL;
                if (fp) __atomic_store_n((uint32_t *)fp, g_aes.fval, __ATOMIC_RELEASE);
                __atomic_store_n(&g_aes.hw_flag, c0 & 0xffU, __ATOMIC_RELEASE);
                (void)__atomic_or_fetch(&g_aes.irq_st, (1U << 5), __ATOMIC_ACQ_REL);
                aes_sync_irq_locked(true);
            }
            g_aes.cmd_need = 0;
        }
    }
    pthread_mutex_unlock(&g_aes_lock);
}

static void *sepos_async_boot(void *arg) {
    vphone_sep_bootstrap_sepos(vphone_hv_g_sep, (uint64_t)(uintptr_t)arg);
    return NULL;
}

void vphone_sep_ensure_started(const vphone_hv_vmm_ctx_t *vctx) {
    if (atomic_load(&vphone_hv_g_use_sep) != 3 || !vphone_hv_g_sep) return;
    pthread_mutex_lock(&g_sep_lock);
    if (atomic_load(&vphone_hv_g_use_sep) == 3 && vphone_hv_g_sep) {
        atomic_store(&vphone_hv_g_use_sep, 1);
        if (vphone_hv_g_sepos_preboot && !vphone_hv_g_dfu_mode) {
            if (pthread_create(&g_sep_boot_th, NULL, sepos_async_boot, (void *)(uintptr_t)vctx->sep_stage_pa) == 0)
                g_sep_boot_th_on = true;
        } else {
            vphone_sep_start(vphone_hv_g_sep);
        }
    }
    pthread_mutex_unlock(&g_sep_lock);
}


uint64_t vphone_aes_read(uint64_t aes_off) {
    pthread_mutex_lock(&g_aes_lock);
    uint64_t r = (aes_off == 0x08ULL) ? 0ULL :
                 (aes_off == 0x0cULL) ? (g_aes.enabled ? 0x3fc0ULL : 0x3f80ULL) :
                 (aes_off == 0x18ULL) ? (uint64_t)__atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE) :
                 (aes_off == 0x1cULL) ? (uint64_t)__atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) :
                 (aes_off == 0x20ULL) ? (uint64_t)g_aes.water :
                 (aes_off == 0x24ULL) ? (g_aes.cmd_need ? ((uint64_t)g_aes.cmd_idx << 8) : 2ULL) :
                 (aes_off == 0x30ULL) ? (uint64_t)__atomic_load_n(&g_aes.hw_flag, __ATOMIC_ACQUIRE) : 0ULL;
    pthread_mutex_unlock(&g_aes_lock);
    return r;
}

uint32_t vphone_sio_aes_disable_read_locked(void) {
    return g_sio_aes_disable;
}

void vphone_sio_aes_disable_write_locked(uint64_t val) {
    g_sio_aes_disable |= (uint32_t)(val & 0xfULL);
}

void vphone_avp_periph_reset(void) {
    pthread_mutex_lock(&g_aes_lock);
    memset(&g_aes, 0, sizeof(g_aes));
    pthread_mutex_unlock(&g_aes_lock);
    pthread_mutex_lock(&vphone_hv_g_mmio_lock);
    g_sio_aes_disable = 0U;
    memset(g_avp_ctrr, 0, sizeof(g_avp_ctrr));
    memset(&g_pl031, 0, sizeof(g_pl031));
    g_pl031.cr = 1U;
    memset(&g_avp_rtc, 0, sizeof(g_avp_rtc));
    pthread_mutex_unlock(&vphone_hv_g_mmio_lock);
}

void vphone_hv_mmio_join_sep_boot(void) {
    pthread_mutex_lock(&g_sep_lock);
    bool join_sep = g_sep_boot_th_on;
    g_sep_boot_th_on = false;
    pthread_mutex_unlock(&g_sep_lock);
    if (join_sep) pthread_join(g_sep_boot_th, NULL);
}


size_t vphone_hv_mmio_save_aes(void *dst, size_t cap) {
    pthread_mutex_lock(&g_aes_lock);
    size_t n = sizeof(g_aes);
    if (dst && cap >= n) memcpy(dst, &g_aes, n);
    pthread_mutex_unlock(&g_aes_lock);
    return n;
}

void vphone_hv_mmio_load_aes(const void *src, size_t len) {
    pthread_mutex_lock(&g_aes_lock);
    if (src && len == sizeof(g_aes)) memcpy(&g_aes, src, len);
    pthread_mutex_unlock(&g_aes_lock);
}

typedef struct {
    uint32_t sio_aes_disable;
    uint32_t _pad;
    uint8_t  ctrr[sizeof(g_avp_ctrr)];
    uint8_t  avp_rtc[sizeof(g_avp_rtc)];
    uint8_t  pl031[sizeof(g_pl031)];
} vphone_mmio_ext_snap_t;

size_t vphone_hv_mmio_save_ext(void *buf, size_t cap) {
    if (!buf || cap < sizeof(vphone_mmio_ext_snap_t)) return sizeof(vphone_mmio_ext_snap_t);
    vphone_mmio_ext_snap_t st;
    memset(&st, 0, sizeof(st));
    st.sio_aes_disable = g_sio_aes_disable;
    memcpy(st.ctrr, g_avp_ctrr, sizeof(g_avp_ctrr));
    memcpy(st.avp_rtc, &g_avp_rtc, sizeof(g_avp_rtc));
    memcpy(st.pl031, &g_pl031, sizeof(g_pl031));
    memcpy(buf, &st, sizeof(st));
    return sizeof(st);
}

int vphone_hv_mmio_load_ext(const void *buf, size_t len) {
    if (!buf || len != sizeof(vphone_mmio_ext_snap_t)) return -1;
    vphone_mmio_ext_snap_t st;
    memcpy(&st, buf, sizeof(st));
    g_sio_aes_disable = st.sio_aes_disable;
    memcpy(g_avp_ctrr, st.ctrr, sizeof(g_avp_ctrr));
    memcpy(&g_avp_rtc, st.avp_rtc, sizeof(g_avp_rtc));
    memcpy(&g_pl031, st.pl031, sizeof(g_pl031));
    return 0;
}

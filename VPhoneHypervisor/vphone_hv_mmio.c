#define _DARWIN_C_SOURCE
#include "vphone_hv_main_internal.h"

#include <CommonCrypto/CommonCryptor.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define VZ_AUX_STORAGE_MAGIC       0x271dad97feb3d5a5ULL
#define VZ_AUX_STORAGE_DATA_OFFSET 0x4000ULL

typedef struct {
    int fd;
    bool read_only;
    bool virtual_zero;
    uint64_t base_offset;
    uint64_t size_bytes;
    uint32_t enable;
    uint32_t status;
    uint32_t qsel;
    uint8_t cfg[64];
    pthread_mutex_t lock;
} simple_blk_t;

static simple_blk_t g_sblk_root = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };
static simple_blk_t g_sblk_util = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };

static pthread_mutex_t g_mmio_lock = PTHREAD_MUTEX_INITIALIZER, g_pg_lock = PTHREAD_MUTEX_INITIALIZER,
    g_aes_lock = PTHREAD_MUTEX_INITIALIZER, g_sep_lock = PTHREAD_MUTEX_INITIALIZER;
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
    if (lvl) vphone_hv_vcpu_notify_irq();
}

static uint64_t avp_rtc_read_locked(uint64_t off) {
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

static void avp_rtc_write_locked(uint64_t off, uint64_t val) {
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

static uint64_t pl031_read_locked(uint64_t off) {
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

static void pl031_write_locked(uint64_t off, uint64_t val) {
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

static uint64_t avp_ctrr_read_locked(uint64_t off) {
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

static void avp_ctrr_write_locked(uint64_t off, uint64_t val) {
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

static inline bool avp_cfg_byte_writable(uint64_t off) {
    return (off >= 0x028ULL && off <= 0x02bULL) ||
           (off >= 0x034ULL && off <= 0x037ULL) ||
           (off >= 0x064ULL && off <= 0x073ULL) ||
           (off >= 0x300ULL && off <= 0x4ffULL) ||
           (off >= 0x60cULL && off <= 0x64fULL);
}

static void handle_avp_cfg_dma_write_locked(uint64_t req_gpa) {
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

static inline uint64_t apply_sse_sf(uint64_t v, uint32_t sz, uint32_t sse, uint32_t sf) {
    if (sz < 8) v &= (1ULL << (sz * 8)) - 1ULL;
    if (sse && sz < 8 && (v & (1ULL << (sz * 8 - 1)))) v |= ~((1ULL << (sz * 8)) - 1ULL);
    return sf ? v : (v & 0xffffffffULL);
}

void vphone_hv_pci_msi_cb(uint64_t a, uint32_t d, uint32_t fb, void *ctx) {
    (void)ctx;
    if (a && hv_gic_send_msi(a, d) == HV_SUCCESS) {
        vphone_hv_vcpu_notify_irq();
        return;
    }
    if (fb >= 32U && fb < 1020U) {
        hv_gic_set_spi(fb, true);
        vphone_hv_vcpu_notify_irq();
    }
}

void vphone_hv_spi_cb(uint32_t spi, bool lvl, void *ctx) {
    (void)ctx;
    hv_gic_set_spi(spi, lvl);
    if (lvl) vphone_hv_vcpu_notify_irq();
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
    if (lvl) vphone_hv_vcpu_notify_irq();
}

static void handle_aes_write(uint64_t off, uint64_t val) {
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
                uint64_t spa = ((uint64_t)(hi & 0xfU) << 32) | g_aes.cmd_buf[2], dpa = ((uint64_t)((hi >> 16) & 0xfU) << 32) | g_aes.cmd_buf[3];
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
            } else if (op == 6) { g_aes.flag_pa = ((uint64_t)(c0 & 0xfU) << 32) | g_aes.cmd_buf[1]; g_aes.fval = c0 & 0x3ffU; }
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
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_AUX_EFFICIENCY);
    vphone_sep_bootstrap_sepos(vphone_hv_g_sep, (uint64_t)(uintptr_t)arg);
    return NULL;
}

static void ensure_sep_started(const vphone_hv_vmm_ctx_t *vctx) {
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

/* ---------- Synchronous SimpleVirtioBlock (0x30000000 root / 0x30010000 util) ---------- */

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint32_t len;
    uint16_t count;
    uint16_t flags;
} simple_blk_desc_t;

typedef struct __attribute__((packed)) {
    uint32_t type;
    uint32_t reserved;
    uint64_t sector;
} simple_blk_req_hdr_t;

static void simple_blk_destroy(simple_blk_t *b) {
    pthread_mutex_lock(&b->lock);
    if (b->fd >= 0) { close(b->fd); b->fd = -1; }
    b->read_only = false;
    b->virtual_zero = false;
    b->base_offset = 0ULL;
    b->size_bytes = 0ULL;
    b->enable = 0U;
    b->status = 0U;
    b->qsel = 0U;
    memset(b->cfg, 0, sizeof(b->cfg));
    pthread_mutex_unlock(&b->lock);
}

static void simple_blk_init(simple_blk_t *b, const char *path, bool fallback_virtual_32m) {
    simple_blk_destroy(b);
    pthread_mutex_lock(&b->lock);
    uint64_t sz = 0ULL;
    const uint32_t blk_sz = 512U;
    if (path && path[0]) {
        int fd = open(path, O_RDWR);
        bool ro = false;
        if (fd < 0 && fallback_virtual_32m) {
            fd = open(path, O_RDWR | O_CREAT, 0666);
            if (fd >= 0) {
                (void)fchmod(fd, 0777);
                if (ftruncate(fd, (off_t)(32ULL * 1024ULL * 1024ULL)) != 0) {
                    close(fd);
                    fd = -1;
                }
            }
        }
        if (fd < 0) { fd = open(path, O_RDONLY); ro = true; }
        if (fd >= 0) {
            struct stat st;
            if (fstat(fd, &st) == 0 && st.st_size > 0) {
                uint64_t base_off = 0ULL;
                if ((uint64_t)st.st_size >= VZ_AUX_STORAGE_DATA_OFFSET) {
                    uint64_t magic = 0ULL;
                    if (pread(fd, &magic, sizeof(magic), 0) == (ssize_t)sizeof(magic) &&
                        magic == VZ_AUX_STORAGE_MAGIC) {
                        base_off = VZ_AUX_STORAGE_DATA_OFFSET;
                    }
                }
                b->fd = fd;
                b->read_only = ro;
                b->base_offset = base_off;
                sz = (uint64_t)st.st_size - base_off;
            } else {
                close(fd);
            }
        }
    }
    if (b->fd < 0 && fallback_virtual_32m) {
        b->virtual_zero = true;
        sz = 32ULL * 1024ULL * 1024ULL;
    }
    b->size_bytes = sz;
    uint64_t sectors = sz / 512ULL;
    memcpy(b->cfg + 0x00, &sectors, 8);
    memcpy(b->cfg + 0x14, &blk_sz, 4);
    pthread_mutex_unlock(&b->lock);
}

static uint64_t simple_blk_read(simple_blk_t *b, uint64_t off, uint32_t sz) {
    uint64_t ret = 0ULL;
    pthread_mutex_lock(&b->lock);
    if (off == 0x000ULL) ret = 1ULL;
    else if (off == 0x004ULL) ret = 2ULL;
    else if (off == 0x008ULL) ret = 0x420ULL;
    else if (off == 0x010ULL) ret = 1ULL;
    else if (off == 0x014ULL) ret = 1ULL;
    else if (off == 0x400ULL) ret = b->enable;
    else if (off == 0x404ULL) ret = b->status;
    else if (off == 0x410ULL) ret = b->qsel;
    else if (off >= 0x420ULL && sz <= 8U && off - 0x420ULL + sz <= sizeof(b->cfg)) {
        memcpy(&ret, b->cfg + (off - 0x420ULL), sz);
    }
    pthread_mutex_unlock(&b->lock);
    return ret;
}

static void simple_blk_submit_locked(simple_blk_t *b, uint64_t desc_gpa) {
    simple_blk_desc_t chain[8];
    uint32_t n = 0U;
    simple_blk_desc_t *first_desc = NULL;
    uint64_t cur_gpa = desc_gpa;

    for (uint32_t i = 0; i < 8U; i++) {
        simple_blk_desc_t *d = (simple_blk_desc_t *)vphone_hv_gpa_to_host(cur_gpa, sizeof(*d));
        if (!d) return;
        if (i == 0U) first_desc = d;
        memcpy(&chain[n], d, sizeof(*d));
        bool has_next = (chain[n].flags & 0x0001U) != 0U;
        n++;
        if (!has_next) break;
        cur_gpa += sizeof(*d);
    }
    if (!first_desc || n < 2U || chain[0].len < sizeof(simple_blk_req_hdr_t)) return;

    const simple_blk_req_hdr_t *hdr = (const simple_blk_req_hdr_t *)vphone_hv_gpa_to_host(chain[0].addr, sizeof(*hdr));
    uint8_t *status_ptr = vphone_hv_boot_ensure_ram_writable(chain[n - 1U].addr, 1U)
        ? (uint8_t *)vphone_hv_gpa_to_host(chain[n - 1U].addr, 1)
        : NULL;
    uint8_t status = 1U; /* VIRTIO_BLK_S_IOERR */

    if (hdr) {
        simple_blk_req_hdr_t req;
        memcpy(&req, hdr, sizeof(req));
        if (req.type == 0U) { /* READ */
            if (req.sector > b->size_bytes / 512ULL) {
                status = 1U;
            } else {
                uint64_t off = req.sector * 512ULL;
                status = 0U;
                for (uint32_t i = 1U; i + 1U < n; i++) {
                    uint32_t dlen = chain[i].len;
                    if (dlen == 0U) continue;
                    if (!vphone_hv_boot_ensure_ram_writable(chain[i].addr, dlen)) {
                        status = 1U;
                        break;
                    }
                    uint8_t *dst = vphone_hv_gpa_to_host(chain[i].addr, dlen);
                    if (!dst || off > b->size_bytes || dlen > b->size_bytes - off) {
                        status = 1U;
                        break;
                    }
                    if (b->fd >= 0) {
                        size_t done = 0;
                        while (done < dlen) {
                            ssize_t r = pread(b->fd, dst + done, dlen - done, (off_t)(b->base_offset + off + done));
                            if (r < 0) { if (errno == EINTR) continue; status = 1U; break; }
                            if (r == 0) { memset(dst + done, 0, dlen - done); done = dlen; break; }
                            done += (size_t)r;
                        }
                        if (status != 0U) break;
                    } else if (b->virtual_zero) {
                        memset(dst, 0, dlen);
                    } else {
                        status = 1U;
                        break;
                    }
                    off += dlen;
                }
            }
        } else if (req.type == 1U) { /* WRITE */
            if (req.sector > b->size_bytes / 512ULL) {
                status = 1U;
            } else {
                uint64_t off = req.sector * 512ULL;
                status = b->read_only ? 1U : 0U;
                for (uint32_t i = 1U; status == 0U && i + 1U < n; i++) {
                    uint32_t dlen = chain[i].len;
                    if (dlen == 0U) continue;
                    const uint8_t *src = vphone_hv_gpa_to_host(chain[i].addr, dlen);
                    if (!src || off > b->size_bytes || dlen > b->size_bytes - off) {
                        status = 1U;
                        break;
                    }
                    if (b->fd >= 0) {
                        size_t done = 0;
                        while (done < dlen) {
                            ssize_t w = pwrite(b->fd, src + done, dlen - done, (off_t)(b->base_offset + off + done));
                            if (w < 0) { if (errno == EINTR) continue; status = 1U; break; }
                            done += (size_t)w;
                        }
                    } else if (!b->virtual_zero) {
                        status = 1U;
                    }
                    off += dlen;
                }
            }
        } else if (req.type == 4U) { /* FLUSH */
            if (b->fd >= 0 && !b->read_only) (void)fsync(b->fd);
            status = 0U;
        } else {
            status = 2U; /* VIRTIO_BLK_S_UNSUPP */
        }
    }

    if (status_ptr) *status_ptr = status;
    atomic_thread_fence(memory_order_release);
    if (vphone_hv_boot_ensure_ram_writable(desc_gpa, sizeof(*first_desc))) {
        first_desc->flags = 0x8000U;
    }
}

static void simple_blk_write(simple_blk_t *b, uint64_t off, uint64_t val) {
    pthread_mutex_lock(&b->lock);
    if (off == 0x400ULL) b->enable = (uint32_t)val;
    else if (off == 0x404ULL) b->status = (uint32_t)val;
    else if (off == 0x410ULL) b->qsel = (uint32_t)val;
    else if (off == 0x408ULL) simple_blk_submit_locked(b, val);
    pthread_mutex_unlock(&b->lock);
}

static uint32_t pl_id_read(uint32_t id0, uint32_t id2, uint64_t off) {
    static const uint32_t tail[7] = {0x10U, 0x00U, 0x00U, 0x0dU, 0xf0U, 0x05U, 0xb1U};
    uint32_t idx = (uint32_t)((off - 0xfe0ULL) >> 2);
    return (idx == 0U) ? id0 : (idx == 2U) ? id2 : tail[idx - 1U];
}

static uint64_t mmio_read(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x1000ULL) {
        if (vphone_hv_g_sep) { ensure_sep_started(vctx); return vphone_sep_mmio_read(vphone_hv_g_sep, ipa, sz); }
        return 0;
    }
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE)
        return (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa)) ? vphone_pci_mmio_read(vphone_hv_g_pci, ipa, sz) : (sz >= 8 ? ~0ULL : (1ULL << (sz * 8)) - 1ULL);
    if (vphone_hv_g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x10000ULL) {
        return vphone_pl011_read(vphone_hv_g_pl011, ipa - VPHONE_UART0_BASE);
    }
    if (vphone_hv_g_pg && vphone_pg_handles_ipa(ipa)) {
        pthread_mutex_lock(&g_pg_lock);
        uint64_t r = vphone_pg_mmio_read(vphone_hv_g_pg, ipa, sz);
        pthread_mutex_unlock(&g_pg_lock);
        return r;
    }
    if (vphone_hv_g_usb && ipa >= VPHONE_USB_SIMPLE_MMIO_BASE && ipa < VPHONE_USB_SIMPLE_MMIO_BASE + VPHONE_USB_SIMPLE_MMIO_SIZE) {
        return vphone_usb_mmio_read(vphone_hv_g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz);
    }
    if (ipa >= VPHONE_SIMPLE_BLK_ROOT_BASE && ipa < VPHONE_SIMPLE_BLK_ROOT_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        return simple_blk_read(&g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, sz);
    }
    if (ipa >= VPHONE_SIMPLE_BLK_UTIL_BASE && ipa < VPHONE_SIMPLE_BLK_UTIL_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        return simple_blk_read(&g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, sz);
    }
    pthread_mutex_lock(&g_mmio_lock);
    uint64_t ret = 0ULL;
    if (ipa == 0x400038ULL || ipa == 0x40003cULL) {
        ret = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    } else if (ipa >= 0x400000ULL && ipa + sz <= 0x4ffff8ULL) {
        memcpy(&ret, vphone_hv_g_sv_buf + (ipa - 0x400000ULL), sz <= 8 ? sz : 8);
    } else if (ipa >= 0x4ffff8ULL && ipa < 0x500000ULL) {
        ret = 0ULL;
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(&ret, vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), sz <= 8 ? sz : 8);
    } else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x10000ULL) {
        uint64_t uoff = ipa - VPHONE_UART0_BASE;
        ret = (uoff == 0x18ULL) ? 0x90ULL : (uoff == 0x30ULL) ? 0x301ULL :
              (uoff >= 0xfe0ULL && uoff < 0x1000ULL && !(uoff & 3ULL)) ? pl_id_read(0x11U, 0x14U, uoff) : 0ULL;
    } else if (ipa >= VPHONE_PL031_BASE && ipa < VPHONE_PL031_BASE + 0x10000ULL) {
        ret = pl031_read_locked(ipa - VPHONE_PL031_BASE);
    } else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x10000ULL) {
        uint64_t goff = ipa - VPHONE_PL061_BASE;
        ret = vphone_hv_g_pl061 ? vphone_pl061_read(vphone_hv_g_pl061, goff) :
              ((goff >= 0xfe0ULL && goff < 0x1000ULL && !(goff & 3ULL)) ? pl_id_read(0x61U, 0x04U, goff) : 0ULL);
    } else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL) {
        ret = vphone_pvpanic_read(ipa - VPHONE_PVPANIC_BASE);
    } else if (ipa >= VPHONE_AVP_RTC_BASE && ipa < VPHONE_AVP_RTC_BASE + 0x10000ULL) {
        ret = avp_rtc_read_locked(ipa - VPHONE_AVP_RTC_BASE);
    } else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x4000ULL) {
        uint64_t aes_off = ipa - VPHONE_AES_BASE;
        pthread_mutex_lock(&g_aes_lock);
        ret = (aes_off == 0x08ULL) ? 0ULL :
              (aes_off == 0x0cULL) ? (g_aes.enabled ? 0x3fc0ULL : 0x3f80ULL) :
              (aes_off == 0x18ULL) ? (uint64_t)__atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE) :
              (aes_off == 0x1cULL) ? (uint64_t)__atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) :
              (aes_off == 0x20ULL) ? (uint64_t)g_aes.water :
              (aes_off == 0x24ULL) ? (g_aes.cmd_need ? ((uint64_t)g_aes.cmd_idx << 8) : 2ULL) :
              (aes_off == 0x30ULL) ? (uint64_t)__atomic_load_n(&g_aes.hw_flag, __ATOMIC_ACQUIRE) : 0ULL;
        pthread_mutex_unlock(&g_aes_lock);
    } else if (ipa >= VPHONE_PMGR_AON_SEC_BASE && ipa < VPHONE_PMGR_AON_SEC_BASE + 0x4000ULL) {
        uint64_t sec_off = ipa - VPHONE_PMGR_AON_SEC_BASE;
        ret = (sec_off == 0x00ULL) ? (uint64_t)g_sio_aes_disable : 0ULL;
    } else if (ipa >= VPHONE_AVP_CTRR_BASE && ipa < VPHONE_AVP_CTRR_BASE + 0x10000ULL) {
        ret = avp_ctrr_read_locked(ipa - VPHONE_AVP_CTRR_BASE);
    } else if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        uint64_t cpc = 0; if (vphone_hv_t_cpu) hv_vcpu_get_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, &cpc);
        fprintf(stderr, "[DFU UNHANDLED R] ipa=0x%llx sz=%u pc=0x%llx\n", ipa, sz, cpc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
    return ret;
}

static void mmio_write(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x1000ULL) {
        if (vphone_hv_g_sep) { ensure_sep_started(vctx); vphone_sep_mmio_write(vphone_hv_g_sep, ipa, sz, val);
            if ((ipa - VPHONE_SEP_MBOX_BASE) == 0x18ULL && (val & 0x10U)) vphone_sep_repulse_irq(vphone_hv_g_sep); }
        return;
    }
    if (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa)) { vphone_pci_mmio_write(vphone_hv_g_pci, ipa, sz, val); return; }
    if (vphone_hv_g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x10000ULL) {
        bool tx = false;
        vphone_pl011_write(vphone_hv_g_pl011, ipa - VPHONE_UART0_BASE, val, &tx);
        if (tx) {
            atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1);
            vphone_hv_uart_observe_char((char)(val & 0xffU));
        }
        return;
    }
    if (vphone_hv_g_pg && vphone_pg_handles_ipa(ipa)) {
        pthread_mutex_lock(&g_pg_lock);
        vphone_pg_mmio_write(vphone_hv_g_pg, ipa, sz, val);
        pthread_mutex_unlock(&g_pg_lock);
        return;
    }
    if (vphone_hv_g_usb && ipa >= VPHONE_USB_SIMPLE_MMIO_BASE && ipa < VPHONE_USB_SIMPLE_MMIO_BASE + VPHONE_USB_SIMPLE_MMIO_SIZE) {
        vphone_usb_mmio_write(vphone_hv_g_usb, ipa - VPHONE_USB_SIMPLE_MMIO_BASE, sz, val);
        return;
    }
    if (ipa >= VPHONE_SIMPLE_BLK_ROOT_BASE && ipa < VPHONE_SIMPLE_BLK_ROOT_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        simple_blk_write(&g_sblk_root, ipa - VPHONE_SIMPLE_BLK_ROOT_BASE, val);
        return;
    }
    if (ipa >= VPHONE_SIMPLE_BLK_UTIL_BASE && ipa < VPHONE_SIMPLE_BLK_UTIL_BASE + VPHONE_SIMPLE_BLK_SIZE) {
        simple_blk_write(&g_sblk_util, ipa - VPHONE_SIMPLE_BLK_UTIL_BASE, val);
        return;
    }
    bool trigger_pvpanic = false;
    pthread_mutex_lock(&g_mmio_lock);
    if (ipa == 0x4ffff8ULL && sz == 8U) {
        handle_avp_cfg_dma_write_locked(val);
    } else if (ipa >= 0x400000ULL && ipa < 0x500000ULL) {
        uint64_t cfg_off = ipa - 0x400000ULL;
        uint32_t wlen = (sz <= 8U) ? sz : 8U;
        if (cfg_off == 0x028ULL && wlen == 4U) {
            uint32_t b34 = 0U;
            memcpy(&b34, vphone_hv_g_sv_buf + 0x034ULL, 4);
            b34 = (b34 & ~1U) | (((uint32_t)val != 0U) ? 1U : 0U);
            uint32_t b28 = b34 & 1U;
            memcpy(vphone_hv_g_sv_buf + 0x034ULL, &b34, 4);
            memcpy(vphone_hv_g_sv_buf + 0x028ULL, &b28, 4);
        } else if (cfg_off == 0x034ULL && wlen == 4U) {
            uint32_t b34 = (uint32_t)val;
            uint32_t b28 = b34 & 1U;
            memcpy(vphone_hv_g_sv_buf + 0x034ULL, &b34, 4);
            memcpy(vphone_hv_g_sv_buf + 0x028ULL, &b28, 4);
        } else if (cfg_off + wlen <= 0x0ffff8ULL) {
            uint8_t raw[8];
            memcpy(raw, &val, 8);
            for (uint32_t b = 0U; b < wlen; b++) {
                if (avp_cfg_byte_writable(cfg_off + b)) {
                    vphone_hv_g_sv_buf[cfg_off + b] = raw[b];
                }
            }
        }
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), &val, sz <= 8 ? sz : 8);
    } else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x10000ULL) {
        if ((ipa - VPHONE_UART0_BASE) == 0x00ULL) { atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1); putchar((int)(val & 0xff)); }
    } else if (ipa >= VPHONE_PL031_BASE && ipa < VPHONE_PL031_BASE + 0x10000ULL) {
        pl031_write_locked(ipa - VPHONE_PL031_BASE, val);
    } else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x10000ULL) {
        if (vphone_hv_g_pl061) vphone_pl061_write(vphone_hv_g_pl061, ipa - VPHONE_PL061_BASE, val);
    } else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL) {
        uint64_t poff = ipa - VPHONE_PVPANIC_BASE;
        if (poff == 0ULL && (val & 1ULL) != 0ULL) {
            vphone_pvpanic_write(poff, val);
            fprintf(stderr, "[CPU%u PVPANIC] ipa=0x%llx val=0x%llx PC=0x%llx\n", cpu_id, ipa, val, pc);
            trigger_pvpanic = true;
        }
    } else if (ipa >= VPHONE_AVP_RTC_BASE && ipa < VPHONE_AVP_RTC_BASE + 0x10000ULL) {
        avp_rtc_write_locked(ipa - VPHONE_AVP_RTC_BASE, val);
    } else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x4000ULL) {
        handle_aes_write(ipa - VPHONE_AES_BASE, val);
    } else if (ipa >= VPHONE_PMGR_AON_SEC_BASE && ipa < VPHONE_PMGR_AON_SEC_BASE + 0x4000ULL) {
        if ((ipa - VPHONE_PMGR_AON_SEC_BASE) == 0x00ULL) {
            g_sio_aes_disable |= (uint32_t)(val & 0xfULL);
        }
    } else if (ipa >= VPHONE_AVP_CTRR_BASE && ipa < VPHONE_AVP_CTRR_BASE + 0x10000ULL) {
        avp_ctrr_write_locked(ipa - VPHONE_AVP_CTRR_BASE, val);
    } else if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        fprintf(stderr, "[DFU UNHANDLED W] ipa=0x%llx sz=%u val=0x%llx pc=0x%llx\n", ipa, sz, val, pc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
    if (trigger_pvpanic) {
        atomic_store_explicit(&vphone_hv_g_wd_fired, 1, memory_order_release);
        vphone_hv_vcpu_wake_waiters();
    }
}

static void simd_mmio_load(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t rt, uint64_t ipa, uint32_t esize) {
    hv_simd_fp_uchar16_t qv = {0};
    if (esize == 16U) {
        uint64_t lo = mmio_read(vctx, ipa, 8U);
        uint64_t hi = mmio_read(vctx, ipa + 8ULL, 8U);
        memcpy(&qv, &lo, 8);
        memcpy(((uint8_t *)&qv) + 8, &hi, 8);
    } else if (esize <= 8U) {
        uint64_t v = mmio_read(vctx, ipa, esize);
        memcpy(&qv, &v, esize);
    }
    hv_vcpu_set_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + rt), qv);
}

static void simd_mmio_store(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint32_t rt, uint64_t ipa, uint32_t esize, uint64_t pc) {
    hv_simd_fp_uchar16_t qv = {0};
    hv_vcpu_get_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + rt), &qv);
    if (esize == 16U) {
        uint64_t lo = 0ULL, hi = 0ULL;
        memcpy(&lo, &qv, 8);
        memcpy(&hi, ((const uint8_t *)&qv) + 8, 8);
        mmio_write(vctx, ipa, 8U, lo, pc, vphone_hv_t_cpu->cpu_id);
        mmio_write(vctx, ipa + 8ULL, 8U, hi, pc, vphone_hv_t_cpu->cpu_id);
    } else if (esize <= 8U) {
        uint64_t v = 0ULL;
        memcpy(&v, &qv, esize);
        mmio_write(vctx, ipa, esize, v, pc, vphone_hv_t_cpu->cpu_id);
    }
}

bool vphone_hv_boot_handle_ro_write_fault(uint64_t ipa);

void vphone_hv_handle_mmio_trap(const vphone_hv_vmm_ctx_t *vctx, hv_vcpu_t vcpu, uint64_t syn, uint64_t ipa, uint64_t pc) {
    uint32_t dfsc = (uint32_t)(syn & 0x3fU);
    if ((syn & (1ULL << 6)) != 0ULL &&
        ((dfsc & 0x3cU) == 0x04U || (dfsc & 0x3cU) == 0x0cU) &&
        vphone_hv_valid_dram(ipa, 1)) {
        if (vphone_hv_boot_handle_ro_write_fault(ipa)) return;
    }
    vphone_hv_t_cpu->mmio_cnt++;
    if ((syn >> 24) & 1U) {
        uint32_t sz = 1U << ((syn >> 22) & 3U), srt = (uint32_t)((syn >> 16) & 0x1fU);
        if ((syn >> 6) & 1U) mmio_write(vctx, ipa, sz, vphone_hv_get_gpr(srt), pc, vphone_hv_t_cpu->cpu_id);
        else vphone_hv_set_gpr(srt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, (uint32_t)((syn >> 21) & 1U), (uint32_t)((syn >> 15) & 1U)));
    } else {
        uint64_t ipc = vphone_hv_guest_va_to_pa_raw(vcpu, vphone_hv_t_cpu->gxf.guest_ttbr0_el1, pc);
        const uint8_t *ip = vphone_hv_gpa_to_host_const(ipc, 4);
        uint32_t insn = 0;
        if (ip) memcpy(&insn, ip, 4);
        if (vphone_hv_g_sep && ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x1000ULL) {
            ensure_sep_started(vctx);
            if (vphone_sep_handle_isv0(vphone_hv_g_sep, vcpu, ipa, insn)) { hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4); return; }
        }
        bool is_simd = (insn & (1U << 26)) != 0U;
        if (!is_simd && ((insn & 0x3f200000U) == 0x38000000U ||
                         (insn & 0x3f000000U) == 0x39000000U ||
                         (insn & 0x3f200c00U) == 0x38200800U)) {
            /* GP single-register load/store (unscaled/pre/post, unsigned scaled immediate, register offset) */
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU;
            bool is_unscaled_wb = ((insn & 0x3f200000U) == 0x38000000U) && ((((insn >> 10) & 3U) == 1U) || (((insn >> 10) & 3U) == 3U));
            if (!((size == 3U && opc >= 2U) || (size == 2U && opc == 3U))) {
                /* Skip PRFM / PRFUM (size==3, opc==2) and unallocated encodings without clobbering GPR[rt]. */
                uint32_t sz = 1U << size;
                uint64_t rn_base = (is_unscaled_wb && rn != 31U) ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (opc == 0U) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                } else {
                    uint32_t sse = (opc >= 2U) ? 1U : 0U;
                    uint32_t sf = (opc == 2U || (opc == 1U && size == 3U)) ? 1U : 0U;
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, sse, sf));
                }
                if (is_unscaled_wb && rn != 31U) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 12) & 0x1ffU) << 23)) >> 23);
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (!is_simd && (insn & 0x3f000000U) == 0x08000000U) {
            /* Exclusive / Load-Acquire / Store-Release (LDAR/STLR/LDXR/STXR/LDXP/STXP) */
            uint32_t size = (insn >> 30) & 3U, o2 = (insn >> 23) & 1U, l = (insn >> 22) & 1U, o1 = (insn >> 21) & 1U;
            uint32_t rs = (insn >> 16) & 0x1fU, rt2 = (insn >> 10) & 0x1fU, rt = insn & 0x1fU;
            if (o1 == 0U) {
                uint32_t sz = 1U << size;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    if (o2 == 0U) vphone_hv_set_gpr((int)rs, 0ULL);
                } else {
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, 0U, (size == 3U) ? 1U : 0U));
                }
            } else if ((size & 2U) != 0U && o2 == 0U) {
                uint32_t sz = (size & 1U) ? 8U : 4U;
                uint32_t sf = (sz == 8U) ? 1U : 0U;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    mmio_write(vctx, ipa + sz, sz, vphone_hv_get_gpr((int)rt2), pc, vphone_hv_t_cpu->cpu_id);
                    vphone_hv_set_gpr((int)rs, 0ULL);
                } else {
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, 0U, sf));
                    vphone_hv_set_gpr((int)rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, 0U, sf));
                }
            }
        } else if (!is_simd && (insn & 0x3a000000U) == 0x28000000U) {
            /* GP load/store pair (LDP/STP/LDPSW/LDNP/STNP) */
            uint32_t opc = (insn >> 30) & 3U, m = (insn >> 23) & 3U, l = (insn >> 22) & 1U;
            uint32_t rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU, rt2 = (insn >> 10) & 0x1fU;
            if (opc != 3U && !(opc == 1U && (!l || m == 0U))) {
                uint32_t sz = (opc & 2U) ? 8U : 4U;
                bool do_wb = (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (!l) {
                    mmio_write(vctx, ipa, sz, vphone_hv_get_gpr((int)rt), pc, vphone_hv_t_cpu->cpu_id);
                    mmio_write(vctx, ipa + sz, sz, vphone_hv_get_gpr((int)rt2), pc, vphone_hv_t_cpu->cpu_id);
                } else {
                    uint32_t sse = (opc == 1U) ? 1U : 0U;
                    uint32_t sf = (opc != 0U) ? 1U : 0U;
                    vphone_hv_set_gpr((int)rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, sse, sf));
                    vphone_hv_set_gpr((int)rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, sse, sf));
                }
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 15) & 0x7fU) << 25)) >> 25) * (int64_t)sz;
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (is_simd && ((insn & 0x3f200000U) == 0x3c000000U ||
                               (insn & 0x3f000000U) == 0x3d000000U ||
                               (insn & 0x3f200c00U) == 0x3c200800U)) {
            /* SIMD/FP single-register load/store (Bt/Ht/St/Dt/Qt: unscaled/pre/post, scaled immediate, register offset) */
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU;
            uint32_t esize = (opc < 2U) ? (1U << size) : ((size == 0U) ? 16U : 0U);
            bool is_unscaled = ((insn & 0x3f200000U) == 0x3c000000U);
            uint32_t m = (insn >> 10) & 3U;
            if (esize > 0U && (!is_unscaled || m != 2U)) {
                bool do_wb = is_unscaled && (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if ((opc & 1U) == 0U) simd_mmio_store(vctx, vcpu, rt, ipa, esize, pc);
                else simd_mmio_load(vctx, vcpu, rt, ipa, esize);
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 12) & 0x1ffU) << 23)) >> 23);
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        } else if (is_simd && (insn & 0x3e000000U) == 0x2c000000U) {
            /* SIMD/FP load/store pair (LDP/STP/LDNP/STNP St/Dt/Qt) */
            uint32_t opc = (insn >> 30) & 3U, m = (insn >> 23) & 3U, l = (insn >> 22) & 1U;
            uint32_t rt = insn & 0x1fU, rn = (insn >> 5) & 0x1fU, rt2 = (insn >> 10) & 0x1fU;
            if (opc <= 2U) {
                uint32_t esize = 4U << opc; /* 4, 8, or 16 */
                bool do_wb = (m == 1U || m == 3U) && rn != 31U;
                uint64_t rn_base = do_wb ? vphone_hv_get_gpr((int)rn) : 0ULL;
                if (!l) {
                    simd_mmio_store(vctx, vcpu, rt, ipa, esize, pc);
                    simd_mmio_store(vctx, vcpu, rt2, ipa + esize, esize, pc);
                } else {
                    simd_mmio_load(vctx, vcpu, rt, ipa, esize);
                    simd_mmio_load(vctx, vcpu, rt2, ipa + esize, esize);
                }
                if (do_wb) {
                    int64_t wb = (int64_t)(((int32_t)(((insn >> 15) & 0x7fU) << 25)) >> 25) * (int64_t)esize;
                    vphone_hv_set_gpr((int)rn, (uint64_t)((int64_t)rn_base + wb));
                }
            }
        }
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
}

void vphone_hv_mmio_init_dfu_blks(void) {
    simple_blk_init(
        &g_sblk_root,
        (vphone_hv_g_disk_explicit || (vphone_hv_g_disk_path && access(vphone_hv_g_disk_path, R_OK) == 0)) ? vphone_hv_g_disk_path : NULL,
        false
    );
    simple_blk_init(&g_sblk_util, vphone_hv_g_nvram_path, true);
}

void vphone_hv_mmio_reset(void) {
    simple_blk_destroy(&g_sblk_root);
    simple_blk_destroy(&g_sblk_util);
    g_sep_boot_th_on = false;
    pthread_mutex_lock(&g_aes_lock);
    memset(&g_aes, 0, sizeof(g_aes));
    pthread_mutex_unlock(&g_aes_lock);
    pthread_mutex_lock(&g_mmio_lock);
    g_sio_aes_disable = 0U;
    memset(g_avp_ctrr, 0, sizeof(g_avp_ctrr));
    memset(&g_pl031, 0, sizeof(g_pl031));
    g_pl031.cr = 1U;
    memset(&g_avp_rtc, 0, sizeof(g_avp_rtc));
    pthread_mutex_unlock(&g_mmio_lock);
}

void vphone_hv_mmio_join_sep_boot(void) {
    pthread_mutex_lock(&g_sep_lock);
    bool join_sep = g_sep_boot_th_on;
    g_sep_boot_th_on = false;
    pthread_mutex_unlock(&g_sep_lock);
    if (join_sep) pthread_join(g_sep_boot_th, NULL);
}

void vphone_hv_mmio_destroy_blks(void) {
    simple_blk_destroy(&g_sblk_root);
    simple_blk_destroy(&g_sblk_util);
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

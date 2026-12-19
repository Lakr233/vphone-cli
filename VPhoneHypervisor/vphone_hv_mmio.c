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

typedef struct {
    int fd;
    bool read_only;
    bool virtual_zero;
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
    uint32_t ctrl, irq_st, irq_en, water, key_cmd, cmd_buf[8], cmd_idx, cmd_need, fval, hw_flag, spi_id;
    uint64_t flag_pa; uint8_t iv[16];
} g_aes;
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

static void handle_aes_write(uint64_t off, uint64_t val) {
    pthread_mutex_lock(&g_aes_lock);
    if (off == 0x08) g_aes.ctrl = (uint32_t)val;
    else if (off == 0x18) {
        uint32_t st = __atomic_and_fetch(&g_aes.irq_st, ~(uint32_t)val, __ATOMIC_ACQ_REL);
        if (g_aes.spi_id && !(st & __atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE))) hv_gic_set_spi(g_aes.spi_id, false);
    } else if (off == 0x1c) {
        __atomic_store_n(&g_aes.irq_en, (uint32_t)val, __ATOMIC_RELEASE);
        if (g_aes.spi_id) {
            uint32_t st = __atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE);
            hv_gic_set_spi(g_aes.spi_id, (st & (uint32_t)val) != 0U);
        }
    } else if (off == 0x20) g_aes.water = (uint32_t)val;
    else if (off == 0x200) {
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
                uint8_t *sp = vphone_hv_gpa_to_host(spa, len), *dp = vphone_hv_gpa_to_host(dpa, len);
                if (sp && dp) {
                    uint8_t key[16] = {0x56,0x50,0x48,0x4f,0x4e,0x45,0x41,0x45,0x53,0x4b,0x45,0x59,0,0,0,0};
                    uint32_t kt = g_aes.key_cmd & ~0x00010000U; memcpy(key + 12, &kt, 4); size_t ol = 0;
                    CCCrypt((g_aes.key_cmd & 0x00010000U) ? kCCEncrypt : kCCDecrypt, kCCAlgorithmAES, 0,
                            key, 16, g_aes.iv, sp, len, dp, len, &ol);
                }
            } else if (op == 6) { g_aes.flag_pa = ((uint64_t)(c0 & 0xfU) << 32) | g_aes.cmd_buf[1]; g_aes.fval = c0 & 0x3ffU; }
            else if (op == 8 && (c0 & 0xff000000U) == 0x88000000U) {
                if (!g_aes.spi_id) {
                    uint64_t en1 = 0, en2 = 0; hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER1, &en1);
                    hv_gic_get_distributor_reg(HV_GIC_DISTRIBUTOR_REG_GICD_ISENABLER2, &en2);
                    g_aes.spi_id = (en1 & (1ULL << 18)) ? VPHONE_SPI_AES : ((en2 & (1ULL << 18)) ? 82U : 0U);
                }
                /* Complete synchronously under g_aes_lock so DMA flag writes, hw_flag
                 * updates, and level-triggered SPI assertions are strictly ordered with
                 * guest IRQ ACKs (off=0x18) under SMP. */
                uint8_t *fp = vphone_hv_gpa_to_host(g_aes.flag_pa, 4);
                if (fp) __atomic_store_n((uint32_t *)fp, g_aes.fval, __ATOMIC_RELEASE);
                __atomic_store_n(&g_aes.hw_flag, c0 & 0xffU, __ATOMIC_RELEASE);
                uint32_t st = __atomic_or_fetch(&g_aes.irq_st, (1U << 5), __ATOMIC_ACQ_REL);
                if ((__atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) & (1U << 5))
                    && g_aes.spi_id && (st & (1U << 5))) {
                    hv_gic_set_spi(g_aes.spi_id, true);
                    vphone_hv_vcpu_notify_irq();
                }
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
                b->fd = fd;
                b->read_only = ro;
                sz = (uint64_t)st.st_size;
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
    uint8_t *status_ptr = (uint8_t *)vphone_hv_gpa_to_host(chain[n - 1U].addr, 1);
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
                    uint8_t *dst = vphone_hv_gpa_to_host(chain[i].addr, dlen);
                    if (!dst || off > b->size_bytes || dlen > b->size_bytes - off) {
                        status = 1U;
                        break;
                    }
                    if (b->fd >= 0) {
                        size_t done = 0;
                        while (done < dlen) {
                            ssize_t r = pread(b->fd, dst + done, dlen - done, (off_t)(off + done));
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
                            ssize_t w = pwrite(b->fd, src + done, dlen - done, (off_t)(off + done));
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
    first_desc->flags = 0x8000U;
}

static void simple_blk_write(simple_blk_t *b, uint64_t off, uint64_t val) {
    pthread_mutex_lock(&b->lock);
    if (off == 0x400ULL) b->enable = (uint32_t)val;
    else if (off == 0x404ULL) b->status = (uint32_t)val;
    else if (off == 0x410ULL) b->qsel = (uint32_t)val;
    else if (off == 0x408ULL) simple_blk_submit_locked(b, val);
    pthread_mutex_unlock(&b->lock);
}

static uint32_t pl_id_read(uint32_t id0, uint64_t off) {
    static const uint32_t tail[7] = {0x10, 0x14, 0x00, 0x0d, 0xf0, 0x05, 0xb1};
    uint32_t idx = (uint32_t)((off - 0xfe0U) >> 2); return idx == 0 ? id0 : tail[idx - 1];
}

static uint64_t mmio_read(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
        if (vphone_hv_g_sep) { ensure_sep_started(vctx); return vphone_sep_mmio_read(vphone_hv_g_sep, ipa, sz); }
        return 0;
    }
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE)
        return (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa)) ? vphone_pci_mmio_read(vphone_hv_g_pci, ipa, sz) : (sz >= 8 ? ~0ULL : (1ULL << (sz * 8)) - 1ULL);
    if (vphone_hv_g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        return vphone_pl011_read(vphone_hv_g_pl011, ipa & 0xfffULL);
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
    uint64_t ret = 0, off = ipa & 0xfffULL;
    if (ipa == 0x400038ULL) {
        ret = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    } else if (ipa >= 0x400000ULL && ipa + sz <= 0x500000ULL) {
        memcpy(&ret, vphone_hv_g_sv_buf + (ipa - 0x400000ULL), sz <= 8 ? sz : 8);
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(&ret, vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), sz <= 8 ? sz : 8);
    }
    else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL)
        ret = (off == 0x18) ? 0x90 : (off == 0x30) ? 0x301 : (off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x11, off) : 0;
    else if (ipa >= VPHONE_PL031_BASE && ipa < VPHONE_PL031_BASE + 0x1000ULL)
        ret = (off == 0x00) ? (uint32_t)time(NULL) : (off == 0x0c) ? 1 : (off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x31, off) : 0;
    else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x1000ULL)
        ret = vphone_hv_g_pl061 ? vphone_pl061_read(vphone_hv_g_pl061, off) : ((off >= 0xfe0 && off <= 0xffc) ? pl_id_read(0x61, off) : 0);
    else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL)
        ret = vphone_pvpanic_read(off);
    else if (ipa >= VPHONE_AVP_RTC_BASE && ipa < VPHONE_AVP_RTC_BASE + 0x10000ULL)
        ret = avp_rtc_read_locked(ipa - VPHONE_AVP_RTC_BASE);
    else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x10000ULL) {
        pthread_mutex_lock(&g_aes_lock);
        ret = (off == 0x08) ? g_aes.ctrl : (off == 0x0c) ? 0x3f80ULL : (off == 0x18) ? __atomic_load_n(&g_aes.irq_st, __ATOMIC_ACQUIRE) :
              (off == 0x1c) ? __atomic_load_n(&g_aes.irq_en, __ATOMIC_ACQUIRE) : (off == 0x20) ? g_aes.water :
              (off == 0x24) ? 2ULL : (off == 0x30) ? __atomic_load_n(&g_aes.hw_flag, __ATOMIC_ACQUIRE) : 0;
        pthread_mutex_unlock(&g_aes_lock);
    } else if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        uint64_t cpc = 0; if (vphone_hv_t_cpu) hv_vcpu_get_reg(vphone_hv_t_cpu->vcpu, HV_REG_PC, &cpc);
        fprintf(stderr, "[DFU UNHANDLED R] ipa=0x%llx sz=%u pc=0x%llx\n", ipa, sz, cpc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
    return ret;
}

static void mmio_write(const vphone_hv_vmm_ctx_t *vctx, uint64_t ipa, uint32_t sz, uint64_t val, uint64_t pc, uint32_t cpu_id) {
    if (ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
        if (vphone_hv_g_sep) { ensure_sep_started(vctx); vphone_sep_mmio_write(vphone_hv_g_sep, ipa, sz, val);
            if ((ipa & 0xfffULL) == 0x18 && (val & 0x10U)) vphone_sep_repulse_irq(vphone_hv_g_sep); }
        return;
    }
    if (vphone_hv_g_pci && vphone_pci_handles_ipa(vphone_hv_g_pci, ipa)) { vphone_pci_mmio_write(vphone_hv_g_pci, ipa, sz, val); return; }
    if (vphone_hv_g_pl011 && ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        bool tx = false;
        vphone_pl011_write(vphone_hv_g_pl011, ipa & 0xfffULL, val, &tx);
        if (tx) atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1);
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
    pthread_mutex_lock(&g_mmio_lock);
    if (ipa >= 0x400000ULL && ipa + sz <= 0x500000ULL) {
        memcpy(vphone_hv_g_sv_buf + (ipa - 0x400000ULL), &val, sz <= 8 ? sz : 8);
    } else if (ipa >= 0x600000ULL && ipa + sz <= 0x604000ULL) {
        memcpy(vphone_hv_g_bmeas_buf + (ipa - 0x600000ULL), &val, sz <= 8 ? sz : 8);
    }
    else if (ipa >= VPHONE_UART0_BASE && ipa < VPHONE_UART0_BASE + 0x1000ULL) {
        if ((ipa & 0xfffULL) == 0x00) { atomic_fetch_add(&vphone_hv_g_uart_w_cnt, 1); putchar((int)(val & 0xff)); }
    } else if (ipa >= VPHONE_PL061_BASE && ipa < VPHONE_PL061_BASE + 0x1000ULL) {
        if (vphone_hv_g_pl061) vphone_pl061_write(vphone_hv_g_pl061, ipa & 0xfffULL, val);
    } else if (ipa >= VPHONE_PVPANIC_BASE && ipa < VPHONE_PVPANIC_BASE + 0x1000ULL) {
        vphone_pvpanic_write(ipa & 0xfffULL, val);
        fprintf(stderr, "[CPU%u PVPANIC] ipa=0x%llx val=0x%llx PC=0x%llx\n", cpu_id, ipa, val, pc);
    } else if (ipa >= VPHONE_AVP_RTC_BASE && ipa < VPHONE_AVP_RTC_BASE + 0x10000ULL) {
        avp_rtc_write_locked(ipa - VPHONE_AVP_RTC_BASE, val);
    } else if (ipa >= VPHONE_AES_BASE && ipa < VPHONE_AES_BASE + 0x10000ULL) handle_aes_write(ipa & 0xfffULL, val);
    else if (vphone_hv_g_verbose && vphone_hv_g_dfu_mode) {
        fprintf(stderr, "[DFU UNHANDLED W] ipa=0x%llx sz=%u val=0x%llx pc=0x%llx\n", ipa, sz, val, pc);
    }
    pthread_mutex_unlock(&g_mmio_lock);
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
        if (vphone_hv_g_sep && ipa >= VPHONE_SEP_MBOX_BASE && ipa < VPHONE_SEP_MBOX_BASE + 0x10000ULL) {
            ensure_sep_started(vctx);
            if (vphone_sep_handle_isv0(vphone_hv_g_sep, vcpu, ipa, insn)) { hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4); return; }
        }
        if ((insn & 0x3b200000U) == 0x38000000U) {
            uint32_t size = (insn >> 30) & 3U, opc = (insn >> 22) & 3U, rt = insn & 0x1fU, sz = 1U << size;
            if (!opc) mmio_write(vctx, ipa, sz, vphone_hv_get_gpr(rt), pc, vphone_hv_t_cpu->cpu_id);
            else vphone_hv_set_gpr(rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, opc >= 2, size == 3 || opc == 2));
            if ((insn & 0x3b200400U) == 0x38000400U) {
                uint32_t m = (insn >> 10) & 3U, rn = (insn >> 5) & 0x1fU;
                if ((m == 1 || m == 3) && rn != 31) vphone_hv_set_gpr(rn, vphone_hv_get_gpr(rn) + (int64_t)(((int32_t)((insn >> 12) & 0x1ffU) << 23) >> 23));
            }
        } else if ((insn & 0x3a000000U) == 0x28000000U && !(insn & (1U << 26))) {
            uint32_t opc = (insn >> 30) & 3U, l = (insn >> 22) & 1U, rt = insn & 0x1fU, rt2 = (insn >> 10) & 0x1fU, sz = (opc & 2) ? 8U : 4U;
            if (!l) { mmio_write(vctx, ipa, sz, vphone_hv_get_gpr(rt), pc, vphone_hv_t_cpu->cpu_id); mmio_write(vctx, ipa + sz, sz, vphone_hv_get_gpr(rt2), pc, vphone_hv_t_cpu->cpu_id); }
            else { vphone_hv_set_gpr(rt, apply_sse_sf(mmio_read(vctx, ipa, sz), sz, opc == 1, opc != 0)); vphone_hv_set_gpr(rt2, apply_sse_sf(mmio_read(vctx, ipa + sz, sz), sz, opc == 1, opc != 0)); }
            uint32_t m = (insn >> 23) & 3U, rn = (insn >> 5) & 0x1fU;
            if ((m == 1 || m == 3) && rn != 31) vphone_hv_set_gpr(rn, vphone_hv_get_gpr(rn) + (int64_t)(((int32_t)((insn >> 15) & 0x7fU) << 25) >> 25) * (int64_t)sz);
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
    memset(&g_aes, 0, sizeof(g_aes));
    pthread_mutex_lock(&g_mmio_lock);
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

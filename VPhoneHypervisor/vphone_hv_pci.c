#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"
#include "vphone_hv_snap.h"

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static inline uint64_t mask_for_sz(uint32_t sz) {
    return (sz >= 8U) ? ~0ULL : ((1ULL << (sz * 8U)) - 1ULL);
}

/* ---- VirtIO BAR0 / BAR1 MMIO & ECAM ---- */
static uint64_t read_u32_window(uint32_t (*rd)(const vphone_pci_dev_t *, uint32_t),
                                const vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    for (uint32_t i = 0; i < sz; i++) {
        uint32_t a = off + i;
        res |= ((uint64_t)(uint8_t)(rd(dev, a & ~3U) >> ((a & 3U) * 8U)) << (i * 8U));
    }
    return res;
}

static uint32_t common_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint16_t qsel = dev->queue_sel;
    const virtq_t *vq = (qsel < dev->num_queues) ? &dev->vqs[qsel] : NULL;
    if (aligned >= 0x20U && aligned <= 0x34U) {
        return vq ? (uint32_t)(vq->ring_addr[(aligned - 0x20U) / 8U] >> (((aligned - 0x20U) & 4U) * 8U)) : 0U;
    }
    switch (aligned) {
    case 0x00U: return dev->device_feature_sel;
    case 0x04U: return (dev->device_feature_sel < 2U) ? (uint32_t)(dev->device_features >> (dev->device_feature_sel * 32U)) : 0U;
    case 0x08U: return dev->driver_feature_sel;
    case 0x0cU: return (dev->driver_feature_sel < 2U) ? (uint32_t)(dev->driver_features >> (dev->driver_feature_sel * 32U)) : 0U;
    case 0x10U: return ((uint32_t)dev->num_queues << 16U) | dev->msix_config_vec;
    case 0x14U: return ((uint32_t)qsel << 16U) | ((uint32_t)dev->config_generation << 8U) | dev->device_status;
    case 0x18U: return ((uint32_t)(vq ? vq->msix_vector : VIRTIO_MSI_NO_VEC) << 16U) | (vq ? vq->size : 0U);
    case 0x1cU: return ((uint32_t)(vq ? qsel : 0U) << 16U) | (vq ? vq->enable : 0U);
    default:    return 0U;
    }
}

static void common_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val,
                                    snd_aq_ctx_t **dispose_aq, bool *out_reset,
                                    bool *out_status_changed, uint8_t *out_status) {
    if ((sz == 8U || sz == 4U) && off >= 0x20U && off <= 0x34U) {
        if (dev->queue_sel >= dev->num_queues) return;
        uint64_t *p = &dev->vqs[dev->queue_sel].ring_addr[(off - 0x20U) / 8U];
        if (sz == 8U && ((off - 0x20U) & 7U) == 0U) *p = val;
        else if (sz == 4U) {
            uint32_t sh = ((off - 0x20U) & 4U) * 8U;
            *p = (*p & ~(0xffffffffULL << sh)) | ((uint64_t)(uint32_t)val << sh);
        }
        return;
    }
    if (sz == 4U && off == 0x00U) { dev->device_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x08U) { dev->driver_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x0cU) {
        if (dev->driver_feature_sel < 2U) {
            uint32_t sh = dev->driver_feature_sel * 32U, allowed = (uint32_t)(dev->device_features >> sh);
            dev->driver_features = (dev->driver_features & ~(0xffffffffULL << sh)) | ((uint64_t)((uint32_t)val & allowed) << sh);
        }
        return;
    }
    for (uint32_t cur = 0; cur < sz;) {
        uint32_t a = off + cur, rem = sz - cur; uint16_t v16 = (uint16_t)(val >> (cur * 8U));
        virtq_t *vq = (dev->queue_sel < dev->num_queues) ? &dev->vqs[dev->queue_sel] : NULL;
        if (a == 0x10U && rem >= 2U) { dev->msix_config_vec = (v16 < dev->msix_nvec) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x14U) {
            uint8_t v8 = (uint8_t)(val >> (cur * 8U));
            if (!v8) {
                vphone_pci_int_dev_virtio_reset_locked(dev, dispose_aq);
                if (out_reset) *out_reset = true;
            } else {
                dev->device_status = v8;
                if (out_status_changed) *out_status_changed = true;
                if (out_status) *out_status = v8;
                if (v8 & 0x04U) {
                    if (dev->kind == DEV_KIND_VSOCK) vphone_pci_int_vsock_wakeup_worker(dev);
                    else if (dev->kind == DEV_KIND_NET) vphone_pci_int_net_wakeup_worker(dev);
                    else if (dev->kind == DEV_KIND_FS) vphone_pci_int_fs_wakeup_worker(dev);
                }
            }
            cur++;
        }
        else if (a == 0x16U && rem >= 2U) { dev->queue_sel = v16; cur += 2U; }
        else if (a == 0x18U && rem >= 2U) { if (vq && v16 > 0U && v16 <= VIRTIO_Q_MAX_SZ) vq->size = v16; cur += 2U; }
        else if (a == 0x1aU && rem >= 2U) { if (vq) vq->msix_vector = (v16 < dev->msix_nvec) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x1cU && rem >= 2U) { if (vq) { if (v16 && !vq->enable) vq->last_avail_idx = 0; vq->enable = v16 ? 1U : 0U; } cur += 2U; }
        else cur++;
    }
}

static uint64_t bar0_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) res = read_u32_window(common_cfg_read32_locked, dev, off, sz);
    else if (off == BAR0_ISR) { res = dev->isr_status; dev->isr_status = 0U; }
    else if (off >= BAR0_DEVICE && off < BAR0_SIZE) {
        if (dev->kind == DEV_KIND_CUSTOM && dev->u.custom.ops.cfg_read) {
            uint64_t (*fn)(vphone_pci_dev_t *, uint32_t, uint32_t, void *) = dev->u.custom.ops.cfg_read;
            void *ctx = dev->u.custom.ctx;
            pthread_mutex_unlock(&dev->lock);
            return fn(dev, off - BAR0_DEVICE, sz, ctx);
        }
        if (dev->dev_cfg) {
            for (uint32_t i = 0, coff = off - BAR0_DEVICE; i < sz && coff + i < dev->dev_cfg_len; i++) {
                res |= ((uint64_t)((const uint8_t *)dev->dev_cfg)[coff + i] << (i * 8U));
            }
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar0_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    if (dev->kind == DEV_KIND_BLK && off >= BAR0_NOTIFY && off < BAR0_NOTIFY + 4U) {
        vphone_pci_int_blk_wakeup_worker(dev);
        return;
    }
    if (dev->kind == DEV_KIND_FS && off >= BAR0_NOTIFY && off < BAR0_NOTIFY + 8U) {
        vphone_pci_int_fs_wakeup_worker(dev);
        return;
    }
    pending_irq_t irqs[VSOCK_MAX_CONNS * 2]; uint32_t nirq = 0;
    const uint32_t max_irqs = VSOCK_MAX_CONNS * 2;
    snd_aq_ctx_t *dispose_aq = NULL;
    bool custom_reset = false, custom_status_changed = false;
    uint8_t custom_status = 0U;
    void (*custom_notify_fn)(vphone_pci_dev_t *, uint16_t, void *) = NULL;
    uint16_t custom_notify_qid = 0U;
    void (*custom_cfg_wr_fn)(vphone_pci_dev_t *, uint32_t, uint32_t, uint64_t, void *) = NULL;
    void (*custom_reset_fn)(vphone_pci_dev_t *, void *) = NULL;
    void (*custom_status_fn)(vphone_pci_dev_t *, uint8_t, void *) = NULL;
    void *custom_ctx = NULL;

    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) {
        common_cfg_write_locked(dev, off, sz, val, &dispose_aq,
                                &custom_reset, &custom_status_changed, &custom_status);
        if (dev->kind == DEV_KIND_CUSTOM) {
            custom_reset_fn = dev->u.custom.ops.on_reset;
            custom_status_fn = dev->u.custom.ops.on_status_change;
            custom_ctx = dev->u.custom.ctx;
        }
    } else if (off >= BAR0_NOTIFY && off < BAR0_ISR) {
        uint16_t qid = (uint16_t)((off - BAR0_NOTIFY) / 4U);
        if (qid < dev->num_queues) {
            if (dev->kind == DEV_KIND_CUSTOM) {
                custom_notify_fn = dev->u.custom.ops.on_queue_notify;
                custom_notify_qid = qid;
                custom_ctx = dev->u.custom.ctx;
            } else {
                pending_irq_t irq = {0};
                if (dev->kind == DEV_KIND_VSOCK && qid == 0U) vphone_pci_int_vsock_wakeup_worker(dev);
                else if (dev->kind == DEV_KIND_VSOCK && qid == 1U) vphone_pci_int_vsock_handle_tx_locked(dev, irqs, &nirq, max_irqs);
                else if (dev->kind == DEV_KIND_NET && qid == 0U) vphone_pci_int_net_wakeup_worker(dev);
                else if (dev->kind == DEV_KIND_NET && qid == 1U) vphone_pci_int_net_handle_tx_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_RNG && qid == 0U) vphone_pci_int_rng_handle_queue_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_INPUT && qid == 0U) vphone_pci_int_input_drain_events_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_INPUT && qid == 1U) vphone_pci_int_input_handle_statusq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_SND && qid == 0U) vphone_pci_int_snd_handle_controlq_locked(dev, irqs, &nirq, max_irqs, &dispose_aq);
                else if (dev->kind == DEV_KIND_SND && qid == 2U) vphone_pci_int_snd_handle_txq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_SND && qid == 3U) vphone_pci_int_snd_handle_rxq_locked(dev, &irq);
                else if (dev->kind == DEV_KIND_BALLOON && qid <= 1U) vphone_pci_int_balloon_handle_queue_locked(dev, qid, &irq);
                if (irq.fire && nirq < max_irqs) irqs[nirq++] = irq;
            }
        }
    } else if (off >= BAR0_DEVICE && off < BAR0_SIZE) {
        if (dev->kind == DEV_KIND_CUSTOM) {
            custom_cfg_wr_fn = dev->u.custom.ops.cfg_write;
            custom_ctx = dev->u.custom.ctx;
        } else if (dev->kind == DEV_KIND_INPUT) {
            vphone_pci_int_input_cfg_write_locked(dev, off - BAR0_DEVICE, sz, val);
        } else if (dev->kind == DEV_KIND_BALLOON) {
            uint32_t coff = off - BAR0_DEVICE;
            for (uint32_t i = 0; i < sz; i++) {
                uint32_t a = coff + i;
                if (a >= 4U && a < 8U) {
                    uint32_t sh = (a - 4U) * 8U;
                    dev->u.balloon.cfg.actual = (dev->u.balloon.cfg.actual & ~(0xffU << sh)) |
                                                ((uint32_t)((uint8_t)(val >> (i * 8U))) << sh);
                }
            }
        }
    }
    pthread_mutex_unlock(&dev->lock);
    if (dispose_aq) vphone_pci_int_snd_aq_dispose_list(dispose_aq);
    vphone_pci_int_dispatch_irqs(dev->bus, irqs, nirq);
    if (custom_reset && dev->kind == DEV_KIND_FS) vphone_pci_int_fs_on_reset(dev);
    if (custom_reset && custom_reset_fn) custom_reset_fn(dev, custom_ctx);
    if (custom_status_changed && custom_status_fn) custom_status_fn(dev, custom_status, custom_ctx);
    if (custom_notify_fn) custom_notify_fn(dev, custom_notify_qid, custom_ctx);
    if (custom_cfg_wr_fn) custom_cfg_wr_fn(dev, off - BAR0_DEVICE, sz, val, custom_ctx);
}

static uint32_t msix_table_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint32_t vec = aligned >> 4U, fld = (aligned >> 2U) & 3U;
    return (vec < dev->msix_nvec) ? dev->msix_table[vec][fld] : 0U;
}

static uint64_t bar1_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < (uint32_t)dev->msix_nvec * 16U) res = read_u32_window(msix_table_read32_locked, dev, off, sz);
    else if (off >= BAR1_PBA && off < BAR1_PBA + 8U) {
        for (uint32_t i = 0, r = off - BAR1_PBA; i < sz && r + i < 8U; i++) {
            res |= ((uint64_t)(uint8_t)(dev->msix_pba >> ((r + i) * 8U)) << (i * 8U));
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar1_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < (uint32_t)dev->msix_nvec * 16U) {
        for (uint32_t i = 0; i < sz; i++) {
            uint32_t a = off + i, vec = a >> 4U, w = (a >> 2U) & 3U, sh = (a & 3U) * 8U;
            if (vec >= dev->msix_nvec) continue;
            uint8_t b = (uint8_t)(val >> (i * 8U));
            if (w < 3U) dev->msix_table[vec][w] = (dev->msix_table[vec][w] & ~(0xffU << sh)) | ((uint32_t)b << sh);
            else if (sh == 0U) dev->msix_table[vec][3] = b & 1U;
        }
        vphone_pci_int_dev_flush_pending_msix_locked(dev, irqs, &nirq);
    }
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(dev->bus, irqs, nirq);
}

static const uint32_t k_virtio_caps[17] = {
    (1U << 24) | (16U << 16) | (0x60U << 8) | PCI_CAP_VNDR, 0U, BAR0_COMMON, BAR0_STRIDE,
    (2U << 24) | (20U << 16) | (0x74U << 8) | PCI_CAP_VNDR, 0U, BAR0_NOTIFY, BAR0_STRIDE, 4U,
    (3U << 24) | (16U << 16) | (0x84U << 8) | PCI_CAP_VNDR, 0U, BAR0_ISR,    BAR0_STRIDE,
    (4U << 24) | (16U << 16) | (0x00U << 8) | PCI_CAP_VNDR, 0U, BAR0_DEVICE, BAR0_STRIDE,
};

static uint32_t pci_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t a) {
    if (a == 0x84U && dev->bar_size[2] > 0U) {
        return (4U << 24) | (16U << 16) | (0x94U << 8) | PCI_CAP_VNDR;
    }
    if (a >= 0x50U && a <= 0x90U) return k_virtio_caps[(a - 0x50U) / 4U];
    if (dev->bar_size[2] > 0U && a >= 0x94U && a <= 0xa8U) {
        switch (a) {
        case 0x94U: return ((uint32_t)VIRTIO_PCI_CAP_SHARED_MEMORY_CFG << 24) | (24U << 16) | (0x00U << 8) | PCI_CAP_VNDR;
        case 0x98U: return 0x00000002U; /* bar = 2, id = 0 (VIRTIO_FS_SHMCAP_ID_CACHE) */
        case 0x9cU: return 0U;          /* offset_lo */
        case 0xa0U: return dev->bar_size[2]; /* length_lo */
        case 0xa4U: return 0U;          /* offset_hi */
        case 0xa8U: return 0U;          /* length_hi */
        default:    return 0U;
        }
    }
    switch (a) {
    case 0x00U: return ((uint32_t)dev->device_id << 16U) | dev->vendor_id;
    case 0x04U: return (((uint32_t)(PCI_STATUS_CAP_LIST |
                        ((dev->isr_status && !(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) ? PCI_STATUS_INT_STATUS : 0U))) << 16U) | dev->pci_cmd;
    case 0x08U: return (dev->class_code << 8U) | dev->revision_id;
    case 0x0cU: return dev->cache_line_size;
    case 0x10U: case 0x14U: return dev->bar[(a - 0x10U) >> 2U];
    case 0x18U: return dev->bar_size[2] ? dev->bar[2] : 0U;
    case 0x2cU: return ((uint32_t)dev->subsystem_id << 16U) | dev->subsystem_vendor_id;
    case 0x34U: return 0x40U;
    case 0x3cU: return (1U << 8U) | dev->irq_line;
    case 0x40U: return ((uint32_t)dev->msix_ctrl << 16U) | (0x50U << 8U) | PCI_CAP_MSIX;
    case 0x44U: return 0x00000001U;
    case 0x48U: return 0x00004001U;
    default:    return 0U;
    }
}

static void pci_cfg_write32_locked(vphone_pci_dev_t *dev, uint32_t aligned, uint32_t val,
                                   uint8_t be, pending_irq_t *irqs, uint32_t *nirq) {
    uint32_t mask = 0;
    for (uint32_t b = 0; b < 4U; b++) if (be & (1U << b)) mask |= (0xffU << (b * 8U));
    if (aligned == 0x04U) dev->pci_cmd = (uint16_t)(((dev->pci_cmd & ~mask) | (val & mask)) & PCI_CMD_WRITABLE_MASK);
    else if (aligned == 0x0cU && (be & 1U)) dev->cache_line_size = (uint8_t)val;
    else if (aligned == 0x10U || aligned == 0x14U || (aligned == 0x18U && dev->bar_size[2] > 0U)) {
        uint32_t bidx = (aligned - 0x10U) >> 2U;
        dev->bar[bidx] = ((dev->bar[bidx] & ~mask) | (val & mask)) & ~(dev->bar_size[bidx] - 1U);
    } else if (aligned == 0x3cU && (be & 1U)) dev->irq_line = (uint8_t)val;
    else if (aligned == 0x40U && (mask >> 16U)) {
        uint16_t m_hi = (uint16_t)(mask >> 16U), v_hi = (uint16_t)(val >> 16U);
        dev->msix_ctrl = (((dev->msix_ctrl & ~m_hi) | (v_hi & m_hi)) &
                          (PCI_MSIX_ENABLE | PCI_MSIX_FUNC_MASK)) | (dev->msix_nvec - 1U);
        vphone_pci_int_dev_flush_pending_msix_locked(dev, irqs, nirq);
    }
}

static vphone_pci_dev_t *ecam_slot(vphone_pci_bus_t *bus, uint64_t off, uint32_t *out_reg) {
    uint32_t b = (uint32_t)((off >> 20U) & 0xffU), d = (uint32_t)((off >> 15U) & 0x1fU), f = (uint32_t)((off >> 12U) & 0x7U);
    if (b || f || d >= MAX_PCI_SLOTS || !bus->slots[d].attached) return NULL;
    *out_reg = (uint32_t)(off & 0xfffU);
    return &bus->slots[d];
}

static vphone_pci_dev_t *find_bar_dev(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t *ob, uint32_t *oo) {
    if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        uint32_t fast_slot = (uint32_t)(((ipa - VPHONE_PCIE_MMIO_BASE) >> 17U) + 1U);
        if (fast_slot < MAX_PCI_SLOTS) {
            vphone_pci_dev_t *dev = &bus->slots[fast_slot];
            if (dev->attached && (dev->pci_cmd & PCI_CMD_MEMORY)) {
                for (uint32_t b = 0; b < 2U; b++) {
                    uint64_t base = dev->bar[b], sz = dev->bar_size[b];
                    if (ipa >= base && ipa < base + sz) {
                        *ob = b; *oo = (uint32_t)(ipa - base);
                        return dev;
                    }
                }
            }
        }
    }
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached || !(dev->pci_cmd & PCI_CMD_MEMORY)) continue;
        for (uint32_t b = 0; b < 2U; b++) {
            uint64_t base = dev->bar[b], sz = dev->bar_size[b];
            if (base >= VPHONE_PCIE_MMIO_BASE && base + sz <= VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE &&
                ipa >= base && ipa < base + sz) {
                *ob = b; *oo = (uint32_t)(ipa - base);
                return dev;
            }
        }
    }
    return NULL;
}

/* ---- Public API ---- */
vphone_pci_bus_t *vphone_pci_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                    vphone_msi_fn msi_cb, void *msi_ctx) {
    vphone_pci_bus_t *bus = calloc(1, sizeof(*bus));
    if (bus) { pthread_mutex_init(&bus->quiesce_lock, NULL); pthread_cond_init(&bus->quiesce_cv, NULL); }
    if (!bus) return NULL;
    bus->guest_ram = ram; bus->dram_base = dram_base; bus->dram_size = dram_size;
    bus->ram_fd = -1;
    bus->msi_cb = msi_cb; bus->msi_ctx = msi_ctx;
    return bus;
}

void vphone_pci_set_ram_fd(vphone_pci_bus_t *bus, int ram_fd) {
    if (!bus) return;
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        if (bus->slots[s].attached && bus->slots[s].kind == DEV_KIND_BLK) return;
    }
    int new_fd = -1;
    if (ram_fd >= 0) {
        new_fd = fcntl(ram_fd, F_DUPFD_CLOEXEC, 0);
        if (new_fd < 0) new_fd = -1;
    }
    if (bus->ram_shared) {
        (void)munmap(bus->ram_shared, (size_t)bus->dram_size);
        bus->ram_shared = NULL;
    }
    if (bus->ram_fd >= 0) close(bus->ram_fd);
    bus->ram_fd = new_fd;
    if (bus->ram_fd >= 0 && bus->dram_size > 0ULL && bus->dram_size <= (uint64_t)SIZE_MAX) {
        void *m = mmap(NULL, (size_t)bus->dram_size, PROT_READ | PROT_WRITE, MAP_SHARED, bus->ram_fd, 0);
        if (m != MAP_FAILED) bus->ram_shared = (uint8_t *)m;
    }
}

bool vphone_pci_set_ram_shared(vphone_pci_bus_t *bus, uint8_t *shared) {
    if (!bus) return false;
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        if (bus->slots[s].attached && bus->slots[s].kind == DEV_KIND_BLK) {
            /* A disk worker may be reading the mapping this would replace. */
            if (shared) (void)munmap(shared, (size_t)bus->dram_size);
            return false;
        }
    }
    if (bus->ram_shared) (void)munmap(bus->ram_shared, (size_t)bus->dram_size);
    bus->ram_shared = shared;
    return true;
}

void vphone_pci_destroy(vphone_pci_bus_t *bus) {
    if (!bus) return;
    vphone_pci_resume_workers(bus);
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached) continue;
        if (dev->kind == DEV_KIND_VSOCK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.vsock.stop = true; vphone_pci_int_vsock_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.vsock.thread_running) pthread_join(dev->u.vsock.thread, NULL);
            for (int i = 0; i < VSOCK_MAX_CONNS; i++) vphone_pci_int_vsock_close_conn_locked(&dev->u.vsock.conns[i]);
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].listen_fd >= 0) close(dev->u.vsock.listeners[li].listen_fd);
                if (dev->u.vsock.listeners[li].unix_sock_path) {
                    unlink(dev->u.vsock.listeners[li].unix_sock_path);
                    free(dev->u.vsock.listeners[li].unix_sock_path);
                }
            }
            if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
            if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_NET) {
            pthread_mutex_lock(&dev->lock);
            dev->u.net.stop = true; vphone_pci_int_net_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.net.thread_running) pthread_join(dev->u.net.thread, NULL);
            if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
            if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
            if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_SND) {
            pthread_mutex_lock(&dev->lock);
            dev->u.snd.stop = true;
            dev->u.snd.streams[0].running = false;
            dev->u.snd.streams[1].running = false;
            pthread_cond_broadcast(&dev->u.snd.cap_cv);
            snd_aq_ctx_t *out_aq = dev->u.snd.out_aq; dev->u.snd.out_aq = NULL;
            snd_aq_ctx_t *in_aq  = dev->u.snd.in_aq;  dev->u.snd.in_aq  = NULL;
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.snd.cap_thread_running) pthread_join(dev->u.snd.cap_thread, NULL);
            if (out_aq) vphone_pci_int_snd_aq_dispose_list(out_aq);
            if (in_aq) vphone_pci_int_snd_aq_dispose_list(in_aq);
            free(dev->u.snd.cap_ring);
            dev->u.snd.cap_ring = NULL;
            pthread_cond_destroy(&dev->u.snd.cap_cv);
            pthread_mutex_destroy(&dev->u.snd.cap_lock);
        } else if (dev->kind == DEV_KIND_BALLOON) {
            free(dev->u.balloon.subpage_mask);
            dev->u.balloon.subpage_mask = NULL;
        } else if (dev->kind == DEV_KIND_BLK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.blk.stop = true;
            pthread_cond_signal(&dev->u.blk.cond);
            vphone_pci_int_blkio_wake_locked(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.blk.thread_running) pthread_join(dev->u.blk.thread, NULL);
            free(dev->u.blk.batch);
            dev->u.blk.batch = NULL;
            pthread_cond_destroy(&dev->u.blk.cond);
            if (dev->u.blk.engine) vphone_pci_int_blkio_close(dev->u.blk.engine);
            vphone_blktrace_close(dev->u.blk.trace);
            if (dev->u.blk.fd >= 0) {
                if (!dev->u.blk.read_only) fsync(dev->u.blk.fd);
                close(dev->u.blk.fd);
            }
        } else if (dev->kind == DEV_KIND_FS) {
            vphone_pci_int_fs_destroy(dev);
        } else if (dev->kind == DEV_KIND_CUSTOM) {
            if (dev->u.custom.ops.on_destroy) {
                dev->u.custom.ops.on_destroy(dev, dev->u.custom.ctx);
            }
        }
        dev->attached = false;
        pthread_mutex_destroy(&dev->lock);
    }
    if (bus->ram_shared) {
        (void)munmap(bus->ram_shared, (size_t)bus->dram_size);
        bus->ram_shared = NULL;
    }
    if (bus->ram_fd >= 0) {
        close(bus->ram_fd);
        bus->ram_fd = -1;
    }
    pthread_cond_destroy(&bus->quiesce_cv);
    pthread_mutex_destroy(&bus->quiesce_lock);
    free(bus);
}

bool vphone_pci_handles_ipa(const vphone_pci_bus_t *bus, uint64_t ipa) {
    return bus && ((ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) ||
                   (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE));
}

uint64_t vphone_pci_mmio_read(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return mask_for_sz(sz);
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return mask_for_sz(sz);
        pthread_mutex_lock(&dev->lock);
        uint64_t res = read_u32_window(pci_cfg_read32_locked, dev, reg, sz) & mask_for_sz(sz);
        pthread_mutex_unlock(&dev->lock);
        return res;
    }
    if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        return dev ? ((b == 0U) ? bar0_read(dev, off, sz) : bar1_read(dev, off, sz)) : mask_for_sz(sz);
    }
    return mask_for_sz(sz);
}

void vphone_pci_mmio_write(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return;
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return;
        pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
        bool sync_dax = false;
        pthread_mutex_lock(&dev->lock);
        for (uint32_t cur = 0; cur < sz;) {
            uint32_t aligned = (reg + cur) & ~3U, dw = 0; uint8_t be = 0;
            for (; cur < sz && ((reg + cur) & ~3U) == aligned; cur++) {
                uint32_t boff = (reg + cur) & 3U;
                dw |= ((uint32_t)(uint8_t)(val >> (cur * 8U)) << (boff * 8U));
                be |= (uint8_t)(1U << boff);
            }
            pci_cfg_write32_locked(dev, aligned, dw, be, irqs, &nirq);
            if (dev->bar_size[2] > 0U && (aligned == 0x04U || aligned == 0x18U)) sync_dax = true;
        }
        pthread_mutex_unlock(&dev->lock);
        if (sync_dax && dev->kind == DEV_KIND_FS) vphone_pci_int_fs_sync_dax(dev);
        vphone_pci_int_dispatch_irqs(bus, irqs, nirq);
    } else if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        if (dev) { if (b == 0U) bar0_write(dev, off, sz, val); else bar1_write(dev, off, sz, val); }
    }
}

void vphone_pci_get_stats(const vphone_pci_bus_t *bus, uint64_t *r_cnt, uint64_t *w_cnt,
                          uint64_t *msi_cnt, uint64_t *fb_cnt) {
    if (r_cnt)   *r_cnt   = bus ? atomic_load_explicit(&bus->r_cnt, memory_order_relaxed) : 0ULL;
    if (w_cnt)   *w_cnt   = bus ? atomic_load_explicit(&bus->w_cnt, memory_order_relaxed) : 0ULL;
    if (msi_cnt) *msi_cnt = bus ? atomic_load_explicit(&bus->msi_cnt, memory_order_relaxed) : 0ULL;
    if (fb_cnt)  *fb_cnt  = bus ? atomic_load_explicit(&bus->fb_cnt, memory_order_relaxed) : 0ULL;
}


#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

/* ---- VirtIO-balloon Backend (00:08.0, 4KB PFN -> 16KB MADV_FREE_REUSABLE) ---- */
void vphone_pci_int_balloon_handle_queue_locked(vphone_pci_dev_t *dev, uint16_t qid, pending_irq_t *irq) {
    if (qid > 1U) return;
    virtq_t *vq = &dev->vqs[qid];
    uint16_t head = 0; vq_chain_t chain; bool notify = false;
    bool is_inflate = (qid == 0U);
    uint32_t pfns[256];
    while (vphone_pci_int_vq_pop(dev->bus, vq, &head, &chain)) {
        uint32_t total = chain.r_bytes & ~3U;
        for (uint32_t off = 0; off < total;) {
            uint32_t chunk = (total - off < sizeof(pfns)) ? (total - off) : (uint32_t)sizeof(pfns);
            vphone_pci_int_iov_copy(chain.r, chain.nr, off, pfns, chunk, false);
            uint32_t cnt = chunk / 4U;
            for (uint32_t i = 0; i < cnt; i++) {
                uint64_t gpa = (uint64_t)pfns[i] << 12;
                if (gpa < dev->bus->dram_base || gpa + 4096ULL > dev->bus->dram_base + dev->bus->dram_size) continue;
                uint64_t rel = gpa - dev->bus->dram_base;
                uint64_t p16 = rel >> 14;
                uint8_t bit = (uint8_t)(1U << ((rel >> 12) & 3ULL));
                if (!dev->u.balloon.subpage_mask || p16 >= dev->u.balloon.num_16k_pages) continue;
                uint8_t cur = dev->u.balloon.subpage_mask[p16];
                if (is_inflate) {
                    if (!(cur & bit)) {
                        uint8_t next = (uint8_t)(cur | bit);
                        dev->u.balloon.subpage_mask[p16] = next;
                        dev->u.balloon.inflated_4k_pages++;
                        if (next == 0x0fU && dev->bus->guest_ram) {
                            (void)madvise(dev->bus->guest_ram + (p16 << 14), VPHONE_PAGE_SZ, MADV_FREE_REUSABLE);
                            dev->u.balloon.reclaimed_16k_pages++;
                        }
                    }
                } else {
                    if (cur & bit) {
                        uint8_t next = (uint8_t)(cur & ~bit);
                        dev->u.balloon.subpage_mask[p16] = next;
                        if (dev->u.balloon.inflated_4k_pages > 0ULL) dev->u.balloon.inflated_4k_pages--;
                        if (cur == 0x0fU) {
                            if (dev->bus->guest_ram) {
                                (void)madvise(dev->bus->guest_ram + (p16 << 14), VPHONE_PAGE_SZ, MADV_FREE_REUSE);
                            }
                            if (dev->u.balloon.reclaimed_16k_pages > 0ULL) dev->u.balloon.reclaimed_16k_pages--;
                        }
                    }
                }
            }
            off += chunk;
        }
        vphone_pci_int_vq_push(dev->bus, vq, head, 0U, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

int vphone_pci_attach_balloon(vphone_pci_bus_t *bus, uint64_t min_dram_bytes) {
    if (!bus || bus->dram_size < VPHONE_PAGE_SZ) return -1;
    uint64_t n16k = bus->dram_size / VPHONE_PAGE_SZ;
    uint8_t *mask = calloc((size_t)n16k, 1U);
    if (!mask) return -1;
    vphone_pci_int_dev_init_common(bus, 8U, DEV_KIND_BALLOON, VIRTIO_DEV_BALLOON, VIRTIO_SUB_BALLOON, VIRTIO_CLASS_BALLOON,
                                   0x500e0000U, 0x500f0000U, VPHONE_GICM_SPI_BASE + 7U, 2U,
                                   VIRTIO_F_VERSION_1 | VIRTIO_BALLOON_F_MUST_TELL_HOST);
    vphone_pci_dev_t *dev = &bus->slots[8];
    dev->u.balloon.subpage_mask      = mask;
    dev->u.balloon.num_16k_pages     = n16k;
    dev->u.balloon.min_dram_bytes    = (min_dram_bytes <= bus->dram_size) ? min_dram_bytes : bus->dram_size;
    dev->u.balloon.target_dram_bytes = bus->dram_size;
    dev->u.balloon.auto_mode         = (min_dram_bytes > 0ULL && min_dram_bytes < bus->dram_size);
    dev->dev_cfg                     = &dev->u.balloon.cfg;
    dev->dev_cfg_len                 = sizeof(dev->u.balloon.cfg);
    return 0;
}

void vphone_pci_balloon_query(vphone_pci_bus_t *bus, uint64_t *out_current_mb,
                              uint64_t *out_target_mb, uint64_t *out_min_mb,
                              uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                              bool *out_auto) {
    uint64_t cur_mb = 0, tgt_mb = 0, min_mb = 0, inf_pg = 0, rec16 = 0;
    bool auto_m = false;
    if (bus) {
        vphone_pci_dev_t *dev = &bus->slots[8];
        if (dev->attached && dev->kind == DEV_KIND_BALLOON) {
            pthread_mutex_lock(&dev->lock);
            uint64_t inf_bytes = dev->u.balloon.inflated_4k_pages * 4096ULL;
            uint64_t cur_bytes = (bus->dram_size > inf_bytes) ? (bus->dram_size - inf_bytes) : 0ULL;
            cur_mb = cur_bytes >> 20;
            tgt_mb = dev->u.balloon.target_dram_bytes >> 20;
            min_mb = dev->u.balloon.min_dram_bytes >> 20;
            inf_pg = dev->u.balloon.inflated_4k_pages;
            rec16  = dev->u.balloon.reclaimed_16k_pages;
            auto_m = dev->u.balloon.auto_mode;
            pthread_mutex_unlock(&dev->lock);
        } else {
            cur_mb = tgt_mb = bus->dram_size >> 20;
        }
    }
    if (out_current_mb)     *out_current_mb     = cur_mb;
    if (out_target_mb)      *out_target_mb      = tgt_mb;
    if (out_min_mb)         *out_min_mb         = min_mb;
    if (out_inflated_pages) *out_inflated_pages = inf_pg;
    if (out_reclaimed_16k)  *out_reclaimed_16k  = rec16;
    if (out_auto)           *out_auto           = auto_m;
}

int vphone_pci_balloon_configure(vphone_pci_bus_t *bus, int64_t target_mb,
                                 int64_t min_mb, int auto_mode) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[8];
    if (!dev->attached || dev->kind != DEV_KIND_BALLOON) return -1;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    if (min_mb >= 0) {
        uint64_t nb = (uint64_t)min_mb << 20;
        if (nb > bus->dram_size) nb = bus->dram_size;
        dev->u.balloon.min_dram_bytes = nb;
    }
    if (auto_mode == 0) dev->u.balloon.auto_mode = false;
    else if (auto_mode > 0) dev->u.balloon.auto_mode = true;
    if (target_mb >= 0) {
        uint64_t tb = (uint64_t)target_mb << 20;
        if (tb > bus->dram_size) tb = bus->dram_size;
        if (dev->u.balloon.min_dram_bytes > 0ULL && tb < dev->u.balloon.min_dram_bytes)
            tb = dev->u.balloon.min_dram_bytes;
        dev->u.balloon.target_dram_bytes = tb;
    } else if (dev->u.balloon.min_dram_bytes > 0ULL &&
               dev->u.balloon.target_dram_bytes < dev->u.balloon.min_dram_bytes) {
        dev->u.balloon.target_dram_bytes = dev->u.balloon.min_dram_bytes;
    }
    /* Apple's iOS VirtIO balloon driver interprets cfg.num_pages in 16 KiB guest
     * pages (whereas inflate/deflate virtqueue entries still report 4 KiB PFNs). */
    uint32_t want_pages = (uint32_t)((bus->dram_size - dev->u.balloon.target_dram_bytes) >> 14);
    if (want_pages != dev->u.balloon.cfg.num_pages) {
        dev->u.balloon.cfg.num_pages = want_pages;
        dev->config_generation++;
        vphone_pci_int_dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
    }
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(bus, &irq, 1U);
    return 0;
}


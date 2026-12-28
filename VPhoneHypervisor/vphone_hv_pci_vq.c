#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

void *vphone_pci_int_gpa_to_host(vphone_pci_bus_t *bus, uint64_t gpa, uint64_t len) {
    if (!bus || !bus->guest_ram || len > bus->dram_size || gpa < bus->dram_base) return NULL;
    uint64_t off = gpa - bus->dram_base;
    return (off <= bus->dram_size - len) ? (bus->guest_ram + off) : NULL;
}

void vphone_pci_int_dispatch_irqs(vphone_pci_bus_t *bus, const pending_irq_t *irqs, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        if (!irqs[i].fire) continue;
        atomic_fetch_add_explicit(irqs[i].is_msi ? &bus->msi_cnt : &bus->fb_cnt, 1ULL, memory_order_relaxed);
        if (bus->msi_cb) bus->msi_cb(irqs[i].addr, irqs[i].data, irqs[i].spi, bus->msi_ctx);
    }
}

static pending_irq_t msix_irq_for_vec(const vphone_pci_dev_t *dev, uint32_t v) {
    const uint32_t *e = dev->msix_table[v];
    return (pending_irq_t){ true, true, ((uint64_t)e[1] << 32) | e[0], e[2], dev->fallback_spi };
}

void vphone_pci_int_dev_prepare_irq_locked(vphone_pci_dev_t *dev, uint16_t vec, uint8_t isr_bit, pending_irq_t *out) {
    if (dev->msix_ctrl & PCI_MSIX_ENABLE) {
        if (vec >= dev->msix_nvec) return;
        if ((dev->msix_ctrl & PCI_MSIX_FUNC_MASK) || (dev->msix_table[vec][3] & 1U)) {
            dev->msix_pba |= (1ULL << vec);
            return;
        }
        dev->msix_pba &= ~(1ULL << vec);
        *out = msix_irq_for_vec(dev, vec);
        return;
    }
    dev->isr_status |= isr_bit;
    if (!(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) *out = (pending_irq_t){true, false, 0ULL, 0U, dev->fallback_spi};
}

void vphone_pci_int_dev_flush_pending_msix_locked(vphone_pci_dev_t *dev, pending_irq_t *out, uint32_t *cnt) {
    *cnt = 0;
    if (!(dev->msix_ctrl & PCI_MSIX_ENABLE) || (dev->msix_ctrl & PCI_MSIX_FUNC_MASK)) return;
    for (uint32_t v = 0; v < dev->msix_nvec; v++) {
        if ((dev->msix_pba & (1ULL << v)) && !(dev->msix_table[v][3] & 1U)) {
            dev->msix_pba &= ~(1ULL << v);
            out[(*cnt)++] = msix_irq_for_vec(dev, v);
        }
    }
}

void vphone_pci_int_dev_virtio_reset_locked(vphone_pci_dev_t *dev, snd_aq_ctx_t **dispose_aq) {
    dev->driver_features = 0; dev->device_feature_sel = dev->driver_feature_sel = 0;
    dev->msix_config_vec = VIRTIO_MSI_NO_VEC;
    dev->device_status = dev->isr_status = 0; dev->queue_sel = 0; dev->msix_pba = 0;
    for (uint32_t i = 0; i < VIRTIO_MAX_Q; i++) {
        dev->vqs[i] = (virtq_t){ .size = VIRTIO_Q_MAX_SZ, .msix_vector = VIRTIO_MSI_NO_VEC };
    }
    if (dev->kind == DEV_KIND_VSOCK) {
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (c->active) {
                if (c->fd >= 0) { close(c->fd); c->fd = -1; }
                free(c->out_buf);
                c->out_buf = NULL;
                c->out_len = c->out_off = c->out_cap = 0U;
                c->pending_shut_wr = false;
                c->connecting = false;
                c->active = false;
            }
        }
    } else if (dev->kind == DEV_KIND_BLK) {
        vphone_pci_int_blkio_on_reset_locked(dev);
        vphone_pci_int_blk_on_reset_locked(dev);
    } else if (dev->kind == DEV_KIND_INPUT) {
        dev->u.input.pending_head = dev->u.input.pending_tail = 0U;
    } else if (dev->kind == DEV_KIND_SND) {
        dev->u.snd.streams[0].running = false;
        dev->u.snd.streams[1].running = false;
        if (dev->u.snd.out_aq) {
            if (dispose_aq) {
                dev->u.snd.out_aq->next = *dispose_aq;
                *dispose_aq = dev->u.snd.out_aq;
            }
            dev->u.snd.out_aq = NULL;
        }
        if (dev->u.snd.in_aq) {
            if (dispose_aq) {
                dev->u.snd.in_aq->next = *dispose_aq;
                *dispose_aq = dev->u.snd.in_aq;
            }
            dev->u.snd.in_aq = NULL;
        }
    } else if (dev->kind == DEV_KIND_BALLOON) {
        dev->u.balloon.cfg.actual = 0U;
        dev->u.balloon.inflated_4k_pages = 0ULL;
        dev->u.balloon.reclaimed_16k_pages = 0ULL;
        if (dev->u.balloon.subpage_mask && dev->u.balloon.num_16k_pages) {
            if (dev->bus && dev->bus->guest_ram) {
                for (uint64_t p16 = 0; p16 < dev->u.balloon.num_16k_pages; p16++) {
                    if (dev->u.balloon.subpage_mask[p16] == 0x0fU &&
                        (p16 + 1ULL) * VPHONE_PAGE_SZ <= dev->bus->dram_size) {
                        (void)madvise(dev->bus->guest_ram + p16 * VPHONE_PAGE_SZ,
                                      VPHONE_PAGE_SZ, MADV_FREE_REUSE);
                    }
                }
            }
            memset(dev->u.balloon.subpage_mask, 0, (size_t)dev->u.balloon.num_16k_pages);
        }
    }
}

void vphone_pci_int_dev_init_common(vphone_pci_bus_t *bus, uint8_t slot, dev_kind_t kind, uint16_t dev_id,
                                    uint16_t sub_id, uint32_t cls, uint32_t bar0, uint32_t bar1,
                                    uint32_t spi, uint16_t nq, uint64_t features) {
    vphone_pci_dev_t *dev = &bus->slots[slot];
    memset(dev, 0, sizeof(*dev));
    pthread_mutex_init(&dev->lock, NULL);
    dev->bus = bus; dev->attached = true; dev->kind = kind; dev->fallback_spi = spi;
    dev->vendor_id = VIRTIO_PCI_VENDOR; dev->subsystem_vendor_id = VIRTIO_PCI_VENDOR;
    dev->device_id = dev_id; dev->subsystem_id = sub_id; dev->class_code = cls;
    dev->revision_id = VIRTIO_PCI_REV;
    dev->bar[0] = bar0; dev->bar[1] = bar1; dev->bar_size[0] = BAR0_SIZE; dev->bar_size[1] = BAR1_SIZE;
    uint16_t nvec = (nq + 1U <= NUM_MSIX_VECTORS) ? (uint16_t)(nq + 1U) : (uint16_t)NUM_MSIX_VECTORS;
    dev->msix_nvec = nvec;
    dev->msix_ctrl = nvec - 1U; dev->num_queues = nq; dev->device_features = features;
    for (uint32_t i = 0; i < NUM_MSIX_VECTORS; i++) dev->msix_table[i][3] = 1U;
    vphone_pci_int_dev_virtio_reset_locked(dev, NULL);
}

bool vphone_pci_int_vq_has_avail(vphone_pci_bus_t *bus, const virtq_t *vq) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_avail *avail = vphone_pci_int_gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!avail || ((uintptr_t)avail & 1U)) return false;
    const uint16_t *aidx_ptr = (const uint16_t *)(const void *)((const uint8_t *)avail + offsetof(struct vring_avail, idx));
    uint16_t aidx = __atomic_load_n(aidx_ptr, __ATOMIC_ACQUIRE);
    return aidx != vq->last_avail_idx;
}

bool vphone_pci_int_vq_pop(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t *out_head, vq_chain_t *out) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_desc *desc_tbl = vphone_pci_int_gpa_to_host(bus, vq->ring_addr[VQ_DESC], 16ULL * vq->size);
    const struct vring_avail *avail = vphone_pci_int_gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!desc_tbl || !avail || ((uintptr_t)avail & 1U)) return false;
    const uint16_t *aidx_ptr = (const uint16_t *)(const void *)((const uint8_t *)avail + offsetof(struct vring_avail, idx));
    uint16_t aidx = __atomic_load_n(aidx_ptr, __ATOMIC_ACQUIRE);
    if (aidx == vq->last_avail_idx) return false;
    uint16_t head = avail->ring[vq->last_avail_idx++ % vq->size];
    if (head >= vq->size) return false;
    out->nr = 0U;
    out->nw = 0U;
    out->r_bytes = 0U;
    out->w_bytes = 0U;
    uint64_t r_total = 0, w_total = 0;
    uint16_t idx = head, limit = vq->size;
    const struct vring_desc *tbl = desc_tbl;
    /* One step more than VIRTIO_MAX_IOV: the descriptor that points at an
     * indirect table is not a segment, and a request filling seg_max + 2
     * entries of that table would otherwise run out of steps and be lost. */
    for (uint32_t steps = 0; steps <= VIRTIO_MAX_IOV; steps++) {
        if (idx >= limit) return false;
        struct vring_desc d = tbl[idx];
        if ((d.flags & VRING_F_INDIRECT) && tbl == desc_tbl) {
            uint32_t cnt = d.len / sizeof(struct vring_desc);
            const struct vring_desc *ind = vphone_pci_int_gpa_to_host(bus, d.addr, d.len);
            if (!ind || !cnt) return false;
            tbl = ind; limit = (uint16_t)(cnt > 0xffffU ? 0xffffU : cnt); idx = 0; continue;
        }
        uint8_t *hptr = vphone_pci_int_gpa_to_host(bus, d.addr, d.len);
        if (!hptr && d.len) return false;
        if (d.flags & VRING_F_WRITE) {
            if (out->nw >= VIRTIO_MAX_IOV || w_total + d.len > UINT32_MAX) return false;
            out->w[out->nw++] = (iov_seg_t){hptr, d.len}; w_total += d.len;
        } else {
            if (out->nr >= VIRTIO_MAX_IOV || r_total + d.len > UINT32_MAX) return false;
            out->r[out->nr++] = (iov_seg_t){hptr, d.len}; r_total += d.len;
        }
        if (!(d.flags & VRING_F_NEXT)) {
            out->r_bytes = (uint32_t)r_total;
            out->w_bytes = (uint32_t)w_total;
            *out_head = head;
            return true;
        }
        idx = d.next;
    }
    return false;
}

bool vphone_pci_int_vq_push(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t head, uint32_t wlen, bool *want_irq) {
    if (!vq->size) return false;
    struct vring_used *used = vphone_pci_int_gpa_to_host(bus, vq->ring_addr[VQ_DEVICE], 6ULL + 8ULL * vq->size);
    const struct vring_avail *avail = vphone_pci_int_gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!used || ((uintptr_t)used & 1U)) return false;
    uint16_t uidx = used->idx;
    used->ring[uidx % vq->size] = (struct vring_used_elem){head, wlen};
    uint16_t *uidx_ptr = (uint16_t *)(void *)((uint8_t *)used + offsetof(struct vring_used, idx));
    __atomic_store_n(uidx_ptr, (uint16_t)(uidx + 1U), __ATOMIC_RELEASE);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (want_irq && (!avail || !(avail->flags & VRING_AVAIL_NO_INT))) *want_irq = true;
    return true;
}

uint32_t vphone_pci_int_iov_copy(const iov_seg_t *segs, uint32_t nseg, uint32_t off,
                                 void *buf, uint32_t len, bool to_iov) {
    uint8_t *p = buf; uint32_t copied = 0; uint64_t pos = 0;
    for (uint32_t i = 0; i < nseg && copied < len; i++) {
        uint32_t slen = segs[i].len;
        if (pos + slen <= (uint64_t)off) { pos += slen; continue; }
        uint32_t s_off = ((uint64_t)off > pos) ? (uint32_t)((uint64_t)off - pos) : 0U, chunk = slen - s_off;
        if (chunk > len - copied) chunk = len - copied;
        if (chunk > 0) {
            memcpy(to_iov ? (segs[i].base + s_off) : (p + copied),
                   to_iov ? (p + copied) : (segs[i].base + s_off), chunk);
            copied += chunk;
        }
        pos += slen;
    }
    return copied;
}


/* ---- Generic Apple (0x106b) / Custom VirtIO-PCI Device Transport API ---- */
vphone_pci_dev_t *vphone_pci_attach_custom(vphone_pci_bus_t *bus,
                                           const vphone_pci_custom_virtio_desc_t *desc,
                                           const vphone_pci_custom_virtio_ops_t *ops,
                                           void *ctx) {
    if (!bus || !desc || desc->num_queues == 0U || desc->num_queues > VIRTIO_MAX_Q) return NULL;
    uint8_t slot = desc->slot;
    if (slot == 0U) {
        for (uint8_t s = VPHONE_PCI_SLOT_VT; s < MAX_PCI_SLOTS; s++) {
            if (!bus->slots[s].attached) { slot = s; break; }
        }
    }
    if (slot == 0U || slot >= MAX_PCI_SLOTS || bus->slots[slot].attached) return NULL;

    uint64_t bar0_64 = VPHONE_PCIE_MMIO_BASE + (uint64_t)(slot - 1U) * 0x20000ULL;
    uint64_t bar1_64 = bar0_64 + 0x10000ULL;
    if (bar1_64 + BAR1_SIZE > VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) return NULL;

    uint16_t vendor_id = desc->vendor_id ? desc->vendor_id : VIRTIO_PCI_VENDOR;
    uint16_t sub_vendor = desc->subsystem_vendor_id ? desc->subsystem_vendor_id : vendor_id;
    uint16_t sub_id = desc->subsystem_id ? desc->subsystem_id : desc->device_id;
    uint8_t rev_id = desc->revision_id ? desc->revision_id : VIRTIO_PCI_REV;
    uint64_t feats = desc->device_features ? desc->device_features : VIRTIO_F_VERSION_1;
    uint32_t spi = VPHONE_GICM_SPI_BASE + (uint32_t)(slot - 1U);

    vphone_pci_int_dev_init_common(bus, slot, DEV_KIND_CUSTOM, desc->device_id, sub_id, desc->class_code,
                                   (uint32_t)bar0_64, (uint32_t)bar1_64, spi, desc->num_queues, feats);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->vendor_id = vendor_id;
    dev->subsystem_vendor_id = sub_vendor;
    dev->revision_id = rev_id;
    dev->dev_cfg = desc->dev_cfg;
    dev->dev_cfg_len = desc->dev_cfg ? desc->dev_cfg_len : 0U;
    if (ops) dev->u.custom.ops = *ops;
    dev->u.custom.ctx = ctx;
    return dev;
}

bool vphone_vq_has_avail(vphone_pci_dev_t *dev, uint16_t qid) {
    if (!dev || !dev->attached || !dev->bus) return false;
    pthread_mutex_lock(&dev->lock);
    bool avail = (qid < dev->num_queues) ? vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[qid]) : false;
    pthread_mutex_unlock(&dev->lock);
    return avail;
}

bool vphone_vq_pop(vphone_pci_dev_t *dev, uint16_t qid, uint16_t *out_head, vphone_vq_chain_t *out_chain) {
    if (!dev || !dev->attached || !dev->bus || !out_head || !out_chain) return false;
    pthread_mutex_lock(&dev->lock);
    bool ok = (qid < dev->num_queues) ? vphone_pci_int_vq_pop(dev->bus, &dev->vqs[qid], out_head, out_chain) : false;
    pthread_mutex_unlock(&dev->lock);
    return ok;
}

uint32_t vphone_vq_read_chain(const vphone_vq_chain_t *chain, uint32_t off, void *dst, uint32_t len) {
    if (!chain || !dst || len == 0U) return 0U;
    return vphone_pci_int_iov_copy(chain->r, chain->nr, off, dst, len, false);
}

uint32_t vphone_vq_write_chain(const vphone_vq_chain_t *chain, uint32_t off, const void *src, uint32_t len) {
    if (!chain || !src || len == 0U) return 0U;
    return vphone_pci_int_iov_copy(chain->w, chain->nw, off, (void *)(uintptr_t)src, len, true);
}

void vphone_vq_complete(vphone_pci_dev_t *dev, uint16_t qid, uint16_t head, uint32_t used_len) {
    if (!dev || !dev->attached || !dev->bus) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    if (qid < dev->num_queues && dev->vqs[qid].enable) {
        bool notify = false;
        vphone_pci_int_vq_push(dev->bus, &dev->vqs[qid], head, used_len, &notify);
        if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, dev->vqs[qid].msix_vector, 1U, &irq);
    }
    pthread_mutex_unlock(&dev->lock);
    if (irq.fire) vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
}

void vphone_pci_dev_notify_config(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached || !dev->bus) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    dev->config_generation++;
    vphone_pci_int_dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
    pthread_mutex_unlock(&dev->lock);
    if (irq.fire) vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
}

uint64_t vphone_pci_dev_driver_features(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached) return 0ULL;
    pthread_mutex_lock(&dev->lock);
    uint64_t f = dev->driver_features;
    pthread_mutex_unlock(&dev->lock);
    return f;
}

uint8_t vphone_pci_dev_status(vphone_pci_dev_t *dev) {
    if (!dev || !dev->attached) return 0U;
    pthread_mutex_lock(&dev->lock);
    uint8_t st = dev->device_status;
    pthread_mutex_unlock(&dev->lock);
    return st;
}

bool vphone_pci_dev_is_quiesced(const vphone_pci_dev_t *dev) {
    return dev && dev->bus && atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire);
}

void vphone_pci_dev_quiesce_point(vphone_pci_dev_t *dev) {
    if (dev) vphone_pci_worker_quiesce_point(dev->bus);
}

void *vphone_pci_gpa_to_hva(vphone_pci_dev_t *dev, uint64_t gpa, uint64_t len) {
    if (!dev || !dev->bus) return NULL;
    return vphone_pci_int_gpa_to_host(dev->bus, gpa, len);
}


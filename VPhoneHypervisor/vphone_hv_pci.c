#include <sys/stat.h>
#include "vphone_hv_snap.h"
#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static inline uint64_t mask_for_sz(uint32_t sz) {
    return (sz >= 8U) ? ~0ULL : ((1ULL << (sz * 8U)) - 1ULL);
}

static inline void *gpa_to_host(vphone_pci_bus_t *bus, uint64_t gpa, uint64_t len) {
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

static void dev_flush_pending_msix_locked(vphone_pci_dev_t *dev, pending_irq_t *out, uint32_t *cnt) {
    *cnt = 0;
    if (!(dev->msix_ctrl & PCI_MSIX_ENABLE) || (dev->msix_ctrl & PCI_MSIX_FUNC_MASK)) return;
    for (uint32_t v = 0; v < dev->msix_nvec; v++) {
        if ((dev->msix_pba & (1ULL << v)) && !(dev->msix_table[v][3] & 1U)) {
            dev->msix_pba &= ~(1ULL << v);
            out[(*cnt)++] = msix_irq_for_vec(dev, v);
        }
    }
}

static void dev_virtio_reset_locked(vphone_pci_dev_t *dev, snd_aq_ctx_t **dispose_aq) {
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
    dev_virtio_reset_locked(dev, NULL);
}

bool vphone_pci_int_vq_has_avail(vphone_pci_bus_t *bus, const virtq_t *vq) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return avail->idx != vq->last_avail_idx;
}

bool vphone_pci_int_vq_pop(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t *out_head, vq_chain_t *out) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_desc *desc_tbl = gpa_to_host(bus, vq->ring_addr[VQ_DESC], 16ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!desc_tbl || !avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    if (avail->idx == vq->last_avail_idx) return false;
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
            const struct vring_desc *ind = gpa_to_host(bus, d.addr, d.len);
            if (!ind || !cnt) return false;
            tbl = ind; limit = (uint16_t)(cnt > 0xffffU ? 0xffffU : cnt); idx = 0; continue;
        }
        uint8_t *hptr = gpa_to_host(bus, d.addr, d.len);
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

void vphone_pci_int_vq_push(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t head, uint32_t wlen, bool *want_irq) {
    struct vring_used *used = gpa_to_host(bus, vq->ring_addr[VQ_DEVICE], 6ULL + 8ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!used) return;
    uint16_t uidx = used->idx;
    used->ring[uidx % vq->size] = (struct vring_used_elem){head, wlen};
    __atomic_thread_fence(__ATOMIC_RELEASE);
    used->idx = (uint16_t)(uidx + 1U);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (want_irq && (!avail || !(avail->flags & VRING_AVAIL_NO_INT))) *want_irq = true;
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
                dev_virtio_reset_locked(dev, dispose_aq);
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
        dev_flush_pending_msix_locked(dev, irqs, &nirq);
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
        dev_flush_pending_msix_locked(dev, irqs, nirq);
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
    if (bus->ram_fd >= 0) close(bus->ram_fd);
    bus->ram_fd = new_fd;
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

void *vphone_pci_gpa_to_hva(vphone_pci_dev_t *dev, uint64_t gpa, uint64_t len) {
    if (!dev || !dev->bus) return NULL;
    return gpa_to_host(dev->bus, gpa, len);
}

/* ---------- Snapshot Save / Load (PCIe + VirtIO) ---------- */
typedef struct {
    uint32_t slot;
    uint32_t attached;
    uint32_t kind;
    uint32_t bar[3];
    uint32_t device_feature_sel;
    uint32_t driver_feature_sel;
    uint16_t pci_cmd;
    uint16_t msix_ctrl;
    uint16_t msix_config_vec;
    uint16_t queue_sel;
    uint16_t num_queues;
    uint8_t  cache_line_size;
    uint8_t  irq_line;
    uint8_t  device_status;
    uint8_t  config_generation;
    uint8_t  isr_status;
    uint8_t  _pad[3];
    uint64_t msix_pba;
    uint64_t driver_features;
    uint32_t msix_table[NUM_MSIX_VECTORS][4];
    virtq_t  vqs[VIRTIO_MAX_Q];
    uint32_t vsock_next_host_port;
    uint32_t balloon_num_pages;
    uint32_t balloon_actual;
    uint32_t balloon_auto;
    uint64_t balloon_inflated_4k;
    uint64_t balloon_reclaimed_16k;
    uint64_t balloon_target_dram;
    uint32_t balloon_subpage_bytes;
    uint32_t _pad_sub;
    struct {
        uint8_t  channels, format, rate, prepared, running, _pad[3];
        uint32_t period_bytes;
    } snd_streams[2];
} pci_slot_snap_t;

typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t num_slots;
    pci_slot_snap_t slots[MAX_PCI_SLOTS];
} pci_bus_snap_t;

int vphone_pci_save_state(const vphone_pci_bus_t *bus, const char *path) {
    if (!bus || !path) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) return -1;
    snap->magic = VPHONE_SNAP_MAGIC;
    snap->version = VPHONE_SNAP_VERSION;
    snap->num_slots = MAX_PCI_SLOTS;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        const vphone_pci_dev_t *d = &bus->slots[i];
        pci_slot_snap_t *s = &snap->slots[i];
        s->slot = i;
        s->attached = d->attached ? 1U : 0U;
        if (!d->attached) continue;
        pthread_mutex_lock((pthread_mutex_t *)&d->lock);
        s->kind = (uint32_t)d->kind;
        s->bar[0] = d->bar[0];
        s->bar[1] = d->bar[1];
        s->bar[2] = d->bar[2];
        s->device_feature_sel = d->device_feature_sel;
        s->driver_feature_sel = d->driver_feature_sel;
        s->pci_cmd = d->pci_cmd;
        s->msix_ctrl = d->msix_ctrl;
        s->msix_config_vec = d->msix_config_vec;
        s->queue_sel = d->queue_sel;
        s->num_queues = d->num_queues;
        s->cache_line_size = d->cache_line_size;
        s->irq_line = d->irq_line;
        s->device_status = d->device_status;
        s->config_generation = d->config_generation;
        s->isr_status = d->isr_status;
        s->msix_pba = d->msix_pba;
        s->driver_features = d->driver_features;
        memcpy(s->msix_table, d->msix_table, sizeof(s->msix_table));
        memcpy(s->vqs, d->vqs, sizeof(s->vqs));
        if (d->kind == DEV_KIND_VSOCK) {
            s->vsock_next_host_port = d->u.vsock.next_host_port;
        } else if (d->kind == DEV_KIND_BALLOON) {
            s->balloon_num_pages = d->u.balloon.cfg.num_pages;
            s->balloon_actual = d->u.balloon.cfg.actual;
            s->balloon_auto = d->u.balloon.auto_mode ? 1U : 0U;
            s->balloon_inflated_4k = d->u.balloon.inflated_4k_pages;
            s->balloon_reclaimed_16k = d->u.balloon.reclaimed_16k_pages;
            s->balloon_target_dram = d->u.balloon.target_dram_bytes;
        } else if (d->kind == DEV_KIND_SND) {
            for (int k = 0; k < 2; k++) {
                s->snd_streams[k].channels     = d->u.snd.streams[k].channels;
                s->snd_streams[k].format       = d->u.snd.streams[k].format;
                s->snd_streams[k].rate         = d->u.snd.streams[k].rate;
                s->snd_streams[k].running      = d->u.snd.streams[k].running ? 1U : 0U;
                s->snd_streams[k].period_bytes = d->u.snd.streams[k].period_bytes;
            }
        }
        pthread_mutex_unlock((pthread_mutex_t *)&d->lock);
    }
    size_t sub_len = 0;
    const uint8_t *sub_ptr = NULL;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        const vphone_pci_dev_t *d = &bus->slots[i];
        if (d->attached && d->kind == DEV_KIND_BALLOON && d->u.balloon.subpage_mask && d->u.balloon.num_16k_pages) {
            sub_len = (size_t)d->u.balloon.num_16k_pages;
            sub_ptr = d->u.balloon.subpage_mask;
            snap->slots[i].balloon_subpage_bytes = (uint32_t)sub_len;
            break;
        }
    }
    size_t total = sizeof(*snap) + sub_len;
    uint8_t *buf = malloc(total);
    if (!buf) { free(snap); return -1; }
    memcpy(buf, snap, sizeof(*snap));
    if (sub_len > 0 && sub_ptr) memcpy(buf + sizeof(*snap), sub_ptr, sub_len);
    int rc = vphone_snap_write_file_0600(path, buf, total);
    free(buf);
    free(snap);
    return rc;
}

int vphone_pci_validate_state_file(const char *path) {
    if (!path || !path[0]) return -1;
    struct stat st;
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) ||
        (size_t)st.st_size < sizeof(pci_bus_snap_t)) {
        return -1;
    }
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) { fclose(f); return -1; }
    bool ok = (fread(snap, 1, sizeof(*snap), f) == sizeof(*snap)) &&
              snap->magic == VPHONE_SNAP_MAGIC &&
              snap->version == VPHONE_SNAP_VERSION &&
              snap->num_slots <= MAX_PCI_SLOTS;
    if (ok) {
        uint64_t expected = (uint64_t)sizeof(*snap);
        for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
            expected += snap->slots[i].balloon_subpage_bytes;
        }
        if ((uint64_t)st.st_size != expected) ok = false;
    }
    fclose(f);
    free(snap);
    return ok ? 0 : -1;
}

int vphone_pci_load_state(vphone_pci_bus_t *bus, const char *path) {
    if (!bus || !path) return -1;
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) { fclose(f); return -1; }
    bool ok = (fread(snap, 1, sizeof(*snap), f) == sizeof(*snap));
    uint8_t *sub_buf = NULL;
    size_t sub_len = 0;
    if (ok) {
        for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
            if (snap->slots[i].balloon_subpage_bytes > 0) {
                sub_len = snap->slots[i].balloon_subpage_bytes;
                sub_buf = malloc(sub_len);
                if (!sub_buf || fread(sub_buf, 1, sub_len, f) != sub_len) ok = false;
                break;
            }
        }
    }
    fclose(f);
    if (!ok || snap->magic != VPHONE_SNAP_MAGIC || snap->version != VPHONE_SNAP_VERSION) {
        free(sub_buf); free(snap);
        return -1;
    }
    for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
        const pci_slot_snap_t *s = &snap->slots[i];
        vphone_pci_dev_t *d = &bus->slots[i];
        if (!s->attached || !d->attached) continue;
        if (s->kind != (uint32_t)d->kind) { free(sub_buf); free(snap); return -1; }
        uint32_t max_vq = (uint32_t)(sizeof(s->vqs) / sizeof(s->vqs[0]));
        for (uint32_t q = 0; q < s->num_queues && q < max_vq; q++) {
            if (s->vqs[q].enable && s->vqs[q].size == 0) { free(sub_buf); free(snap); return -1; }
        }
        pthread_mutex_lock(&d->lock);
        d->bar[0] = s->bar[0];
        d->bar[1] = s->bar[1];
        if (d->bar_size[2]) d->bar[2] = s->bar[2];
        d->device_feature_sel = s->device_feature_sel;
        d->driver_feature_sel = s->driver_feature_sel;
        d->pci_cmd = s->pci_cmd;
        d->msix_ctrl = s->msix_ctrl;
        d->msix_config_vec = s->msix_config_vec;
        d->queue_sel = s->queue_sel;
        d->cache_line_size = s->cache_line_size;
        d->irq_line = s->irq_line;
        d->device_status = s->device_status;
        d->config_generation = s->config_generation;
        d->isr_status = s->isr_status;
        d->msix_pba = s->msix_pba;
        d->driver_features = s->driver_features;
        memcpy(d->msix_table, s->msix_table, sizeof(d->msix_table));
        memcpy(d->vqs, s->vqs, sizeof(d->vqs));
        if (d->kind == DEV_KIND_VSOCK && s->vsock_next_host_port >= 10000U) {
            d->u.vsock.next_host_port = s->vsock_next_host_port;
        } else if (d->kind == DEV_KIND_BALLOON) {
            d->u.balloon.cfg.num_pages = s->balloon_num_pages;
            d->u.balloon.cfg.actual = s->balloon_actual;
            d->u.balloon.auto_mode = (s->balloon_auto != 0U);
            d->u.balloon.inflated_4k_pages = s->balloon_inflated_4k;
            d->u.balloon.reclaimed_16k_pages = s->balloon_reclaimed_16k;
            d->u.balloon.target_dram_bytes = s->balloon_target_dram;
            if (sub_buf && d->u.balloon.subpage_mask && sub_len == (size_t)d->u.balloon.num_16k_pages) {
                memcpy(d->u.balloon.subpage_mask, sub_buf, sub_len);
            }
        } else if (d->kind == DEV_KIND_SND) {
            for (int k = 0; k < 2; k++) {
                d->u.snd.streams[k].channels     = s->snd_streams[k].channels;
                d->u.snd.streams[k].format       = s->snd_streams[k].format;
                d->u.snd.streams[k].rate         = s->snd_streams[k].rate;
                d->u.snd.streams[k].running      = (s->snd_streams[k].running != 0U);
                d->u.snd.streams[k].period_bytes = s->snd_streams[k].period_bytes;
            }
            vphone_pci_int_snd_restore_queues(d);
        }
        pthread_mutex_unlock(&d->lock);
    }
    free(sub_buf);
    free(snap);
    return 0;
}

int vphone_pci_quiesce_workers(vphone_pci_bus_t *bus) {
    if (!bus) return 0;
    atomic_store_explicit(&bus->quiesce_req, true, memory_order_release);
    int expected = 0;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        vphone_pci_dev_t *d = &bus->slots[i];
        if (!d->attached) continue;
        if (d->kind == DEV_KIND_BLK && d->u.blk.thread_running) {
            expected++;
            vphone_pci_int_blk_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_VSOCK && d->u.vsock.thread_running) {
            expected++;
            vphone_pci_int_vsock_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_NET && d->u.net.thread_running) {
            expected++;
            vphone_pci_int_net_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_SND && d->u.snd.cap_thread_running) {
            expected++;
            pthread_mutex_lock(&d->lock);
            pthread_cond_broadcast(&d->u.snd.cap_cv);
            pthread_mutex_unlock(&d->lock);
        } else if (d->kind == DEV_KIND_FS && d->u.fs.state) {
            expected++;
            vphone_pci_int_fs_wakeup_worker(d);
        }
    }
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 1000000000ULL;
    while (atomic_load_explicit(&bus->workers_paused, memory_order_acquire) < expected &&
           clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline) {
        usleep(1000);
    }
    if (atomic_load_explicit(&bus->workers_paused, memory_order_acquire) < expected) {
        vphone_pci_resume_workers(bus);
        return -1;
    }
    return vphone_pci_flush_blk(bus);
}

void vphone_pci_resume_workers(vphone_pci_bus_t *bus) {
    if (!bus) return;
    pthread_mutex_lock(&bus->quiesce_lock);
    atomic_store_explicit(&bus->quiesce_req, false, memory_order_release);
    pthread_cond_broadcast(&bus->quiesce_cv);
    pthread_mutex_unlock(&bus->quiesce_lock);
}

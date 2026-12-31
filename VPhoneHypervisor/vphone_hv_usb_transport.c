#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *usb_gpa_to_host_locked(const vphone_usb_t *usb, uint64_t gpa, uint64_t len) {
    if (usb->guest_ram && len <= usb->dram_size && gpa >= usb->dram_base) {
        uint64_t off = gpa - usb->dram_base;
        if (off <= usb->dram_size - len) return usb->guest_ram + off;
    }
    for (uint32_t i = 0; i < usb->num_mem_regions; i++) {
        const usb_mem_region_t *r = &usb->mem_regions[i];
        if (!r->host_ptr || len > r->size || gpa < r->ipa_base) continue;
        uint64_t off = gpa - r->ipa_base;
        if (off <= r->size - len) return r->host_ptr + off;
    }
    return NULL;
}

/* ---------- VQ 0 (Host -> Guest) Delivery Engine ---------- */

static uint32_t write_evt_to_iovs(const usb_pending_evt_t *ev,
                                  const vphone_usb_iov_t *w, uint32_t nw) {
    const uint8_t *parts[3] = {
        (const uint8_t *)&ev->hdr,
        ev->has_setup ? ev->setup : NULL,
        ev->payload
    };
    uint32_t lens[3] = {
        (uint32_t)sizeof(ev->hdr),
        ev->has_setup ? 8U : 0U,
        ev->payload_len
    };
    uint64_t total = (uint64_t)lens[0] + (uint64_t)lens[1] + (uint64_t)lens[2];
    uint64_t w_cap = 0;
    for (uint32_t i = 0; i < nw; i++) w_cap += (uint64_t)w[i].len;
    if (w_cap < total) return 0;

    uint32_t wi = 0, woff = 0, written = 0;
    for (int p = 0; p < 3; p++) {
        uint32_t rem = lens[p];
        const uint8_t *src = parts[p];
        while (rem > 0 && wi < nw) {
            uint32_t avail = w[wi].len - woff;
            uint32_t n = rem < avail ? rem : avail;
            memcpy(w[wi].base + woff, src, n);
            src += n;
            rem -= n;
            woff += n;
            written += n;
            if (woff == w[wi].len) {
                wi++;
                woff = 0;
            }
        }
    }
    return written;
}

static bool usb_deliver_one_simple_locked(vphone_usb_t *usb, const usb_pending_evt_t *ev) {
    if (usb->simple_vq0_count == 0) return false;
    uint64_t desc_gpa = usb->simple_vq0[usb->simple_vq0_head];

    vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
    uint32_t nw = 0;
    uint64_t cur_gpa = desc_gpa;
    simple_virtio_desc_t *first_desc = NULL;

    for (uint32_t i = 0; i < VPHONE_USB_MAX_IOV; i++) {
        simple_virtio_desc_t *d = (simple_virtio_desc_t *)usb_gpa_to_host_locked(
            usb, cur_gpa, sizeof(simple_virtio_desc_t));
        if (!d) return false;
        if (i == 0) first_desc = d;
        simple_virtio_desc_t snap;
        memcpy(&snap, d, sizeof(snap));
        if ((snap.flags & USB_SIMPLE_DESC_WRITE) && snap.len > 0) {
            uint8_t *ptr = (uint8_t *)usb_gpa_to_host_locked(usb, snap.addr, snap.len);
            if (!ptr) return false;
            w[nw].base = ptr;
            w[nw].len = snap.len;
            nw++;
        }
        if (!(snap.flags & USB_SIMPLE_DESC_NEXT)) break;
        cur_gpa += sizeof(simple_virtio_desc_t);
    }

    uint32_t used = write_evt_to_iovs(ev, w, nw);
    if (used == 0 || !first_desc) return false;

    usb->simple_vq0_head = (usb->simple_vq0_head + 1U) % USB_SIMPLE_VQ_CAP;
    usb->simple_vq0_count--;

    first_desc->len = used;
    atomic_thread_fence(memory_order_release);
    first_desc->flags = USB_SIMPLE_DESC_COMPLETE;
    atomic_fetch_add_explicit(&usb->stat_vq0, 1ULL, memory_order_relaxed);
    return true;
}

static bool usb_evt_slot_stale_locked(const vphone_usb_t *usb, const usb_pending_evt_t *ev) {
    if (ev->hdr.type != VPHONE_USB_EVT_TRANSFER) return false;
    const usb_ep_slot_t *slot = &usb->eps[vphone_usb_int_ep_to_slot(ev->hdr.endpoint)];
    return slot->generation != ev->slot_gen || !slot->in_flight || slot->completed;
}

static void usb_fail_dropped_evt_locked(vphone_usb_t *usb, const usb_pending_evt_t *ev) {
    if (ev->hdr.type != VPHONE_USB_EVT_TRANSFER) return;
    uint32_t slot_idx = vphone_usb_int_ep_to_slot(ev->hdr.endpoint);
    usb_ep_slot_t *slot = &usb->eps[slot_idx];
    if (slot->in_flight && !slot->completed && !slot->pause_pending &&
        slot->active_gen == slot->generation && slot->active_gen == ev->slot_gen) {
        slot->rx_len = 0;
        slot->status = VPHONE_USB_STATUS_IO_ERROR;
        slot->completed = true;
        pthread_cond_broadcast(&slot->done_cv);
    }
}

/*
 * Drain pending Host -> Guest events onto whichever transport is active.
 * MUST be called WITHOUT holding `usb->lock` so PCI vq_ops never invert lock order.
 */
void vphone_usb_int_drain_vq0(vphone_usb_t *usb) {
    pthread_mutex_lock(&usb->vq0_drain_lock);
    for (;;) {
        pthread_mutex_lock(&usb->lock);
        if (usb->disabled || !usb->evt_head) {
            pthread_mutex_unlock(&usb->lock);
            break;
        }

        if (usb->transport == USB_TRANSPORT_SIMPLE) {
            usb_pending_evt_t *ev = usb->evt_head;
            if (!usb_deliver_one_simple_locked(usb, ev)) {
                pthread_mutex_unlock(&usb->lock);
                break;
            }
            usb->evt_head = ev->next;
            if (!usb->evt_head) usb->evt_tail = NULL;
            pthread_mutex_unlock(&usb->lock);
            free(ev->payload);
            free(ev);
            continue;
        }

        if (usb->transport == USB_TRANSPORT_PCI && usb->has_vq_ops) {
            /* Pop event from FIFO before releasing lock; snapshot generation/transport to discard stale requeues */
            usb_pending_evt_t *ev = usb->evt_head;
            usb->evt_head = ev->next;
            if (!usb->evt_head) usb->evt_tail = NULL;
            uint32_t gen = usb->generation;
            usb_transport_t tr = usb->transport;
            vphone_usb_vq_ops_t ops = usb->vq_ops;
            void *vq_ctx = usb->vq_ctx;
            pthread_mutex_unlock(&usb->lock);

            uint16_t head = 0;
            vphone_usb_iov_t r[VPHONE_USB_MAX_IOV];
            vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
            uint32_t nr = VPHONE_USB_MAX_IOV;
            uint32_t nw = VPHONE_USB_MAX_IOV;
            if (!ops.pop_vq(vq_ctx, 0, &head, r, &nr, w, &nw)) {
                /* Requeue at head of FIFO unless reset/disconnect/destroy superseded this event */
                pthread_mutex_lock(&usb->lock);
                bool stale = atomic_load(&usb->stop) || usb->disabled ||
                             usb->transport != tr || usb->generation != gen ||
                             usb_evt_slot_stale_locked(usb, ev);
                if (!stale) {
                    ev->next = usb->evt_head;
                    usb->evt_head = ev;
                    if (!usb->evt_tail) usb->evt_tail = ev;
                } else {
                    usb_fail_dropped_evt_locked(usb, ev);
                }
                pthread_mutex_unlock(&usb->lock);
                if (stale) {
                    free(ev->payload);
                    free(ev);
                }
                break;
            }

            uint32_t used = write_evt_to_iovs(ev, w, nw);
            ops.push_vq(vq_ctx, 0, head, used);
            if (used == 0) {
                uint64_t w_cap = 0;
                for (uint32_t i = 0; i < nw; i++) w_cap += (uint64_t)w[i].len;
                if (w_cap > 0 && ev->short_retries < 4U) {
                    ev->short_retries++;
                    pthread_mutex_lock(&usb->lock);
                    bool stop_or_switched = atomic_load(&usb->stop) || usb->disabled || usb->transport != tr;
                    bool stale = stop_or_switched || usb->generation != gen ||
                                 usb_evt_slot_stale_locked(usb, ev);
                    if (!stale) {
                        ev->next = usb->evt_head;
                        usb->evt_head = ev;
                        if (!usb->evt_tail) usb->evt_tail = ev;
                    } else {
                        usb_fail_dropped_evt_locked(usb, ev);
                    }
                    pthread_mutex_unlock(&usb->lock);
                    if (stale) {
                        free(ev->payload);
                        free(ev);
                        if (stop_or_switched) break;
                    }
                    continue;
                }
                fprintf(stderr,
                        "[USB] WARN: dropping VQ0 event type=%u ep=0x%02x (need %u bytes, guest cap %" PRIu64 ")\n",
                        ev->hdr.type, ev->hdr.endpoint,
                        (unsigned)(sizeof(ev->hdr) + (ev->has_setup ? 8U : 0U) + ev->payload_len),
                        w_cap);
                if (ev->hdr.type == VPHONE_USB_EVT_TRANSFER) {
                    pthread_mutex_lock(&usb->lock);
                    usb_fail_dropped_evt_locked(usb, ev);
                    pthread_mutex_unlock(&usb->lock);
                }
                free(ev->payload);
                free(ev);
                continue;
            }
            atomic_fetch_add_explicit(&usb->stat_vq0, 1ULL, memory_order_relaxed);
            free(ev->payload);
            free(ev);
            continue;
        }

        pthread_mutex_unlock(&usb->lock);
        break;
    }
    pthread_mutex_unlock(&usb->vq0_drain_lock);
}

/* ---------- VQ 1 (Guest -> Host) Response Processing ---------- */

static void usb_handle_vq1_packet(vphone_usb_t *usb, const uint8_t *buf, uint32_t len) {
    if (len < sizeof(usb_vq1_cmd_hdr_t)) return;
    atomic_fetch_add_explicit(&usb->stat_vq1, 1ULL, memory_order_relaxed);

    uint8_t type = buf[0];
    uint8_t ep = buf[1];
    const uint8_t *data = buf + 2;
    uint32_t data_len = len - 2U;

    pthread_mutex_lock(&usb->lock);
    uint32_t slot_idx = vphone_usb_int_ep_to_slot(ep);
    usb_ep_slot_t *slot = &usb->eps[slot_idx];

    switch (type) {
    case VPHONE_USB_CMD_RESPONSE:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            if (slot->rx_buf && data_len > 0) {
                uint32_t copy_n = data_len < slot->rx_cap ? data_len : slot->rx_cap;
                memcpy(slot->rx_buf, data, copy_n);
                slot->rx_len = copy_n;
            } else {
                slot->rx_len = data_len;
            }
            slot->status = VPHONE_USB_STATUS_OK;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_STALL:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            slot->rx_len = 0;
            slot->status = VPHONE_USB_STATUS_PIPE_STALL;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_ABORT:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            slot->rx_len = 0;
            slot->status = VPHONE_USB_STATUS_IO_ERROR;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_RESET_COMPLETE:
        for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) { /* a reset ends every transfer */
            if (!usb->eps[i].pause_pending) continue;
            usb->eps[i].pause_pending = false;
            pthread_cond_broadcast(&usb->eps[i].done_cv);
        }
        if (usb->reset_in_flight && !usb->reset_completed) {
            usb->reset_completed = true;
            pthread_cond_broadcast(&usb->reset_cv);
        }
        break;
    case VPHONE_USB_CMD_PAUSE_COMPLETE:
        if (slot->pause_pending) {
            slot->pause_pending = false;
            slot->paused = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    default:
        break;
    }
    pthread_mutex_unlock(&usb->lock);
}

/* ---------- SimpleVirtioDevice MMIO (0x30100000) ---------- */

uint64_t vphone_usb_mmio_read(vphone_usb_t *usb, uint64_t off, uint32_t size) {
    if (!usb) return 0ULL;
    (void)size;
    uint64_t val = 0ULL;
    pthread_mutex_lock(&usb->lock);
    switch (off) {
    case 0x000:
        val = 1ULL; /* SimpleVirtioDevice version */
        break;
    case 0x004:
        val = VPHONE_USB_PCI_DEVICE_ID; /* 0x1a01 */
        break;
    case 0x008:
        val = 0x420ULL; /* device config offset */
        break;
    case 0x010:
        /* Queue idle status for simple_qsel (1 = idle, 0 = busy) */
        if (usb->simple_qsel == 0U) {
            val = (usb->simple_vq0_count == 0U) ? 1ULL : 0ULL;
        } else {
            val = 1ULL;
        }
        break;
    case 0x014:
        val = VPHONE_USB_NUM_QUEUES; /* 2 */
        break;
    case 0x400:
        val = usb->simple_enable;
        break;
    case 0x404:
        val = usb->simple_status;
        break;
    case 0x410:
        val = usb->simple_qsel;
        break;
    case 0x420:
        val = usb->disabled;
        break;
    default:
        val = 0ULL;
        break;
    }
    pthread_mutex_unlock(&usb->lock);
    return val;
}

static void usb_handle_simple_vq1_submit(vphone_usb_t *usb, uint64_t desc_gpa) {
    uint8_t stack_buf[4096];
    uint8_t *heap_buf = NULL;
    uint8_t *buf = stack_buf;
    uint32_t total = 0;

    pthread_mutex_lock(&usb->lock);
    simple_virtio_desc_t snap[VPHONE_USB_MAX_IOV];
    uint32_t n_desc = 0;
    simple_virtio_desc_t *first_desc = NULL;
    uint64_t cur_gpa = desc_gpa;

    /* First pass: snapshot descriptor chain and measure total readable length */
    for (uint32_t i = 0; i < VPHONE_USB_MAX_IOV; i++) {
        simple_virtio_desc_t *d = (simple_virtio_desc_t *)usb_gpa_to_host_locked(
            usb, cur_gpa, sizeof(simple_virtio_desc_t));
        if (!d) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        if (i == 0) first_desc = d;
        simple_virtio_desc_t s;
        memcpy(&s, d, sizeof(s));
        snap[n_desc++] = s;
        if (!(s.flags & USB_SIMPLE_DESC_WRITE) && s.len > 0) {
            if (s.len > VPHONE_USB_RPC_MAX_BODY || total > VPHONE_USB_RPC_MAX_BODY - s.len) {
                pthread_mutex_unlock(&usb->lock);
                return;
            }
            total += s.len;
        }
        if (!(s.flags & USB_SIMPLE_DESC_NEXT)) break;
        cur_gpa += sizeof(simple_virtio_desc_t);
    }

    if (total > sizeof(stack_buf)) {
        heap_buf = (uint8_t *)malloc(total);
        if (!heap_buf) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        buf = heap_buf;
    }

    /* Second pass: copy payload using snapshotted descriptors only */
    uint32_t copied = 0;
    for (uint32_t i = 0; i < n_desc; i++) {
        const simple_virtio_desc_t *s = &snap[i];
        if (!(s->flags & USB_SIMPLE_DESC_WRITE) && s->len > 0) {
            const uint8_t *src = (const uint8_t *)usb_gpa_to_host_locked(usb, s->addr, s->len);
            if (src && s->len <= total - copied) {
                memcpy(buf + copied, src, s->len);
                copied += s->len;
            }
        }
    }

    if (first_desc) {
        first_desc->len = 0;
        atomic_thread_fence(memory_order_release);
        first_desc->flags = USB_SIMPLE_DESC_COMPLETE;
    }
    pthread_mutex_unlock(&usb->lock);

    if (copied >= sizeof(usb_vq1_cmd_hdr_t)) {
        usb_handle_vq1_packet(usb, buf, copied);
    }
    free(heap_buf);
}

void vphone_usb_mmio_write(vphone_usb_t *usb, uint64_t off, uint32_t size, uint64_t val) {
    if (!usb) return;
    (void)size;

    switch (off) {
    case 0x400: {
        pthread_mutex_lock(&usb->lock);
        uint32_t nv = (uint32_t)val;
        usb->simple_enable = nv;
        if (nv == 0U) {
            vphone_usb_int_disconnect_locked(usb);
        } else {
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_SIMPLE;
            if (usb->simple_status != 0U) {
                usb->guest_present = true;
            }
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x404: {
        pthread_mutex_lock(&usb->lock);
        uint32_t nv = (uint32_t)val;
        usb->simple_status = nv;
        if (nv == 0U) {
            /* OpenAVB writes +0x404 = 0, +0x400 = 0 before jumping to iBSS. */
            vphone_usb_int_disconnect_locked(usb);
        } else if (usb->simple_enable != 0U) {
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_SIMPLE;
            usb->guest_present = true;
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x408: {
        pthread_mutex_lock(&usb->lock);
        uint32_t qsel = usb->simple_qsel;
        bool active = (usb->simple_enable != 0U) && (usb->simple_status != 0U) && !usb->disabled;
        if (!active) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        usb->transport = USB_TRANSPORT_SIMPLE;
        usb->guest_present = true;
        if (qsel == 0U) {
            if (usb->simple_vq0_count < USB_SIMPLE_VQ_CAP) {
                usb->simple_vq0[usb->simple_vq0_tail] = val;
                usb->simple_vq0_tail = (usb->simple_vq0_tail + 1U) % USB_SIMPLE_VQ_CAP;
                usb->simple_vq0_count++;
            }
            pthread_mutex_unlock(&usb->lock);
            vphone_usb_int_drain_vq0(usb);
        } else if (qsel == 1U) {
            pthread_mutex_unlock(&usb->lock);
            usb_handle_simple_vq1_submit(usb, val);
        } else {
            pthread_mutex_unlock(&usb->lock);
        }
        break;
    }
    case 0x410: {
        pthread_mutex_lock(&usb->lock);
        if (val < VPHONE_USB_NUM_QUEUES) {
            usb->simple_qsel = (uint32_t)val;
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x420: {
        pthread_mutex_lock(&usb->lock);
        if ((val & 0xffU) != 0U) {
            usb->disabled = 1U;
            vphone_usb_int_disconnect_locked(usb);
        } else {
            usb->disabled = 0U;
            if (usb->simple_enable != 0U && usb->simple_status != 0U) {
                usb->transport = USB_TRANSPORT_SIMPLE;
                usb->guest_present = true;
            }
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    default:
        break;
    }
}

/* ---------- VirtIO-PCI Device Config & Queue Notify ---------- */

uint32_t vphone_usb_pci_cfg_read(vphone_usb_t *usb, uint32_t off, uint32_t size) {
    if (!usb || off >= 4U) return 0U;
    pthread_mutex_lock(&usb->lock);
    uint32_t d = usb->disabled;
    pthread_mutex_unlock(&usb->lock);
    uint32_t shifted = d >> (off * 8U);
    if (size == 1U) return shifted & 0xffU;
    if (size == 2U) return shifted & 0xffffU;
    return shifted;
}

void vphone_usb_pci_cfg_write(vphone_usb_t *usb, uint32_t off, uint32_t size, uint32_t val) {
    if (!usb || off != 0U || size == 0U) return;
    bool drain = false;
    pthread_mutex_lock(&usb->lock);
    if ((val & 0xffU) != 0U) {
        usb->disabled = 1U;
        vphone_usb_int_disconnect_locked(usb);
    } else {
        usb->disabled = 0U;
        if (usb->transport == USB_TRANSPORT_PCI && usb->has_vq_ops) {
            usb->guest_present = true;
            drain = true;
        }
        if (usb->guest_present) {
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    pthread_mutex_unlock(&usb->lock);
    if (drain) {
        vphone_usb_int_drain_vq0(usb);
    }
}

void vphone_usb_pci_status_change(vphone_usb_t *usb, uint8_t status) {
    if (!usb) return;
    bool driver_ok = false;
    pthread_mutex_lock(&usb->lock);
    if ((status & 0x04U) != 0U && usb->has_vq_ops) {
        if (usb->transport != USB_TRANSPORT_PCI) {
            /* Clean handoff from SimpleVirtioDevice (OpenAVB/iBSS/iBEC) to PCI Restore OS. */
            vphone_usb_int_disconnect_locked(usb);
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_PCI;
        }
        if (!usb->disabled) {
            usb->guest_present = true;
            driver_ok = true;
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    pthread_mutex_unlock(&usb->lock);
    if (driver_ok) {
        vphone_usb_int_drain_vq0(usb);
    }
}

void vphone_usb_restore_attach(vphone_usb_t *usb, uint8_t status, bool disabled) {
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    if ((status & 0x04U) != 0U && usb->has_vq_ops) {
        usb->transport = USB_TRANSPORT_PCI;
        usb->disabled = disabled ? 1U : 0U;
        if (!disabled) {
            usb->guest_present = true;
            usb->restore_reset = USB_RESTORE_RESET_PENDING;
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_vq_notify(vphone_usb_t *usb, uint16_t qidx) {
    if (!usb) return;

    pthread_mutex_lock(&usb->lock);
    bool has_ops = usb->has_vq_ops;
    vphone_usb_vq_ops_t ops = usb->vq_ops;
    void *vq_ctx = usb->vq_ctx;
    if (has_ops && !usb->disabled) {
        bool was_present = usb->guest_present;
        usb->transport = USB_TRANSPORT_PCI;
        usb->guest_present = true;
        if (!was_present || !usb->connected) {
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    bool disabled = usb->disabled != 0U;
    pthread_mutex_unlock(&usb->lock);

    if (!has_ops || disabled) return;

    if (qidx == 0U) {
        vphone_usb_int_drain_vq0(usb);
        return;
    }

    if (qidx == 1U) {
        pthread_mutex_lock(&usb->vq1_drain_lock);
        for (;;) {
            uint16_t head = 0;
            vphone_usb_iov_t r[VPHONE_USB_MAX_IOV];
            vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
            uint32_t nr = VPHONE_USB_MAX_IOV;
            uint32_t nw = VPHONE_USB_MAX_IOV;
            if (!ops.pop_vq(vq_ctx, 1, &head, r, &nr, w, &nw)) break;

            uint32_t total = 0;
            for (uint32_t i = 0; i < nr; i++) {
                if (r[i].len > VPHONE_USB_RPC_MAX_BODY ||
                    total > VPHONE_USB_RPC_MAX_BODY - r[i].len) {
                    total = 0;
                    break;
                }
                total += r[i].len;
            }

            uint8_t stack_buf[4096];
            uint8_t *heap_buf = NULL;
            uint8_t *buf = stack_buf;
            if (total > sizeof(stack_buf)) {
                heap_buf = (uint8_t *)malloc(total);
                if (!heap_buf) {
                    ops.push_vq(vq_ctx, 1, head, 0);
                    continue;
                }
                buf = heap_buf;
            }

            uint32_t off = 0;
            for (uint32_t i = 0; i < nr; i++) {
                if (r[i].base && r[i].len > 0 && r[i].len <= total - off) {
                    memcpy(buf + off, r[i].base, r[i].len);
                    off += r[i].len;
                }
            }
            ops.push_vq(vq_ctx, 1, head, 0);

            if (off >= sizeof(usb_vq1_cmd_hdr_t)) {
                usb_handle_vq1_packet(usb, buf, off);
            }
            free(heap_buf);
        }
        pthread_mutex_unlock(&usb->vq1_drain_lock);
    }
}

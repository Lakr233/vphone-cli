#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool usb_enqueue_evt_locked(vphone_usb_t *usb,
                                   uint8_t type, uint8_t ep, uint32_t hdr_len,
                                   const uint8_t *setup8,
                                   const uint8_t *payload, uint32_t payload_len) {
    usb_pending_evt_t *ev = vphone_usb_int_evt_alloc_locked(usb);
    if (!ev) return false;
    ev->hdr.length = hdr_len;
    ev->hdr.endpoint = ep;
    ev->hdr.type = type;
    if (type == VPHONE_USB_EVT_TRANSFER) {
        ev->slot_gen = usb->eps[vphone_usb_int_ep_to_slot(ep)].active_gen;
    }
    if (setup8) {
        ev->has_setup = true;
        memcpy(ev->setup, setup8, 8);
    }
    if (payload && payload_len > 0) {
        if (payload_len <= sizeof(ev->inline_buf)) {
            ev->payload = ev->inline_buf;
        } else {
            ev->payload = (uint8_t *)malloc(payload_len);
            if (!ev->payload) {
                vphone_usb_int_evt_free_locked(usb, ev);
                return false;
            }
        }
        memcpy(ev->payload, payload, payload_len);
        ev->payload_len = payload_len;
    }
    if (usb->evt_tail) {
        usb->evt_tail->next = ev;
        usb->evt_tail = ev;
    } else {
        usb->evt_head = usb->evt_tail = ev;
    }
    return true;
}

static void usb_remove_queued_transfer_locked(vphone_usb_t *usb, uint8_t ep, uint32_t slot_gen) {
    usb_pending_evt_t *prev = NULL;
    usb_pending_evt_t *cur = usb->evt_head;
    while (cur) {
        usb_pending_evt_t *next = cur->next;
        if (cur->hdr.type == VPHONE_USB_EVT_TRANSFER &&
            cur->hdr.endpoint == ep &&
            cur->slot_gen == slot_gen) {
            if (prev) {
                prev->next = next;
            } else {
                usb->evt_head = next;
            }
            if (usb->evt_tail == cur) {
                usb->evt_tail = prev;
            }
            vphone_usb_int_evt_free_locked(usb, cur);
        } else {
            prev = cur;
        }
        cur = next;
    }
}

/* ---------- Core USB Transactions (Host -> Guest -> Host) ---------- */

/* For a USB/IP client, time stands still while the guest is paused. */
static bool time_is_up_locked(const vphone_usb_t *usb, bool for_export, uint32_t timeout_ms, uint64_t *deadline_ns) {
    if (!for_export) return true;
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t later_ns = (usb->guest_paused ? now_ns : usb->guest_resumed_ns) + (uint64_t)timeout_ms * 1000000ULL;
    if (later_ns <= now_ns) return true;
    *deadline_ns = later_ns;
    return false;
}

/*
 * PAUSE_ENDPOINT is queued: gives the guest a moment to let go of the transfer. Its answers do
 * not say which transfer they are for. So while a USB/IP client has the device, an endpoint the
 * guest has not let go of stays out of use until PAUSE_COMPLETE, a bus reset or a disconnect.
 */
static void wait_for_pause(vphone_usb_t *usb, usb_ep_slot_t *slot, bool for_export) {
    vphone_usb_int_drain_vq0(usb);
    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(200);
    pthread_mutex_lock(&usb->lock);
    while (slot->pause_pending && usb->guest_present && !usb->disabled && !atomic_load(&usb->stop)) {
        if (vphone_usb_int_cond_timedwait_until(&slot->done_cv, &usb->lock, deadline_ns) != 0) break;
    }
    if (!for_export) slot->pause_pending = false;
    slot->in_flight = false;
    pthread_mutex_unlock(&usb->lock);
}

static int32_t control_transfer(vphone_usb_t *usb, bool for_export,
                                uint8_t bm_request_type, uint8_t b_request,
                                uint16_t w_value, uint16_t w_index,
                                uint8_t *data, uint16_t w_length,
                                uint32_t timeout_ms, uint32_t *out_transferred) {
    if (out_transferred) *out_transferred = 0;
    if (timeout_ms == 0) timeout_ms = USB_DEFAULT_TIMEOUT_MS;
    bool is_in = (bm_request_type & 0x80U) != 0U;

    usb_setup_pkt_t setup;
    setup.bm_request_type = bm_request_type;
    setup.b_request = b_request;
    setup.w_value = w_value;
    setup.w_index = w_index;
    setup.w_length = w_length;

    pthread_mutex_lock(&usb->xfer_lock);
    pthread_mutex_lock(&usb->lock);

    usb_ep_slot_t *slot = &usb->eps[0];
    uint64_t free_deadline_ns = vphone_usb_int_monotonic_deadline_ns(timeout_ms);
    while (for_export && slot->pause_pending && !atomic_load(&usb->stop)) {
        if (vphone_usb_int_cond_timedwait_until(&slot->done_cv, &usb->lock, free_deadline_ns) != 0 &&
            time_is_up_locked(usb, for_export, timeout_ms, &free_deadline_ns)) {
            pthread_mutex_unlock(&usb->lock);
            pthread_mutex_unlock(&usb->xfer_lock);
            return VPHONE_USB_STATUS_TIMEOUT;
        }
    }
    if (!usb->guest_present || usb->disabled || usb->exported != for_export || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    slot->generation++;
    slot->active_gen = slot->generation;
    slot->in_flight = true;
    slot->completed = false;
    slot->paused = false;
    slot->pause_pending = false;
    slot->status = VPHONE_USB_STATUS_IO_ERROR;
    slot->rx_buf = is_in ? data : NULL;
    slot->rx_cap = is_in ? w_length : 0U;
    slot->rx_len = 0U;

    uint32_t hdr_len = is_in ? 8U : (8U + (uint32_t)w_length);
    const uint8_t *out_payload = (!is_in && w_length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && w_length > 0) ? (uint32_t)w_length : 0U;

    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_TRANSFER, 0U, hdr_len,
                                (const uint8_t *)&setup, out_payload, out_len)) {
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    vphone_usb_int_drain_vq0(usb);

    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(timeout_ms);

    pthread_mutex_lock(&usb->lock);
    while (!slot->completed && !atomic_load(&usb->stop)) {
        int wait_rc = vphone_usb_int_cond_timedwait_until(&slot->done_cv, &usb->lock, deadline_ns);
        if (wait_rc != 0 && time_is_up_locked(usb, for_export, timeout_ms, &deadline_ns)) break;
    }

    int32_t st;
    uint32_t xferred = 0;
    bool need_pause = false;
    if (slot->completed) {
        st = slot->status;
        xferred = (st == VPHONE_USB_STATUS_OK) ? (is_in ? slot->rx_len : (uint32_t)w_length) : 0U;
    } else if (atomic_load(&usb->stop)) {
        st = VPHONE_USB_STATUS_NO_DEVICE;
    } else {
        st = VPHONE_USB_STATUS_TIMEOUT;
        usb_remove_queued_transfer_locked(usb, 0U, slot->active_gen);
        slot->generation++;
        slot->pause_pending = true;
        slot->paused = false;
        if (usb->guest_present && !usb->disabled) {
            need_pause = usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_PAUSE_ENDPOINT,
                                                0U, 0U, NULL, NULL, 0U);
        }
    }
    slot->rx_buf = NULL;
    slot->rx_cap = 0;
    if (!need_pause) {
        slot->pause_pending = false;
        slot->in_flight = false;
    }
    pthread_mutex_unlock(&usb->lock);

    if (need_pause) wait_for_pause(usb, slot, for_export);
    pthread_mutex_unlock(&usb->xfer_lock);

    atomic_fetch_add_explicit(&usb->stat_ctrl, 1ULL, memory_order_relaxed);
    if (out_transferred) *out_transferred = xferred;
    return st;
}

static int32_t bulk_transfer(vphone_usb_t *usb, bool for_export,
                             uint8_t endpoint, uint8_t *data,
                             uint32_t length, uint32_t timeout_ms,
                             uint32_t *out_transferred) {
    if (out_transferred) *out_transferred = 0;
    if (timeout_ms == 0) timeout_ms = USB_DEFAULT_TIMEOUT_MS;
    if ((endpoint & 0x0fU) == 0U) return VPHONE_USB_STATUS_INVALID;
    bool is_in = (endpoint & 0x80U) != 0U;

    pthread_mutex_lock(&usb->lock);
    if (!usb->guest_present || usb->disabled || usb->exported != for_export || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    uint32_t slot_idx = vphone_usb_int_ep_to_slot(endpoint);
    usb_ep_slot_t *slot = &usb->eps[slot_idx];
    if (slot->in_flight || slot->pause_pending) {
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    slot->generation++;
    slot->active_gen = slot->generation;
    slot->in_flight = true;
    slot->completed = false;
    slot->paused = false;
    slot->pause_pending = false;
    slot->cancelled = false;
    slot->status = VPHONE_USB_STATUS_IO_ERROR;
    slot->rx_buf = is_in ? data : NULL;
    slot->rx_cap = is_in ? length : 0U;
    slot->rx_len = 0U;

    const uint8_t *out_payload = (!is_in && length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && length > 0) ? length : 0U;

    /*
     * Recovered wire rule (VirtualMachine.xpc 0x100272710 / 0x100272534):
     *   - Bulk IN  (ep & 0x80): hdr.length = requested_read_len, 0 payload bytes
     *   - Bulk OUT (!(ep & 0x80)): hdr.length = length, followed by `length` bytes
     */
    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_TRANSFER, endpoint, length,
                                NULL, out_payload, out_len)) {
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    vphone_usb_int_drain_vq0(usb);

    bool infinite_wait = (timeout_ms == UINT32_MAX);
    uint64_t deadline_ns = infinite_wait ? 0ULL : vphone_usb_int_monotonic_deadline_ns(timeout_ms);

    pthread_mutex_lock(&usb->lock);
    while (!slot->completed && !slot->cancelled && !atomic_load(&usb->stop)) {
        if (infinite_wait) {
            if (pthread_cond_wait(&slot->done_cv, &usb->lock) != 0) break;
        } else {
            int wait_rc = vphone_usb_int_cond_timedwait_until(&slot->done_cv, &usb->lock, deadline_ns);
            if (wait_rc != 0) break;
        }
    }

    int32_t st;
    uint32_t xferred = 0;
    bool need_pause = false;
    if (slot->completed) {
        st = slot->status;
        xferred = (st == VPHONE_USB_STATUS_OK) ? (is_in ? slot->rx_len : length) : 0U;
    } else if (atomic_load(&usb->stop)) {
        st = VPHONE_USB_STATUS_NO_DEVICE;
    } else {
        st = VPHONE_USB_STATUS_TIMEOUT;
        usb_remove_queued_transfer_locked(usb, endpoint, slot->active_gen);
        slot->generation++;
        slot->pause_pending = true;
        slot->paused = false;
        if (usb->guest_present && !usb->disabled) {
            need_pause = usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_PAUSE_ENDPOINT,
                                                endpoint, 0U, NULL, NULL, 0U);
        }
    }
    bool timed_out = st == VPHONE_USB_STATUS_TIMEOUT && !slot->cancelled;
    slot->rx_buf = NULL;
    slot->rx_cap = 0;
    if (!need_pause) {
        slot->pause_pending = false;
        slot->in_flight = false;
    }
    pthread_mutex_unlock(&usb->lock);

    if (timed_out) {
        fprintf(stderr, "[USB] WARN: bulk ep=0x%02x len=%u timed out after %ums\n",
                (unsigned)endpoint, length, timeout_ms);
    }

    if (need_pause) wait_for_pause(usb, slot, for_export);

    atomic_fetch_add_explicit(&usb->stat_bulk, 1ULL, memory_order_relaxed);
    if (out_transferred) *out_transferred = xferred;
    return st;
}

static int32_t bus_reset(vphone_usb_t *usb, bool for_export, uint32_t timeout_ms) {
    if (timeout_ms == 0) timeout_ms = 2000;

    pthread_mutex_lock(&usb->xfer_lock);
    pthread_mutex_lock(&usb->lock);

    if (!usb->guest_present || usb->disabled || usb->exported != for_export || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    usb->reset_in_flight = true;
    usb->reset_completed = false;

    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_RESET, 0U, 0U, NULL, NULL, 0U)) {
        usb->reset_in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    vphone_usb_int_drain_vq0(usb);

    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(timeout_ms);

    pthread_mutex_lock(&usb->lock);
    while (!usb->reset_completed && !atomic_load(&usb->stop)) {
        int wait_rc = vphone_usb_int_cond_timedwait_until(&usb->reset_cv, &usb->lock, deadline_ns);
        if (wait_rc != 0 && time_is_up_locked(usb, for_export, timeout_ms, &deadline_ns)) break;
    }
    bool done = usb->reset_completed;
    usb->reset_in_flight = false;
    usb->enumerated = false;
    usb->generation++;
    pthread_mutex_unlock(&usb->lock);
    pthread_mutex_unlock(&usb->xfer_lock);

    atomic_fetch_add_explicit(&usb->stat_resets, 1ULL, memory_order_relaxed);
    return done ? VPHONE_USB_STATUS_OK : VPHONE_USB_STATUS_TIMEOUT;
}

int32_t vphone_usb_int_do_control_transfer(vphone_usb_t *usb,
                                           uint8_t bm_request_type, uint8_t b_request,
                                           uint16_t w_value, uint16_t w_index,
                                           uint8_t *data, uint16_t w_length,
                                           uint32_t timeout_ms, uint32_t *out_transferred) {
    return control_transfer(usb, false, bm_request_type, b_request, w_value, w_index,
                            data, w_length, timeout_ms, out_transferred);
}

int32_t vphone_usb_int_do_bulk_transfer(vphone_usb_t *usb,
                                        uint8_t endpoint, uint8_t *data,
                                        uint32_t length, uint32_t timeout_ms,
                                        uint32_t *out_transferred) {
    return bulk_transfer(usb, false, endpoint, data, length, timeout_ms, out_transferred);
}

int32_t vphone_usb_int_do_bus_reset(vphone_usb_t *usb, uint32_t timeout_ms) {
    return bus_reset(usb, false, timeout_ms);
}

/* ---------- The USB/IP Client's Transfers ---------- */

int32_t vphone_usb_int_export_control_transfer(vphone_usb_t *usb, const uint8_t setup[8], uint8_t *data,
                                               uint32_t timeout_ms, uint32_t *out_transferred) {
    usb_setup_pkt_t pkt;
    memcpy(&pkt, setup, sizeof(pkt));
    return control_transfer(usb, true, pkt.bm_request_type, pkt.b_request, pkt.w_value, pkt.w_index,
                            data, pkt.w_length, timeout_ms, out_transferred);
}

int32_t vphone_usb_int_export_bulk_transfer(vphone_usb_t *usb, uint8_t endpoint, uint8_t *data,
                                            uint32_t length, uint32_t *out_transferred) {
    return bulk_transfer(usb, true, endpoint, data, length, UINT32_MAX, out_transferred);
}

int32_t vphone_usb_int_export_bus_reset(vphone_usb_t *usb, uint32_t timeout_ms) {
    return bus_reset(usb, true, timeout_ms);
}

void vphone_usb_int_cancel_bulk_transfers_locked(vphone_usb_t *usb, bool writes_too) {
    for (uint32_t i = writes_too ? 1U : 17U; i < USB_MAX_EP_SLOTS; i++) {
        usb_ep_slot_t *slot = &usb->eps[i];
        if (i == 16U || !slot->in_flight || slot->completed || slot->pause_pending) continue;
        slot->cancelled = true;
        pthread_cond_broadcast(&slot->done_cv);
    }
}

bool vphone_usb_int_bulk_idle_locked(const vphone_usb_t *usb) {
    for (uint32_t i = 1; i < USB_MAX_EP_SLOTS; i++) {
        if (i != 16U && usb->eps[i].in_flight) return false;
    }
    return true;
}

/* ---------- USB Descriptor Enumeration ---------- */

static void parse_ecid_from_serial(const char *serial, uint64_t *out_ecid) {
    if (!serial || !out_ecid) return;
    const char *p = strstr(serial, "ECID:");
    if (!p) return;
    uint64_t val = 0;
    if (sscanf(p + 5, "%" SCNx64, &val) == 1 && val != 0) {
        *out_ecid = val;
    }
}

static bool usb_read_string_ascii(vphone_usb_t *usb, uint8_t idx, uint16_t langid,
                                  char *out, size_t out_sz) {
    if (!out || out_sz == 0) return false;
    out[0] = '\0';
    if (idx == 0) return false;

    uint8_t buf[256];
    memset(buf, 0, sizeof(buf));
    uint32_t got = 0;
    int32_t st = vphone_usb_int_do_control_transfer(usb, 0x80, 0x06,
                                                    (uint16_t)((0x03U << 8) | idx), langid,
                                                    buf, (uint16_t)(sizeof(buf) - 1U), 2000, &got);
    if (st != VPHONE_USB_STATUS_OK || got < 2U || buf[1] != 0x03U) return false;
    uint32_t dlen = buf[0] < got ? buf[0] : got;
    size_t pos = 0;
    for (uint32_t i = 2; i + 1U < dlen && pos + 1U < out_sz; i += 2U) {
        out[pos++] = buf[i + 1U] ? '?' : (char)buf[i];
    }
    out[pos] = '\0';
    return true;
}

static void usb_parse_config_for_mux(vphone_usb_t *usb, const uint8_t *cfg, uint32_t len) {
    if (!cfg || len < 9U || cfg[1] != 0x02U) return;
    uint8_t cfg_val = cfg[5];
    bool in_mux_intf = false;
    uint8_t ep_in = 0, ep_out = 0;

    uint32_t off = 0;
    while (off + 2U <= len) {
        uint8_t blen = cfg[off];
        uint8_t btype = cfg[off + 1U];
        if (blen < 2U || off + blen > len) break;
        if (btype == 0x04U && blen >= 9U) {
            /* Interface descriptor: AppleUSBDeviceMux is 0xff / 0xfe / 0x02 */
            uint8_t cls = cfg[off + 5U];
            uint8_t sub = cfg[off + 6U];
            uint8_t proto = cfg[off + 7U];
            in_mux_intf = (cls == 0xffU && sub == 0xfeU && proto == 0x02U);
            if (in_mux_intf) {
                ep_in = 0;
                ep_out = 0;
            }
        } else if (btype == 0x05U && blen >= 7U && in_mux_intf) {
            uint8_t addr = cfg[off + 2U];
            uint8_t attr = cfg[off + 3U] & 0x03U;
            if (attr == 0x02U) { /* Bulk endpoint */
                if (addr & 0x80U) ep_in = addr;
                else ep_out = addr;
            }
        }
        off += blen;
    }

    if (ep_in != 0 && ep_out != 0) {
        pthread_mutex_lock(&usb->lock);
        usb->mux_config_val = cfg_val;
        usb->mux_ep_in = ep_in;
        usb->mux_ep_out = ep_out;
        pthread_mutex_unlock(&usb->lock);
    }
}

bool vphone_usb_int_ensure_enumerated(vphone_usb_t *usb) {
    pthread_mutex_lock(&usb->lock);
    bool present = usb->guest_present && !usb->disabled;
    bool already = usb->enumerated && usb->connected;
    usb_restore_reset_t restore_reset = usb->restore_reset;
    if (present && restore_reset == USB_RESTORE_RESET_PENDING) {
        usb->restore_reset = USB_RESTORE_RESET_RUNNING;
    }
    pthread_mutex_unlock(&usb->lock);

    if (!present) return false;
    if (already) return true;
    if (restore_reset == USB_RESTORE_RESET_RUNNING) return false; /* Another thread is resetting the bus */
    if (restore_reset == USB_RESTORE_RESET_PENDING) {
        bool reset_ok = vphone_usb_int_do_bus_reset(usb, 2000) == VPHONE_USB_STATUS_OK;
        pthread_mutex_lock(&usb->lock);
        if (usb->restore_reset == USB_RESTORE_RESET_RUNNING) {
            usb->restore_reset = reset_ok ? USB_RESTORE_RESET_NONE : USB_RESTORE_RESET_PENDING;
        }
        pthread_mutex_unlock(&usb->lock);
        /* Never enumerate without it: AppleVirtIOUSBDeviceController panics ("not implemented")
         * on a transfer for an endpoint that still has one from before the snapshot. */
        if (!reset_ok) return false;
        fprintf(stderr, "[USB] guest acknowledged the bus reset it still owed\n");
    }

    uint8_t dev_desc[18];
    memset(dev_desc, 0, sizeof(dev_desc));
    uint32_t got = 0;
    int32_t st = vphone_usb_int_do_control_transfer(usb, 0x80, 0x06, 0x0100, 0,
                                                    dev_desc, sizeof(dev_desc), 2000, &got);
    if (st != VPHONE_USB_STATUS_OK || got < 18U || dev_desc[1] != 0x01U) {
        return false;
    }

    uint16_t vid = (uint16_t)dev_desc[8] | ((uint16_t)dev_desc[9] << 8);
    uint16_t pid = (uint16_t)dev_desc[10] | ((uint16_t)dev_desc[11] << 8);
    uint16_t bcd = (uint16_t)dev_desc[12] | ((uint16_t)dev_desc[13] << 8);
    uint8_t i_prod = dev_desc[15];
    uint8_t i_ser = dev_desc[16];
    uint8_t num_cfgs = dev_desc[17];

    uint16_t langid = 0x0409U;
    uint8_t lang_buf[16];
    memset(lang_buf, 0, sizeof(lang_buf));
    if (vphone_usb_int_do_control_transfer(usb, 0x80, 0x06, 0x0300, 0,
                                           lang_buf, sizeof(lang_buf), 1000, &got) == VPHONE_USB_STATUS_OK &&
        got >= 4U && lang_buf[0] >= 4U && lang_buf[1] == 0x03U) {
        langid = (uint16_t)lang_buf[2] | ((uint16_t)lang_buf[3] << 8);
    }

    char serial[256];
    char product[128];
    serial[0] = '\0';
    product[0] = '\0';
    if (i_ser != 0) (void)usb_read_string_ascii(usb, i_ser, langid, serial, sizeof(serial));
    if (i_prod != 0) (void)usb_read_string_ascii(usb, i_prod, langid, product, sizeof(product));

    uint64_t parsed_ecid = usb->fallback_ecid;
    parse_ecid_from_serial(serial, &parsed_ecid);

    /* Inspect configuration descriptors if normal/mux mode to locate AppleUSBDeviceMux pipes */
    if (!vphone_usb_int_is_boot_mode_pid(pid) && num_cfgs > 0) {
        for (uint8_t ci = 0; ci < num_cfgs && ci < 8U; ci++) {
            uint8_t cfg_buf[USB_MAX_ENUM_DESC];
            memset(cfg_buf, 0, sizeof(cfg_buf));
            if (vphone_usb_int_do_control_transfer(usb, 0x80, 0x06, (uint16_t)(0x0200U | ci), 0,
                                                   cfg_buf, sizeof(cfg_buf), 1000, &got) == VPHONE_USB_STATUS_OK &&
                got >= 9U) {
                usb_parse_config_for_mux(usb, cfg_buf, got);
            }
        }
    }

    pthread_mutex_lock(&usb->lock);
    if (usb->guest_present && !usb->disabled) {
        bool was_connected = usb->connected;
        usb->vid = vid;
        usb->pid = pid;
        usb->bcd_device = bcd;
        usb->ecid = parsed_ecid;
        snprintf(usb->serial_string, sizeof(usb->serial_string), "%s", serial);
        snprintf(usb->product_string, sizeof(usb->product_string), "%s", product);
        usb->enumerated = true;
        usb->connected = true;
        usb->generation++;
        if (!was_connected) {
            vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    bool ok = usb->connected;
    pthread_mutex_unlock(&usb->lock);
    return ok;
}

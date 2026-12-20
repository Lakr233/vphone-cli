#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <stdio.h>
#include <string.h>

/* ---- VirtIO-input Backend (Touch & Keyboard) ---- */
static void input_refresh_cfg_locked(vphone_pci_dev_t *dev) {
    struct virtio_input_config *c = &dev->u.input.cfg;
    bool touch = dev->u.input.is_touch;
    c->size = 0U;
    memset(&c->u, 0, sizeof(c->u));
    switch (c->select) {
    case INPUT_CFG_ID_NAME: {
        const char *name = touch ? "VirtIO Multi-Touch" : "VirtIO Keyboard";
        size_t len = strlen(name);
        memcpy(c->u.string, name, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_SERIAL: {
        const char *ser = touch ? "virtio-mt-0" : "virtio-kbd-0";
        size_t len = strlen(ser);
        memcpy(c->u.string, ser, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_DEVIDS:
        c->u.ids = (struct virtio_input_devids){ .bustype = 0x06U, .vendor = VIRTIO_PCI_VENDOR,
                                                 .product = touch ? 0x0002U : 0x0001U, .version = 0x0001U };
        c->size = (uint8_t)sizeof(c->u.ids);
        break;
    case INPUT_CFG_PROP_BITS:
        if (touch) {
            c->u.bitmap[0] = (uint8_t)(1U << INPUT_PROP_DIRECT);
            c->size = 1U;
        }
        break;
    case INPUT_CFG_EV_BITS:
        if (c->subsel == EV_SYN) {
            c->u.bitmap[0] = (uint8_t)(1U << SYN_REPORT);
            c->size = 1U;
        } else if (c->subsel == EV_KEY) {
            if (touch) {
                c->u.bitmap[BTN_TOUCH / 8U] = (uint8_t)(1U << (BTN_TOUCH % 8U));
                c->size = (uint8_t)((BTN_TOUCH / 8U) + 1U);
            } else {
                c->u.bitmap[0] = 0xfeU;
                memset(c->u.bitmap + 1, 0xff, 30);
                c->u.bitmap[31] = 0x01U;
                c->size = 32U;
            }
        } else if (c->subsel == EV_ABS && touch) {
            c->u.bitmap[0] = (uint8_t)((1U << ABS_X) | (1U << ABS_Y));
            c->size = 1U;
        }
        break;
    case INPUT_CFG_ABS_INFO:
        if (touch && (c->subsel == ABS_X || c->subsel == ABS_Y)) {
            c->u.abs = (struct virtio_input_absinfo){ .min = 0U, .max = 32767U };
            c->size = (uint8_t)sizeof(c->u.abs);
        }
        break;
    default:
        break;
    }
}

void vphone_pci_int_input_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t coff, uint32_t sz, uint64_t val) {
    bool changed = false;
    for (uint32_t i = 0; i < sz; i++) {
        uint8_t b = (uint8_t)(val >> (i * 8U));
        if (coff + i == 0U) { dev->u.input.cfg.select = b; changed = true; }
        else if (coff + i == 1U) { dev->u.input.cfg.subsel = b; changed = true; }
    }
    if (changed) input_refresh_cfg_locked(dev);
}

void vphone_pci_int_input_drain_events_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    if (!(dev->device_status & 0x04U) || !dev->vqs[0].enable) return;
    virtq_t *evq = &dev->vqs[0];
    bool notify = false;
    while (dev->u.input.pending_head != dev->u.input.pending_tail) {
        uint16_t head = 0; vq_chain_t chain;
        if (!vphone_pci_int_vq_pop(dev->bus, evq, &head, &chain)) break;
        struct virtio_input_event ev = dev->u.input.pending[dev->u.input.pending_head % INPUT_PENDING_MAX];
        dev->u.input.pending_head++;
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(ev)) {
            vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &ev, (uint32_t)sizeof(ev), true);
            wlen = (uint32_t)sizeof(ev);
        }
        vphone_pci_int_vq_push(dev->bus, evq, head, wlen, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, evq->msix_vector, 1U, irq);
}

void vphone_pci_int_input_handle_statusq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *stq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, stq, &head, &chain)) vphone_pci_int_vq_push(dev->bus, stq, head, 0U, &notify);
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, stq->msix_vector, 1U, irq);
}

static void input_push_events(vphone_pci_bus_t *bus, uint8_t slot,
                              const struct virtio_input_event *evs, uint32_t n) {
    if (!bus || slot >= MAX_PCI_SLOTS || !evs || n == 0U) return;
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (!dev->attached || dev->kind != DEV_KIND_INPUT) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    for (uint32_t i = 0; i < n; i++) {
        if ((dev->u.input.pending_tail - dev->u.input.pending_head) >= INPUT_PENDING_MAX) {
            dev->u.input.pending_head++;
        }
        dev->u.input.pending[dev->u.input.pending_tail % INPUT_PENDING_MAX] = evs[i];
        dev->u.input.pending_tail++;
    }
    vphone_pci_int_input_drain_events_locked(dev, &irq);
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(bus, &irq, 1U);
}

static int pci_attach_input_common(vphone_pci_bus_t *bus, uint8_t slot, bool is_touch,
                                   uint32_t cls, uint32_t bar0, uint32_t bar1, uint32_t spi) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, slot, DEV_KIND_INPUT, VIRTIO_DEV_INPUT, VIRTIO_SUB_INPUT, cls,
                                   bar0, bar1, spi, 2U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->u.input.is_touch = is_touch;
    dev->dev_cfg = &dev->u.input.cfg;
    dev->dev_cfg_len = sizeof(dev->u.input.cfg);
    input_refresh_cfg_locked(dev);
    return 0;
}

int vphone_pci_attach_input_touch(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 5U, true, VIRTIO_CLASS_INPUT_TOUCH,
                                   0x50080000U, 0x50090000U, VPHONE_GICM_SPI_BASE + 4U);
}

int vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 6U, false, VIRTIO_CLASS_INPUT_KBD,
                                   0x500a0000U, 0x500b0000U, VPHONE_GICM_SPI_BASE + 5U);
}

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down) {
    struct virtio_input_event evs[4] = {
        { .type = EV_ABS, .code = ABS_X,      .value = abs_x },
        { .type = EV_ABS, .code = ABS_Y,      .value = abs_y },
        { .type = EV_KEY, .code = BTN_TOUCH,  .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 5U, evs, 4U);
}

void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down) {
    struct virtio_input_event evs[2] = {
        { .type = EV_KEY, .code = keycode,    .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 6U, evs, 2U);
}


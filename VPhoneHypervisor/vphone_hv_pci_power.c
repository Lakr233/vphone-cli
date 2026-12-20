#define _DARWIN_C_SOURCE
#include "vphone_hv_periph.h"

#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Apple Virtual Platform Power Source (PCI 0x106b:0x1a07, class 0xff0000).
 *
 * BAR0 VirtIO device-specific config (1 byte at offset 0x0):
 *   0 = internal battery installed (iPhone, iPad, Apple Watch, Apple Vision Pro)
 *   1 = AC-only mains appliance (Apple TV, HomePod, HomeView: BatteryInstalled = false,
 *       ExternalConnected = true)
 *
 * Single VirtQueue (VQ0): the guest posts writable buffers (>= 12 bytes) and
 * the host completes one buffer per power-state update with a 12-byte packed
 * payload:
 *   offset  0 (u8):  version (1)
 *   offset  1 (f64): charge percentage [0.0, 100.0] (IEEE 754 little-endian)
 *   offset  9 (u8):  external_power (1 = external/AC power, 0 = battery)
 *   offset 10 (u8):  is_charging (1 = charging, 0 = not charging)
 *   offset 11 (u8):  is_fully_charged (1 = full on external power, 0 = otherwise)
 */
#define AVP_POWER_CLASS_CODE       0xff0000U
#define AVP_POWER_VERSION          1U
#define AVP_POWER_DEV_TYPE_BATTERY 0U
#define AVP_POWER_DEV_TYPE_AC_ONLY 1U

struct __attribute__((packed)) vphone_avp_power_packet {
    uint8_t version;
    double  charge;
    uint8_t external_power;
    uint8_t is_charging;
    uint8_t is_fully_charged;
};

_Static_assert(sizeof(struct vphone_avp_power_packet) == 12U,
               "AvpPowerSource packet must be 12 bytes");

struct vphone_pci_power {
    vphone_pci_dev_t *dev;
    pthread_mutex_t lock;
    struct vphone_avp_power_packet state;
    uint8_t device_type;
    bool ac_only;
    bool pending;
    bool destroyed;
    _Atomic uint64_t updates_sent;
};

static struct vphone_avp_power_packet power_make_packet(double charge,
                                                        bool external_power,
                                                        bool is_charging) {
    if (isnan(charge)) {
        charge = 100.0;
    } else if (charge < 0.0) {
        charge = 0.0;
    } else if (charge > 100.0) {
        charge = 100.0;
    }
    bool ext = external_power;
    bool chg = ext && is_charging;
    bool full = ext && !chg && charge >= 100.0;

    struct vphone_avp_power_packet pkt = {
        .version = AVP_POWER_VERSION,
        .charge = charge,
        .external_power = ext ? 1U : 0U,
        .is_charging = chg ? 1U : 0U,
        .is_fully_charged = full ? 1U : 0U,
    };
    return pkt;
}

static void power_deliver_locked(vphone_pci_power_t *p) {
    if (!p || !p->pending || p->destroyed || !p->dev || vphone_pci_dev_is_quiesced(p->dev)) return;

    uint16_t head = 0U;
    vphone_vq_chain_t chain;
    while (vphone_vq_pop(p->dev, 0U, &head, &chain)) {
        if (chain.w_bytes < (uint32_t)sizeof(p->state)) {
            vphone_vq_complete(p->dev, 0U, head, 0U);
            continue;
        }
        uint32_t written = vphone_vq_write_chain(&chain, 0U, &p->state, (uint32_t)sizeof(p->state));
        vphone_vq_complete(p->dev, 0U, head, written);
        if (written == (uint32_t)sizeof(p->state)) {
            p->pending = false;
            atomic_fetch_add_explicit(&p->updates_sent, 1ULL, memory_order_relaxed);
            break;
        }
    }
}

static void power_on_queue_notify(vphone_pci_dev_t *dev, uint16_t qid, void *ctx) {
    (void)dev;
    vphone_pci_power_t *p = (vphone_pci_power_t *)ctx;
    if (!p || qid != 0U) return;
    pthread_mutex_lock(&p->lock);
    power_deliver_locked(p);
    pthread_mutex_unlock(&p->lock);
}

static void power_on_reset(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev;
    vphone_pci_power_t *p = (vphone_pci_power_t *)ctx;
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->pending = !p->ac_only;
    pthread_mutex_unlock(&p->lock);
}

static void power_on_destroy(vphone_pci_dev_t *dev, void *ctx) {
    (void)dev;
    vphone_pci_power_t *p = (vphone_pci_power_t *)ctx;
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->destroyed = true;
    p->dev = NULL;
    pthread_mutex_unlock(&p->lock);
}

vphone_pci_power_t *vphone_pci_power_attach_ex(vphone_pci_bus_t *bus, bool ac_only) {
    if (!bus) return NULL;
    vphone_pci_power_t *p = (vphone_pci_power_t *)calloc(1, sizeof(*p));
    if (!p) return NULL;
    pthread_mutex_init(&p->lock, NULL);
    p->ac_only = ac_only;
    p->device_type = ac_only ? AVP_POWER_DEV_TYPE_AC_ONLY : AVP_POWER_DEV_TYPE_BATTERY;
    if (ac_only) {
        p->state = (struct vphone_avp_power_packet){
            .version = AVP_POWER_VERSION,
            .charge = 0.0,
            .external_power = 1U,
            .is_charging = 0U,
            .is_fully_charged = 0U,
        };
        p->pending = false;
    } else {
        p->state = power_make_packet(100.0, true, false);
        p->pending = true;
    }

    static const vphone_pci_custom_virtio_ops_t k_power_ops = {
        .on_queue_notify = power_on_queue_notify,
        .on_reset = power_on_reset,
        .on_destroy = power_on_destroy,
    };
    vphone_pci_custom_virtio_desc_t desc = {
        .slot = VPHONE_PCI_SLOT_POWER,
        .vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .device_id = VPHONE_PCI_DEV_AVP_POWER,
        .subsystem_vendor_id = VPHONE_PCI_VENDOR_APPLE,
        .subsystem_id = VPHONE_PCI_DEV_AVP_POWER,
        .class_code = AVP_POWER_CLASS_CODE,
        .revision_id = 1U,
        .num_queues = 1U,
        .device_features = 0ULL,
        .dev_cfg = &p->device_type,
        .dev_cfg_len = (uint32_t)sizeof(p->device_type),
    };
    p->dev = vphone_pci_attach_custom(bus, &desc, &k_power_ops, p);
    if (!p->dev) {
        pthread_mutex_destroy(&p->lock);
        free(p);
        return NULL;
    }
    return p;
}

vphone_pci_power_t *vphone_pci_power_attach(vphone_pci_bus_t *bus) {
    return vphone_pci_power_attach_ex(bus, false);
}

void vphone_pci_power_destroy(vphone_pci_power_t *p) {
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->destroyed = true;
    p->dev = NULL;
    pthread_mutex_unlock(&p->lock);
    pthread_mutex_destroy(&p->lock);
    free(p);
}

void vphone_pci_power_set(vphone_pci_power_t *p,
                          double charge,
                          bool external_power,
                          bool is_charging) {
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    if (!p->ac_only) {
        p->state = power_make_packet(charge, external_power, is_charging);
        p->pending = true;
        power_deliver_locked(p);
    }
    pthread_mutex_unlock(&p->lock);
}

void vphone_pci_power_flush_pending(vphone_pci_power_t *p) {
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    power_deliver_locked(p);
    pthread_mutex_unlock(&p->lock);
}

bool vphone_pci_power_is_ac_only(const vphone_pci_power_t *p) {
    return p ? p->ac_only : false;
}

uint64_t vphone_pci_power_updates_sent(const vphone_pci_power_t *p) {
    return p ? atomic_load_explicit(&p->updates_sent, memory_order_relaxed) : 0ULL;
}

typedef struct {
    struct vphone_avp_power_packet state;
    uint8_t pending;
    uint8_t _pad[3];
} vphone_pci_power_snap_t;

int vphone_pci_power_save_state(const struct vphone_pci_power *pw, void *buf, size_t *io_len) {
    if (!pw || !io_len) return -1;
    if (!buf || *io_len < sizeof(vphone_pci_power_snap_t)) {
        *io_len = sizeof(vphone_pci_power_snap_t);
        return -1;
    }
    vphone_pci_power_snap_t st;
    memset(&st, 0, sizeof(st));
    pthread_mutex_lock((pthread_mutex_t *)&pw->lock);
    st.state = pw->state;
    st.pending = pw->pending ? 1U : 0U;
    pthread_mutex_unlock((pthread_mutex_t *)&pw->lock);
    memcpy(buf, &st, sizeof(st));
    *io_len = sizeof(st);
    return 0;
}

int vphone_pci_power_load_state(struct vphone_pci_power *pw, const void *buf, size_t len) {
    if (!pw || !buf || len < sizeof(vphone_pci_power_snap_t)) return -1;
    vphone_pci_power_snap_t st;
    memcpy(&st, buf, sizeof(st));
    pthread_mutex_lock(&pw->lock);
    pw->state = st.state;
    pw->pending = !pw->ac_only && (st.pending != 0U);
    pthread_mutex_unlock(&pw->lock);
    return 0;
}

#include "../vphone_hv_periph.h"

#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct vphone_pci_bus { int unused; };
struct vphone_pci_dev { int unused; };

static vphone_pci_custom_virtio_desc_t g_desc;
static vphone_pci_custom_virtio_ops_t g_ops;
static void *g_ctx;
static struct vphone_pci_dev g_dev;

typedef struct {
    uint16_t head;
    uint8_t buf[64];
    uint32_t cap;
    bool completed;
    uint32_t used_len;
} mock_desc_t;

static mock_desc_t g_q[16];
static int g_q_head = 0;
static int g_q_tail = 0;
static bool g_mock_quiesced = false;

bool vphone_pci_dev_is_quiesced(const vphone_pci_dev_t *dev) {
    assert(dev == &g_dev);
    return g_mock_quiesced;
}

static void mock_push_avail(uint16_t head, uint32_t cap) {
    assert(g_q_tail < (int)(sizeof(g_q) / sizeof(g_q[0])));
    g_q[g_q_tail].head = head;
    memset(g_q[g_q_tail].buf, 0xaa, sizeof(g_q[g_q_tail].buf));
    g_q[g_q_tail].cap = cap;
    g_q[g_q_tail].completed = false;
    g_q[g_q_tail].used_len = 0;
    g_q_tail++;
}

vphone_pci_dev_t *vphone_pci_attach_custom(vphone_pci_bus_t *bus,
                                           const vphone_pci_custom_virtio_desc_t *desc,
                                           const vphone_pci_custom_virtio_ops_t *ops,
                                           void *ctx) {
    (void)bus;
    g_desc = *desc;
    g_ops = *ops;
    g_ctx = ctx;
    return &g_dev;
}

bool vphone_vq_pop(vphone_pci_dev_t *dev, uint16_t qid, uint16_t *out_head, vphone_vq_chain_t *out_chain) {
    assert(dev == &g_dev && qid == 0U);
    if (g_q_head >= g_q_tail) return false;
    mock_desc_t *d = &g_q[g_q_head++];
    *out_head = d->head;
    memset(out_chain, 0, sizeof(*out_chain));
    out_chain->nw = 1U;
    out_chain->w[0].base = d->buf;
    out_chain->w[0].len = d->cap;
    out_chain->w_bytes = d->cap;
    return true;
}

uint32_t vphone_vq_write_chain(const vphone_vq_chain_t *chain, uint32_t off, const void *src, uint32_t len) {
    assert(off == 0U && chain->nw == 1U && len <= chain->w[0].len);
    memcpy(chain->w[0].base, src, len);
    return len;
}

void vphone_vq_complete(vphone_pci_dev_t *dev, uint16_t qid, uint16_t head, uint32_t used_len) {
    assert(dev == &g_dev && qid == 0U);
    for (int i = 0; i < g_q_tail; i++) {
        if (g_q[i].head == head) {
            g_q[i].completed = true;
            g_q[i].used_len = used_len;
            return;
        }
    }
    assert(0 && "head not found");
}

static void assert_packet(const uint8_t *buf, double charge, uint8_t ext, uint8_t chg, uint8_t full) {
    assert(buf[0] == 1U);
    double got = 0.0;
    memcpy(&got, buf + 1, sizeof(double));
    assert(got == charge);
    assert(buf[9] == ext);
    assert(buf[10] == chg);
    assert(buf[11] == full);
}

int main(void) {
    struct vphone_pci_bus bus = {0};
    vphone_pci_power_t *p = vphone_pci_power_attach(&bus);
    assert(p != NULL);
    assert(!vphone_pci_power_is_ac_only(p));
    assert(g_desc.slot == VPHONE_PCI_SLOT_POWER);
    assert(g_desc.vendor_id == VPHONE_PCI_VENDOR_APPLE);
    assert(g_desc.device_id == VPHONE_PCI_DEV_AVP_POWER);
    assert(g_desc.subsystem_vendor_id == VPHONE_PCI_VENDOR_APPLE);
    assert(g_desc.subsystem_id == VPHONE_PCI_DEV_AVP_POWER);
    assert(g_desc.class_code == 0xff0000U);
    assert(g_desc.num_queues == 1U);
    assert(g_desc.dev_cfg != NULL && g_desc.dev_cfg_len == 1U);
    assert(*(const uint8_t *)g_desc.dev_cfg == 0U);

    /* Short buffer is completed empty; next valid buffer receives default 100% full on external power. */
    mock_push_avail(1U, 8U);
    mock_push_avail(2U, 12U);
    g_ops.on_queue_notify(&g_dev, 0U, g_ctx);
    assert(g_q[0].completed && g_q[0].used_len == 0U);
    assert(g_q[1].completed && g_q[1].used_len == 12U);
    assert_packet(g_q[1].buf, 100.0, 1U, 0U, 1U);
    assert(vphone_pci_power_updates_sent(p) == 1ULL);

    /* Update with pre-posted buffer delivers immediately. */
    mock_push_avail(3U, 16U);
    vphone_pci_power_set(p, 73.5, true, true);
    assert(g_q[2].completed && g_q[2].used_len == 12U);
    assert_packet(g_q[2].buf, 73.5, 1U, 1U, 0U);
    assert(vphone_pci_power_updates_sent(p) == 2ULL);

    /* AC connected below 100% without charging (e.g. 80% charge-limit hold): ext=1, chg=0, full=0. */
    mock_push_avail(4U, 12U);
    vphone_pci_power_set(p, 80.0, true, false);
    assert(g_q[3].completed && g_q[3].used_len == 12U);
    assert_packet(g_q[3].buf, 80.0, 1U, 0U, 0U);
    assert(vphone_pci_power_updates_sent(p) == 3ULL);

    /* Update with empty queue defers until next notify; clamps < 0 and clears charging on battery. */
    vphone_pci_power_set(p, -5.0, false, true);
    assert(vphone_pci_power_updates_sent(p) == 3ULL);
    mock_push_avail(5U, 12U);
    g_ops.on_queue_notify(&g_dev, 0U, g_ctx);
    assert(g_q[4].completed && g_q[4].used_len == 12U);
    assert_packet(g_q[4].buf, 0.0, 0U, 0U, 0U);

    /* Device reset marks current state pending again for the next queue notify. */
    g_ops.on_reset(&g_dev, g_ctx);
    mock_push_avail(6U, 12U);
    g_ops.on_queue_notify(&g_dev, 0U, g_ctx);
    assert(g_q[5].completed && g_q[5].used_len == 12U);
    assert_packet(g_q[5].buf, 0.0, 0U, 0U, 0U);

    /* NaN and >100 clamp to 100%. */
    mock_push_avail(7U, 12U);
    vphone_pci_power_set(p, NAN, true, false);
    assert_packet(g_q[6].buf, 100.0, 1U, 0U, 1U);

    mock_push_avail(8U, 12U);
    vphone_pci_power_set(p, 150.0, false, false);
    assert_packet(g_q[7].buf, 100.0, 0U, 0U, 0U);

    /* While bus is quiesced (save or pre-GIC restore), updates remain pending until flushed. */
    g_mock_quiesced = true;
    mock_push_avail(9U, 12U);
    vphone_pci_power_set(p, 62.0, false, false);
    assert(!g_q[8].completed);
    vphone_pci_power_flush_pending(p);
    assert(!g_q[8].completed);
    g_mock_quiesced = false;
    vphone_pci_power_flush_pending(p);
    assert(g_q[8].completed && g_q[8].used_len == 12U);
    assert_packet(g_q[8].buf, 62.0, 0U, 0U, 0U);

    /* Destroy detaches safely; subsequent set calls become no-ops. */
    g_ops.on_destroy(&g_dev, g_ctx);
    vphone_pci_power_set(p, 50.0, false, false);
    vphone_pci_power_destroy(p);

    /* AC-only mode (Apple TV, HomePod, HomeView): BAR0 device_type == 1 and no synthetic battery packets. */
    g_q_head = 0;
    g_q_tail = 0;
    vphone_pci_power_t *ac = vphone_pci_power_attach_ex(&bus, true);
    assert(ac != NULL);
    assert(vphone_pci_power_is_ac_only(ac));
    assert(g_desc.dev_cfg != NULL && g_desc.dev_cfg_len == 1U);
    assert(*(const uint8_t *)g_desc.dev_cfg == 1U);
    mock_push_avail(9U, 12U);
    g_ops.on_queue_notify(&g_dev, 0U, g_ctx);
    assert(!g_q[0].completed);
    vphone_pci_power_set(ac, 42.0, false, false);
    assert(!g_q[0].completed);
    g_ops.on_reset(&g_dev, g_ctx);
    g_ops.on_queue_notify(&g_dev, 0U, g_ctx);
    assert(!g_q[0].completed);
    assert(vphone_pci_power_updates_sent(ac) == 0ULL);
    g_ops.on_destroy(&g_dev, g_ctx);
    vphone_pci_power_destroy(ac);
    return 0;
}

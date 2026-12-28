#define _DARWIN_C_SOURCE
#include "../vphone_hv_pci_internal.h"
#include "../vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

/* Stubs for vphone_hv_pci_vq.c standalone ASan+UBSan link without the disk backends. */
void vphone_pci_int_blkio_on_reset_locked(vphone_pci_dev_t *dev) {
    (void)dev;
}

void vphone_pci_int_blk_on_reset_locked(vphone_pci_dev_t *dev) {
    (void)dev;
}

/* ---------- Test (a): VirtIO VQ valid pop, indirect chain, misaligned rings, malformed head ---------- */

static void test_vq_pop_and_push_safety(void) {
    enum {
        RAM_SIZE = 65536,
        QSZ = 8,
        OFF_DESC = 0x0000,
        OFF_AVAIL = 0x1000,
        OFF_USED = 0x2000,
        OFF_IND = 0x3000,
        OFF_DATA0 = 0x4000,
        OFF_DATA1 = 0x5000,
    };
    const uint64_t ram_base = 0x800000000ULL;
    uint8_t *ram = (uint8_t *)calloc(1, RAM_SIZE);
    assert(ram != NULL);

    vphone_pci_bus_t bus;
    memset(&bus, 0, sizeof(bus));
    bus.guest_ram = ram;
    bus.dram_base = ram_base;
    bus.dram_size = RAM_SIZE;

    virtq_t vq;
    memset(&vq, 0, sizeof(vq));
    vq.size = QSZ;
    vq.enable = 1U;
    vq.last_avail_idx = 0U;
    vq.ring_addr[VQ_DESC] = ram_base + OFF_DESC;
    vq.ring_addr[VQ_DRIVER] = ram_base + OFF_AVAIL;
    vq.ring_addr[VQ_DEVICE] = ram_base + OFF_USED;

    struct vring_desc *desc = (struct vring_desc *)(void *)(ram + OFF_DESC);
    struct vring_avail *avail = (struct vring_avail *)(void *)(ram + OFF_AVAIL);
    struct vring_used *used = (struct vring_used *)(void *)(ram + OFF_USED);
    struct vring_desc *ind = (struct vring_desc *)(void *)(ram + OFF_IND);
    uint16_t *aidx_ptr = (uint16_t *)(void *)((uint8_t *)avail + offsetof(struct vring_avail, idx));

    /* Case 1: valid direct descriptor pops cleanly, advances last_avail_idx, and pushes used entry. */
    desc[0] = (struct vring_desc){
        .addr = ram_base + OFF_DATA0,
        .len = 64U,
        .flags = 0U,
        .next = 0U,
    };
    avail->ring[0] = 0U;
    __atomic_store_n(aidx_ptr, 1U, __ATOMIC_RELEASE);
    assert(vphone_pci_int_vq_has_avail(&bus, &vq));

    uint16_t out_head = 0xffffU;
    vq_chain_t chain;
    memset(&chain, 0, sizeof(chain));
    assert(vphone_pci_int_vq_pop(&bus, &vq, &out_head, &chain));
    assert(out_head == 0U);
    assert(vq.last_avail_idx == 1U);
    assert(chain.nr == 1U && chain.r_bytes == 64U && chain.nw == 0U && chain.w_bytes == 0U);
    assert(!vphone_pci_int_vq_has_avail(&bus, &vq));

    bool want_irq = false;
    vphone_pci_int_vq_push(&bus, &vq, out_head, 17U, &want_irq);
    assert(want_irq);
    assert(used->idx == 1U);
    assert(used->ring[0].id == 0U && used->ring[0].len == 17U);

    /* Case 2: indirect descriptor chain (1 read segment + 1 write segment). */
    memcpy(ram + OFF_DATA0, "hello-indirect", 14U);
    ind[0] = (struct vring_desc){
        .addr = ram_base + OFF_DATA0,
        .len = 14U,
        .flags = VRING_F_NEXT,
        .next = 1U,
    };
    ind[1] = (struct vring_desc){
        .addr = ram_base + OFF_DATA1,
        .len = 32U,
        .flags = VRING_F_WRITE,
        .next = 0U,
    };
    desc[1] = (struct vring_desc){
        .addr = ram_base + OFF_IND,
        .len = (uint32_t)(2U * sizeof(struct vring_desc)),
        .flags = VRING_F_INDIRECT,
        .next = 0U,
    };
    avail->ring[1] = 1U;
    __atomic_store_n(aidx_ptr, 2U, __ATOMIC_RELEASE);
    assert(vphone_pci_int_vq_has_avail(&bus, &vq));

    out_head = 0xffffU;
    memset(&chain, 0, sizeof(chain));
    assert(vphone_pci_int_vq_pop(&bus, &vq, &out_head, &chain));
    assert(out_head == 1U);
    assert(vq.last_avail_idx == 2U);
    assert(chain.nr == 1U && chain.r_bytes == 14U);
    assert(chain.nw == 1U && chain.w_bytes == 32U);
    char rbuf[16];
    memset(rbuf, 0, sizeof(rbuf));
    assert(vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, rbuf, 14U, false) == 14U);
    assert(memcmp(rbuf, "hello-indirect", 14U) == 0);
    assert(!vphone_pci_int_vq_has_avail(&bus, &vq));

    /* Case 3: malformed head >= vq.size must fail AND advance last_avail_idx so vq_has_avail
     * becomes false and workers do not spin at 100% CPU. */
    avail->ring[2] = QSZ;
    __atomic_store_n(aidx_ptr, 3U, __ATOMIC_RELEASE);
    assert(vphone_pci_int_vq_has_avail(&bus, &vq));
    assert(!vphone_pci_int_vq_pop(&bus, &vq, &out_head, &chain));
    assert(vq.last_avail_idx == 3U);
    assert(!vphone_pci_int_vq_has_avail(&bus, &vq));

    /* Case 4: malformed chained next index also consumes the broken entry cleanly. */
    desc[2] = (struct vring_desc){
        .addr = ram_base + OFF_DATA0,
        .len = 64U,
        .flags = VRING_F_NEXT,
        .next = 99U,
    };
    avail->ring[3] = 2U;
    __atomic_store_n(aidx_ptr, 4U, __ATOMIC_RELEASE);
    assert(vphone_pci_int_vq_has_avail(&bus, &vq));
    assert(!vphone_pci_int_vq_pop(&bus, &vq, &out_head, &chain));
    assert(vq.last_avail_idx == 4U);
    assert(!vphone_pci_int_vq_has_avail(&bus, &vq));

    /* Case 5: misaligned avail ring (& 1U) must safely return false without UB. */
    virtq_t bad_avail = vq;
    bad_avail.ring_addr[VQ_DRIVER] = ram_base + OFF_AVAIL + 1U;
    assert(!vphone_pci_int_vq_has_avail(&bus, &bad_avail));
    assert(!vphone_pci_int_vq_pop(&bus, &bad_avail, &out_head, &chain));
    assert(bad_avail.last_avail_idx == 4U);

    /* Case 6: misaligned used ring (& 1U) must be a safe no-op without UB or writes. */
    virtq_t bad_used = vq;
    bad_used.ring_addr[VQ_DEVICE] = ram_base + OFF_USED + 1U;
    uint8_t used_snap[64];
    memcpy(used_snap, ram + OFF_USED, sizeof(used_snap));
    want_irq = false;
    vphone_pci_int_vq_push(&bus, &bad_used, 0U, 12U, &want_irq);
    assert(!want_irq);
    assert(memcmp(used_snap, ram + OFF_USED, sizeof(used_snap)) == 0);

    free(ram);
}

/* ---------- Fake VirtIO-USB Queue Harness ---------- */

typedef struct {
    uint8_t  buf[256];
    uint32_t cap;
    uint32_t used_len;
    bool     pushed;
} mock_vq_entry_t;

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t  cv;
    mock_vq_entry_t vq0[16];
    uint32_t        vq0_head;
    uint32_t        vq0_tail;
    uint32_t        vq0_pushed;
    mock_vq_entry_t vq1[16];
    uint32_t        vq1_head;
    uint32_t        vq1_tail;
    vphone_usb_t   *bump_gen_on_empty_vq0_usb;
} mock_usb_vq_t;

static void mock_usb_vq_init(mock_usb_vq_t *m) {
    memset(m, 0, sizeof(*m));
    pthread_mutex_init(&m->lock, NULL);
    pthread_cond_init(&m->cv, NULL);
}

static void mock_usb_vq_destroy(mock_usb_vq_t *m) {
    pthread_cond_destroy(&m->cv);
    pthread_mutex_destroy(&m->lock);
}

static void mock_vq0_post(mock_usb_vq_t *m, uint32_t cap) {
    pthread_mutex_lock(&m->lock);
    assert(m->vq0_tail < 16U);
    assert(cap <= sizeof(m->vq0[0].buf));
    memset(&m->vq0[m->vq0_tail], 0, sizeof(m->vq0[0]));
    m->vq0[m->vq0_tail].cap = cap;
    m->vq0_tail++;
    pthread_mutex_unlock(&m->lock);
}

static void mock_vq1_post_cmd(mock_usb_vq_t *m, uint8_t type, uint8_t ep,
                              const uint8_t *data, uint32_t len) {
    pthread_mutex_lock(&m->lock);
    assert(m->vq1_tail < 16U);
    assert(2U + len <= sizeof(m->vq1[0].buf));
    mock_vq_entry_t *e = &m->vq1[m->vq1_tail++];
    memset(e, 0, sizeof(*e));
    e->buf[0] = type;
    e->buf[1] = ep;
    if (data && len > 0) memcpy(e->buf + 2, data, len);
    e->cap = 2U + len;
    pthread_mutex_unlock(&m->lock);
}

static bool mock_pop_vq(void *ctx, uint16_t qidx, uint16_t *out_head,
                        vphone_usb_iov_t *r, uint32_t *nr,
                        vphone_usb_iov_t *w, uint32_t *nw) {
    mock_usb_vq_t *m = (mock_usb_vq_t *)ctx;
    pthread_mutex_lock(&m->lock);
    if (qidx == 0U) {
        if (m->vq0_head >= m->vq0_tail) {
            vphone_usb_t *bump = m->bump_gen_on_empty_vq0_usb;
            m->bump_gen_on_empty_vq0_usb = NULL;
            pthread_mutex_unlock(&m->lock);
            if (bump) {
                pthread_mutex_lock(&bump->lock);
                bump->generation++;
                pthread_mutex_unlock(&bump->lock);
            }
            return false;
        }
        uint32_t idx = m->vq0_head++;
        *out_head = (uint16_t)idx;
        *nr = 0U;
        w[0].base = m->vq0[idx].buf;
        w[0].len = m->vq0[idx].cap;
        *nw = 1U;
        pthread_mutex_unlock(&m->lock);
        return true;
    }
    if (qidx == 1U) {
        if (m->vq1_head >= m->vq1_tail) {
            pthread_mutex_unlock(&m->lock);
            return false;
        }
        uint32_t idx = m->vq1_head++;
        *out_head = (uint16_t)idx;
        r[0].base = m->vq1[idx].buf;
        r[0].len = m->vq1[idx].cap;
        *nr = 1U;
        *nw = 0U;
        pthread_mutex_unlock(&m->lock);
        return true;
    }
    pthread_mutex_unlock(&m->lock);
    return false;
}

static void mock_push_vq(void *ctx, uint16_t qidx, uint16_t head, uint32_t used_len) {
    mock_usb_vq_t *m = (mock_usb_vq_t *)ctx;
    pthread_mutex_lock(&m->lock);
    if (qidx == 0U && head < 16U) {
        m->vq0[head].used_len = used_len;
        m->vq0[head].pushed = true;
        m->vq0_pushed++;
        pthread_cond_broadcast(&m->cv);
    } else if (qidx == 1U && head < 16U) {
        m->vq1[head].used_len = used_len;
        m->vq1[head].pushed = true;
        pthread_cond_broadcast(&m->cv);
    }
    pthread_mutex_unlock(&m->lock);
}

static void mock_wait_vq0_pushed(mock_usb_vq_t *m, uint32_t want) {
    pthread_mutex_lock(&m->lock);
    while (m->vq0_pushed < want) {
        pthread_cond_wait(&m->cv, &m->lock);
    }
    pthread_mutex_unlock(&m->lock);
}

typedef struct {
    vphone_usb_t *usb;
    uint8_t       ep;
    uint8_t      *buf;
    uint32_t      len;
    uint32_t      timeout_ms;
    int32_t       status;
    uint32_t      xferred;
    _Atomic bool  done;
} bulk_worker_t;

static void *bulk_worker_main(void *arg) {
    bulk_worker_t *w = (bulk_worker_t *)arg;
    w->status = vphone_usb_int_do_bulk_transfer(w->usb, w->ep, w->buf, w->len, w->timeout_ms, &w->xferred);
    atomic_store(&w->done, true);
    return NULL;
}

/* ---------- Test (b): Late PAUSE_COMPLETE must not abort a newer in-flight transfer ---------- */

static void test_usb_late_pause_complete_does_not_abort_inflight_bulk(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);

    /* Transfer #1 on ep 0x02 times out and sends PAUSE_ENDPOINT; guest does not reply in 200ms. */
    mock_vq0_post(&mock, 128U);
    mock_vq0_post(&mock, 128U);
    uint8_t payload[4] = { 0xde, 0xad, 0xbe, 0xef };
    uint32_t xferred = 0;
    int32_t st1 = vphone_usb_int_do_bulk_transfer(usb, 0x02U, payload, sizeof(payload), 25U, &xferred);
    assert(st1 == VPHONE_USB_STATUS_TIMEOUT);
    assert(xferred == 0U);
    assert(mock.vq0_pushed == 2U);
    usb_vq0_evt_hdr_t h0, h1;
    memcpy(&h0, mock.vq0[0].buf, sizeof(h0));
    memcpy(&h1, mock.vq0[1].buf, sizeof(h1));
    assert(h0.type == VPHONE_USB_EVT_TRANSFER && h0.endpoint == 0x02U);
    assert(h1.type == VPHONE_USB_EVT_PAUSE_ENDPOINT && h1.endpoint == 0x02U);

    /* Transfer #2 starts on ep 0x02 and waits for guest completion. */
    mock_vq0_post(&mock, 128U);
    bulk_worker_t w = {
        .usb = usb,
        .ep = 0x02U,
        .buf = payload,
        .len = sizeof(payload),
        .timeout_ms = 2000U,
    };
    pthread_t th;
    assert(pthread_create(&th, NULL, bulk_worker_main, &w) == 0);
    mock_wait_vq0_pushed(&mock, 3U);

    /* Late PAUSE_COMPLETE from Transfer #1 arrives while Transfer #2 is in flight. */
    mock_vq1_post_cmd(&mock, VPHONE_USB_CMD_PAUSE_COMPLETE, 0x02U, NULL, 0U);
    vphone_usb_vq_notify(usb, 1U);

    usleep(25000);
    assert(!atomic_load(&w.done));

    /* Real RESPONSE completes Transfer #2 cleanly. */
    mock_vq1_post_cmd(&mock, VPHONE_USB_CMD_RESPONSE, 0x02U, NULL, 0U);
    vphone_usb_vq_notify(usb, 1U);

    assert(pthread_join(th, NULL) == 0);
    assert(w.status == VPHONE_USB_STATUS_OK);
    assert(w.xferred == sizeof(payload));

    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (c): VQ0 drop wakes in-flight infinite-timeout ep_in with IO_ERROR ---------- */

static void test_usb_vq0_drop_wakes_inflight_ep_in_with_io_error(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);

    /* 5 undersized buffers (< 6-byte usb_vq0_evt_hdr_t) trigger 4 retries then drop on the 5th. */
    for (int i = 0; i < 5; i++) {
        mock_vq0_post(&mock, 4U);
    }

    uint8_t rx[64];
    bulk_worker_t w = {
        .usb = usb,
        .ep = 0x81U,
        .buf = rx,
        .len = sizeof(rx),
        .timeout_ms = UINT32_MAX,
    };
    pthread_t th;
    assert(pthread_create(&th, NULL, bulk_worker_main, &w) == 0);

    for (int i = 0; i < 200 && !atomic_load(&w.done); i++) {
        usleep(10000);
    }
    assert(atomic_load(&w.done));
    assert(pthread_join(th, NULL) == 0);
    assert(w.status == VPHONE_USB_STATUS_IO_ERROR);
    assert(w.xferred == 0U);
    assert(mock.vq0_pushed == 5U);
    for (int i = 0; i < 5; i++) {
        assert(mock.vq0[i].pushed && mock.vq0[i].used_len == 0U);
    }

    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (d): VQ0 stale discard on pop_vq empty wakes infinite-timeout bulk ---------- */

static void test_usb_vq0_stale_discard_wakes_inflight_bulk(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);

    /* Simulate usb->generation changing (e.g., enumeration) while drain_vq0 finds VQ0 empty. */
    mock.bump_gen_on_empty_vq0_usb = usb;

    uint8_t rx[64];
    bulk_worker_t w = {
        .usb = usb,
        .ep = 0x81U,
        .buf = rx,
        .len = sizeof(rx),
        .timeout_ms = UINT32_MAX,
    };
    pthread_t th;
    assert(pthread_create(&th, NULL, bulk_worker_main, &w) == 0);

    for (int i = 0; i < 200 && !atomic_load(&w.done); i++) {
        usleep(10000);
    }
    assert(atomic_load(&w.done));
    assert(pthread_join(th, NULL) == 0);
    assert(w.status == VPHONE_USB_STATUS_IO_ERROR);
    assert(w.xferred == 0U);

    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (e): Timed-out bulk transfer still queued in evt_head is purged ---------- */

static void test_usb_timed_out_bulk_purges_queued_evt_from_fifo(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);

    /* Do not post any VQ0 buffer so the transfer event stays queued in usb->evt_head. */
    uint8_t payload[4] = { 0xde, 0xad, 0xbe, 0xef };
    uint32_t xferred = 0;
    int32_t st = vphone_usb_int_do_bulk_transfer(usb, 0x02U, payload, sizeof(payload), 25U, &xferred);
    assert(st == VPHONE_USB_STATUS_TIMEOUT);
    assert(xferred == 0U);
    assert(mock.vq0_pushed == 0U);

    /* Once the guest finally posts VQ0 buffers, the timed-out transfer MUST NOT be delivered late;
     * only the PAUSE_ENDPOINT event should remain in the FIFO. */
    mock_vq0_post(&mock, 128U);
    mock_vq0_post(&mock, 128U);
    vphone_usb_vq_notify(usb, 0U);

    assert(mock.vq0_pushed == 1U);
    usb_vq0_evt_hdr_t h0;
    memcpy(&h0, mock.vq0[0].buf, sizeof(h0));
    assert(h0.type == VPHONE_USB_EVT_PAUSE_ENDPOINT);
    assert(h0.endpoint == 0x02U);
    assert(mock.vq0[0].used_len == sizeof(usb_vq0_evt_hdr_t));
    assert(usb->evt_head == NULL && usb->evt_tail == NULL);

    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (f): close_after_flush rejects payload data but allows FIN-ACK ---------- */

typedef struct {
    vphone_usb_t    *usb;
    usbmux_client_t *cli;
    int32_t          status;
} mux_ack_worker_t;

static void *mux_ack_worker_main(void *arg) {
    mux_ack_worker_t *w = (mux_ack_worker_t *)arg;
    w->status = vphone_usb_int_mux_send_tcp_packet(
        w->usb, 0x02U, w->cli, 42, 1024U, 62078U, MUX_TCP_ACK, NULL, 0U
    );
    return NULL;
}

static void test_usb_mux_close_after_flush_allows_ack_rejects_data(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);

    usbmux_client_t *cli = &usb->usbmux_clients[0];
    cli->active = true;
    cli->fd = 42;
    cli->mode = USBMUX_CLI_STREAM;
    cli->local_port = 1024U;
    cli->remote_port = 62078U;
    cli->tx_seq = 10U;
    cli->rx_seq = 21U;
    cli->close_after_flush = true;
    cli->pending_ack = true;

    const uint8_t data[4] = { 1, 2, 3, 4 };
    int32_t data_st = vphone_usb_int_mux_send_tcp_packet(
        usb, 0x02U, cli, 42, 1024U, 62078U, MUX_TCP_ACK, data, sizeof(data)
    );
    assert(data_st == VPHONE_USB_STATUS_INVALID);
    assert(mock.vq0_pushed == 0U);

    mock_vq0_post(&mock, 256U);
    mux_ack_worker_t aw = { .usb = usb, .cli = cli };
    pthread_t th;
    assert(pthread_create(&th, NULL, mux_ack_worker_main, &aw) == 0);
    mock_wait_vq0_pushed(&mock, 1U);

    mock_vq1_post_cmd(&mock, VPHONE_USB_CMD_RESPONSE, 0x02U, NULL, 0U);
    vphone_usb_vq_notify(usb, 1U);

    assert(pthread_join(th, NULL) == 0);
    assert(aw.status == VPHONE_USB_STATUS_OK);
    assert(cli->tx_seq == 10U);

    /* Inspect the exact VQ0 wire frame: usb_vq0_evt_hdr_t + mux_v2_hdr_t + mux_tcp_hdr_t. */
    const uint32_t mux_len = (uint32_t)(sizeof(mux_v2_hdr_t) + sizeof(mux_tcp_hdr_t));
    assert(mock.vq0[0].used_len == sizeof(usb_vq0_evt_hdr_t) + mux_len);

    usb_vq0_evt_hdr_t ev_hdr;
    mux_v2_hdr_t mh;
    mux_tcp_hdr_t thdr;
    memcpy(&ev_hdr, mock.vq0[0].buf, sizeof(ev_hdr));
    memcpy(&mh, mock.vq0[0].buf + sizeof(ev_hdr), sizeof(mh));
    memcpy(&thdr, mock.vq0[0].buf + sizeof(ev_hdr) + sizeof(mh), sizeof(thdr));

    assert(ev_hdr.type == VPHONE_USB_EVT_TRANSFER);
    assert(ev_hdr.endpoint == 0x02U);
    assert(ev_hdr.length == mux_len);

    assert(ntohl(mh.protocol) == MUX_PROTO_TCP);
    assert(ntohl(mh.length) == mux_len);
    assert(ntohl(mh.magic) == MUX_MAGIC);
    assert(ntohs(mh.tx_seq) == 0U);
    assert(ntohs(mh.rx_seq) == 0U);

    assert(ntohs(thdr.sport) == 1024U);
    assert(ntohs(thdr.dport) == 62078U);
    assert(ntohl(thdr.seq) == 10U);
    assert(ntohl(thdr.ack) == 21U);
    assert(thdr.flags == MUX_TCP_ACK);

    cli->active = false;
    cli->fd = -1;
    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (g): Connect SYN failure after concurrent SYN|ACK establish ---------- */

typedef struct {
    vphone_usb_t    *usb;
    usbmux_client_t *cli;
    const char      *xml;
} plist_worker_t;

static void *plist_worker_main(void *arg) {
    plist_worker_t *w = (plist_worker_t *)arg;
    vphone_usb_int_usbmux_handle_plist_request(w->usb, w->cli, 42, 7U, w->xml);
    return NULL;
}

static void test_usb_connect_syn_failure_after_concurrent_establish(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };

    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    vphone_usb_pci_status_change(usb, 0x04U);
    assert(pipe(usb->usbmuxd_wakeup_pipe) == 0);
    vphone_usb_int_set_nonblock(usb->usbmuxd_wakeup_pipe[0]);
    vphone_usb_int_set_nonblock(usb->usbmuxd_wakeup_pipe[1]);

    pthread_mutex_lock(&usb->lock);
    usb->connected = true;
    usb->enumerated = true;
    usb->vid = USB_APPLE_VID;
    usb->pid = 0x12a8U;
    usb->cur_config = 1U;
    usb->mux_config_val = 1U;
    usb->mux_ep_in = 0x81U;
    usb->mux_ep_out = 0x02U;
    usb->mux_version_negotiated = true;
    usbmux_client_t *cli = &usb->usbmux_clients[0];
    cli->active = true;
    cli->fd = 42;
    cli->mode = USBMUX_CLI_CONTROL;
    pthread_mutex_unlock(&usb->lock);

    char xml[512];
    snprintf(xml, sizeof(xml),
             "<plist><dict>"
             "<key>MessageType</key><string>Connect</string>"
             "<key>DeviceID</key><integer>1</integer>"
             "<key>PortNumber</key><integer>%u</integer>"
             "</dict></plist>",
             (unsigned)htons(62078U));

    mock_vq0_post(&mock, 256U);
    plist_worker_t pw = { .usb = usb, .cli = cli, .xml = xml };
    pthread_t th;
    assert(pthread_create(&th, NULL, plist_worker_main, &pw) == 0);
    mock_wait_vq0_pushed(&mock, 1U);

    /* Guest concurrently replied SYN|ACK (establishing stream + queueing Result(OK) + pending_ack)
     * before the SYN bulk OUT completes with an error. */
    pthread_mutex_lock(&usb->lock);
    cli->established = true;
    cli->pending_ack = true;
    vphone_usb_int_usbmux_client_queue_result_locked(cli, cli->connect_tag, USBMUX_RESULT_OK);
    cli->connect_tag = 0;
    size_t out_len_after_ok = cli->out_len;
    pthread_mutex_unlock(&usb->lock);

    mock_vq1_post_cmd(&mock, VPHONE_USB_CMD_ABORT, 0x02U, NULL, 0U);
    vphone_usb_vq_notify(usb, 1U);

    assert(pthread_join(th, NULL) == 0);

    assert(cli->mode == USBMUX_CLI_STREAM);
    assert(cli->pending_ack == false);
    assert(cli->close_after_flush == true);
    assert(cli->out_len == out_len_after_ok);

    uint8_t wake_byte = 0;
    assert(read(usb->usbmuxd_wakeup_pipe[0], &wake_byte, 1) == 1);

    free(cli->out_buf);
    cli->out_buf = NULL;
    cli->out_len = cli->out_off = cli->out_cap = 0;
    cli->active = false;
    cli->fd = -1;
    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (h): cond_timedwait_until clamps huge relative timeout cleanly ---------- */

typedef struct {
    pthread_mutex_t mtx;
    pthread_cond_t  cv;
    bool            ready;
} cond_wake_ctx_t;

static void *cond_wake_thread(void *arg) {
    cond_wake_ctx_t *c = (cond_wake_ctx_t *)arg;
    usleep(10000);
    pthread_mutex_lock(&c->mtx);
    c->ready = true;
    pthread_cond_signal(&c->cv);
    pthread_mutex_unlock(&c->mtx);
    return NULL;
}

static void test_usb_cond_timedwait_clamps_far_deadline(void) {
    cond_wake_ctx_t ctx;
    memset(&ctx, 0, sizeof(ctx));
    pthread_mutex_init(&ctx.mtx, NULL);
    pthread_cond_init(&ctx.cv, NULL);

    /* Expired deadline immediately returns ETIMEDOUT. */
    pthread_mutex_lock(&ctx.mtx);
    assert(vphone_usb_int_cond_timedwait_until(&ctx.cv, &ctx.mtx, 0ULL) == ETIMEDOUT);
    pthread_mutex_unlock(&ctx.mtx);

    /* Far-future deadline (UINT64_MAX) clamps cleanly and waits without EINVAL/overflow. */
    pthread_t th;
    assert(pthread_create(&th, NULL, cond_wake_thread, &ctx) == 0);
    pthread_mutex_lock(&ctx.mtx);
    while (!ctx.ready) {
        int rc = vphone_usb_int_cond_timedwait_until(&ctx.cv, &ctx.mtx, UINT64_MAX);
        assert(rc == 0);
    }
    pthread_mutex_unlock(&ctx.mtx);
    assert(pthread_join(th, NULL) == 0);

    pthread_cond_destroy(&ctx.cv);
    pthread_mutex_destroy(&ctx.mtx);
}

/* ---------- Test (i): A guest restored from a snapshot is reset, then enumerated ---------- */

typedef struct {
    mock_usb_vq_t *mock;
    vphone_usb_t  *usb;
    uint32_t       want;
    uint8_t        types[16];
} mock_guest_t;

/* Answers `want` VQ0 events in order: RESET_COMPLETE, device descriptor, or STALL. */
static void *mock_guest_main(void *arg) {
    static const uint8_t dev_desc[18] = {
        18, 0x01, 0x00, 0x02, 0, 0, 0, 64, 0xac, 0x05, 0xab, 0x12, 0, 0x27, 0, 0, 0, 1,
    };
    mock_guest_t *g = (mock_guest_t *)arg;
    for (uint32_t i = 0; i < g->want; i++) {
        mock_wait_vq0_pushed(g->mock, i + 1U);
        usb_vq0_evt_hdr_t hdr;
        uint8_t setup[8];
        memcpy(&hdr, g->mock->vq0[i].buf, sizeof(hdr));
        memcpy(setup, g->mock->vq0[i].buf + sizeof(hdr), sizeof(setup));
        g->types[i] = hdr.type;
        if (hdr.type == VPHONE_USB_EVT_RESET) {
            mock_vq1_post_cmd(g->mock, VPHONE_USB_CMD_RESET_COMPLETE, 0U, NULL, 0U);
        } else if (setup[1] == 0x06U && setup[3] == 0x01U) {
            mock_vq1_post_cmd(g->mock, VPHONE_USB_CMD_RESPONSE, 0U, dev_desc, sizeof(dev_desc));
        } else {
            mock_vq1_post_cmd(g->mock, VPHONE_USB_CMD_STALL, 0U, NULL, 0U);
        }
        vphone_usb_vq_notify(g->usb, 1U);
    }
    return NULL;
}

static void test_usb_restore_attach_resets_then_enumerates(void) {
    mock_usb_vq_t mock;
    mock_usb_vq_init(&mock);
    vphone_usb_vq_ops_t ops = { .pop_vq = mock_pop_vq, .push_vq = mock_push_vq };
    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, &ops, &mock);
    assert(usb != NULL);
    for (int i = 0; i < 8; i++) mock_vq0_post(&mock, 128U);

    /* The guest driver had not started when the snapshot was saved: nothing to attach to. */
    vphone_usb_restore_attach(usb, 0x03U, false);
    assert(!vphone_usb_int_ensure_enumerated(usb));

    /* The guest had disabled the controller: the config word survives and the bus stays quiet. */
    vphone_usb_restore_attach(usb, 0x0fU, true);
    assert(vphone_usb_pci_cfg_read(usb, 0U, 4U) == 1U);
    assert(!vphone_usb_int_ensure_enumerated(usb));
    assert(mock.vq0_pushed == 0U);

    /* Running guest, no new DRIVER_OK: bus reset first, then device, language and config descriptors. */
    vphone_usb_restore_attach(usb, 0x0fU, false);
    mock_guest_t guest = { .mock = &mock, .usb = usb, .want = 4U };
    pthread_t th;
    assert(pthread_create(&th, NULL, mock_guest_main, &guest) == 0);
    assert(vphone_usb_int_ensure_enumerated(usb));
    assert(mock.vq0_pushed == guest.want); /* Without the reset the guest thread would wait forever */
    assert(pthread_join(th, NULL) == 0);
    assert(guest.types[0] == VPHONE_USB_EVT_RESET);
    for (uint32_t i = 1U; i < guest.want; i++) assert(guest.types[i] == VPHONE_USB_EVT_TRANSFER);

    vphone_usb_stats_t st;
    vphone_usb_get_stats(usb, &st);
    assert(st.connected && st.vid == 0x05acU && st.pid == 0x12abU && st.resets == 1U);

    /* The reset is owed once. */
    assert(vphone_usb_int_ensure_enumerated(usb));
    assert(mock.vq0_pushed == guest.want);

    vphone_usb_destroy(usb);
    mock_usb_vq_destroy(&mock);
}

/* ---------- Test (j): usbmuxd pair records are saved, read back, replaced and deleted ---------- */

static int pair_client_fd = -1; /* One end of a socket pair, whose peer is this process */

static const char *pair_record_request(vphone_usb_t *usb, const char *type, const char *udid, const char *data) {
    static char reply[1024];
    char xml[1024];
    int n = snprintf(xml, sizeof(xml), "<plist><dict><key>MessageType</key><string>%s</string>", type);
    if (udid) n += snprintf(xml + n, sizeof(xml) - (size_t)n, "<key>PairRecordID</key><string>%s</string>", udid);
    if (data) n += snprintf(xml + n, sizeof(xml) - (size_t)n, "<key>PairRecordData</key>\n\t%s", data);
    snprintf(xml + n, sizeof(xml) - (size_t)n, "<key>DeviceID</key><integer>1</integer></dict></plist>");

    usbmux_client_t *cli = &usb->usbmux_clients[0];
    memset(cli, 0, sizeof(*cli));
    cli->active = true;
    cli->fd = pair_client_fd;
    vphone_usb_int_usbmux_handle_plist_request(usb, cli, pair_client_fd, 7U, xml);

    usbmuxd_hdr_t hdr;
    assert(cli->out_len > sizeof(hdr));
    memcpy(&hdr, cli->out_buf, sizeof(hdr));
    assert(hdr.tag == 7U && hdr.length == cli->out_len); /* Exactly one reply */
    size_t len = cli->out_len - sizeof(hdr);
    assert(len < sizeof(reply));
    memcpy(reply, cli->out_buf + sizeof(hdr), len);
    reply[len] = '\0';
    free(cli->out_buf);
    memset(cli, 0, sizeof(*cli));
    cli->fd = -1;
    return reply;
}

static void test_usbmux_pair_records(void) {
    static const char *const OK = "<integer>0</integer>";
    static const char *const BAD = "<integer>1</integer>";
    static const char *const MISSING = "<integer>2</integer>";
    char root[] = "/tmp/vphone-pair.XXXXXX";
    assert(mkdtemp(root) != NULL);
    char sock[64], dir[64], file[96], victim[64];
    snprintf(sock, sizeof(sock), "%s/mux.sock", root);
    snprintf(dir, sizeof(dir), "%s/PairRecords", root);
    snprintf(file, sizeof(file), "%s/0000FE01AA.plist", dir);
    snprintf(victim, sizeof(victim), "%s/victim", root);

    int ends[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, ends) == 0);
    pair_client_fd = ends[0];

    /* Without a server thread the requests below are the only users of `usb`. */
    vphone_usb_t *usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, NULL, NULL);
    assert(usb != NULL && (usb->usbmuxd_sock_path = strdup(sock)) != NULL);

    /* Nothing is created until there is a record to save. */
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL), MISSING));
    assert(strstr(pair_record_request(usb, "DeletePairRecord", "0000FE01-AA", NULL), OK));
    assert(access(dir, F_OK) != 0);

    /* The record comes back under PairRecordData, whichever way the UDID is written. */
    mode_t mask = umask(0);
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01-AA", "<data>\n\tQUJD\n\tREVG\n\t</data>"), OK));
    umask(mask);
    struct stat st;
    /* The folder is as open as the machine's, but a record holds private keys: it is for this user only. */
    assert(stat(dir, &st) == 0 && (st.st_mode & 07777) == 0777);
    assert(stat(file, &st) == 0 && (st.st_mode & 07777) == 0600);
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL),
                  "<key>PairRecordData</key>\n\t<data>QUJD\n\tREVG\n\t</data>"));
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01AA", NULL), "QUJD"));
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01AAB", NULL), MISSING));

    /* Another process finds it, and saving again replaces it. */
    vphone_usb_destroy(usb);
    usb = vphone_usb_create(NULL, NULL, 0x12345678ULL, NULL, NULL);
    assert(usb != NULL && (usb->usbmuxd_sock_path = strdup(sock)) != NULL);
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL), "QUJD"));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>WFla</data>"), OK));
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL), "<data>WFla</data>"));

    /* Malformed requests are refused and leave the record alone. */
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", NULL), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data></data>"), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>QUJD"), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>QU<x/>JD</data>"), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<string>QUJD</string>"), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", NULL, "<data>QUJD</data>"), BAD));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "", "<data>QUJD</data>"), BAD));
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL), "<data>WFla</data>"));

    /* A client that is not known to be this user or root gets no record and changes none. */
    int unknown[2];
    assert(pipe(unknown) == 0);
    pair_client_fd = unknown[0];
    const char *refused = pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL);
    assert(strstr(refused, BAD) && !strstr(refused, "WFla"));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>QUJD</data>"), BAD));
    assert(strstr(pair_record_request(usb, "DeletePairRecord", "0000FE01AA", NULL), BAD));
    assert(close(unknown[0]) == 0 && close(unknown[1]) == 0);
    pair_client_fd = ends[0];
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01-AA", NULL), "<data>WFla</data>"));

    /* The UDID names a file, so nothing that could be a path passes. */
    assert(strstr(pair_record_request(usb, "SavePairRecord", "../victim", "<data>QUJD</data>"), BAD));
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "a.b", NULL), BAD));
    assert(strstr(pair_record_request(usb, "DeletePairRecord", "-", NULL), BAD));

    assert(strstr(pair_record_request(usb, "DeletePairRecord", "0000FE01-AA", NULL), OK));
    assert(access(file, F_OK) != 0);
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01AA", NULL), MISSING));

    /* A damaged file and a link to somewhere else count as no record; saving replaces the link itself. */
    static const char partial[] = "<key>PairRecordData</key><data>QU";
    static const char whole[] = "<key>PairRecordData</key><data>QUJD</data>";
    FILE *f = fopen(file, "w");
    assert(f != NULL && fputs(partial, f) >= 0 && fclose(f) == 0);
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01AA", NULL), MISSING));
    assert(unlink(file) == 0);
    f = fopen(victim, "w");
    assert(f != NULL && fputs(whole, f) >= 0 && fclose(f) == 0);
    assert(symlink(victim, file) == 0);
    assert(strstr(pair_record_request(usb, "ReadPairRecord", "0000FE01AA", NULL), MISSING));
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>WFla</data>"), OK));
    assert(lstat(file, &st) == 0 && S_ISREG(st.st_mode));
    assert(stat(victim, &st) == 0 && st.st_size == (off_t)strlen(whole));

    /* A record that cannot be written is reported, not silently lost. */
    assert(unlink(file) == 0 && rmdir(dir) == 0); /* No temporary file left behind */
    assert(rename(victim, dir) == 0);
    assert(strstr(pair_record_request(usb, "SavePairRecord", "0000FE01AA", "<data>WFla</data>"), BAD));

    assert(strstr(pair_record_request(usb, "DeletePairRecord", "0000FE01AA", NULL), BAD));

    assert(close(ends[0]) == 0 && close(ends[1]) == 0);
    pair_client_fd = -1;
    vphone_usb_destroy(usb);
    assert(unlink(dir) == 0 && rmdir(root) == 0);
}

int main(void) {
    test_vq_pop_and_push_safety();
    test_usb_late_pause_complete_does_not_abort_inflight_bulk();
    test_usb_vq0_drop_wakes_inflight_ep_in_with_io_error();
    test_usb_vq0_stale_discard_wakes_inflight_bulk();
    test_usb_timed_out_bulk_purges_queued_evt_from_fifo();
    test_usb_mux_close_after_flush_allows_ack_rejects_data();
    test_usb_connect_syn_failure_after_concurrent_establish();
    test_usb_cond_timedwait_clamps_far_deadline();
    test_usb_restore_attach_resets_then_enumerates();
    test_usbmux_pair_records();
    printf("UsbTransportTests: all tests passed\n");
    return 0;
}

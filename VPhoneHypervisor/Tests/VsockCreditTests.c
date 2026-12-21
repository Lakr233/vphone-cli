#define _DARWIN_C_SOURCE
#include <assert.h>
#include <poll.h>
#include <unistd.h>

// Step the worker through POLLOUT, controlled write backpressure/errors, and guest RX kicks.
static int step_poll(struct pollfd *fds, nfds_t count, int timeout);
static ssize_t step_write(int fd, const void *buf, size_t n);
#define poll step_poll
#define write step_write
#include "../vphone_hv_pci_vsock.c"
#undef write
#undef poll

void vphone_hv_qos_apply_role(vphone_hv_qos_role_t role) { (void)role; }

static uint8_t ram[4096 + VSOCK_BUF_ALLOC];
static vphone_pci_bus_t bus;
static vphone_pci_dev_t dev;
static unsigned step;
static bool drain;
static bool single_pollout;
static bool mock_write_active;
static size_t mock_write_budget;
static int mock_write_errno;

static ssize_t step_write(int fd, const void *buf, size_t n) {
    if (!mock_write_active) return write(fd, buf, n);
    if (mock_write_budget > 0U) {
        size_t take = n < mock_write_budget ? n : mock_write_budget;
        mock_write_budget -= take;
        return (ssize_t)take;
    }
    errno = mock_write_errno;
    return -1;
}

static void post(virtq_t *q, uint32_t addr, uint32_t len, uint16_t flags) {
    struct vring_desc *desc = (void *)(ram + q->ring_addr[VQ_DESC]);
    struct vring_avail *avail = (void *)(ram + q->ring_addr[VQ_DRIVER]);
    uint16_t index = avail->idx % q->size;
    desc[index] = (struct vring_desc){addr, len, flags, 0};
    avail->ring[index] = index;
    avail->idx++;
}

static int step_poll(struct pollfd *fds, nfds_t count, int timeout) {
    for (nfds_t i = 0; i < count; i++) fds[i].revents = 0;
    if (single_pollout) {
        if (++step == 1) {
            assert(count == 2 && (fds[1].events & POLLOUT));
            fds[1].revents = POLLOUT;
            return 1;
        }
        dev.u.vsock.stop = true;
        return 0;
    }
    if (++step == 1 && drain) {
        assert(count == 2 && (fds[1].events & POLLOUT));
        fds[1].revents = POLLOUT;
        return 1;
    }
    if (step == 2) {
        // The first descriptor cannot hold a header. The next two are usable.
        post(&dev.vqs[0], 512, 1, VRING_F_WRITE);
        post(&dev.vqs[0], 640, 128, VRING_F_WRITE);
        post(&dev.vqs[0], 768, 128, VRING_F_WRITE);
    }
    // No further RX kick is due. Waiting indefinitely after the short chain stalls.
    if (step == 3) assert(timeout == 0);
    if (step == 5) dev.u.vsock.stop = true;
    return 0;
}

static vsock_conn_t *setup_conn(uint32_t initial) {
    memset(ram, 0, sizeof(ram));
    memset(&dev, 0, sizeof(dev));
    bus.guest_ram = ram;
    bus.dram_size = sizeof(ram);
    dev.bus = &bus;
    dev.device_status = 4;
    dev.vqs[0] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {0, 64, 128}};
    dev.vqs[1] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {256, 320, 384}};
    dev.u.vsock.wakeup_pipe[0] = dev.u.vsock.wakeup_pipe[1] = -1;
    assert(pthread_mutex_init(&dev.lock, NULL) == 0);
    vsock_conn_t *c = &dev.u.vsock.conns[0];
    *c = (vsock_conn_t){.active = true, .local_port = 1339, .peer_port = 88,
                        .fd = open("/dev/null", O_WRONLY), .rx_cnt = initial, .last_cred_rx = initial};
    assert(c->fd >= 0);
    step = 0;
    drain = false;
    single_pollout = false;
    mock_write_active = false;
    mock_write_budget = 0;
    mock_write_errno = EAGAIN;
    return c;
}

static void teardown_conn(vsock_conn_t *c) {
    mock_write_active = false;
    vphone_pci_int_vsock_close_conn_locked(c);
    pthread_mutex_destroy(&dev.lock);
}

static void send_tx(uint16_t op, uint32_t bytes) {
    struct virtio_vsock_hdr *hdr = (void *)(ram + 1024);
    *hdr = (struct virtio_vsock_hdr){.op = op, .src_port = 1339, .dst_port = 88, .len = bytes};
    post(&dev.vqs[1], 1024, (uint32_t)sizeof(*hdr) + bytes, 0);
    pending_irq_t irqs[2];
    uint32_t nirq = 0;
    vphone_pci_int_vsock_handle_tx_locked(&dev, irqs, &nirq, 2);
}

static void check_credit(bool buffered, uint16_t op, uint32_t bytes, uint32_t initial) {
    vsock_conn_t *c = setup_conn(initial);
    drain = buffered;
    if (buffered) {
        assert(vsock_enqueue_out_locked(c, ram + 4096, bytes));
        c->rx_cnt += bytes;
    } else {
        send_tx(op, bytes);
    }
    vsock_worker_main(&dev);
    const struct vring_used *used = (const void *)(ram + 128);
    assert(used->idx == 2 && used->ring[0].len == 0);
    const struct virtio_vsock_hdr *reply = (const void *)(ram + 640);
    assert(used->ring[1].len == sizeof(*reply) && reply->op == VSOCK_OP_CRED_UPD);
    assert(reply->src_port == 88 && reply->dst_port == 1339 && reply->fwd_cnt == (uint32_t)(initial + bytes));
    assert(c->last_cred_rx == reply->fwd_cnt && !c->credit_pending);
    teardown_conn(c);
}

static void check_buffered_fwd_cnt(uint32_t initial) {
    const uint32_t total = 65536U;
    const uint32_t partial = 40000U;
    vsock_conn_t *c = setup_conn(initial);
    const struct vring_used *used = (const void *)(ram + 128);

    // 1. Completely undrained: write returns EAGAIN, payload stays in out_buf.
    mock_write_active = true;
    mock_write_budget = 0U;
    mock_write_errno = EAGAIN;
    post(&dev.vqs[0], 512, 128, VRING_F_WRITE);
    send_tx(VSOCK_OP_RW, total);
    assert(used->idx == 0);
    assert(c->out_len - c->out_off == total);

    // CRED_REQ while completely undrained must report initial, not initial + total.
    send_tx(VSOCK_OP_CRED_REQ, 0U);
    assert(used->idx == 1);
    const struct virtio_vsock_hdr *r0 = (const void *)(ram + 512);
    assert(used->ring[0].len == sizeof(*r0) && r0->op == VSOCK_OP_CRED_UPD);
    assert(r0->fwd_cnt == initial && c->last_cred_rx == initial && !c->credit_pending);

    // 2. Partially drained via POLLOUT: advance fwd_cnt only by drained bytes.
    post(&dev.vqs[0], 640, 128, VRING_F_WRITE);
    mock_write_budget = partial;
    mock_write_errno = EAGAIN;
    single_pollout = true;
    step = 0;
    dev.u.vsock.stop = false;
    vsock_worker_main(&dev);
    assert(used->idx == 2);
    const struct virtio_vsock_hdr *r1 = (const void *)(ram + 640);
    assert(used->ring[1].len == sizeof(*r1) && r1->op == VSOCK_OP_CRED_UPD);
    assert(r1->fwd_cnt == (uint32_t)(initial + partial));
    assert(c->last_cred_rx == (uint32_t)(initial + partial) && !c->credit_pending);
    assert(c->out_len - c->out_off == total - partial);

    // CRED_REQ while still partially drained must still exclude the buffered tail.
    dev.u.vsock.stop = false;
    post(&dev.vqs[0], 768, 128, VRING_F_WRITE);
    send_tx(VSOCK_OP_CRED_REQ, 0U);
    assert(used->idx == 3);
    const struct virtio_vsock_hdr *r2 = (const void *)(ram + 768);
    assert(used->ring[2].len == sizeof(*r2) && r2->op == VSOCK_OP_CRED_UPD);
    assert(r2->fwd_cnt == (uint32_t)(initial + partial));

    // 3. Fully drained via POLLOUT: remaining bytes trigger final CRED_UPD.
    post(&dev.vqs[0], 896, 128, VRING_F_WRITE);
    mock_write_budget = total - partial;
    step = 0;
    dev.u.vsock.stop = false;
    vsock_worker_main(&dev);
    assert(used->idx == 4);
    const struct virtio_vsock_hdr *r3 = (const void *)(ram + 896);
    assert(used->ring[3].len == sizeof(*r3) && r3->op == VSOCK_OP_CRED_UPD);
    assert(r3->fwd_cnt == (uint32_t)(initial + total));
    assert(c->last_cred_rx == (uint32_t)(initial + total) && !c->credit_pending);
    assert(c->out_len == c->out_off);

    teardown_conn(c);
}

static void check_write_failure_rst(uint32_t initial, uint32_t plen, uint32_t partial_ok) {
    vsock_conn_t *c = setup_conn(initial);
    const struct vring_used *used = (const void *)(ram + 128);
    post(&dev.vqs[0], 512, 128, VRING_F_WRITE);
    mock_write_active = true;
    mock_write_budget = partial_ok;
    mock_write_errno = EPIPE;

    send_tx(VSOCK_OP_RW, plen);
    assert(used->idx == 1);
    const struct virtio_vsock_hdr *reply = (const void *)(ram + 512);
    assert(used->ring[0].len == sizeof(*reply) && reply->op == VSOCK_OP_RST);
    assert(reply->fwd_cnt == (uint32_t)(initial + partial_ok));
    assert(!c->active);

    teardown_conn(c);
}

int main(void) {
    check_credit(true, VSOCK_OP_RW, VSOCK_BUF_ALLOC, 0);
    check_credit(true, VSOCK_OP_RW, 17, UINT32_MAX - 8);
    check_credit(false, VSOCK_OP_RW, 65536, UINT32_MAX - 100);
    check_credit(false, VSOCK_OP_CRED_REQ, 0, 100);
    check_buffered_fwd_cnt(20U);
    check_buffered_fwd_cnt(UINT32_MAX - 10U);
    check_write_failure_rst(20U, 17U, 0U);
    check_write_failure_rst(20U, 17U, 5U);
    check_write_failure_rst(UINT32_MAX - 8U, 17U, 5U);
    puts("VSOCK credit recovery passed");
}

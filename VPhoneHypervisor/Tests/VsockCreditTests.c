#define _DARWIN_C_SOURCE
#include <assert.h>
#include <poll.h>

// Step the worker through POLLOUT and a later guest RX kick without timing a thread.
static int step_poll(struct pollfd *fds, nfds_t count, int timeout);
#define poll step_poll
#include "../vphone_hv_pci_vsock.c"
#undef poll

void vphone_hv_qos_apply_role(vphone_hv_qos_role_t role) { (void)role; }

static uint8_t ram[4096 + VSOCK_BUF_ALLOC];
static vphone_pci_bus_t bus;
static vphone_pci_dev_t dev;
static unsigned step;
static bool drain;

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

static void check_credit(bool buffered, uint16_t op, uint32_t bytes, uint32_t initial) {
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
    drain = buffered;
    if (buffered) {
        assert(vsock_enqueue_out_locked(c, ram + 4096, bytes));
        c->rx_cnt += bytes;
    } else {
        struct virtio_vsock_hdr *hdr = (void *)(ram + 1024);
        *hdr = (struct virtio_vsock_hdr){.op = op, .src_port = 1339, .dst_port = 88, .len = bytes};
        post(&dev.vqs[1], 1024, sizeof(*hdr) + bytes, 0);
        pending_irq_t irqs[2];
        uint32_t nirq = 0;
        vphone_pci_int_vsock_handle_tx_locked(&dev, irqs, &nirq, 2);
    }
    vsock_worker_main(&dev);
    const struct vring_used *used = (const void *)(ram + 128);
    assert(used->idx == 2 && used->ring[0].len == 0);
    const struct virtio_vsock_hdr *reply = (const void *)(ram + 640);
    assert(used->ring[1].len == sizeof(*reply) && reply->op == VSOCK_OP_CRED_UPD);
    assert(reply->src_port == 88 && reply->dst_port == 1339 && reply->fwd_cnt == initial + bytes);
    assert(c->last_cred_rx == reply->fwd_cnt && !c->credit_pending);
    vphone_pci_int_vsock_close_conn_locked(c);
    pthread_mutex_destroy(&dev.lock);
}

int main(void) {
    check_credit(true, VSOCK_OP_RW, VSOCK_BUF_ALLOC, 0);
    check_credit(true, VSOCK_OP_RW, 17, UINT32_MAX - 8);
    check_credit(false, VSOCK_OP_RW, 65536, UINT32_MAX - 100);
    check_credit(false, VSOCK_OP_CRED_REQ, 0, 100);
    puts("VSOCK credit recovery passed");
}

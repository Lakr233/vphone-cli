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
static bool mock_track_qos;
static uint32_t last_noted_port;
static uint64_t last_poll_deadline;
bool vphone_hv_qos_tracks_vphoned(void) { return mock_track_qos; }
void vphone_hv_qos_register_preview(int wake_fd) { (void)wake_fd; }
uint64_t vphone_hv_qos_note_request(uint32_t guest_port) {
    last_noted_port = guest_port;
    return guest_port == 1339U ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5800000000ULL : 0ULL;
}
int vphone_hv_qos_poll_timeout(int timeout_ms, uint64_t reply_deadline, bool stopping) {
    if (!stopping) last_poll_deadline = reply_deadline;
    return timeout_ms;
}
bool vphone_hv_g_snap_restoring = false;
static int (*custom_step_poll)(struct pollfd *fds, nfds_t count, int timeout);

static uint8_t ram[4096 + VSOCK_BUF_ALLOC];
static vphone_pci_bus_t bus;
static vphone_pci_dev_t dev;
static unsigned step;
static bool drain;
static bool single_pollout;
static bool mock_poll_active = true;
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
    if (custom_step_poll) return custom_step_poll(fds, count, timeout);
    if (!mock_poll_active) return poll(fds, count, timeout);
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
    vphone_pci_int_vsock_close_conn_locked(c, NULL);
    pthread_mutex_destroy(&dev.lock);
}

static void send_tx(uint16_t op, uint32_t bytes) {
    struct virtio_vsock_hdr *hdr = (void *)(ram + 1024);
    *hdr = (struct virtio_vsock_hdr){.op = op, .src_port = 1339, .dst_port = 88, .len = bytes};
    post(&dev.vqs[1], 1024, (uint32_t)sizeof(*hdr) + bytes, 0);
    pending_irq_t irqs[2];
    uint32_t nirq = 0;
    vphone_pci_int_vsock_handle_tx_locked(&dev, irqs, &nirq, 2, NULL, NULL, 0U);
}

static void check_pending_reply(void) {
    vsock_conn_t *c = setup_conn(0);
    c->reply_deadline = 123;
    send_tx(VSOCK_OP_CRED_UPD, 0);
    assert(c->reply_deadline == 123);
    send_tx(VSOCK_OP_RW, 1);
    assert(!c->reply_deadline);
    teardown_conn(c);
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

enum { PEER_QSIZE = 8, PEER_SLOT = 256 };
struct peer_queue {
    struct vring_desc desc[PEER_QSIZE];
    uint16_t flags, avail, ring[PEER_QSIZE], used_event;
    uint16_t used_flags, used;
    struct vring_used_elem results[PEER_QSIZE];
    uint16_t avail_event;
    uint8_t data[PEER_QSIZE][PEER_SLOT];
};

static void expect_peer_pkt(struct peer_queue *q, unsigned index, uint16_t op, const void *bytes, unsigned len) {
    for (unsigned i = 0; ; ++i) {
        assert(i < 1000);
        pthread_mutex_lock(&dev.lock);
        if (q->used > index) {
            struct virtio_vsock_hdr hdr;
            memcpy(&hdr, q->data[index], sizeof(hdr));
            assert(hdr.op == op && hdr.len == len);
            assert(!len || !memcmp(q->data[index] + sizeof(hdr), bytes, len));
            pthread_mutex_unlock(&dev.lock);
            return;
        }
        pthread_mutex_unlock(&dev.lock);
        usleep(1000);
    }
}

static void send_peer_tx(struct peer_queue *q, uint16_t op, uint32_t alloc, uint32_t fwd) {
    pthread_mutex_lock(&dev.lock);
    struct virtio_vsock_hdr hdr = {3, 2, 1339, 40000, op == VSOCK_OP_RW ? 1U : 0U,
                                   VSOCK_STREAM, op, op == VSOCK_OP_SHUT ? 2U : 0U, alloc, fwd};
    memcpy(q->data[q->avail], &hdr, sizeof(hdr));
    q->data[q->avail++][sizeof(hdr)] = 'T';
    pending_irq_t irqs[4];
    uint32_t nirq = 0;
    vphone_pci_int_vsock_handle_tx_locked(&dev, irqs, &nirq, 4, NULL, NULL, 0U);
    assert(q->used == q->avail);
    pthread_mutex_unlock(&dev.lock);
}

static void check_peer_credit_worker(uint16_t update, uint32_t base) {
    enum { WINDOW = 512 * 1024 };
    struct peer_queue *queues = calloc(2, sizeof(*queues));
    assert(queues);
    memset(&bus, 0, sizeof(bus));
    memset(&dev, 0, sizeof(dev));
    bus.guest_ram = (uint8_t *)queues;
    bus.dram_size = 2 * sizeof(*queues);
    assert(pthread_mutex_init(&bus.quiesce_lock, NULL) == 0);
    assert(pthread_cond_init(&bus.quiesce_cv, NULL) == 0);
    dev.bus = &bus;
    dev.device_status = 4;
    assert(pthread_mutex_init(&dev.lock, NULL) == 0);
    assert(pipe(dev.u.vsock.wakeup_pipe) == 0);
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev.u.vsock.wakeup_pipe[i], F_GETFL, 0);
        assert(fl >= 0 && fcntl(dev.u.vsock.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK) == 0);
    }
    for (unsigned q = 0; q < 2; ++q) {
        size_t qbase = q * sizeof(*queues);
        bool rx = (q == 0);
        for (unsigned i = 0; i < PEER_QSIZE; ++i) {
            queues[q].ring[i] = i;
            queues[q].desc[i] = (struct vring_desc){
                qbase + offsetof(struct peer_queue, data) + i * PEER_SLOT, PEER_SLOT, rx ? VRING_F_WRITE : 0, 0
            };
        }
        queues[q].avail = rx ? PEER_QSIZE : 0;
        dev.vqs[q] = (virtq_t){
            .size = PEER_QSIZE, .enable = 1,
            .ring_addr = {
                qbase,
                qbase + offsetof(struct peer_queue, flags),
                qbase + offsetof(struct peer_queue, used_flags)
            }
        };
    }

    int pair[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    assert(fcntl(pair[0], F_SETFL, O_NONBLOCK) == 0);
    mock_poll_active = false;
    mock_write_active = false;

    dev.u.vsock.conns[0] = (vsock_conn_t){
        .active = true, .fd = pair[0], .local_cid = 3, .peer_cid = 2,
        .local_port = 1339, .peer_port = 40000, .peer_buf_alloc = WINDOW,
        .peer_fwd_cnt = base, .tx_cnt = base + WINDOW - 50
    };
    pthread_t worker;
    assert(pthread_create(&worker, NULL, vsock_worker_main, &dev) == 0);

    uint8_t frames[87 + 16];
    for (unsigned i = 0; i < sizeof(frames); ++i) frames[i] = (uint8_t)i;
    assert(write(pair[1], frames, sizeof(frames)) == sizeof(frames));

    expect_peer_pkt(&queues[0], 0, VSOCK_OP_RW, frames, 50);
    expect_peer_pkt(&queues[0], 1, VSOCK_OP_CRED_REQ, NULL, 0);

    send_peer_tx(&queues[1], update, WINDOW, base);
    if (update == VSOCK_OP_RW) {
        char byte = 0;
        assert(read(pair[1], &byte, 1) == 1 && byte == 'T');
    }

    send_peer_tx(&queues[1], update, WINDOW, base + WINDOW);
    expect_peer_pkt(&queues[0], 2, VSOCK_OP_RW, frames + 50, sizeof(frames) - 50);

    uint16_t tail_op = (update == VSOCK_OP_SHUT) ? VSOCK_OP_SHUT : VSOCK_OP_RW;
    send_peer_tx(&queues[1], tail_op, 0, base + WINDOW + 53);
    assert(write(pair[1], frames, 1) == 1);
    expect_peer_pkt(&queues[0], 3, VSOCK_OP_CRED_REQ, NULL, 0);

    send_peer_tx(&queues[1], tail_op, 1, base + WINDOW + 53);
    expect_peer_pkt(&queues[0], 4, VSOCK_OP_RW, frames, 1);

    pthread_mutex_lock(&dev.lock);
    dev.u.vsock.stop = true;
    vphone_pci_int_vsock_wakeup_worker(&dev);
    pthread_mutex_unlock(&dev.lock);
    pthread_join(worker, NULL);
    pthread_mutex_lock(&dev.lock);
    vsock_credit_log_t close_log;
    bool logged = vphone_pci_int_vsock_close_conn_locked(&dev.u.vsock.conns[0], &close_log);
    pthread_mutex_unlock(&dev.lock);
    assert(logged && close_log.credit_requests >= 2U && close_log.piggyback_updates >= 1U);
    close(dev.u.vsock.wakeup_pipe[0]);
    close(dev.u.vsock.wakeup_pipe[1]);
    close(pair[1]);
    pthread_mutex_destroy(&dev.lock);
    pthread_cond_destroy(&bus.quiesce_cv);
    pthread_mutex_destroy(&bus.quiesce_lock);
    free(queues);
    mock_poll_active = true;
}


static int restore_defer_fd_1339 = -1;
static int restore_defer_fd_other = -1;
static unsigned restore_defer_step;

static int step_poll_restore_defer(struct pollfd *fds, nfds_t count, int timeout) {
    bool has_1339 = false, has_other = false;
    for (nfds_t i = 0; i < count; i++) {
        if (fds[i].fd == restore_defer_fd_1339) has_1339 = true;
        if (fds[i].fd == restore_defer_fd_other) has_other = true;
    }
    if (restore_defer_step == 0) {
        assert(!has_1339);
        assert(has_other);
        assert(timeout > 0 && timeout <= 1400);
        pthread_mutex_lock(&dev.lock);
        dev.device_status = 0x04U;
        dev.vqs[0].enable = 1;
        dev.vqs[1].enable = 1;
        post(&dev.vqs[0], 4096U, 256U, VRING_F_WRITE);
        pthread_mutex_unlock(&dev.lock);
        restore_defer_step++;
        return 0;
    }
    assert(has_1339);
    assert(has_other);
    pthread_mutex_lock(&dev.lock);
    dev.u.vsock.stop = true;
    pthread_mutex_unlock(&dev.lock);
    return 0;
}

static void check_restore_listener_deferral(void) {
    int p1[2], p2[2];
    assert(pipe(p1) == 0 && pipe(p2) == 0);
    memset(ram, 0, sizeof(ram));
    memset(&bus, 0, sizeof(bus));
    memset(&dev, 0, sizeof(dev));
    bus.guest_ram = ram;
    bus.dram_base = 0;
    bus.dram_size = sizeof(ram);
    pthread_mutex_init(&bus.quiesce_lock, NULL);
    pthread_cond_init(&bus.quiesce_cv, NULL);
    dev.bus = &bus;
    dev.vqs[0] = (virtq_t){.size = 4, .enable = 0, .ring_addr = {0, 64, 128}};
    dev.vqs[1] = (virtq_t){.size = 4, .enable = 0, .ring_addr = {256, 320, 384}};
    pthread_mutex_init(&dev.lock, NULL);
    assert(pipe(dev.u.vsock.wakeup_pipe) == 0);
    dev.u.vsock.listeners[0] = (vsock_listener_t){ .active = true, .listen_fd = p1[0], .guest_port = 1339U };
    dev.u.vsock.listeners[1] = (vsock_listener_t){ .active = true, .listen_fd = p2[0], .guest_port = 2222U };

    restore_defer_fd_1339 = p1[0];
    restore_defer_fd_other = p2[0];
    restore_defer_step = 0;
    vphone_hv_g_snap_restoring = true;
    custom_step_poll = step_poll_restore_defer;
    vsock_worker_main(&dev);
    custom_step_poll = NULL;
    vphone_hv_g_snap_restoring = false;
    assert(restore_defer_step == 1);

    close(dev.u.vsock.wakeup_pipe[0]);
    close(dev.u.vsock.wakeup_pipe[1]);
    close(p1[0]); close(p1[1]);
    close(p2[0]); close(p2[1]);
    pthread_mutex_destroy(&dev.lock);
    pthread_cond_destroy(&bus.quiesce_cv);
    pthread_mutex_destroy(&bus.quiesce_lock);
}

static int race_listen_fd = -1;
static unsigned race_step;

static int step_poll_accept_vq_race(struct pollfd *fds, nfds_t count, int timeout) {
    (void)timeout;
    if (race_step == 0) {
        nfds_t li_idx = count;
        for (nfds_t i = 0; i < count; i++) {
            fds[i].revents = 0;
            if (fds[i].fd == race_listen_fd) li_idx = i;
        }
        assert(li_idx < count);
        /* Simulate an earlier completion draining the last RX descriptor after poll(). */
        pthread_mutex_lock(&dev.lock);
        dev.vqs[0].last_avail_idx++;
        pthread_mutex_unlock(&dev.lock);
        fds[li_idx].revents = POLLIN;
        race_step++;
        return 1;
    }
    pthread_mutex_lock(&dev.lock);
    dev.u.vsock.stop = true;
    pthread_mutex_unlock(&dev.lock);
    return 0;
}

static void check_accept_rx_vq_race_guard(void) {
    char sock_path[] = "/tmp/vphone-vsock-race-XXXXXX";
    int tmpfd = mkstemp(sock_path);
    assert(tmpfd >= 0);
    close(tmpfd);
    unlink(sock_path);

    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(lfd >= 0);
    struct sockaddr_un addr = {0};
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);
    assert(bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(lfd, 4) == 0);

    int cfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(cfd >= 0);
    assert(connect(cfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);

    memset(ram, 0, sizeof(ram));
    memset(&bus, 0, sizeof(bus));
    memset(&dev, 0, sizeof(dev));
    bus.guest_ram = ram;
    bus.dram_base = 0;
    bus.dram_size = sizeof(ram);
    pthread_mutex_init(&bus.quiesce_lock, NULL);
    pthread_cond_init(&bus.quiesce_cv, NULL);
    dev.bus = &bus;
    dev.device_status = 0x04U;
    dev.vqs[0] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {0, 64, 128}};
    dev.vqs[1] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {256, 320, 384}};
    post(&dev.vqs[0], 4096U, 256U, VRING_F_WRITE);
    pthread_mutex_init(&dev.lock, NULL);
    assert(pipe(dev.u.vsock.wakeup_pipe) == 0);
    dev.u.vsock.listeners[0] = (vsock_listener_t){ .active = true, .listen_fd = lfd, .guest_port = 1339U };

    race_listen_fd = lfd;
    race_step = 0;
    custom_step_poll = step_poll_accept_vq_race;
    vsock_worker_main(&dev);
    custom_step_poll = NULL;
    assert(race_step == 1);
    assert(!dev.u.vsock.conns[0].active);

    /* Client must still be queued in the kernel backlog, not accepted and dropped. */
    assert(fcntl(lfd, F_SETFL, O_NONBLOCK) == 0);
    int accepted = accept(lfd, NULL, NULL);
    assert(accepted >= 0);
    close(accepted);

    close(cfd);
    close(lfd);
    unlink(sock_path);
    close(dev.u.vsock.wakeup_pipe[0]);
    close(dev.u.vsock.wakeup_pipe[1]);
    pthread_mutex_destroy(&dev.lock);
    pthread_cond_destroy(&bus.quiesce_cv);
    pthread_mutex_destroy(&bus.quiesce_lock);
}

static int handshake_step;
static int step_poll_connecting_qos(struct pollfd *fds, nfds_t count, int timeout) {
    (void)timeout;
    for (nfds_t i = 0; i < count; i++) fds[i].revents = 0;
    if (++handshake_step == 1) {
        assert(last_poll_deadline == 0ULL);
        for (nfds_t i = 0; i < count; i++) {
            if (fds[i].fd == dev.u.vsock.listeners[0].listen_fd) {
                fds[i].revents = POLLIN;
                return 1;
            }
        }
        assert(false);
    }
    /* On the next poll cycle, the accepted connection is still connecting,
     * and its reply_deadline must be passed to QoS bounded by the 2 s connect timeout. */
    assert(dev.u.vsock.conns[0].active && dev.u.vsock.conns[0].connecting);
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    assert(last_noted_port == 1339U);
    assert(last_poll_deadline > now && last_poll_deadline <= now + 2000000000ULL);
    dev.u.vsock.stop = true;
    return 0;
}

static void check_connecting_qos_deadline(void) {
    char sock_path[104];
    snprintf(sock_path, sizeof(sock_path), "/tmp/vphone-vsock-qos-%d.sock", (int)getpid());
    unlink(sock_path);
    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(lfd >= 0);
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    strlcpy(addr.sun_path, sock_path, sizeof(addr.sun_path));
    assert(bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    assert(listen(lfd, 4) == 0);
    int cfd = socket(AF_UNIX, SOCK_STREAM, 0);
    assert(cfd >= 0);
    assert(connect(cfd, (struct sockaddr *)&addr, sizeof(addr)) == 0);

    memset(ram, 0, sizeof(ram));
    memset(&bus, 0, sizeof(bus));
    memset(&dev, 0, sizeof(dev));
    bus.guest_ram = ram;
    bus.dram_size = sizeof(ram);
    pthread_mutex_init(&bus.quiesce_lock, NULL);
    pthread_cond_init(&bus.quiesce_cv, NULL);
    dev.bus = &bus;
    dev.device_status = 0x04U;
    dev.vqs[0] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {0, 64, 128}};
    dev.vqs[1] = (virtq_t){.size = 4, .enable = 1, .ring_addr = {256, 320, 384}};
    post(&dev.vqs[0], 4096U, 256U, VRING_F_WRITE);
    pthread_mutex_init(&dev.lock, NULL);
    assert(pipe(dev.u.vsock.wakeup_pipe) == 0);
    dev.u.vsock.listeners[0] = (vsock_listener_t){ .active = true, .listen_fd = lfd, .guest_port = 1339U };

    mock_track_qos = true;
    last_noted_port = 0;
    last_poll_deadline = 0;
    handshake_step = 0;
    custom_step_poll = step_poll_connecting_qos;
    vsock_worker_main(&dev);
    custom_step_poll = NULL;
    mock_track_qos = false;
    assert(handshake_step == 2);

    vphone_pci_int_vsock_close_conn_locked(&dev.u.vsock.conns[0], NULL);
    assert(dev.u.vsock.conns[0].reply_deadline == 0ULL);
    close(cfd);
    close(lfd);
    unlink(sock_path);
    close(dev.u.vsock.wakeup_pipe[0]);
    close(dev.u.vsock.wakeup_pipe[1]);
    pthread_mutex_destroy(&dev.lock);
    pthread_cond_destroy(&bus.quiesce_cv);
    pthread_mutex_destroy(&bus.quiesce_lock);
}

int main(void) {
    check_pending_reply();
    check_connecting_qos_deadline();
    check_restore_listener_deferral();
    check_accept_rx_vq_race_guard();
    check_credit(true, VSOCK_OP_RW, VSOCK_BUF_ALLOC, 0);
    check_credit(true, VSOCK_OP_RW, 17, UINT32_MAX - 8);
    check_credit(false, VSOCK_OP_RW, 65536, UINT32_MAX - 100);
    check_credit(false, VSOCK_OP_CRED_REQ, 0, 100);
    check_buffered_fwd_cnt(20U);
    check_buffered_fwd_cnt(UINT32_MAX - 10U);
    check_write_failure_rst(20U, 17U, 0U);
    check_write_failure_rst(20U, 17U, 5U);
    check_write_failure_rst(UINT32_MAX - 8U, 17U, 5U);
    check_peer_credit_worker(VSOCK_OP_RW, 0);
    check_peer_credit_worker(VSOCK_OP_CRED_UPD, UINT32_MAX - 100);
    check_peer_credit_worker(VSOCK_OP_SHUT, 0);
    puts("VSOCK credit recovery passed");
}

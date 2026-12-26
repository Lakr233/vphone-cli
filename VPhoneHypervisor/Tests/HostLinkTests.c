#include "../vphone_hv_host_link.c"

/* The host link's switch, DHCP answers, adapter requests and backpressure, without a client or a
 * guest: the three ports are socket pairs and the USB/IP side is called directly. */

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

static const uint8_t k_guest[6] = {0xfa, 0x6e, 0x55, 0xff, 0x34, 0x91};
static const uint8_t k_adapter[6] = {0xfa, 0x6e, 0x55, 0xff, 0x34, 0x90};

static int g_done_result = -1;
static uint32_t g_done_len;
static int g_dones;
static void on_done(void *token, vphone_usb_ip_result_t result, uint32_t length) {
    (void)token;
    g_done_result = (int)result;
    g_done_len = length;
    g_dones++;
}

static ssize_t take(int fd, uint8_t *buf, size_t cap) { return recv(fd, buf, cap, MSG_DONTWAIT); }

typedef struct {
    host_link_t l;
    int stack[2]; /* [0] the link's, [1] the userspace network's */
    int guest[2]; /* [0] the link's, [1] virtio-net's */
} world_t;

static void world_init(world_t *w, uint8_t third_octet, int guest_buffer) {
    memset(w, 0, sizeof(*w));
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, w->stack) == 0);
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, w->guest) == 0);
    for (int i = 0; i < 2; i++) { socket_buffers(w->stack[i]); socket_buffers(w->guest[i]); } /* as attach does */
    if (guest_buffer) {
        CHECK(setsockopt(w->guest[0], SOL_SOCKET, SO_SNDBUF, &guest_buffer, sizeof(guest_buffer)) == 0);
        CHECK(setsockopt(w->guest[1], SOL_SOCKET, SO_RCVBUF, &guest_buffer, sizeof(guest_buffer)) == 0);
    }
    host_link_t *l = &w->l;
    l->queue = calloc(LINK_QUEUE_FRAMES, sizeof(*l->queue));
    l->stack_hold = malloc(LINK_HOLD_MAX);
    l->stack_fd = w->stack[0];
    l->guest_fd = w->guest[0];
    memcpy(l->guest_mac, k_guest, 6);
    memcpy(l->adapter_mac, k_adapter, 6);
    vphone_host_link_config_t cfg = { 1, (192U << 24) | (168U << 16) | ((uint32_t)third_octet << 8) | 2U,
                                      (192U << 24) | (168U << 16) | ((uint32_t)third_octet << 8) | 1U, 24 };
    wr32be(l->addresses.mac, cfg.mac_address);
    wr32be(l->addresses.server, cfg.server_address);
    wr32be(l->addresses.netmask, 0xffffff00U);
    l->client = (vphone_usb_ip_t *)1; /* adapter_up() only checks that there is one */
    l->imported = true;
    l->configuration = 1;
    l->data_alt = 1;
}

static void world_free(world_t *w) {
    for (int i = 0; i < 2; i++) { close(w->stack[i]); close(w->guest[i]); }
    free(w->l.queue);
    free(w->l.stack_hold);
}

static uint32_t dhcp_request(uint8_t *d, uint8_t type, const uint8_t *requested) {
    memset(d, 0, 342);
    memset(d, 0xff, 6);
    memcpy(d + 6, k_adapter, 6);
    d[12] = 0x08;
    uint8_t *ip = d + 14, *udp = ip + 20, *b = udp + 8;
    ip[0] = 0x45; ip[9] = 17; memset(ip + 16, 0xff, 4);
    wr16be(udp, 68); wr16be(udp + 2, 67);
    b[0] = 1; b[1] = 1; b[2] = 6; b[4] = 0xde; b[5] = 0xad; b[6] = 0xbe; b[7] = 0xef;
    memcpy(b + 28, k_adapter, 6);
    memcpy(b + 236, k_dhcp_cookie, 4);
    uint8_t *o = b + 240;
    *o++ = 53; *o++ = 1; *o++ = type;
    if (requested) { *o++ = 50; *o++ = 4; memcpy(o, requested, 4); o += 4; }
    *o = 255;
    return 342;
}

static void test_dhcp(void) {
    world_t w;
    world_init(&w, 70, 0);
    host_link_t *l = &w.l;
    uint8_t d[342], buf[2048], in[2048];

    /* DISCOVER: an OFFER of the subnet's .2, nothing for the guest */
    CHECK(from_mac(l, d, dhcp_request(d, 1, NULL)));
    CHECK(l->queue_count == 1);
    CHECK(take(w.guest[1], buf, sizeof(buf)) < 0);
    const link_frame_t *r = &l->queue[l->queue_head];
    CHECK(r->length == 342);
    const uint8_t *rip = r->bytes + 14, *rb = rip + 28;
    CHECK(ip_checksum(rip, 20) == 0);
    CHECK(memcmp(rip + 12, (uint8_t[]){192, 168, 70, 1}, 4) == 0);
    CHECK(rb[0] == 2 && memcmp(rb + 4, d + 42 + 4, 4) == 0 && memcmp(rb + 16, (uint8_t[]){192, 168, 70, 2}, 4) == 0);
    CHECK(memcmp(rb + 28, k_adapter, 6) == 0 && rb[240] == 53 && rb[242] == 2);
    bool mask = false;
    for (int off = 240; rb[off] != 255; off += 2 + rb[off + 1]) {
        CHECK(rb[off] != 3 && rb[off] != 6); /* no router, no DNS server */
        if (rb[off] == 1) mask = memcmp(rb + off + 2, (uint8_t[]){255, 255, 255, 0}, 4) == 0;
    }
    CHECK(mask);

    /* a held read takes it */
    CHECK(device_transfer(l, EP_DATA_IN, in, sizeof(in), on_done, NULL));
    CHECK(l->data_read.busy);
    deliver(l);
    CHECK(g_done_result == VPHONE_USB_IP_MOVED && g_done_len == 342 && l->queue_count == 0 && !l->data_read.busy);

    /* REQUEST for .2: ACK; for another address: NAK */
    CHECK(from_mac(l, d, dhcp_request(d, 3, (uint8_t[]){192, 168, 70, 2})));
    CHECK(l->queue_count == 1 && l->queue[l->queue_head].bytes[14 + 28 + 242] == 5);
    l->queue_head = l->queue_count = 0;
    CHECK(from_mac(l, d, dhcp_request(d, 3, (uint8_t[]){192, 168, 127, 2})));
    CHECK(l->queue_count == 1 && l->queue[l->queue_head].bytes[14 + 28 + 242] == 6);
    world_free(&w);
}

static void test_switch(void) {
    world_t w;
    world_init(&w, 127, 0);
    host_link_t *l = &w.l;
    uint8_t f[60] = {0}, buf[2048], in[2048];
    static const uint8_t gw[6] = {0x02, 0, 0, 0, 0, 1};

    /* the Mac to the guest: the guest only; to the gateway: nowhere */
    memcpy(f, k_guest, 6); memcpy(f + 6, k_adapter, 6); f[12] = 0x08;
    CHECK(from_mac(l, f, sizeof(f)));
    CHECK(take(w.guest[1], buf, sizeof(buf)) == 60);
    CHECK(take(w.stack[1], buf, sizeof(buf)) < 0);
    memcpy(f, gw, 6);
    CHECK(from_mac(l, f, sizeof(f)));
    CHECK(take(w.guest[1], buf, sizeof(buf)) < 0 && take(w.stack[1], buf, sizeof(buf)) < 0);

    /* the guest's broadcast: both; to the Mac: the Mac only; to the gateway: the network only */
    memset(f, 0xff, 6); memcpy(f + 6, k_guest, 6); f[13] = 0x06;
    from_guest(l, f, sizeof(f));
    CHECK(take(w.stack[1], buf, sizeof(buf)) == 60 && l->queue_count == 1);
    l->queue_head = l->queue_count = 0;
    memcpy(f, k_adapter, 6);
    from_guest(l, f, sizeof(f));
    CHECK(take(w.stack[1], buf, sizeof(buf)) < 0 && l->queue_count == 1);
    l->queue_head = l->queue_count = 0;
    memcpy(f, gw, 6);
    from_guest(l, f, sizeof(f));
    CHECK(take(w.stack[1], buf, sizeof(buf)) == 60 && l->queue_count == 0);

    /* with the adapter off, nothing is queued for the Mac */
    l->data_alt = 0;
    memset(f, 0xff, 6);
    from_guest(l, f, sizeof(f));
    CHECK(take(w.stack[1], buf, sizeof(buf)) == 60 && l->queue_count == 0);
    l->data_alt = 1;

    /* a frame longer than the host's read is split across reads */
    uint8_t big[1514];
    memset(big, 0x5a, sizeof(big)); memcpy(big, k_adapter, 6); memcpy(big + 6, k_guest, 6);
    from_guest(l, big, sizeof(big));
    CHECK(device_transfer(l, EP_DATA_IN, in, 1024, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 1024 && l->queue_count == 1);
    CHECK(device_transfer(l, EP_DATA_IN, in, 1024, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 490 && l->queue_count == 0);
    world_free(&w);
}

/* A frame that fills a read in whole packets is ended by an empty read, and nothing else is. */
static void test_zero_length(void) {
    world_t w;
    world_init(&w, 127, 0);
    host_link_t *l = &w.l;
    uint8_t f[1024], small[60] = {0}, in[2048];
    memset(f, 0x5a, sizeof(f)); memcpy(f, k_adapter, 6); memcpy(f + 6, k_guest, 6);
    memcpy(small, k_adapter, 6); memcpy(small + 6, k_guest, 6);

    /* one read of the frame's own length, then an empty one, then the next frame */
    from_guest(l, f, sizeof(f));
    from_guest(l, small, sizeof(small));
    CHECK(device_transfer(l, EP_DATA_IN, in, 1024, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 1024 && l->queue_count == 1);
    CHECK(device_transfer(l, EP_DATA_IN, in, 1024, on_done, NULL)); deliver(l);
    CHECK(g_done_result == VPHONE_USB_IP_MOVED && g_done_len == 0 && l->queue_count == 1);
    CHECK(device_transfer(l, EP_DATA_IN, in, 1024, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 60 && l->queue_count == 0);

    /* split across full reads: the empty read comes after the last part */
    from_guest(l, f, sizeof(f));
    CHECK(device_transfer(l, EP_DATA_IN, in, 512, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 512 && l->queue_count == 1);
    CHECK(device_transfer(l, EP_DATA_IN, in, 512, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 512 && l->queue_count == 0 && l->zero_length_due);
    g_dones = 0;
    CHECK(device_transfer(l, EP_DATA_IN, in, 512, on_done, NULL)); deliver(l);
    CHECK(g_dones == 1 && g_done_len == 0 && !l->zero_length_due);

    /* a read longer than the frame ends short: nothing more */
    from_guest(l, f, sizeof(f));
    CHECK(device_transfer(l, EP_DATA_IN, in, sizeof(in), on_done, NULL)); deliver(l);
    CHECK(g_done_len == 1024 && !l->zero_length_due);
    g_dones = 0;
    CHECK(device_transfer(l, EP_DATA_IN, in, sizeof(in), on_done, NULL)); deliver(l);
    CHECK(g_dones == 0 && l->data_read.busy);
    CHECK(set_interface(l, 1, 0) && !l->data_read.busy); /* macOS turns the adapter off: the read ends */
    world_free(&w);
}

static void test_adapter_requests(void) {
    world_t w;
    world_init(&w, 127, 0);
    host_link_t *l = &w.l;
    uint8_t data[256], in[64];
    device_control(l, (uint8_t[]){0x80, 0x06, 0x00, 0x02, 0, 0, 0xff, 0}, data, on_done, NULL);
    CHECK(g_done_result == VPHONE_USB_IP_MOVED && g_done_len == 80 && data[2] == 80);
    device_control(l, (uint8_t[]){0x80, 0x06, 0x04, 0x03, 0x09, 0x04, 0xff, 0}, data, on_done, NULL);
    CHECK(g_done_len == 26 && data[2] == 'F' && data[4] == 'A' && data[24] == '0'); /* FA6E55FF3490 */
    l->data_alt = 0;
    device_control(l, (uint8_t[]){0x01, 0x0b, 0x01, 0x00, 0x01, 0x00, 0, 0}, data, on_done, NULL);
    CHECK(g_done_result == VPHONE_USB_IP_MOVED && l->data_alt == 1 && l->notices_count == 2);
    CHECK(device_transfer(l, EP_NOTIFY, in, 16, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 8 && in[0] == 0xa1 && in[1] == 0x00 && in[2] == 1);
    CHECK(device_transfer(l, EP_NOTIFY, in, 16, on_done, NULL)); deliver(l);
    CHECK(g_done_len == 16 && in[1] == 0x2a);
    device_control(l, (uint8_t[]){0x80, 0x06, 0x00, 0x06, 0, 0, 10, 0}, data, on_done, NULL);
    CHECK(g_done_result == VPHONE_USB_IP_STALLED);
    world_free(&w);
}

/* Frames for the Mac wait in the guest's socket while the queue is full, and only past the stall
 * limit are they dropped. */
static void test_mac_backpressure(void) {
    world_t w;
    world_init(&w, 127, 0);
    host_link_t *l = &w.l;
    uint8_t f[100] = {0}, buf[LINK_READ_SIZE], in[2048];
    memcpy(f, k_adapter, 6); memcpy(f + 6, k_guest, 6); f[12] = 0x08;
    for (int i = 0; i < LINK_QUEUE_FRAMES + 10; i++) CHECK(send(w.guest[1], f, sizeof(f), 0) == sizeof(f));
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    CHECK(l->queue_count == LINK_QUEUE_FRAMES && l->dropped_to_mac == 0);
    CHECK(mac_queue_blocks(l));
    drain_socket(l, &l->guest_fd, POLLIN, true, buf); /* reads nothing */
    CHECK(l->dropped_to_mac == 0);

    /* the host reads one: room for one more */
    CHECK(device_transfer(l, EP_DATA_IN, in, sizeof(in), on_done, NULL)); deliver(l);
    CHECK(l->queue_count == LINK_QUEUE_FRAMES - 1 && !mac_queue_blocks(l));
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    CHECK(l->queue_count == LINK_QUEUE_FRAMES && l->dropped_to_mac == 0);

    /* a host that stops reading holds the guest back no longer than the stall limit */
    CHECK(mac_queue_blocks(l));
    l->queue_full_since_ns -= (uint64_t)LINK_STALL_MS * 1000000ULL;
    CHECK(!mac_queue_blocks(l));
    drain_socket(l, &l->guest_fd, POLLIN, true, buf);
    CHECK(l->dropped_to_mac == 9);
    world_free(&w);
}

/* A frame from the Mac the guest has no room for holds the host's write until there is room. */
static void test_guest_backpressure(void) {
    world_t w;
    world_init(&w, 127, 8192);
    host_link_t *l = &w.l;
    uint8_t f[1000] = {0}, buf[LINK_READ_SIZE];
    memcpy(f, k_guest, 6); memcpy(f + 6, k_adapter, 6); f[12] = 0x08;
    int sent = 0;
    while (offer_to_guest(l, f, sizeof(f)) && sent < 1000) sent++;
    CHECK(sent > 0 && sent < 1000);

    g_dones = 0;
    CHECK(device_transfer(l, EP_DATA_OUT, f, sizeof(f), on_done, NULL));
    CHECK(l->data_write.busy && g_dones == 0);
    retry_held(l);
    CHECK(l->data_write.busy && g_dones == 0);
    CHECK(take(w.guest[1], buf, sizeof(buf)) == sizeof(f)); /* virtio-net reads one */
    retry_held(l);
    CHECK(!l->data_write.busy && g_dones == 1 && g_done_result == VPHONE_USB_IP_MOVED && l->dropped_to_guest == 0);

    /* one that waits too long is dropped, and the write ends so the host goes on */
    CHECK(device_transfer(l, EP_DATA_OUT, f, sizeof(f), on_done, NULL));
    CHECK(l->data_write.busy);
    l->data_write.since_ns -= (uint64_t)LINK_STALL_MS * 1000000ULL;
    retry_held(l);
    CHECK(!l->data_write.busy && g_dones == 2 && l->dropped_to_guest == 1);

    /* the userspace network's frames wait too, and the network is not read meanwhile */
    CHECK(send(w.stack[1], f, sizeof(f), 0) == sizeof(f));
    CHECK(send(w.stack[1], f, sizeof(f), 0) == sizeof(f));
    drain_socket(l, &l->stack_fd, POLLIN, false, buf);
    CHECK(l->stack_hold_len == sizeof(f));
    CHECK(take(w.guest[1], buf, sizeof(buf)) == sizeof(f));
    retry_held(l);
    CHECK(l->stack_hold_len == 0 && l->dropped_to_guest == 1);
    drain_socket(l, &l->stack_fd, POLLIN, false, buf); /* the second one */
    CHECK(take(w.stack[1], buf, sizeof(buf)) < 0);
    world_free(&w);
}

/* A client belongs only on a port the link listens on. */
static void test_listener(void) {
    /* another process listens on the port: no link and no port to report */
    int taken = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = { .sin_len = sizeof(a), .sin_family = AF_INET };
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t a_len = sizeof(a);
    CHECK(taken >= 0 && bind(taken, (struct sockaddr *)&a, sizeof(a)) == 0 && listen(taken, 1) == 0);
    CHECK(getsockname(taken, (struct sockaddr *)&a, &a_len) == 0);
    int network[2];
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, network) == 0);
    static const uint8_t guest[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x00};
    vphone_host_link_config_t cfg = { ntohs(a.sin_port), (192U << 24) | (168U << 16) | (127U << 8) | 2U,
                                      (192U << 24) | (168U << 16) | (127U << 8) | 1U, 24 };
    CHECK(vphone_host_link_port() == 0);
    CHECK(vphone_host_link_attach(network[0], guest, &cfg) == -1);
    CHECK(vphone_host_link_port() == 0);

    /* once it is free, the next attach listens on it */
    close(taken);
    int link_fd = vphone_host_link_attach(network[0], guest, &cfg);
    CHECK(link_fd >= 0 && vphone_host_link_port() == cfg.port);
    /* the guest's MAC with the last bit flipped would be the gateway's */
    CHECK(memcmp(g_link->adapter_mac, (uint8_t[]){0x02, 0x00, 0x00, 0x00, 0x00, 0x03}, 6) == 0);

    /* a /30 has no address for the Mac beside the gateway and the guest */
    cfg.prefix_length = 30;
    CHECK(vphone_host_link_attach(network[0], guest, &cfg) == -1);
    vphone_host_link_detach();
    close(link_fd);
    close(network[0]);
    close(network[1]);
}

int main(void) {
    test_dhcp();
    test_switch();
    test_zero_length();
    test_adapter_requests();
    test_mac_backpressure();
    test_guest_backpressure();
    test_listener();
    printf("host link tests passed\n");
    return 0;
}

#define _DARWIN_C_SOURCE
#include "../vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

/* The guest's USB device offered to a USB/IP client over TCP, with a guest that echoes. */

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

/* ---------- The guest ---------- */

enum { QUEUE = 64, BUFFER = 70000 };

typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t  changed;
    vphone_usb_t   *usb;
    pthread_t       thread;
    bool            stop;
    uint8_t         vq0[QUEUE][BUFFER]; /* one event at a time in each */
    bool            vq0_free[QUEUE];
    uint16_t        events[QUEUE];      /* filled buffers, in order */
    uint32_t        event_lengths[QUEUE];
    uint32_t        event_head, event_tail;
    uint8_t         vq1[QUEUE][BUFFER];
    uint32_t        vq1_lengths[QUEUE];
    uint32_t        vq1_head, vq1_tail;
    /* The device */
    bool            reading;            /* a transfer waits on 0x81 */
    uint32_t        read_length;
    uint8_t         echo[BUFFER];
    uint32_t        echo_length;
    int             configuration;
    int             resets;
    bool            holds_writes;       /* a write waits until release_write() */
    bool            holding;
    bool            write_paused;       /* a write was taken back half way */
    bool            stuck;              /* busy with a string request, everything else waits */
    bool            asleep;             /* the user paused the guest */
    bool            reading_at_reset;   /* the real guest may not have a read then */
} guest_t;

static guest_t g_guest;

static bool guest_pop(void *ctx, uint16_t queue, uint16_t *head, vphone_usb_iov_t *r, uint32_t *nr,
                      vphone_usb_iov_t *w, uint32_t *nw) {
    guest_t *g = ctx;
    bool found = false;
    pthread_mutex_lock(&g->lock);
    if (queue == 0) {
        for (uint16_t i = 0; i < QUEUE && !found; i++) {
            if (!g->vq0_free[i]) continue;
            g->vq0_free[i] = false;
            *head = i;
            w[0] = (vphone_usb_iov_t){ g->vq0[i], BUFFER };
            *nw = 1;
            *nr = 0;
            found = true;
        }
    } else if (g->vq1_head != g->vq1_tail) {
        uint16_t i = (uint16_t)(g->vq1_head++ % QUEUE);
        *head = i;
        r[0] = (vphone_usb_iov_t){ g->vq1[i], g->vq1_lengths[i] };
        *nr = 1;
        *nw = 0;
        found = true;
    }
    pthread_mutex_unlock(&g->lock);
    return found;
}

static void guest_push(void *ctx, uint16_t queue, uint16_t head, uint32_t used) {
    guest_t *g = ctx;
    if (queue != 0) return;
    pthread_mutex_lock(&g->lock);
    g->events[g->event_tail % QUEUE] = head;
    g->event_lengths[g->event_tail++ % QUEUE] = used;
    pthread_cond_broadcast(&g->changed);
    pthread_mutex_unlock(&g->lock);
}

static void answer_locked(guest_t *g, uint8_t type, uint8_t endpoint, const uint8_t *data, uint32_t length) {
    uint32_t i = g->vq1_tail % QUEUE;
    CHECK(g->vq1_tail - g->vq1_head < QUEUE && length + 2 <= BUFFER);
    g->vq1[i][0] = type;
    g->vq1[i][1] = endpoint;
    if (length > 0) memcpy(g->vq1[i] + 2, data, length);
    g->vq1_lengths[i] = length + 2;
    g->vq1_tail++;
}

static void echo_locked(guest_t *g) {
    if (!g->reading || g->echo_length == 0) return;
    uint32_t n = g->echo_length < g->read_length ? g->echo_length : g->read_length;
    answer_locked(g, VPHONE_USB_CMD_RESPONSE, 0x81, g->echo, n);
    memmove(g->echo, g->echo + n, g->echo_length - n);
    g->echo_length -= n;
    g->reading = false;
}

static void handle_event_locked(guest_t *g, const uint8_t *event) {
    static const uint8_t k_device[18] = { 18, 1, 0, 2, 0, 0, 0, 64, 0xac, 5, 0xa8, 0x12, 1, 0x27, 0, 0, 0, 1 };
    static const uint8_t k_config[] = {
        9, 2, 32, 0, 1, 1, 0, 0xc0, 0xfa,
        9, 4, 0, 0, 2, 0xff, 0xfe, 2, 0, 7, 5, 1, 2, 0, 2, 0, 7, 5, 0x81, 2, 0, 2, 0,
    };
    usb_vq0_evt_hdr_t h;
    memcpy(&h, event, sizeof(h));
    const uint8_t *body = event + sizeof(h);
    if (h.type == VPHONE_USB_EVT_RESET) {
        if (g->reading) answer_locked(g, VPHONE_USB_CMD_ABORT, 0x81, NULL, 0);
        g->reading_at_reset |= g->reading;
        g->reading = false;
        g->echo_length = 0;
        g->configuration = 0;
        g->resets++;
        answer_locked(g, VPHONE_USB_CMD_RESET_COMPLETE, 0, NULL, 0);
    } else if (h.type == VPHONE_USB_EVT_PAUSE_ENDPOINT) {
        if (h.endpoint == 0x81) g->reading = false;
        if (h.endpoint == 1) g->write_paused = true;
        answer_locked(g, VPHONE_USB_CMD_PAUSE_COMPLETE, h.endpoint, NULL, 0);
    } else if (h.endpoint == 0) {
        uint32_t wanted = (uint32_t)body[6] | ((uint32_t)body[7] << 8);
        if (body[0] == 0x80 && body[1] == 6 && body[3] == 1) {
            answer_locked(g, VPHONE_USB_CMD_RESPONSE, 0, k_device, wanted < 18 ? wanted : 18);
        } else if (body[0] == 0x80 && body[1] == 6 && body[3] == 2) {
            uint32_t n = wanted < sizeof(k_config) ? wanted : (uint32_t)sizeof(k_config);
            answer_locked(g, VPHONE_USB_CMD_RESPONSE, 0, k_config, n);
        } else if (body[0] == 0x80 && body[1] == 6 && body[2] == 9 && body[3] == 3) {
            g->stuck = true; /* until answer_late() */
        } else if (body[0] == 0 && body[1] == 9) {
            g->configuration = body[2];
            answer_locked(g, VPHONE_USB_CMD_RESPONSE, 0, NULL, 0);
        } else {
            answer_locked(g, VPHONE_USB_CMD_STALL, 0, NULL, 0);
        }
    } else if (h.endpoint == 0x81) {
        CHECK(!g->reading); /* the real guest panics here */
        g->reading = true;
        g->read_length = h.length;
    } else {
        CHECK(h.endpoint == 1 && g->echo_length + h.length <= sizeof(g->echo));
        memcpy(g->echo + g->echo_length, body, h.length);
        g->echo_length += h.length;
        CHECK(!g->holding);
        if (g->holds_writes) g->holding = true;
        else answer_locked(g, VPHONE_USB_CMD_RESPONSE, 1, NULL, 0);
    }
    echo_locked(g);
}

static void *guest_main(void *arg) {
    guest_t *g = arg;
    pthread_mutex_lock(&g->lock);
    while (!g->stop) {
        if (g->asleep || g->stuck || g->event_head == g->event_tail) {
            pthread_cond_wait(&g->changed, &g->lock);
            continue;
        }
        uint16_t buffer = g->events[g->event_head++ % QUEUE];
        handle_event_locked(g, g->vq0[buffer]);
        g->vq0_free[buffer] = true;
        pthread_mutex_unlock(&g->lock);
        vphone_usb_vq_notify(g->usb, 0);
        vphone_usb_vq_notify(g->usb, 1);
        pthread_mutex_lock(&g->lock);
    }
    pthread_mutex_unlock(&g->lock);
    return NULL;
}

/* Long after the host gave up, the guest answers the string request and goes on with the rest. */
static void *answer_late(void *arg) {
    guest_t *g = arg;
    usleep(1100000);
    pthread_mutex_lock(&g->lock);
    CHECK(g->stuck);
    g->stuck = false;
    answer_locked(g, VPHONE_USB_CMD_RESPONSE, 0, (const uint8_t *)"stale", 5);
    pthread_cond_broadcast(&g->changed);
    pthread_mutex_unlock(&g->lock);
    vphone_usb_vq_notify(g->usb, 1);
    return NULL;
}

static void set_asleep(guest_t *g, bool asleep) {
    vphone_usb_set_guest_paused(g->usb, asleep);
    pthread_mutex_lock(&g->lock);
    g->asleep = asleep;
    pthread_cond_broadcast(&g->changed);
    pthread_mutex_unlock(&g->lock);
}

/* The guest takes the write it was holding, 200 ms from now. */
static void *release_write(void *arg) {
    guest_t *g = arg;
    usleep(200000);
    pthread_mutex_lock(&g->lock);
    CHECK(g->holding);
    g->holding = g->holds_writes = false;
    answer_locked(g, VPHONE_USB_CMD_RESPONSE, 1, NULL, 0);
    pthread_mutex_unlock(&g->lock);
    vphone_usb_vq_notify(g->usb, 1);
    return NULL;
}

/* ---------- Clients ---------- */

static void put32(uint8_t *p, uint32_t v) {
    v = htonl(v);
    memcpy(p, &v, 4);
}

static uint32_t get32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return ntohl(v);
}

static int dial(uint16_t port) {
    struct sockaddr_in a = { .sin_len = sizeof(a), .sin_family = AF_INET, .sin_port = htons(port) };
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    CHECK(fd >= 0);
    if (connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0) return fd;
    close(fd);
    return -1;
}

static bool closed_by_server(int fd) {
    uint8_t byte;
    return vphone_usb_int_fd_read_exact(fd, &byte, 1, 5000) == false;
}

static vphone_usb_export_status_t status(void) {
    vphone_usb_export_status_t s;
    vphone_usb_export_status(g_guest.usb, &s);
    return s;
}

static void wait_until_ended(void) {
    for (int i = 0; i < 500 && (status().attached || status().listening); i++) usleep(10000);
    CHECK(!status().attached && !status().listening && status().port == 0);
}

static uint16_t start(void) {
    char err[256];
    CHECK(vphone_usb_export_start(g_guest.usb, err, sizeof(err)));
    vphone_usb_export_status_t s = status();
    CHECK(s.ready && s.listening && !s.attached && s.port != 0);
    CHECK(vphone_usb_export_start(g_guest.usb, err, sizeof(err)) && status().port == s.port); /* no second one */
    return s.port;
}

static void list_devices(uint16_t port) {
    static const uint8_t k_list[8] = { 0x01, 0x11, 0x80, 0x05 };
    uint8_t reply[8 + 4 + 312 + 4];
    int fd = dial(port);
    CHECK(fd >= 0 && vphone_usb_int_fd_write_exact(fd, k_list, sizeof(k_list), 5000));
    CHECK(vphone_usb_int_fd_read_exact(fd, reply, sizeof(reply), 5000) && get32(reply + 8) == 1);
    CHECK(closed_by_server(fd));
    close(fd);
    CHECK(status().listening && !status().attached && status().port == port); /* still there for the import */
}

/* usbip-macos lists the devices on one connection and imports on a second one. */
static int import(uint16_t port) {
    list_devices(port);
    uint8_t reply[8 + 312];
    uint8_t request[40] = { 0x01, 0x11, 0x80, 0x03, 0, 0, 0, 0, '1', '-', '1' };
    int fd = dial(port);
    CHECK(fd >= 0 && vphone_usb_int_fd_write_exact(fd, request, sizeof(request), 5000));
    CHECK(vphone_usb_int_fd_read_exact(fd, reply, 8 + 312, 10000) && get32(reply + 4) == 0);
    for (int i = 0; i < 500 && !status().attached; i++) usleep(1000);
    CHECK(status().attached && !status().listening && status().port == 0);
    CHECK(dial(port) < 0); /* nobody else can connect */
    return fd;
}

static void submit(int fd, uint32_t seq, uint32_t endpoint, bool in, const uint8_t *setup,
                   const uint8_t *data, uint32_t length) {
    uint8_t h[48] = { 0 };
    put32(h, 1);
    put32(h + 4, seq);
    put32(h + 12, in ? 1 : 0);
    put32(h + 16, endpoint);
    put32(h + 24, length);
    if (setup) memcpy(h + 40, setup, 8);
    CHECK(vphone_usb_int_fd_write_exact(fd, h, sizeof(h), 5000));
    if (!in && length > 0) CHECK(vphone_usb_int_fd_write_exact(fd, data, length, 5000));
}

static uint32_t reply(int fd, int32_t *out_status, uint32_t *out_actual) {
    uint8_t h[48];
    CHECK(vphone_usb_int_fd_read_exact(fd, h, sizeof(h), 10000) && get32(h) == 3);
    *out_status = (int32_t)get32(h + 20);
    *out_actual = get32(h + 24);
    return get32(h + 4);
}

static void configure(int fd) {
    static const uint8_t k_setup[8] = { 0, 9, 1, 0, 0, 0, 0, 0 };
    int32_t st;
    uint32_t n;
    submit(fd, 1, 0, false, k_setup, NULL, 0);
    CHECK(reply(fd, &st, &n) == 1 && st == 0);
    CHECK(g_guest.configuration == 1);
}

static void echo(int fd, uint32_t count) {
    static uint8_t sent[32768], got[32768];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t length = i % 3 == 0 ? sizeof(sent) : 1 + i % 4000;
        memset(sent, (int)(i & 0xff), length);
        submit(fd, 1000 + i, 1, true, NULL, NULL, sizeof(got));
        submit(fd, 500000 + i, 1, false, NULL, sent, length);
        for (int r = 0; r < 2; r++) {
            int32_t st;
            uint32_t n, seq = reply(fd, &st, &n);
            CHECK(st == 0 && n == length);
            if (seq == 500000 + i) continue;
            CHECK(seq == 1000 + i && vphone_usb_int_fd_read_exact(fd, got, n, 5000));
            CHECK(memcmp(got, sent, n) == 0);
        }
    }
}

/* The most requests usbip-macos keeps open on one endpoint, in both directions. */
static void eight_at_once(int fd) {
    static const char k_letters[] = "abcdefgh";
    char got[8];
    for (uint32_t i = 0; i < 8; i++) submit(fd, 100 + i, 1, true, NULL, NULL, 1);
    for (uint32_t i = 0; i < 8; i++) submit(fd, 200 + i, 1, false, NULL, (const uint8_t *)k_letters + i, 1);
    uint32_t reads = 0, writes = 0;
    while (reads + writes < 16) {
        int32_t st;
        uint32_t n, seq = reply(fd, &st, &n);
        CHECK(st == 0 && n == 1);
        if (seq >= 200) {
            CHECK(seq == 200 + writes++);
        } else {
            CHECK(seq == 100 + reads && vphone_usb_int_fd_read_exact(fd, &got[reads++], 1, 5000));
        }
    }
    CHECK(memcmp(got, k_letters, 8) == 0);
}

static void expect_descriptor(int fd, uint32_t seq) {
    int32_t st;
    uint32_t n;
    uint8_t got[18];
    CHECK(reply(fd, &st, &n) == seq && st == 0 && n == sizeof(got));
    CHECK(vphone_usb_int_fd_read_exact(fd, got, sizeof(got), 5000) && got[0] == 18 && got[8] == 0xac);
}

static void special_requests(int fd) {
    static const uint8_t k_address[8] = { 0, 5, 7, 0, 0, 0, 0, 0 };
    static const uint8_t k_port_reset[8] = { 0x23, 3, 4, 0, 1, 0, 0, 0 };
    static const uint8_t k_device[8] = { 0x80, 6, 0, 1, 0, 0, 18, 0 };
    static const uint8_t k_string[8] = { 0x80, 6, 9, 3, 0, 0, 64, 0 };
    guest_t *g = &g_guest;
    int32_t st;
    uint32_t n;

    /* What the device does not have never reaches it. */
    submit(fd, 40, 9, true, NULL, NULL, 8);
    CHECK(reply(fd, &st, &n) == 40 && st == -32);
    submit(fd, 41, 0, false, k_address, NULL, 0);
    CHECK(reply(fd, &st, &n) == 41 && st == -32);

    /* A port reset takes the reads back first. */
    pthread_mutex_lock(&g->lock);
    int resets = g->resets;
    pthread_mutex_unlock(&g->lock);
    submit(fd, 42, 1, true, NULL, NULL, 64);
    submit(fd, 43, 1, true, NULL, NULL, 64);
    submit(fd, 44, 0, false, k_port_reset, NULL, 0);
    CHECK(reply(fd, &st, &n) == 42 && st == -71);
    CHECK(reply(fd, &st, &n) == 43 && st == -71);
    CHECK(reply(fd, &st, &n) == 44 && st == 0);
    CHECK(g->resets == resets + 1 && !g->reading_at_reset);
    configure(fd);
    echo(fd, 10);

    /* An answer that comes after its request timed out is not taken for the next one. */
    pthread_t late;
    CHECK(pthread_create(&late, NULL, answer_late, g) == 0);
    submit(fd, 45, 0, true, k_string, NULL, 64);
    submit(fd, 46, 0, true, k_device, NULL, 18);
    CHECK(reply(fd, &st, &n) == 45 && st == -71);
    expect_descriptor(fd, 46);
    pthread_join(late, NULL);

    /* A paused guest is slow, not broken: requests wait for it, before and after they reach it. */
    set_asleep(g, true);
    submit(fd, 47, 0, true, k_device, NULL, 18);
    usleep(1200000);
    CHECK(status().attached);
    set_asleep(g, false);
    expect_descriptor(fd, 47);
    submit(fd, 48, 0, true, k_device, NULL, 18);
    set_asleep(g, true);
    usleep(1200000);
    set_asleep(g, false);
    expect_descriptor(fd, 48);
    echo(fd, 10);
}

/* A client of the machine's own usbmuxd that waits for devices to come and go. */
static int listen_to_usbmuxd(const char *path) {
    static const char k_listen[] =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>"
        "<key>MessageType</key><string>Listen</string></dict></plist>";
    struct sockaddr_un a = { .sun_family = AF_UNIX };
    strlcpy(a.sun_path, path, sizeof(a.sun_path));
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(fd >= 0 && connect(fd, (struct sockaddr *)&a, sizeof(a)) == 0);
    usbmuxd_hdr_t h = { (uint32_t)(sizeof(h) + sizeof(k_listen) - 1), 1, 8, 1 };
    CHECK(vphone_usb_int_fd_write_exact(fd, &h, sizeof(h), 5000));
    CHECK(vphone_usb_int_fd_write_exact(fd, k_listen, sizeof(k_listen) - 1, 5000));
    return fd;
}

static void expect_message(int fd, const char *type) {
    usbmuxd_hdr_t h;
    CHECK(vphone_usb_int_fd_read_exact(fd, &h, sizeof(h), 10000));
    char *body = calloc(1, h.length - sizeof(h) + 1);
    CHECK(body && vphone_usb_int_fd_read_exact(fd, body, h.length - sizeof(h), 5000));
    if (!strstr(body, type)) {
        fprintf(stderr, "expected %s, got %s\n", type, body);
        abort();
    }
    free(body);
}

int main(void) {
    guest_t *g = &g_guest;
    pthread_mutex_init(&g->lock, NULL);
    pthread_cond_init(&g->changed, NULL);
    for (int i = 0; i < QUEUE; i++) g->vq0_free[i] = true;
    char mux_path[64];
    snprintf(mux_path, sizeof(mux_path), "/tmp/vphone-usb-export-%d.sock", getpid());
    static const vphone_usb_vq_ops_t k_ops = { .pop_vq = guest_pop, .push_vq = guest_push };
    g->usb = vphone_usb_create(NULL, mux_path, 0x1234, &k_ops, g);
    CHECK(g->usb && pthread_create(&g->thread, NULL, guest_main, g) == 0);

    /* Before the guest's driver is up there is nothing to offer. */
    char err[256];
    CHECK(!vphone_usb_export_start(g->usb, err, sizeof(err)) && err[0] != '\0' && !status().ready);

    vphone_usb_pci_status_change(g->usb, 0x0f);
    int listener = listen_to_usbmuxd(mux_path);
    expect_message(listener, "Result");
    expect_message(listener, "Attached");

    /* Two clients one after the other. The guest's own usbmuxd steps aside for each. */
    for (int round = 0; round < 2; round++) {
        int fd = import(start());
        expect_message(listener, "Detached");
        CHECK(vphone_usb_int_do_control_transfer(g->usb, 0x80, 6, 0x0100, 0, (uint8_t[18]){ 0 }, 18, 1000, NULL) ==
              VPHONE_USB_STATUS_NO_DEVICE);
        configure(fd);
        echo(fd, 300);
        eight_at_once(fd);
        special_requests(fd);
        submit(fd, 9, 1, true, NULL, NULL, 64); /* left waiting when the client goes */
        close(fd);
        wait_until_ended();
        expect_message(listener, "Attached");
        CHECK(g->configuration == 0 && !g->reading && status().ready);
    }

    /* A list alone takes nothing from the machine's usbmuxd. */
    list_devices(start());
    vphone_usb_export_stop(g->usb);
    wait_until_ended();

    /* The client goes in the middle of a copy: the write on its way ends by itself, then the next client. */
    {
        int fd = import(start());
        expect_message(listener, "Detached");
        configure(fd);
        pthread_mutex_lock(&g->lock);
        g->holds_writes = true;
        pthread_mutex_unlock(&g->lock);
        static const uint8_t k_data[4096];
        submit(fd, 8, 1, true, NULL, NULL, 64);
        for (uint32_t i = 0; i < 8; i++) submit(fd, 20 + i, 1, false, NULL, k_data, sizeof(k_data));
        for (bool holding = false; !holding; usleep(1000)) {
            pthread_mutex_lock(&g->lock);
            holding = g->holding;
            pthread_mutex_unlock(&g->lock);
        }
        pthread_t releaser;
        CHECK(pthread_create(&releaser, NULL, release_write, g) == 0);
        close(fd);
        wait_until_ended();
        pthread_join(releaser, NULL);
        expect_message(listener, "Attached");
        CHECK(!g->write_paused);

        fd = import(start());
        expect_message(listener, "Detached");
        configure(fd);
        echo(fd, 30);
        close(fd);
        wait_until_ended();
        expect_message(listener, "Attached");
    }

    /* The host takes the device back. */
    uint16_t port = start();
    int fd = import(port);
    expect_message(listener, "Detached");
    vphone_usb_export_stop(g->usb);
    CHECK(closed_by_server(fd));
    close(fd);
    wait_until_ended();
    expect_message(listener, "Attached");

    /* Stopped while it only listens, and started again at once. */
    port = start();
    vphone_usb_export_stop(g->usb);
    port = start();
    int silent = dial(port); /* does not keep the next client out */
    CHECK(silent >= 0 && closed_by_server(silent));
    close(silent);

    /* The guest restarts: the client is dropped and nothing listens. */
    fd = import(port);
    expect_message(listener, "Detached");
    configure(fd);
    submit(fd, 9, 1, true, NULL, NULL, 64);
    vphone_usb_reset(g->usb);
    CHECK(closed_by_server(fd));
    close(fd);
    wait_until_ended();
    CHECK(!status().ready);
    pthread_mutex_lock(&g->lock);
    g->reading = false;
    pthread_mutex_unlock(&g->lock);
    vphone_usb_pci_status_change(g->usb, 0x0f);
    expect_message(listener, "Attached");
    CHECK(!status().listening);

    /* The machine stops with a client attached. */
    fd = import(start());
    configure(fd);
    submit(fd, 9, 1, true, NULL, NULL, 64);
    vphone_usb_destroy(g->usb);
    CHECK(closed_by_server(fd));
    close(fd);
    close(listener);

    pthread_mutex_lock(&g->lock);
    g->stop = true;
    pthread_cond_broadcast(&g->changed);
    pthread_mutex_unlock(&g->lock);
    pthread_join(g->thread, NULL);
    printf("USB/IP export tests passed\n");
    return 0;
}

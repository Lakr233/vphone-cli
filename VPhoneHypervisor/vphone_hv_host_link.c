#define _DARWIN_C_SOURCE
#include "vphone_hv_host_link.h"
#include "vphone_hv_usb_internal.h"
#include "vphone_hv_usb_ip.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/*
 * A switch with three ports:
 *
 *   guest (virtio-net)   ->  the userspace network, unless the frame is for the Mac alone;
 *                            the Mac, when the frame is for it or for everyone
 *   userspace network    ->  the guest
 *   Mac (the adapter)    ->  the guest, when the frame is for it or for everyone
 *
 * The userspace network never sees the Mac: it takes the sender of any frame that is not its own
 * for the guest, and it would hand the Mac the guest's lease. The Mac's DHCP is answered here, with
 * no router and no DNS server, so macOS keeps its default route and resolvers on its own network.
 *
 * Nothing is dropped while a queue or a socket is only briefly full: frames for the Mac wait in a
 * queue and, once it is full, in the guest's socket; frames for the guest wait for room in its
 * socket. Past LINK_STALL_MS a stuck side no longer holds the others back, and its frames are
 * dropped and counted.
 *
 * One thread does everything: the sockets, the USB/IP protocol and the switch. The adapter is
 * the device side of CDC-ECM: one frame per bulk transfer, link state on the interrupt endpoint.
 * A short read ends a frame; one that fills a read in whole packets is ended by an empty read, the
 * zero-length packet a USB device sends.
 */

enum {
    LINK_FRAME_MAX     = 1536,
    LINK_HOLD_MAX      = 16384,           /* the userspace network writes frames of up to 9216 bytes */
    LINK_QUEUE_FRAMES  = 256,
    LINK_READ_SIZE     = 64 * 1024,
    LINK_BURST         = 64,              /* frames from one socket before the others get a turn */
    LINK_REQUEST_MS    = 5000,            /* a connection that imports nothing is dropped */
    LINK_STALL_MS      = 250,
    LINK_RETRY_MS      = 1,               /* the guest's socket says nothing when it has room again */
    LINK_MAX_UNSENT    = 64 * 1024 * 1024,
    LINK_SOCKET_BUFFER = 4 << 20,         /* as VPhoneUserspaceNetwork sizes its pair */
    EP_NOTIFY          = 0x81,
    EP_DATA_IN         = 0x82,
    EP_DATA_OUT        = 0x02,
    EP_DATA_PACKET     = 512,             /* the bulk endpoints' wMaxPacketSize */
};

static const uint8_t k_gateway_mac[6]  = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01}; /* VPhoneMACAddress.gateway */
static const uint8_t k_dhcp_cookie[4]  = {0x63, 0x82, 0x53, 0x63};

static const uint8_t k_device_descriptor[18] = {
    18, 0x01, 0x00, 0x02, /* USB 2.0 */
    0x02, 0x00, 0x00, 64, /* class: Communications */
    0x25, 0x05, 0xa1, 0xa4, /* 0525:a4a1, the IDs of Linux's CDC Ethernet gadget */
    0x00, 0x01, 1, 2, 3, 1,
};

static const uint8_t k_config_descriptor[] = {
    9, 0x02, 80, 0, 2, 1, 0, 0xc0, 50,
    /* Communications interface, Ethernet Networking Control Model */
    9, 0x04, 0, 0, 1, 0x02, 0x06, 0x00, 0,
    5, 0x24, 0x00, 0x10, 0x01,                          /* header: CDC 1.10 */
    5, 0x24, 0x06, 0, 1,                                /* union: interface 0 controls 1 */
    13, 0x24, 0x0f, 4, 0, 0, 0, 0, 0xea, 0x05, 0, 0, 0, /* Ethernet: MAC address in string 4, 1514-byte frames */
    7, 0x05, EP_NOTIFY, 0x03, 16, 0, 9,
    /* Data interface: no endpoints until alternate setting 1 */
    9, 0x04, 1, 0, 0, 0x0a, 0x00, 0x00, 0,
    9, 0x04, 1, 1, 2, 0x0a, 0x00, 0x00, 0,
    7, 0x05, EP_DATA_IN, 0x02, 0x00, 0x02, 0,
    7, 0x05, EP_DATA_OUT, 0x02, 0x00, 0x02, 0,
};
_Static_assert(sizeof(k_config_descriptor) == 80, "wTotalLength above");

/* A transfer the adapter holds: a read until there is something to send, a write until the guest
 * has room for it. */
typedef struct {
    bool                 busy;
    uint8_t             *data;
    uint32_t             length;
    vphone_usb_ip_done_t done;
    void                *token;
    uint64_t             since_ns;
} link_transfer_t;

typedef struct {
    uint32_t length;
    uint8_t  bytes[LINK_FRAME_MAX];
} link_frame_t;

typedef struct {
    uint8_t mac[4];
    uint8_t server[4];
    uint8_t netmask[4];
} link_addresses_t;

typedef struct {
    pthread_mutex_t  lock;            /* the next four */
    bool             change;
    int              next_stack_fd;
    int              next_guest_fd;
    uint8_t          next_guest_mac[6];
    link_addresses_t next_addresses;
    int              wake_pipe[2];
    pthread_t        thread;
    uint16_t         port;

    /* The thread's own */
    int              stack_fd;
    int              guest_fd;
    int              listen_fd;
    int              client_fd;
    vphone_usb_ip_t *client;
    bool             reading;
    bool             imported;
    uint64_t         request_deadline_ns;
    uint8_t         *out;
    size_t           out_len;
    size_t           out_off;
    size_t           out_cap;
    bool             out_failed;
    bool             kick;            /* a read may be answerable */

    link_addresses_t addresses;
    uint8_t          guest_mac[6];
    uint8_t          adapter_mac[6];  /* in the descriptors, then learned from what macOS sends */
    uint8_t          configuration;
    uint8_t          data_alt;
    link_transfer_t  notify_read;
    link_transfer_t  data_read;
    link_transfer_t  data_write;      /* a frame from the Mac the guest has no room for yet */
    uint8_t          notices[2][16];
    uint32_t         notice_len[2];
    uint32_t         notices_head;
    uint32_t         notices_count;
    link_frame_t    *queue;
    uint32_t         queue_head;
    uint32_t         queue_count;
    uint32_t         queue_off;       /* bytes of the first frame already read */
    bool             zero_length_due; /* the last frame filled a read in whole packets */
    uint64_t         queue_full_since_ns;
    uint8_t         *stack_hold;      /* a frame from the userspace network the guest has no room for yet */
    uint32_t         stack_hold_len;
    uint64_t         stack_hold_since_ns;
    uint64_t         to_mac;
    uint64_t         from_mac;
    uint64_t         dropped_to_mac;
    uint64_t         dropped_to_guest;
} host_link_t;

static pthread_mutex_t g_link_lock = PTHREAD_MUTEX_INITIALIZER;
static host_link_t    *g_link;

static uint16_t rd16le(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static uint16_t rd16be(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static void     wr16be(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void     wr32be(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}
static void     wr32le(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }

static int remaining_ms(uint64_t deadline_ns) {
    uint64_t now = now_ns();
    return now >= deadline_ns ? 0 : (int)((deadline_ns - now) / 1000000ULL) + 1;
}

static bool stalled(uint64_t since_ns) {
    return now_ns() - since_ns >= (uint64_t)LINK_STALL_MS * 1000000ULL;
}

/* -1 is no timeout. */
static int sooner(int a, int b) {
    if (a < 0) return b;
    if (b < 0) return a;
    return a < b ? a : b;
}

static void close_fd(int *fd) {
    if (*fd >= 0) close(*fd);
    *fd = -1;
}

static void format_ip(char out[16], const uint8_t ip[4]) {
    snprintf(out, 16, "%u.%u.%u.%u", ip[0], ip[1], ip[2], ip[3]);
}

/* ---------- Transfers the Adapter Holds ---------- */

static void finish_transfer(link_transfer_t *transfer, vphone_usb_ip_result_t result, uint32_t length) {
    link_transfer_t taken = *transfer;
    transfer->busy = false;
    taken.done(taken.token, result, length); /* may start the next transfer on the endpoint */
}

/* Back to the state after a bus reset: unconfigured, nothing queued, no transfer held. */
static void forget_state(host_link_t *l) {
    if (l->notify_read.busy) finish_transfer(&l->notify_read, VPHONE_USB_IP_ABORTED, 0);
    if (l->data_read.busy) finish_transfer(&l->data_read, VPHONE_USB_IP_ABORTED, 0);
    if (l->data_write.busy) finish_transfer(&l->data_write, VPHONE_USB_IP_ABORTED, 0);
    l->configuration = 0;
    l->data_alt = 0;
    l->notices_head = l->notices_count = 0;
    l->queue_head = l->queue_count = l->queue_off = 0;
    l->zero_length_due = false;
    l->queue_full_since_ns = 0;
}

static bool adapter_up(const host_link_t *l) {
    return l->client && l->imported && l->configuration == 1 && l->data_alt == 1;
}

/* True while the guest's frames wait because the Mac's queue is full. */
static bool mac_queue_blocks(host_link_t *l) {
    if (!adapter_up(l) || l->queue_count < LINK_QUEUE_FRAMES) {
        l->queue_full_since_ns = 0;
        return false;
    }
    if (!l->queue_full_since_ns) l->queue_full_since_ns = now_ns();
    return !stalled(l->queue_full_since_ns);
}

static void queue_for_mac(host_link_t *l, const uint8_t *frame, uint32_t length) {
    if (length > LINK_FRAME_MAX || l->queue_count == LINK_QUEUE_FRAMES) {
        l->dropped_to_mac++;
        return;
    }
    link_frame_t *slot = &l->queue[(l->queue_head + l->queue_count) % LINK_QUEUE_FRAMES];
    memcpy(slot->bytes, frame, length);
    slot->length = length;
    l->queue_count++;
    l->kick = true;
}

static void queue_notice(host_link_t *l, const uint8_t *notice, uint32_t length) {
    if (l->notices_count == 2) return;
    uint32_t i = (l->notices_head + l->notices_count) % 2;
    memcpy(l->notices[i], notice, length);
    l->notice_len[i] = length;
    l->notices_count++;
    l->kick = true;
}

/* Answers the reads the host is waiting on with what is queued. */
static void deliver(host_link_t *l) {
    while (l->notify_read.busy && l->notices_count) {
        uint32_t i = l->notices_head;
        uint32_t n = l->notice_len[i] < l->notify_read.length ? l->notice_len[i] : l->notify_read.length;
        memcpy(l->notify_read.data, l->notices[i], n);
        l->notices_head = (l->notices_head + 1) % 2;
        l->notices_count--;
        finish_transfer(&l->notify_read, VPHONE_USB_IP_MOVED, n);
    }
    while (l->data_read.busy && (l->queue_count || l->zero_length_due)) {
        if (l->zero_length_due) {
            l->zero_length_due = false;
            finish_transfer(&l->data_read, VPHONE_USB_IP_MOVED, 0);
            continue;
        }
        link_frame_t *frame = &l->queue[l->queue_head];
        uint32_t rest = frame->length - l->queue_off;
        uint32_t n = rest < l->data_read.length ? rest : l->data_read.length;
        memcpy(l->data_read.data, frame->bytes + l->queue_off, n);
        l->queue_off += n;
        if (l->queue_off == frame->length) {
            l->queue_head = (l->queue_head + 1) % LINK_QUEUE_FRAMES;
            l->queue_count--;
            l->queue_off = 0;
            l->to_mac++;
            l->zero_length_due = n == l->data_read.length && n % EP_DATA_PACKET == 0;
        }
        finish_transfer(&l->data_read, VPHONE_USB_IP_MOVED, n);
    }
}

/* ---------- Switch ---------- */

/* False if the guest's socket is full and the frame should be offered again. Without a guest, or
 * on any other error, the frame is gone. */
static bool offer_to_guest(host_link_t *l, const uint8_t *frame, uint32_t length) {
    if (l->guest_fd < 0 || send(l->guest_fd, frame, length, MSG_DONTWAIT) >= 0) return true;
    return errno != EAGAIN && errno != ENOBUFS;
}

static uint16_t ip_checksum(const uint8_t *p, size_t n) {
    uint32_t sum = 0;
    for (size_t i = 0; i + 1 < n; i += 2) sum += (uint32_t)((p[i] << 8) | p[i + 1]);
    if (n & 1U) sum += (uint32_t)(p[n - 1] << 8);
    while (sum >> 16) sum = (sum & 0xffffU) + (sum >> 16);
    return (uint16_t)~sum;
}

/*
 * True if `frame` is for a DHCP server, which is this switch: a DISCOVER gets an OFFER and a REQUEST
 * for the Mac's address an ACK, both with an infinite lease, a REQUEST for another address a NAK.
 * Other messages get no answer.
 */
static bool answer_dhcp(host_link_t *l, const uint8_t *frame, uint32_t length) {
    if (length < 14 + 20 + 8 || frame[12] != 0x08 || frame[13] != 0x00) return false;
    const uint8_t *ip = frame + 14;
    uint32_t ihl = (uint32_t)(ip[0] & 0x0f) * 4U;
    if ((ip[0] >> 4) != 4 || ihl < 20 || ip[9] != 17 || 14 + ihl + 8 > length) return false;
    const uint8_t *udp = ip + ihl;
    if (rd16be(udp + 2) != 67) return false;
    const uint8_t *bootp = udp + 8;
    uint32_t bootp_len = length - 14 - ihl - 8;
    if (bootp_len < 240 || bootp[0] != 1 || memcmp(bootp + 236, k_dhcp_cookie, 4) != 0) return true;

    uint8_t type = 0;
    const uint8_t *requested = NULL, *server = NULL;
    for (uint32_t off = 240; off < bootp_len;) {
        uint8_t code = bootp[off];
        if (code == 0) { off++; continue; }
        if (code == 255 || off + 1 >= bootp_len) break;
        uint32_t len = bootp[off + 1];
        if (off + 2 + len > bootp_len) break;
        const uint8_t *value = bootp + off + 2;
        if (code == 53 && len == 1) type = value[0];
        else if (code == 50 && len == 4) requested = value;
        else if (code == 54 && len == 4) server = value;
        off += 2 + len;
    }
    const link_addresses_t *a = &l->addresses;
    uint8_t reply_type;
    if (type == 1) {
        reply_type = 2;
    } else if (type == 3) {
        if (server && memcmp(server, a->server, 4) != 0) return true; /* it chose someone else */
        const uint8_t *wanted = requested ? requested : bootp + 12;    /* or ciaddr, when renewing */
        reply_type = memcmp(wanted, a->mac, 4) == 0 ? 5 : 6;
    } else {
        return true;
    }

    enum { BOOTP_LEN = 300, REPLY_LEN = 14 + 20 + 8 + BOOTP_LEN };
    uint8_t reply[REPLY_LEN];
    memset(reply, 0, sizeof(reply));
    memset(reply, 0xff, 6);
    memcpy(reply + 6, k_gateway_mac, 6);
    reply[12] = 0x08;
    uint8_t *rip = reply + 14, *rudp = rip + 20, *rb = rudp + 8;
    rb[0] = 2;
    rb[1] = 1;
    rb[2] = 6;
    memcpy(rb + 4, bootp + 4, 4);    /* xid */
    memcpy(rb + 10, bootp + 10, 2);  /* flags */
    if (reply_type != 6) memcpy(rb + 16, a->mac, 4);
    memcpy(rb + 28, bootp + 28, 16); /* chaddr */
    memcpy(rb + 236, k_dhcp_cookie, 4);
    uint8_t *o = rb + 240;
    *o++ = 53; *o++ = 1; *o++ = reply_type;
    *o++ = 54; *o++ = 4; memcpy(o, a->server, 4); o += 4;
    if (reply_type != 6) {
        *o++ = 51; *o++ = 4; memset(o, 0xff, 4); o += 4;
        *o++ = 1;  *o++ = 4; memcpy(o, a->netmask, 4); o += 4;
    }
    *o = 255;
    wr16be(rudp, 67);
    wr16be(rudp + 2, 68);
    wr16be(rudp + 4, 8 + BOOTP_LEN);
    rip[0] = 0x45;
    wr16be(rip + 2, 20 + 8 + BOOTP_LEN);
    rip[8] = 64;
    rip[9] = 17;
    memcpy(rip + 12, a->server, 4);
    memset(rip + 16, 0xff, 4);
    wr16be(rip + 10, ip_checksum(rip, 20));
    char mac_ip[16];
    format_ip(mac_ip, a->mac);
    fprintf(stderr, "[host-link] DHCP %s from the Mac: %s %s\n", type == 1 ? "DISCOVER" : "REQUEST",
            reply_type == 2 ? "offered" : reply_type == 5 ? "acknowledged" : "refused, it is not", mac_ip);
    queue_for_mac(l, reply, sizeof(reply));
    return true;
}

static void from_guest(host_link_t *l, const uint8_t *frame, uint32_t length) {
    if (length < 14) return;
    memcpy(l->guest_mac, frame + 6, 6);
    bool for_mac = memcmp(frame, l->adapter_mac, 6) == 0;
    if (!for_mac && l->stack_fd >= 0) (void)send(l->stack_fd, frame, length, MSG_DONTWAIT);
    if ((for_mac || (frame[0] & 1U)) && adapter_up(l)) queue_for_mac(l, frame, length);
}

/* False if the frame is for the guest and has to wait for room. */
static bool from_mac(host_link_t *l, const uint8_t *frame, uint32_t length) {
    if (length < 14 || length > LINK_FRAME_MAX) return true;
    memcpy(l->adapter_mac, frame + 6, 6);
    if (answer_dhcp(l, frame, length)) return true;
    if (!(frame[0] & 1U) && memcmp(frame, l->guest_mac, 6) != 0) return true; /* not the guest's */
    return offer_to_guest(l, frame, length);
}

/* Offers the guest again what it had no room for, and gives up on what waited too long. */
static void retry_held(host_link_t *l) {
    if (l->stack_hold_len) {
        if (offer_to_guest(l, l->stack_hold, l->stack_hold_len)) {
            l->stack_hold_len = 0;
        } else if (stalled(l->stack_hold_since_ns)) {
            l->stack_hold_len = 0;
            l->dropped_to_guest++;
        }
    }
    if (l->data_write.busy) {
        bool taken = offer_to_guest(l, l->data_write.data, l->data_write.length);
        if (taken || stalled(l->data_write.since_ns)) {
            if (taken) l->from_mac++;
            else l->dropped_to_guest++;
            finish_transfer(&l->data_write, VPHONE_USB_IP_MOVED, l->data_write.length);
        }
    }
}

/* ---------- Adapter ---------- */

static uint32_t string_descriptor(const host_link_t *l, uint8_t index, uint8_t *out) {
    char text[32];
    switch (index) {
    case 0:
        out[0] = 4; out[1] = 0x03; out[2] = 0x09; out[3] = 0x04; /* English (United States) */
        return 4;
    case 1: snprintf(text, sizeof(text), "vphone"); break;
    case 2: snprintf(text, sizeof(text), "vphone host link"); break;
    case 3: /* the serial number: the MAC too, so each machine's adapter is a device of its own */
    case 4:
        snprintf(text, sizeof(text), "%02X%02X%02X%02X%02X%02X", l->adapter_mac[0], l->adapter_mac[1],
                 l->adapter_mac[2], l->adapter_mac[3], l->adapter_mac[4], l->adapter_mac[5]);
        break;
    default: return 0;
    }
    uint32_t n = (uint32_t)strlen(text);
    out[0] = (uint8_t)(2 + 2 * n);
    out[1] = 0x03;
    for (uint32_t i = 0; i < n; i++) {
        out[2 + 2 * i] = (uint8_t)text[i];
        out[3 + 2 * i] = 0;
    }
    return 2 + 2 * n;
}

static bool set_interface(host_link_t *l, uint16_t interface, uint16_t alt) {
    if (interface == 0) return alt == 0;
    if (interface != 1 || alt > 1) return false;
    if (alt == l->data_alt) return true;
    l->data_alt = (uint8_t)alt;
    if (alt == 0) {
        if (l->data_read.busy) finish_transfer(&l->data_read, VPHONE_USB_IP_ABORTED, 0);
        if (l->data_write.busy) finish_transfer(&l->data_write, VPHONE_USB_IP_ABORTED, 0);
        l->queue_head = l->queue_count = l->queue_off = 0;
        l->zero_length_due = false;
        return true;
    }
    /* NETWORK_CONNECTION (connected), then CONNECTION_SPEED_CHANGE, as Linux's ECM function sends them. */
    static const uint8_t connected[8] = {0xa1, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00};
    uint8_t speed[16] = {0xa1, 0x2a, 0x00, 0x00, 0x00, 0x00, 0x08, 0x00};
    wr32le(speed + 8, 1000000000U);
    wr32le(speed + 12, 1000000000U);
    queue_notice(l, connected, sizeof(connected));
    queue_notice(l, speed, sizeof(speed));
    fprintf(stderr, "[host-link] macOS turned the adapter on\n");
    return true;
}

static bool device_control(void *ctx, const uint8_t setup[8], uint8_t *data,
                           vphone_usb_ip_done_t done, void *token) {
    host_link_t *l = ctx;
    uint16_t value = rd16le(setup + 2), index = rd16le(setup + 4), length = rd16le(setup + 6);
    uint8_t reply[256];
    uint32_t reply_len = 0;
    bool ok = true;
    switch ((setup[0] << 8) | setup[1]) {
    case 0x8006: /* GET_DESCRIPTOR */
        if ((value >> 8) == 1) {
            memcpy(reply, k_device_descriptor, sizeof(k_device_descriptor));
            reply_len = sizeof(k_device_descriptor);
        } else if ((value >> 8) == 2 && (value & 0xff) == 0) {
            memcpy(reply, k_config_descriptor, sizeof(k_config_descriptor));
            reply_len = sizeof(k_config_descriptor);
        } else if ((value >> 8) == 3) {
            reply_len = string_descriptor(l, (uint8_t)value, reply);
            ok = reply_len > 0;
        } else {
            ok = false; /* no device qualifier, no BOS */
        }
        break;
    case 0x0005: break; /* SET_ADDRESS: the bus here has no addresses */
    case 0x0009: /* SET_CONFIGURATION */
        ok = value <= 1;
        if (ok) {
            forget_state(l);
            l->configuration = (uint8_t)value;
        }
        break;
    case 0x8008: reply[0] = l->configuration; reply_len = 1; break;
    case 0x8000: case 0x8100: case 0x8200: reply[0] = reply[1] = 0; reply_len = 2; break; /* GET_STATUS */
    case 0x0001: case 0x0101: case 0x0201: break; /* CLEAR_FEATURE */
    case 0x0003: case 0x0103: case 0x0203: break; /* SET_FEATURE */
    case 0x010b: ok = l->configuration == 1 && set_interface(l, index, value); break;
    case 0x810a: reply[0] = index == 1 ? l->data_alt : 0; reply_len = 1; break;
    case 0x2140: case 0x2141: case 0x2143: break; /* multicast, power and packet filters: everything passes */
    case 0xa142: case 0xa144: /* GET_ETHERNET_POWER_MANAGEMENT_PATTERN_FILTER, GET_ETHERNET_STATISTIC */
        reply_len = length < sizeof(reply) ? length : sizeof(reply);
        memset(reply, 0, reply_len);
        break;
    default: ok = false; break;
    }
    if (!ok) {
        done(token, VPHONE_USB_IP_STALLED, 0);
        return true;
    }
    if (!(setup[0] & 0x80)) {
        done(token, VPHONE_USB_IP_MOVED, length); /* whatever the host sent is taken */
        return true;
    }
    if (reply_len > length) reply_len = length;
    memcpy(data, reply, reply_len);
    done(token, VPHONE_USB_IP_MOVED, reply_len);
    return true;
}

static bool device_transfer(void *ctx, uint8_t endpoint, uint8_t *data, uint32_t length,
                            vphone_usb_ip_done_t done, void *token) {
    host_link_t *l = ctx;
    bool data_on = l->configuration == 1 && l->data_alt == 1;
    if (endpoint == EP_DATA_OUT && data_on) {
        if (from_mac(l, data, length)) {
            l->from_mac++;
            done(token, VPHONE_USB_IP_MOVED, length);
        } else {
            /* The host sends nothing more until this ends: retry_held() finishes it. */
            l->data_write = (link_transfer_t){ .busy = true, .data = data, .length = length,
                                               .done = done, .token = token, .since_ns = now_ns() };
        }
    } else if ((endpoint == EP_DATA_IN && data_on) || (endpoint == EP_NOTIFY && l->configuration == 1)) {
        /* Held until there is something to read; deliver() answers it. */
        link_transfer_t *read = endpoint == EP_NOTIFY ? &l->notify_read : &l->data_read;
        *read = (link_transfer_t){ .busy = true, .data = data, .length = length, .done = done, .token = token };
        l->kick = true;
    } else {
        done(token, VPHONE_USB_IP_STALLED, 0);
    }
    return true;
}

static bool device_reset(void *ctx, vphone_usb_ip_done_t done, void *token) {
    forget_state(ctx);
    done(token, VPHONE_USB_IP_MOVED, 0);
    return true;
}

static void device_cancel(void *ctx, uint8_t endpoint) {
    host_link_t *l = ctx;
    link_transfer_t *held = endpoint == EP_NOTIFY ? &l->notify_read
                          : endpoint == EP_DATA_IN ? &l->data_read
                          : endpoint == EP_DATA_OUT ? &l->data_write : NULL;
    if (held && held->busy) finish_transfer(held, VPHONE_USB_IP_ABORTED, 0); /* nothing was moved */
}

static bool device_describe(void *ctx, vphone_usb_ip_device_t *out) {
    (void)ctx;
    memcpy(out->device_descriptor, k_device_descriptor, sizeof(k_device_descriptor));
    memcpy(out->config_descriptor, k_config_descriptor, sizeof(k_config_descriptor));
    out->config_len = sizeof(k_config_descriptor);
    return true;
}

static vphone_usb_ip_claim_t device_claim(void *ctx) {
    (void)ctx;
    return VPHONE_USB_IP_CLAIMED;
}

/* ---------- Connection ---------- */

/* As vphone_hv_usb_export.c queues output, without the lock: only this thread calls it. */
static void queue_output(void *ctx, const void *bytes, size_t length) {
    host_link_t *x = ctx;
    if (x->out_failed || length == 0) return;
    if (x->out_off == x->out_len) x->out_off = x->out_len = 0;
    if (x->out_len + length > x->out_cap && x->out_off > 0) {
        memmove(x->out, x->out + x->out_off, x->out_len - x->out_off);
        x->out_len -= x->out_off;
        x->out_off = 0;
    }
    if (x->out_len + length > x->out_cap) {
        size_t cap = x->out_cap ? x->out_cap : 128 * 1024;
        while (cap < x->out_len + length) cap *= 2;
        uint8_t *grown = cap <= LINK_MAX_UNSENT ? realloc(x->out, cap) : NULL;
        if (!grown) {
            x->out_failed = true;
            return;
        }
        x->out = grown;
        x->out_cap = cap;
    }
    memcpy(x->out + x->out_len, bytes, length);
    x->out_len += length;
}

/* False once the connection is broken. */
static bool send_output(host_link_t *x, int fd) {
    bool ok = true;
    while (ok && x->out_off < x->out_len) {
        ssize_t n = send(fd, x->out + x->out_off, x->out_len - x->out_off, MSG_DONTWAIT);
        if (n > 0) x->out_off += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else if (n < 0 && errno == EAGAIN) break;
        else ok = false;
    }
    return ok;
}

static void end_client(host_link_t *l, const char *reason) {
    vphone_usb_ip_close(l->client);
    forget_state(l); /* ends the transfers it still holds */
    vphone_usb_ip_destroy(l->client);
    l->client = NULL;
    close_fd(&l->client_fd);
    if (l->imported) {
        fprintf(stderr, "[host-link] the adapter was unplugged: %s (frames to the Mac %llu, from the Mac %llu, "
                "dropped for the Mac %llu, for the guest %llu)\n", reason, (unsigned long long)l->to_mac,
                (unsigned long long)l->from_mac, (unsigned long long)l->dropped_to_mac,
                (unsigned long long)l->dropped_to_guest);
    }
    l->imported = false;
}

static void begin_client(host_link_t *l, int fd) {
    static const vphone_usb_ip_ops_t k_ops = {
        .send = queue_output,
        .describe = device_describe,
        .claim = device_claim,
        .control = device_control,
        .transfer = device_transfer,
        .reset = device_reset,
        .cancel = device_cancel,
    };
    l->client = vphone_usb_ip_create(&k_ops, l);
    if (!l->client) {
        close(fd);
        return;
    }
    l->client_fd = fd;
    l->reading = true;
    l->imported = false;
    l->out_len = l->out_off = 0;
    l->out_failed = false;
    l->request_deadline_ns = vphone_usb_int_monotonic_deadline_ns(LINK_REQUEST_MS);
}

static void accept_client(host_link_t *l) {
    int fd = accept(l->listen_fd, NULL, NULL);
    if (fd < 0) return;
    int one = 1;
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    vphone_usb_int_set_nosigpipe(fd);
    vphone_usb_int_set_nonblock(fd);
    if (!vphone_usb_int_is_own_client(fd)) {
        fprintf(stderr, "[host-link] refused a client that does not run as this user\n");
        close(fd);
        return;
    }
    begin_client(l, fd);
}

/* One round of the client's socket. */
static void serve_client(host_link_t *l, short revents, uint8_t *buf) {
    if ((revents & POLLOUT) && !send_output(l, l->client_fd)) {
        end_client(l, "the client closed the connection");
        return;
    }
    if (l->out_failed) {
        end_client(l, "the client does not read its data");
        return;
    }
    if (!l->reading) {
        if (l->out_off == l->out_len || (revents & (POLLHUP | POLLERR))) end_client(l, "the request is answered");
        return;
    }
    if (!(revents & (POLLIN | POLLHUP | POLLERR))) return;
    ssize_t got = recv(l->client_fd, buf, LINK_READ_SIZE, MSG_DONTWAIT);
    if (got < 0 && (errno == EINTR || errno == EAGAIN)) return;
    if (got <= 0) {
        end_client(l, "the client closed the connection");
        return;
    }
    l->reading = vphone_usb_ip_receive(l->client, buf, (size_t)got);
    if (!l->imported && vphone_usb_ip_imported(l->client)) {
        l->imported = true;
        l->to_mac = l->from_mac = l->dropped_to_mac = l->dropped_to_guest = 0;
        fprintf(stderr, "[host-link] a client plugged the adapter into this Mac\n");
    }
}

/* ---------- Thread ---------- */

static void take_change(host_link_t *l) {
    pthread_mutex_lock(&l->lock);
    if (l->change) {
        close_fd(&l->stack_fd);
        close_fd(&l->guest_fd);
        l->stack_hold_len = 0;
        l->stack_fd = l->next_stack_fd;
        l->guest_fd = l->next_guest_fd;
        if (l->guest_fd >= 0) {
            memcpy(l->guest_mac, l->next_guest_mac, 6);
            l->addresses = l->next_addresses;
        }
        l->next_stack_fd = l->next_guest_fd = -1;
        l->change = false;
    }
    pthread_mutex_unlock(&l->lock);
}

/* Passes on what one network socket has, a burst at a time, until something has to wait. */
static void drain_socket(host_link_t *l, int *fd, short revents, bool from_guest_port, uint8_t *buf) {
    for (int i = 0; i < LINK_BURST && *fd >= 0; i++) {
        if (from_guest_port ? mac_queue_blocks(l) : l->stack_hold_len != 0) break;
        ssize_t n = recv(*fd, buf, LINK_READ_SIZE, MSG_DONTWAIT);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) break;
        if (n <= 0) {
            if (revents & (POLLHUP | POLLERR)) close_fd(fd); /* the other end is gone */
            break;
        }
        if (from_guest_port) {
            from_guest(l, buf, (uint32_t)n);
        } else if (!offer_to_guest(l, buf, (uint32_t)n)) {
            if ((size_t)n > LINK_HOLD_MAX) {
                l->dropped_to_guest++;
            } else {
                memcpy(l->stack_hold, buf, (size_t)n);
                l->stack_hold_len = (uint32_t)n;
                l->stack_hold_since_ns = now_ns();
            }
        }
    }
}

static void *link_main(void *arg) {
    host_link_t *l = arg;
    pthread_setname_np("vphone-host-link");
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    uint8_t *buf = malloc(LINK_READ_SIZE);
    if (!buf) return NULL;
    for (;;) {
        take_change(l);
        if (l->client && !l->reading && l->out_off == l->out_len) end_client(l, "the request is answered");
        retry_held(l);
        if (l->kick) {
            l->kick = false;
            deliver(l);
        }
        bool guest_waits = mac_queue_blocks(l);
        bool held = l->stack_hold_len != 0 || l->data_write.busy;
        struct pollfd pfds[4];
        int slots[4] = {-1, -1, -1, -1}; /* wake, userspace network, guest, listener or client */
        nfds_t n = 0;
        pfds[n] = (struct pollfd){ .fd = l->wake_pipe[0], .events = POLLIN }; slots[0] = (int)n++;
        if (l->stack_fd >= 0 && !l->stack_hold_len) {
            pfds[n] = (struct pollfd){ .fd = l->stack_fd, .events = POLLIN }; slots[1] = (int)n++;
        }
        if (l->guest_fd >= 0 && !guest_waits) {
            pfds[n] = (struct pollfd){ .fd = l->guest_fd, .events = POLLIN }; slots[2] = (int)n++;
        }
        if (l->client) {
            short events = (short)((l->reading ? POLLIN : 0) | (l->out_len > l->out_off ? POLLOUT : 0));
            pfds[n] = (struct pollfd){ .fd = l->client_fd, .events = events }; slots[3] = (int)n++;
        } else {
            pfds[n] = (struct pollfd){ .fd = l->listen_fd, .events = POLLIN }; slots[3] = (int)n++;
        }
        int timeout = l->client && !l->imported ? remaining_ms(l->request_deadline_ns) : -1;
        if (held) timeout = sooner(timeout, LINK_RETRY_MS);
        if (guest_waits) {
            timeout = sooner(timeout, remaining_ms(l->queue_full_since_ns + (uint64_t)LINK_STALL_MS * 1000000ULL));
        }
        int ready = poll(pfds, n, timeout);
        if (l->client && !l->imported && remaining_ms(l->request_deadline_ns) == 0) {
            end_client(l, "the client asked for nothing");
            continue;
        }
        if (ready <= 0) continue;
        if (pfds[slots[0]].revents) vphone_usb_int_wakeup_pipe_drain(l->wake_pipe[0]);
        if (slots[1] >= 0 && pfds[slots[1]].revents) drain_socket(l, &l->stack_fd, pfds[slots[1]].revents, false, buf);
        if (slots[2] >= 0 && pfds[slots[2]].revents) drain_socket(l, &l->guest_fd, pfds[slots[2]].revents, true, buf);
        short revents = pfds[slots[3]].revents;
        if (!revents) continue;
        if (l->client) serve_client(l, revents, buf);
        else accept_client(l);
    }
    return NULL;
}

static host_link_t *link_start(uint16_t port, const uint8_t guest_mac[6]) {
    host_link_t *l = calloc(1, sizeof(*l));
    if (!l) return NULL;
    l->queue = calloc(LINK_QUEUE_FRAMES, sizeof(*l->queue));
    l->stack_hold = malloc(LINK_HOLD_MAX);
    l->port = port;
    /* The adapter's MAC follows the guest's, which is the machine's own: two machines' adapters
     * differ. Locally administered and unicast, and never the guest's or the gateway's. Set before
     * the thread starts, which reads it. */
    memcpy(l->adapter_mac, guest_mac, 6);
    l->adapter_mac[0] = (uint8_t)((l->adapter_mac[0] | 0x02) & ~0x01);
    l->adapter_mac[5] ^= 0x01;
    if (memcmp(l->adapter_mac, k_gateway_mac, 6) == 0) l->adapter_mac[5] ^= 0x02;
    l->next_stack_fd = l->next_guest_fd = l->stack_fd = l->guest_fd = l->client_fd = -1;
    l->wake_pipe[0] = l->wake_pipe[1] = -1;
    pthread_mutex_init(&l->lock, NULL);

    struct sockaddr_in address = { .sin_len = sizeof(address), .sin_family = AF_INET, .sin_port = htons(port) };
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    int one = 1;
    l->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    bool ok = l->queue && l->stack_hold && l->listen_fd >= 0 &&
              setsockopt(l->listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one)) == 0 &&
              bind(l->listen_fd, (struct sockaddr *)&address, sizeof(address)) == 0 &&
              listen(l->listen_fd, 4) == 0 && pipe(l->wake_pipe) == 0;
    if (ok) {
        (void)fcntl(l->listen_fd, F_SETFD, FD_CLOEXEC);
        vphone_usb_int_set_nonblock(l->listen_fd);
        for (int i = 0; i < 2; i++) {
            (void)fcntl(l->wake_pipe[i], F_SETFD, FD_CLOEXEC);
            vphone_usb_int_set_nonblock(l->wake_pipe[i]);
        }
        ok = pthread_create(&l->thread, NULL, link_main, l) == 0;
    }
    if (!ok) {
        fprintf(stderr, "[host-link] cannot listen on 127.0.0.1:%u: %s\n", (unsigned)port, strerror(errno ? errno : EAGAIN));
        close_fd(&l->listen_fd);
        close_fd(&l->wake_pipe[0]);
        close_fd(&l->wake_pipe[1]);
        pthread_mutex_destroy(&l->lock);
        free(l->stack_hold);
        free(l->queue);
        free(l);
        return NULL;
    }
    fprintf(stderr, "[host-link] listening on 127.0.0.1:%u: usbip-macos -r 127.0.0.1 -p %u attach --busid %s\n",
            (unsigned)port, (unsigned)port, VPHONE_USB_IP_BUS_ID);
    return l;
}

static void socket_buffers(int fd) {
    int size = LINK_SOCKET_BUFFER;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, sizeof(size));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size));
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
}

/* Hands the thread its next pair of network sockets, -1 for none. */
static void hand_over(host_link_t *l, int stack_fd, int guest_fd, const uint8_t guest_mac[6],
                      const link_addresses_t *addresses) {
    pthread_mutex_lock(&l->lock);
    close_fd(&l->next_stack_fd); /* a pair the thread never took */
    close_fd(&l->next_guest_fd);
    l->next_stack_fd = stack_fd;
    l->next_guest_fd = guest_fd;
    if (guest_mac) memcpy(l->next_guest_mac, guest_mac, 6);
    if (addresses) l->next_addresses = *addresses;
    l->change = true;
    pthread_mutex_unlock(&l->lock);
    vphone_usb_int_wakeup_pipe_signal(l->wake_pipe[1]);
}

int vphone_host_link_attach(int stack_fd, const uint8_t guest_mac[6], const vphone_host_link_config_t *cfg) {
    if (!cfg || cfg->port == 0 || stack_fd < 0) return -1;
    if (cfg->prefix_length < 8 || cfg->prefix_length > 29 || !cfg->mac_address || !cfg->server_address) {
        fprintf(stderr, "[host-link] no usable addresses for the Mac; the host link is off\n");
        return -1;
    }
    link_addresses_t addresses;
    wr32be(addresses.mac, cfg->mac_address);
    wr32be(addresses.server, cfg->server_address);
    wr32be(addresses.netmask, 0xffffffffU << (32 - cfg->prefix_length));

    pthread_mutex_lock(&g_link_lock);
    if (!g_link) {
        g_link = link_start(cfg->port, guest_mac);
    } else if (g_link->port != cfg->port) {
        fprintf(stderr, "[host-link] still on port %u until vphone-hv restarts\n", (unsigned)g_link->port);
    }
    host_link_t *l = g_link;
    pthread_mutex_unlock(&g_link_lock);
    if (!l) return -1;

    int pair[2] = {-1, -1};
    int stack = -1;
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, pair) != 0 || (stack = dup(stack_fd)) < 0) {
        fprintf(stderr, "[host-link] cannot make the switch: %s\n", strerror(errno));
        close_fd(&pair[0]);
        close_fd(&pair[1]);
        return -1;
    }
    socket_buffers(pair[0]);
    socket_buffers(pair[1]);
    (void)fcntl(stack, F_SETFD, FD_CLOEXEC);
    hand_over(l, stack, pair[0], guest_mac, &addresses);
    return pair[1];
}

uint16_t vphone_host_link_port(void) {
    pthread_mutex_lock(&g_link_lock);
    uint16_t port = g_link ? g_link->port : 0;
    pthread_mutex_unlock(&g_link_lock);
    return port;
}

void vphone_host_link_detach(void) {
    pthread_mutex_lock(&g_link_lock);
    host_link_t *l = g_link;
    pthread_mutex_unlock(&g_link_lock);
    if (l) hand_over(l, -1, -1, NULL, NULL);
}

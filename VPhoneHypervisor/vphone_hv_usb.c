#define _DARWIN_C_SOURCE
#include "vphone_hv_usb.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

/* ---------- Constants & Wire Structures ---------- */

enum {
    USB_MAX_MEM_REGIONS        = 4,
    USB_MAX_EP_SLOTS           = 32,
    USB_SIMPLE_VQ_CAP          = 64,
    USB_SIMPLE_DESC_NEXT       = 0x0001,
    USB_SIMPLE_DESC_WRITE      = 0x0002,
    USB_SIMPLE_DESC_COMPLETE   = 0x8000,
    USB_APPLE_VID              = 0x05ac,
    USB_PID_WTF                = 0x1222,
    USB_PID_DFU                = 0x1227,
    USB_PID_RECOVERY_1         = 0x1280,
    USB_PID_RECOVERY_2         = 0x1281,
    USB_PID_RECOVERY_3         = 0x1282,
    USB_PID_RECOVERY_4         = 0x1283,
    USB_PID_PORT_DFU           = 0xf014,
    USB_DEFAULT_TIMEOUT_MS     = 5000,
    USB_MAX_ENUM_DESC          = 2048,
    USB_MAX_RPC_CLIENTS        = 32,
    USBMUX_MAX_CLIENTS         = 32,
    USBMUX_MAX_MSG             = 256 * 1024,
    USBMUX_CLIENT_MAX_OUT      = 1024 * 1024,
    USBMUX_MAX_PAIR_RECORDS    = 4,
    USBMUX_HDR_LEN             = 16,
    USBMUX_VERSION_BINARY      = 0,
    USBMUX_VERSION_PLIST       = 1,
    USBMUX_MSG_RESULT          = 1,
    USBMUX_MSG_CONNECT         = 2,
    USBMUX_MSG_LISTEN          = 3,
    USBMUX_MSG_PLIST           = 8,
    USBMUX_RESULT_OK           = 0,
    USBMUX_RESULT_BADCOMMAND   = 1,
    USBMUX_RESULT_BADDEV       = 2,
    USBMUX_RESULT_CONNREFUSED  = 3,
    USBMUX_RESULT_BADVERSION   = 6,
    MUX_PROTO_VERSION          = 0,
    MUX_PROTO_TCP              = 6,
    MUX_TCP_FIN                = 0x01,
    MUX_TCP_SYN                = 0x02,
    MUX_TCP_RST                = 0x04,
    MUX_TCP_PSH                = 0x08,
    MUX_TCP_ACK                = 0x10,
    MUX_MAX_CONNS              = 16,
    MUX_BULK_BUF_SZ            = 65536,
};

#define MUX_MAGIC 0xfeedfaceU

typedef enum {
    USB_TRANSPORT_NONE   = 0,
    USB_TRANSPORT_SIMPLE = 1,
    USB_TRANSPORT_PCI    = 2,
} usb_transport_t;

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint32_t len;
    uint16_t count;
    uint16_t flags;
} simple_virtio_desc_t;

typedef struct __attribute__((packed)) {
    uint32_t length;
    uint8_t  endpoint;
    uint8_t  type;
} usb_vq0_evt_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t type;
    uint8_t endpoint;
} usb_vq1_cmd_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t  bm_request_type;
    uint8_t  b_request;
    uint16_t w_value;
    uint16_t w_index;
    uint16_t w_length;
} usb_setup_pkt_t;

typedef struct __attribute__((packed)) {
    uint32_t length;
    uint32_t version;
    uint32_t message;
    uint32_t tag;
} usbmuxd_hdr_t;

typedef struct __attribute__((packed)) {
    uint32_t protocol;
    uint32_t length;
    uint32_t magic;
    uint16_t tx_seq;
    uint16_t rx_seq;
} mux_v2_hdr_t;

typedef struct __attribute__((packed)) {
    uint32_t major;
    uint32_t minor;
    uint32_t padding;
} mux_version_body_t;

typedef struct __attribute__((packed)) {
    uint16_t sport;
    uint16_t dport;
    uint32_t seq;
    uint32_t ack;
    uint8_t  off_res;
    uint8_t  flags;
    uint16_t window;
    uint16_t checksum;
    uint16_t urg_ptr;
} mux_tcp_hdr_t;

/* ---------- Internal State ---------- */

typedef struct {
    uint8_t *host_ptr;
    uint64_t ipa_base;
    uint64_t size;
} usb_mem_region_t;

typedef struct usb_pending_evt {
    usb_vq0_evt_hdr_t       hdr;
    bool                    has_setup;
    uint8_t                 setup[8];
    uint8_t                *payload;
    uint32_t                payload_len;
    uint32_t                short_retries;
    struct usb_pending_evt *next;
} usb_pending_evt_t;

typedef struct {
    bool           in_flight;
    bool           completed;
    bool           paused;
    bool           pause_pending;
    uint32_t       generation;
    uint32_t       active_gen;
    int32_t        status;
    uint8_t       *rx_buf;
    uint32_t       rx_len;
    uint32_t       rx_cap;
    pthread_cond_t done_cv;
} usb_ep_slot_t;

typedef struct {
    bool     used;
    char     udid[128];
    uint8_t *data;
    size_t   len;
} usbmux_pair_record_t;

typedef enum {
    USBMUX_CLI_CONTROL  = 0,
    USBMUX_CLI_LISTENER = 1,
    USBMUX_CLI_STREAM   = 2,
} usbmux_cli_mode_t;

typedef struct {
    bool              active;
    int               fd;
    usbmux_cli_mode_t mode;
    uint16_t          local_port;
    uint16_t          remote_port;
    uint32_t          tx_seq;
    uint32_t          rx_seq;
    uint32_t          peer_ack;
    uint32_t          peer_wnd;
    uint32_t          connect_tag;
    bool              syn_sent;
    bool              established;
    bool              notified_attached;
    uint8_t          *out_buf;
    size_t            out_len;
    size_t            out_off;
    size_t            out_cap;
    bool              close_after_flush;
} usbmux_client_t;

struct vphone_usb {
    pthread_mutex_t     lock;
    pthread_mutex_t     xfer_lock;
    pthread_mutex_t     vq0_drain_lock;
    pthread_cond_t      reset_cv;

    /* Guest memory regions for SimpleVirtioDevice DMA */
    uint8_t            *guest_ram;
    uint64_t            dram_base;
    uint64_t            dram_size;
    usb_mem_region_t    mem_regions[USB_MAX_MEM_REGIONS];
    uint32_t            num_mem_regions;

    /* VirtIO-PCI transport callbacks */
    vphone_usb_vq_ops_t vq_ops;
    void               *vq_ctx;
    bool                has_vq_ops;

    /* Active guest transport & enable registers */
    usb_transport_t     transport;
    uint32_t            simple_enable;  /* +0x400 */
    uint32_t            simple_status;  /* +0x404 */
    uint32_t            simple_qsel;    /* +0x410 */
    uint32_t            disabled;       /* +0x420 / PCI dev cfg +0x00 */

    /* SimpleVirtioDevice submitted VQ 0 descriptor GPAs */
    uint64_t            simple_vq0[USB_SIMPLE_VQ_CAP];
    uint32_t            simple_vq0_head;
    uint32_t            simple_vq0_tail;
    uint32_t            simple_vq0_count;

    /* Host -> Guest pending event FIFO */
    usb_pending_evt_t  *evt_head;
    usb_pending_evt_t  *evt_tail;

    /* Per-endpoint synchronous transaction state */
    usb_ep_slot_t       eps[USB_MAX_EP_SLOTS];
    bool                reset_in_flight;
    bool                reset_completed;

    /* Enumerated USB device identity */
    bool                guest_present;
    bool                enumerated;
    bool                connected;
    uint32_t            generation;
    uint64_t            fallback_ecid;
    uint64_t            ecid;
    uint16_t            vid;
    uint16_t            pid;
    uint16_t            bcd_device;
    uint8_t             cur_config;
    uint8_t             cur_interface;
    uint8_t             cur_alt_setting;
    uint8_t             mux_config_val;
    uint8_t             mux_ep_in;
    uint8_t             mux_ep_out;
    char                serial_string[256];
    char                product_string[128];
    char                buid[64];

    /* DFU/Recovery Unix RPC server */
    char               *usb_sock_path;
    int                 usb_listen_fd;
    int                 usb_wakeup_pipe[2];
    pthread_t           usb_thread;
    bool                usb_thread_running;
    int                 rpc_client_fds[USB_MAX_RPC_CLIENTS];
    uint32_t            active_rpc_workers;
    pthread_cond_t      rpc_workers_cv;

    /* User-space usbmuxd Unix server */
    char               *usbmuxd_sock_path;
    int                 usbmuxd_listen_fd;
    int                 usbmuxd_wakeup_pipe[2];
    pthread_t           usbmuxd_thread;
    bool                usbmuxd_thread_running;
    usbmux_client_t     usbmux_clients[USBMUX_MAX_CLIENTS];
    usbmux_pair_record_t pair_records[USBMUX_MAX_PAIR_RECORDS];
    uint16_t            next_mux_sport;
    pthread_mutex_t     mux_tx_lock;
    uint16_t            mux_tx_pkt_seq;
    uint16_t            mux_rx_pkt_seq;
    bool                mux_version_negotiated;
    pthread_cond_t      mux_rx_cv;
    pthread_t           mux_rx_thread;
    bool                mux_rx_thread_running;

    _Atomic bool        stop;

    /* Diagnostics */
    _Atomic uint64_t    stat_ctrl;
    _Atomic uint64_t    stat_bulk;
    _Atomic uint64_t    stat_resets;
    _Atomic uint64_t    stat_vq0;
    _Atomic uint64_t    stat_vq1;
    _Atomic uint64_t    stat_usbmux;
};

/* ---------- Utility Helpers ---------- */

static inline uint32_t ep_to_slot(uint8_t ep) {
    return (uint32_t)(ep & 0x0fU) | ((ep & 0x80U) ? 16U : 0U);
}

static void set_nosigpipe(int fd) {
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
}

static void set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static void wakeup_pipe_signal(int wfd) {
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t r = write(wfd, &b, 1);
        (void)r;
    }
}

static void wakeup_pipe_drain(int rfd) {
    if (rfd < 0) return;
    uint8_t tmp[32];
    while (read(rfd, tmp, sizeof(tmp)) > 0) {
    }
}

static int bind_unix_socket(const char *path) {
    if (!path || path[0] == '\0') return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    set_nosigpipe(fd);
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    if (strlen(path) >= sizeof(sa.sun_path)) {
        close(fd);
        return -1;
    }
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", path);
    unlink(path);
    if (bind(fd, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        close(fd);
        return -1;
    }
    (void)chmod(path, 0777);
    if (listen(fd, 32) != 0) {
        unlink(path);
        close(fd);
        return -1;
    }
    set_nonblock(fd);
    return fd;
}

static int clamp_poll_timeout(uint32_t timeout_ms) {
    return (timeout_ms > (uint32_t)INT_MAX) ? INT_MAX : (int)timeout_ms;
}

static bool fd_read_exact(int fd, void *buf, size_t len, uint32_t timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    int tmo = clamp_poll_timeout(timeout_ms);
    while (got < len) {
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        int pr = poll(&pfd, 1, tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) return false;
        ssize_t n = recv(fd, p + got, len - got, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return false;
        }
        if (n == 0) return false;
        got += (size_t)n;
    }
    return true;
}

static bool fd_write_exact(int fd, const void *buf, size_t len, uint32_t timeout_ms) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    int tmo = clamp_poll_timeout(timeout_ms);
    while (sent < len) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        int pr = poll(&pfd, 1, tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) return false;
        ssize_t n = send(fd, p + sent, len - sent, 0);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            return false;
        }
        if (n == 0) return false;
        sent += (size_t)n;
    }
    return true;
}

static void abs_timeout_ms(struct timespec *ts, uint32_t timeout_ms) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    uint64_t ns = (uint64_t)tv.tv_usec * 1000ULL + (uint64_t)(timeout_ms % 1000U) * 1000000ULL;
    ts->tv_sec = tv.tv_sec + (time_t)(timeout_ms / 1000U) + (time_t)(ns / 1000000000ULL);
    ts->tv_nsec = (long)(ns % 1000000000ULL);
}

static void *usb_gpa_to_host_locked(const vphone_usb_t *usb, uint64_t gpa, uint64_t len) {
    if (usb->guest_ram && len <= usb->dram_size && gpa >= usb->dram_base) {
        uint64_t off = gpa - usb->dram_base;
        if (off <= usb->dram_size - len) return usb->guest_ram + off;
    }
    for (uint32_t i = 0; i < usb->num_mem_regions; i++) {
        const usb_mem_region_t *r = &usb->mem_regions[i];
        if (!r->host_ptr || len > r->size || gpa < r->ipa_base) continue;
        uint64_t off = gpa - r->ipa_base;
        if (off <= r->size - len) return r->host_ptr + off;
    }
    return NULL;
}

static bool is_boot_mode_pid(uint16_t pid) {
    return pid == USB_PID_WTF || pid == USB_PID_DFU || pid == USB_PID_PORT_DFU ||
           (pid >= USB_PID_RECOVERY_1 && pid <= USB_PID_RECOVERY_4);
}

static bool is_usbmux_device_locked(const vphone_usb_t *usb) {
    if (!usb->connected || usb->disabled) return false;
    if (usb->vid != USB_APPLE_VID) return false;
    if (usb->mux_ep_in != 0 && usb->mux_ep_out != 0) return true;
    return (usb->pid != 0 && !is_boot_mode_pid(usb->pid));
}

static void parse_ecid_from_serial(const char *serial, uint64_t *out_ecid) {
    if (!serial || !out_ecid) return;
    const char *p = strstr(serial, "ECID:");
    if (!p) return;
    uint64_t val = 0;
    if (sscanf(p + 5, "%" SCNx64, &val) == 1 && val != 0) {
        *out_ecid = val;
    }
}

static void free_pending_events_locked(vphone_usb_t *usb) {
    usb_pending_evt_t *cur = usb->evt_head;
    usb->evt_head = usb->evt_tail = NULL;
    while (cur) {
        usb_pending_evt_t *next = cur->next;
        free(cur->payload);
        free(cur);
        cur = next;
    }
}

static void abort_all_inflight_locked(vphone_usb_t *usb, int32_t status) {
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) {
        usb_ep_slot_t *s = &usb->eps[i];
        bool wake = false;
        if (s->in_flight && !s->completed) {
            s->status = status;
            s->completed = true;
            wake = true;
        }
        if (s->pause_pending) {
            s->pause_pending = false;
            wake = true;
        }
        if (wake) {
            s->generation++;
            pthread_cond_broadcast(&s->done_cv);
        }
    }
    if (usb->reset_in_flight && !usb->reset_completed) {
        usb->reset_completed = true;
        pthread_cond_broadcast(&usb->reset_cv);
    }
    pthread_cond_broadcast(&usb->mux_rx_cv);
}

static void usb_disconnect_locked(vphone_usb_t *usb) {
    bool was_connected = usb->connected || usb->guest_present || usb->enumerated;
    usb->guest_present = false;
    usb->enumerated = false;
    usb->connected = false;
    usb->vid = 0;
    usb->pid = 0;
    usb->bcd_device = 0;
    usb->cur_config = 0;
    usb->cur_interface = 0;
    usb->cur_alt_setting = 0;
    usb->mux_config_val = 0;
    usb->mux_ep_in = 0;
    usb->mux_ep_out = 0;
    usb->mux_tx_pkt_seq = 0;
    usb->mux_rx_pkt_seq = 0;
    usb->mux_version_negotiated = false;
    usb->serial_string[0] = '\0';
    usb->product_string[0] = '\0';
    usb->simple_vq0_head = usb->simple_vq0_tail = usb->simple_vq0_count = 0;
    free_pending_events_locked(usb);
    abort_all_inflight_locked(usb, VPHONE_USB_STATUS_NO_DEVICE);
    if (was_connected) {
        usb->generation++;
        wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
    }
}

/* ---------- VQ 0 (Host -> Guest) Delivery Engine ---------- */

static uint32_t write_evt_to_iovs(const usb_pending_evt_t *ev,
                                  const vphone_usb_iov_t *w, uint32_t nw) {
    const uint8_t *parts[3] = {
        (const uint8_t *)&ev->hdr,
        ev->has_setup ? ev->setup : NULL,
        ev->payload
    };
    uint32_t lens[3] = {
        (uint32_t)sizeof(ev->hdr),
        ev->has_setup ? 8U : 0U,
        ev->payload_len
    };
    uint64_t total = (uint64_t)lens[0] + (uint64_t)lens[1] + (uint64_t)lens[2];
    uint64_t w_cap = 0;
    for (uint32_t i = 0; i < nw; i++) w_cap += (uint64_t)w[i].len;
    if (w_cap < total) return 0;

    uint32_t wi = 0, woff = 0, written = 0;
    for (int p = 0; p < 3; p++) {
        uint32_t rem = lens[p];
        const uint8_t *src = parts[p];
        while (rem > 0 && wi < nw) {
            uint32_t avail = w[wi].len - woff;
            uint32_t n = rem < avail ? rem : avail;
            memcpy(w[wi].base + woff, src, n);
            src += n;
            rem -= n;
            woff += n;
            written += n;
            if (woff == w[wi].len) {
                wi++;
                woff = 0;
            }
        }
    }
    return written;
}

static bool usb_deliver_one_simple_locked(vphone_usb_t *usb, const usb_pending_evt_t *ev) {
    if (usb->simple_vq0_count == 0) return false;
    uint64_t desc_gpa = usb->simple_vq0[usb->simple_vq0_head];

    vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
    uint32_t nw = 0;
    uint64_t cur_gpa = desc_gpa;
    simple_virtio_desc_t *first_desc = NULL;

    for (uint32_t i = 0; i < VPHONE_USB_MAX_IOV; i++) {
        simple_virtio_desc_t *d = (simple_virtio_desc_t *)usb_gpa_to_host_locked(
            usb, cur_gpa, sizeof(simple_virtio_desc_t));
        if (!d) return false;
        if (i == 0) first_desc = d;
        simple_virtio_desc_t snap;
        memcpy(&snap, d, sizeof(snap));
        if ((snap.flags & USB_SIMPLE_DESC_WRITE) && snap.len > 0) {
            uint8_t *ptr = (uint8_t *)usb_gpa_to_host_locked(usb, snap.addr, snap.len);
            if (!ptr) return false;
            w[nw].base = ptr;
            w[nw].len = snap.len;
            nw++;
        }
        if (!(snap.flags & USB_SIMPLE_DESC_NEXT)) break;
        cur_gpa += sizeof(simple_virtio_desc_t);
    }

    uint32_t used = write_evt_to_iovs(ev, w, nw);
    if (used == 0 || !first_desc) return false;

    usb->simple_vq0_head = (usb->simple_vq0_head + 1U) % USB_SIMPLE_VQ_CAP;
    usb->simple_vq0_count--;

    first_desc->len = used;
    atomic_thread_fence(memory_order_release);
    first_desc->flags = USB_SIMPLE_DESC_COMPLETE;
    atomic_fetch_add_explicit(&usb->stat_vq0, 1ULL, memory_order_relaxed);
    return true;
}

/*
 * Drain pending Host -> Guest events onto whichever transport is active.
 * MUST be called WITHOUT holding `usb->lock` so PCI vq_ops never invert lock order.
 */
static void usb_drain_vq0(vphone_usb_t *usb) {
    pthread_mutex_lock(&usb->vq0_drain_lock);
    for (;;) {
        pthread_mutex_lock(&usb->lock);
        if (usb->disabled || !usb->evt_head) {
            pthread_mutex_unlock(&usb->lock);
            break;
        }

        if (usb->transport == USB_TRANSPORT_SIMPLE) {
            usb_pending_evt_t *ev = usb->evt_head;
            if (!usb_deliver_one_simple_locked(usb, ev)) {
                pthread_mutex_unlock(&usb->lock);
                break;
            }
            usb->evt_head = ev->next;
            if (!usb->evt_head) usb->evt_tail = NULL;
            pthread_mutex_unlock(&usb->lock);
            free(ev->payload);
            free(ev);
            continue;
        }

        if (usb->transport == USB_TRANSPORT_PCI && usb->has_vq_ops) {
            /* Pop event from FIFO before releasing lock */
            usb_pending_evt_t *ev = usb->evt_head;
            usb->evt_head = ev->next;
            if (!usb->evt_head) usb->evt_tail = NULL;
            vphone_usb_vq_ops_t ops = usb->vq_ops;
            void *vq_ctx = usb->vq_ctx;
            pthread_mutex_unlock(&usb->lock);

            uint16_t head = 0;
            vphone_usb_iov_t r[VPHONE_USB_MAX_IOV];
            vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
            uint32_t nr = VPHONE_USB_MAX_IOV;
            uint32_t nw = VPHONE_USB_MAX_IOV;
            if (!ops.pop_vq(vq_ctx, 0, &head, r, &nr, w, &nw)) {
                /* Requeue at head of FIFO */
                pthread_mutex_lock(&usb->lock);
                ev->next = usb->evt_head;
                usb->evt_head = ev;
                if (!usb->evt_tail) usb->evt_tail = ev;
                pthread_mutex_unlock(&usb->lock);
                break;
            }

            uint32_t used = write_evt_to_iovs(ev, w, nw);
            ops.push_vq(vq_ctx, 0, head, used);
            if (used == 0) {
                uint64_t w_cap = 0;
                for (uint32_t i = 0; i < nw; i++) w_cap += (uint64_t)w[i].len;
                if (w_cap > 0 && ev->short_retries < 4U) {
                    ev->short_retries++;
                    pthread_mutex_lock(&usb->lock);
                    ev->next = usb->evt_head;
                    usb->evt_head = ev;
                    if (!usb->evt_tail) usb->evt_tail = ev;
                    pthread_mutex_unlock(&usb->lock);
                    continue;
                }
                fprintf(stderr,
                        "[USB] WARN: dropping VQ0 event type=%u ep=0x%02x (need %u bytes, guest cap %" PRIu64 ")\n",
                        ev->hdr.type, ev->hdr.endpoint,
                        (unsigned)(sizeof(ev->hdr) + (ev->has_setup ? 8U : 0U) + ev->payload_len),
                        w_cap);
                free(ev->payload);
                free(ev);
                continue;
            }
            atomic_fetch_add_explicit(&usb->stat_vq0, 1ULL, memory_order_relaxed);
            free(ev->payload);
            free(ev);
            continue;
        }

        pthread_mutex_unlock(&usb->lock);
        break;
    }
    pthread_mutex_unlock(&usb->vq0_drain_lock);
}

static bool usb_enqueue_evt_locked(vphone_usb_t *usb,
                                   uint8_t type, uint8_t ep, uint32_t hdr_len,
                                   const uint8_t *setup8,
                                   const uint8_t *payload, uint32_t payload_len) {
    usb_pending_evt_t *ev = (usb_pending_evt_t *)calloc(1, sizeof(*ev));
    if (!ev) return false;
    ev->hdr.length = hdr_len;
    ev->hdr.endpoint = ep;
    ev->hdr.type = type;
    if (setup8) {
        ev->has_setup = true;
        memcpy(ev->setup, setup8, 8);
    }
    if (payload && payload_len > 0) {
        ev->payload = (uint8_t *)malloc(payload_len);
        if (!ev->payload) {
            free(ev);
            return false;
        }
        memcpy(ev->payload, payload, payload_len);
        ev->payload_len = payload_len;
    }
    if (usb->evt_tail) {
        usb->evt_tail->next = ev;
        usb->evt_tail = ev;
    } else {
        usb->evt_head = usb->evt_tail = ev;
    }
    return true;
}

/* ---------- VQ 1 (Guest -> Host) Response Processing ---------- */

static void usb_handle_vq1_packet(vphone_usb_t *usb, const uint8_t *buf, uint32_t len) {
    if (len < sizeof(usb_vq1_cmd_hdr_t)) return;
    atomic_fetch_add_explicit(&usb->stat_vq1, 1ULL, memory_order_relaxed);

    uint8_t type = buf[0];
    uint8_t ep = buf[1];
    const uint8_t *data = buf + 2;
    uint32_t data_len = len - 2U;

    pthread_mutex_lock(&usb->lock);
    uint32_t slot_idx = ep_to_slot(ep);
    usb_ep_slot_t *slot = &usb->eps[slot_idx];

    switch (type) {
    case VPHONE_USB_CMD_RESPONSE:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            if (slot->rx_buf && data_len > 0) {
                uint32_t copy_n = data_len < slot->rx_cap ? data_len : slot->rx_cap;
                memcpy(slot->rx_buf, data, copy_n);
                slot->rx_len = copy_n;
            } else {
                slot->rx_len = data_len;
            }
            slot->status = VPHONE_USB_STATUS_OK;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_STALL:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            slot->rx_len = 0;
            slot->status = VPHONE_USB_STATUS_PIPE_STALL;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_ABORT:
        if (!slot->pause_pending && slot->in_flight && !slot->completed &&
            slot->active_gen == slot->generation) {
            slot->rx_len = 0;
            slot->status = VPHONE_USB_STATUS_IO_ERROR;
            slot->completed = true;
            pthread_cond_broadcast(&slot->done_cv);
        }
        break;
    case VPHONE_USB_CMD_RESET_COMPLETE:
        if (usb->reset_in_flight && !usb->reset_completed) {
            usb->reset_completed = true;
            pthread_cond_broadcast(&usb->reset_cv);
        }
        break;
    case VPHONE_USB_CMD_PAUSE_COMPLETE:
        slot->paused = true;
        slot->pause_pending = false;
        if (slot->in_flight && !slot->completed && slot->active_gen == slot->generation) {
            slot->rx_len = 0;
            slot->status = VPHONE_USB_STATUS_TIMEOUT;
            slot->completed = true;
        }
        pthread_cond_broadcast(&slot->done_cv);
        break;
    default:
        break;
    }
    pthread_mutex_unlock(&usb->lock);
}

/* ---------- Core USB Transactions (Host -> Guest -> Host) ---------- */

static int32_t usb_do_control_transfer(vphone_usb_t *usb,
                                       uint8_t bm_request_type, uint8_t b_request,
                                       uint16_t w_value, uint16_t w_index,
                                       uint8_t *data, uint16_t w_length,
                                       uint32_t timeout_ms, uint32_t *out_transferred) {
    if (out_transferred) *out_transferred = 0;
    if (timeout_ms == 0) timeout_ms = USB_DEFAULT_TIMEOUT_MS;
    bool is_in = (bm_request_type & 0x80U) != 0U;

    usb_setup_pkt_t setup;
    setup.bm_request_type = bm_request_type;
    setup.b_request = b_request;
    setup.w_value = w_value;
    setup.w_index = w_index;
    setup.w_length = w_length;

    pthread_mutex_lock(&usb->xfer_lock);
    pthread_mutex_lock(&usb->lock);

    if (!usb->guest_present || usb->disabled || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    usb_ep_slot_t *slot = &usb->eps[0];
    slot->generation++;
    slot->active_gen = slot->generation;
    slot->in_flight = true;
    slot->completed = false;
    slot->paused = false;
    slot->pause_pending = false;
    slot->status = VPHONE_USB_STATUS_IO_ERROR;
    slot->rx_buf = is_in ? data : NULL;
    slot->rx_cap = is_in ? w_length : 0U;
    slot->rx_len = 0U;

    uint32_t hdr_len = is_in ? 8U : (8U + (uint32_t)w_length);
    const uint8_t *out_payload = (!is_in && w_length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && w_length > 0) ? (uint32_t)w_length : 0U;

    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_TRANSFER, 0U, hdr_len,
                                (const uint8_t *)&setup, out_payload, out_len)) {
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    usb_drain_vq0(usb);

    struct timespec deadline;
    abs_timeout_ms(&deadline, timeout_ms);

    pthread_mutex_lock(&usb->lock);
    int wait_rc = 0;
    while (!slot->completed && !atomic_load(&usb->stop)) {
        wait_rc = pthread_cond_timedwait(&slot->done_cv, &usb->lock, &deadline);
        if (wait_rc == ETIMEDOUT) break;
    }

    int32_t st;
    uint32_t xferred = 0;
    bool need_pause = false;
    if (slot->completed) {
        st = slot->status;
        xferred = (st == VPHONE_USB_STATUS_OK) ? (is_in ? slot->rx_len : (uint32_t)w_length) : 0U;
    } else if (atomic_load(&usb->stop)) {
        st = VPHONE_USB_STATUS_NO_DEVICE;
    } else {
        st = VPHONE_USB_STATUS_TIMEOUT;
        slot->generation++;
        slot->pause_pending = true;
        slot->paused = false;
        if (usb->guest_present && !usb->disabled) {
            need_pause = usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_PAUSE_ENDPOINT,
                                                0U, 0U, NULL, NULL, 0U);
        }
    }
    slot->rx_buf = NULL;
    slot->rx_cap = 0;
    if (!need_pause) {
        slot->pause_pending = false;
        slot->in_flight = false;
    }
    pthread_mutex_unlock(&usb->lock);

    if (need_pause) {
        usb_drain_vq0(usb);
        struct timespec pdeadline;
        abs_timeout_ms(&pdeadline, 200);
        pthread_mutex_lock(&usb->lock);
        while (slot->pause_pending && usb->guest_present && !usb->disabled && !atomic_load(&usb->stop)) {
            if (pthread_cond_timedwait(&slot->done_cv, &usb->lock, &pdeadline) == ETIMEDOUT) {
                break;
            }
        }
        slot->pause_pending = false;
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
    }
    pthread_mutex_unlock(&usb->xfer_lock);

    atomic_fetch_add_explicit(&usb->stat_ctrl, 1ULL, memory_order_relaxed);
    if (out_transferred) *out_transferred = xferred;
    return st;
}

static int32_t usb_do_bulk_transfer(vphone_usb_t *usb,
                                    uint8_t endpoint, uint8_t *data,
                                    uint32_t length, uint32_t timeout_ms,
                                    uint32_t *out_transferred) {
    if (out_transferred) *out_transferred = 0;
    if (timeout_ms == 0) timeout_ms = USB_DEFAULT_TIMEOUT_MS;
    if ((endpoint & 0x0fU) == 0U) return VPHONE_USB_STATUS_INVALID;
    bool is_in = (endpoint & 0x80U) != 0U;

    pthread_mutex_lock(&usb->lock);
    if (!usb->guest_present || usb->disabled || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    uint32_t slot_idx = ep_to_slot(endpoint);
    usb_ep_slot_t *slot = &usb->eps[slot_idx];
    if (slot->in_flight || slot->pause_pending) {
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    slot->generation++;
    slot->active_gen = slot->generation;
    slot->in_flight = true;
    slot->completed = false;
    slot->paused = false;
    slot->pause_pending = false;
    slot->status = VPHONE_USB_STATUS_IO_ERROR;
    slot->rx_buf = is_in ? data : NULL;
    slot->rx_cap = is_in ? length : 0U;
    slot->rx_len = 0U;

    const uint8_t *out_payload = (!is_in && length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && length > 0) ? length : 0U;

    /*
     * Recovered wire rule (VirtualMachine.xpc 0x100272710 / 0x100272534):
     *   - Bulk IN  (ep & 0x80): hdr.length = requested_read_len, 0 payload bytes
     *   - Bulk OUT (!(ep & 0x80)): hdr.length = length, followed by `length` bytes
     */
    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_TRANSFER, endpoint, length,
                                NULL, out_payload, out_len)) {
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    usb_drain_vq0(usb);

    struct timespec deadline;
    bool infinite_wait = (timeout_ms == UINT32_MAX);
    if (!infinite_wait) {
        abs_timeout_ms(&deadline, timeout_ms);
    }

    pthread_mutex_lock(&usb->lock);
    while (!slot->completed && !atomic_load(&usb->stop)) {
        if (infinite_wait) {
            pthread_cond_wait(&slot->done_cv, &usb->lock);
        } else {
            int wait_rc = pthread_cond_timedwait(&slot->done_cv, &usb->lock, &deadline);
            if (wait_rc == ETIMEDOUT) break;
        }
    }

    int32_t st;
    uint32_t xferred = 0;
    bool need_pause = false;
    if (slot->completed) {
        st = slot->status;
        xferred = (st == VPHONE_USB_STATUS_OK) ? (is_in ? slot->rx_len : length) : 0U;
    } else if (atomic_load(&usb->stop)) {
        st = VPHONE_USB_STATUS_NO_DEVICE;
    } else {
        st = VPHONE_USB_STATUS_TIMEOUT;
        slot->generation++;
        slot->pause_pending = true;
        slot->paused = false;
        if (usb->guest_present && !usb->disabled) {
            need_pause = usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_PAUSE_ENDPOINT,
                                                endpoint, 0U, NULL, NULL, 0U);
        }
    }
    slot->rx_buf = NULL;
    slot->rx_cap = 0;
    if (!need_pause) {
        slot->pause_pending = false;
        slot->in_flight = false;
    }
    pthread_mutex_unlock(&usb->lock);

    if (need_pause) {
        usb_drain_vq0(usb);
        struct timespec pdeadline;
        abs_timeout_ms(&pdeadline, 200);
        pthread_mutex_lock(&usb->lock);
        while (slot->pause_pending && usb->guest_present && !usb->disabled && !atomic_load(&usb->stop)) {
            if (pthread_cond_timedwait(&slot->done_cv, &usb->lock, &pdeadline) == ETIMEDOUT) {
                break;
            }
        }
        slot->pause_pending = false;
        slot->in_flight = false;
        pthread_mutex_unlock(&usb->lock);
    }

    atomic_fetch_add_explicit(&usb->stat_bulk, 1ULL, memory_order_relaxed);
    if (out_transferred) *out_transferred = xferred;
    return st;
}

static int32_t usb_do_bus_reset(vphone_usb_t *usb, uint32_t timeout_ms) {
    if (timeout_ms == 0) timeout_ms = 2000;

    pthread_mutex_lock(&usb->xfer_lock);
    pthread_mutex_lock(&usb->lock);

    if (!usb->guest_present || usb->disabled || atomic_load(&usb->stop)) {
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_NO_DEVICE;
    }

    usb->reset_in_flight = true;
    usb->reset_completed = false;

    if (!usb_enqueue_evt_locked(usb, VPHONE_USB_EVT_RESET, 0U, 0U, NULL, NULL, 0U)) {
        usb->reset_in_flight = false;
        pthread_mutex_unlock(&usb->lock);
        pthread_mutex_unlock(&usb->xfer_lock);
        return VPHONE_USB_STATUS_IO_ERROR;
    }

    pthread_mutex_unlock(&usb->lock);
    usb_drain_vq0(usb);

    struct timespec deadline;
    abs_timeout_ms(&deadline, timeout_ms);

    pthread_mutex_lock(&usb->lock);
    while (!usb->reset_completed && !atomic_load(&usb->stop)) {
        int wait_rc = pthread_cond_timedwait(&usb->reset_cv, &usb->lock, &deadline);
        if (wait_rc == ETIMEDOUT) break;
    }
    bool done = usb->reset_completed;
    usb->reset_in_flight = false;
    usb->enumerated = false;
    usb->generation++;
    pthread_mutex_unlock(&usb->lock);
    pthread_mutex_unlock(&usb->xfer_lock);

    atomic_fetch_add_explicit(&usb->stat_resets, 1ULL, memory_order_relaxed);
    return done ? VPHONE_USB_STATUS_OK : VPHONE_USB_STATUS_TIMEOUT;
}

/* ---------- USB Descriptor Enumeration ---------- */

static bool usb_read_string_ascii(vphone_usb_t *usb, uint8_t idx, uint16_t langid,
                                  char *out, size_t out_sz) {
    if (!out || out_sz == 0) return false;
    out[0] = '\0';
    if (idx == 0) return false;

    uint8_t buf[256];
    memset(buf, 0, sizeof(buf));
    uint32_t got = 0;
    int32_t st = usb_do_control_transfer(usb, 0x80, 0x06,
                                         (uint16_t)((0x03U << 8) | idx), langid,
                                         buf, (uint16_t)(sizeof(buf) - 1U), 2000, &got);
    if (st != VPHONE_USB_STATUS_OK || got < 2U || buf[1] != 0x03U) return false;
    uint32_t dlen = buf[0] < got ? buf[0] : got;
    size_t pos = 0;
    for (uint32_t i = 2; i + 1U < dlen && pos + 1U < out_sz; i += 2U) {
        out[pos++] = buf[i + 1U] ? '?' : (char)buf[i];
    }
    out[pos] = '\0';
    return true;
}

static void usb_parse_config_for_mux(vphone_usb_t *usb, const uint8_t *cfg, uint32_t len) {
    if (!cfg || len < 9U || cfg[1] != 0x02U) return;
    uint8_t cfg_val = cfg[5];
    bool in_mux_intf = false;
    uint8_t ep_in = 0, ep_out = 0;

    uint32_t off = 0;
    while (off + 2U <= len) {
        uint8_t blen = cfg[off];
        uint8_t btype = cfg[off + 1U];
        if (blen < 2U || off + blen > len) break;
        if (btype == 0x04U && blen >= 9U) {
            /* Interface descriptor: AppleUSBDeviceMux is 0xff / 0xfe / 0x02 */
            uint8_t cls = cfg[off + 5U];
            uint8_t sub = cfg[off + 6U];
            uint8_t proto = cfg[off + 7U];
            in_mux_intf = (cls == 0xffU && sub == 0xfeU && proto == 0x02U);
            if (in_mux_intf) {
                ep_in = 0;
                ep_out = 0;
            }
        } else if (btype == 0x05U && blen >= 7U && in_mux_intf) {
            uint8_t addr = cfg[off + 2U];
            uint8_t attr = cfg[off + 3U] & 0x03U;
            if (attr == 0x02U) { /* Bulk endpoint */
                if (addr & 0x80U) ep_in = addr;
                else ep_out = addr;
            }
        }
        off += blen;
    }

    if (ep_in != 0 && ep_out != 0) {
        pthread_mutex_lock(&usb->lock);
        usb->mux_config_val = cfg_val;
        usb->mux_ep_in = ep_in;
        usb->mux_ep_out = ep_out;
        pthread_mutex_unlock(&usb->lock);
    }
}

static bool usb_ensure_enumerated(vphone_usb_t *usb) {
    pthread_mutex_lock(&usb->lock);
    bool present = usb->guest_present && !usb->disabled;
    bool already = usb->enumerated && usb->connected;
    pthread_mutex_unlock(&usb->lock);

    if (!present) return false;
    if (already) return true;

    uint8_t dev_desc[18];
    memset(dev_desc, 0, sizeof(dev_desc));
    uint32_t got = 0;
    int32_t st = usb_do_control_transfer(usb, 0x80, 0x06, 0x0100, 0,
                                         dev_desc, sizeof(dev_desc), 2000, &got);
    if (st != VPHONE_USB_STATUS_OK || got < 18U || dev_desc[1] != 0x01U) {
        return false;
    }

    uint16_t vid = (uint16_t)dev_desc[8] | ((uint16_t)dev_desc[9] << 8);
    uint16_t pid = (uint16_t)dev_desc[10] | ((uint16_t)dev_desc[11] << 8);
    uint16_t bcd = (uint16_t)dev_desc[12] | ((uint16_t)dev_desc[13] << 8);
    uint8_t i_prod = dev_desc[15];
    uint8_t i_ser = dev_desc[16];
    uint8_t num_cfgs = dev_desc[17];

    uint16_t langid = 0x0409U;
    uint8_t lang_buf[16];
    memset(lang_buf, 0, sizeof(lang_buf));
    if (usb_do_control_transfer(usb, 0x80, 0x06, 0x0300, 0,
                                lang_buf, sizeof(lang_buf), 1000, &got) == VPHONE_USB_STATUS_OK &&
        got >= 4U && lang_buf[0] >= 4U && lang_buf[1] == 0x03U) {
        langid = (uint16_t)lang_buf[2] | ((uint16_t)lang_buf[3] << 8);
    }

    char serial[256];
    char product[128];
    serial[0] = '\0';
    product[0] = '\0';
    if (i_ser != 0) (void)usb_read_string_ascii(usb, i_ser, langid, serial, sizeof(serial));
    if (i_prod != 0) (void)usb_read_string_ascii(usb, i_prod, langid, product, sizeof(product));

    uint64_t parsed_ecid = usb->fallback_ecid;
    parse_ecid_from_serial(serial, &parsed_ecid);

    /* Inspect configuration descriptors if normal/mux mode to locate AppleUSBDeviceMux pipes */
    if (!is_boot_mode_pid(pid) && num_cfgs > 0) {
        for (uint8_t ci = 0; ci < num_cfgs && ci < 8U; ci++) {
            uint8_t cfg_buf[USB_MAX_ENUM_DESC];
            memset(cfg_buf, 0, sizeof(cfg_buf));
            if (usb_do_control_transfer(usb, 0x80, 0x06, (uint16_t)(0x0200U | ci), 0,
                                        cfg_buf, sizeof(cfg_buf), 1000, &got) == VPHONE_USB_STATUS_OK &&
                got >= 9U) {
                usb_parse_config_for_mux(usb, cfg_buf, got);
            }
        }
    }

    pthread_mutex_lock(&usb->lock);
    if (usb->guest_present && !usb->disabled) {
        bool was_connected = usb->connected;
        usb->vid = vid;
        usb->pid = pid;
        usb->bcd_device = bcd;
        usb->ecid = parsed_ecid;
        snprintf(usb->serial_string, sizeof(usb->serial_string), "%s", serial);
        snprintf(usb->product_string, sizeof(usb->product_string), "%s", product);
        usb->enumerated = true;
        usb->connected = true;
        usb->generation++;
        if (!was_connected) {
            wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    bool ok = usb->connected;
    pthread_mutex_unlock(&usb->lock);
    return ok;
}

/* ---------- DFU / Recovery Framed Unix RPC Server ('VPUS') ---------- */

static void usb_rpc_send_reply(int fd, uint32_t op, uint32_t seq,
                               int32_t status, const void *payload, uint32_t payload_len) {
    vphone_usb_rpc_hdr_t hdr;
    hdr.magic = VPHONE_USB_RPC_MAGIC;
    hdr.version = VPHONE_USB_RPC_VERSION;
    hdr.op = op;
    hdr.seq = seq;
    hdr.status = status;
    hdr.payload_len = payload_len;
    if (!fd_write_exact(fd, &hdr, sizeof(hdr), 5000)) return;
    if (payload && payload_len > 0) {
        (void)fd_write_exact(fd, payload, payload_len, 5000);
    }
}

static bool usb_rpc_handle_one(vphone_usb_t *usb, int cfd) {
    vphone_usb_rpc_hdr_t hdr;
    if (!fd_read_exact(cfd, &hdr, sizeof(hdr), 30000)) return false;
    if (hdr.magic != VPHONE_USB_RPC_MAGIC || hdr.version != VPHONE_USB_RPC_VERSION ||
        hdr.payload_len > VPHONE_USB_RPC_MAX_BODY) {
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
        return false;
    }

    uint8_t *body = NULL;
    if (hdr.payload_len > 0) {
        body = (uint8_t *)malloc(hdr.payload_len);
        if (!body) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
            return false;
        }
        if (!fd_read_exact(cfd, body, hdr.payload_len, 10000)) {
            free(body);
            return false;
        }
    }

    switch (hdr.op) {
    case VPHONE_USB_OP_GET_INFO: {
        (void)usb_ensure_enumerated(usb);
        vphone_usb_rpc_info_t info;
        memset(&info, 0, sizeof(info));
        pthread_mutex_lock(&usb->lock);
        info.vid = usb->vid;
        info.pid = usb->pid;
        info.bcd_device = usb->bcd_device;
        info.connected = (usb->connected && !usb->disabled) ? 1U : 0U;
        info.ecid = usb->ecid ? usb->ecid : usb->fallback_ecid;
        info.generation = usb->generation;
        snprintf(info.serial_string, sizeof(info.serial_string), "%s", usb->serial_string);
        snprintf(info.product_string, sizeof(info.product_string), "%s", usb->product_string);
        pthread_mutex_unlock(&usb->lock);
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_OK, &info, (uint32_t)sizeof(info));
        break;
    }
    case VPHONE_USB_OP_CONTROL_TRANSFER: {
        if (hdr.payload_len < sizeof(vphone_usb_rpc_ctrl_req_t)) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        vphone_usb_rpc_ctrl_req_t req;
        memcpy(&req, body, sizeof(req));
        bool is_in = (req.bm_request_type & 0x80U) != 0U;
        uint32_t out_bytes = hdr.payload_len - (uint32_t)sizeof(req);
        if (!is_in && out_bytes < req.w_length) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        uint8_t *xfer_buf = NULL;
        if (req.w_length > 0) {
            xfer_buf = (uint8_t *)calloc(1, req.w_length);
            if (!xfer_buf) {
                usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
                break;
            }
            if (!is_in) memcpy(xfer_buf, body + sizeof(req), req.w_length);
        }
        uint32_t transferred = 0;
        int32_t st = usb_do_control_transfer(usb, req.bm_request_type, req.b_request,
                                             req.w_value, req.w_index,
                                             xfer_buf, req.w_length, req.timeout_ms,
                                             &transferred);
        uint32_t rep_data_len = (st == VPHONE_USB_STATUS_OK && is_in) ? transferred : 0U;
        uint32_t rep_len = (uint32_t)sizeof(vphone_usb_rpc_xfer_rep_t) + rep_data_len;
        uint8_t *rep = (uint8_t *)malloc(rep_len);
        if (rep) {
            vphone_usb_rpc_xfer_rep_t xrep = { .transferred = transferred };
            memcpy(rep, &xrep, sizeof(xrep));
            if (rep_data_len > 0 && xfer_buf) memcpy(rep + sizeof(xrep), xfer_buf, rep_data_len);
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, rep, rep_len);
            free(rep);
        } else {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
        }
        free(xfer_buf);
        break;
    }
    case VPHONE_USB_OP_BULK_TRANSFER: {
        if (hdr.payload_len < sizeof(vphone_usb_rpc_bulk_req_t)) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        vphone_usb_rpc_bulk_req_t req;
        memcpy(&req, body, sizeof(req));
        bool is_in = (req.endpoint & 0x80U) != 0U;
        uint32_t out_bytes = hdr.payload_len - (uint32_t)sizeof(req);
        if (req.length > VPHONE_USB_RPC_MAX_BODY || (!is_in && out_bytes < req.length)) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        uint8_t *xfer_buf = NULL;
        if (req.length > 0) {
            xfer_buf = (uint8_t *)calloc(1, req.length);
            if (!xfer_buf) {
                usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
                break;
            }
            if (!is_in) memcpy(xfer_buf, body + sizeof(req), req.length);
        }
        uint32_t transferred = 0;
        int32_t st = usb_do_bulk_transfer(usb, req.endpoint, xfer_buf,
                                          req.length, req.timeout_ms, &transferred);
        uint32_t rep_data_len = (st == VPHONE_USB_STATUS_OK && is_in) ? transferred : 0U;
        uint32_t rep_len = (uint32_t)sizeof(vphone_usb_rpc_xfer_rep_t) + rep_data_len;
        uint8_t *rep = (uint8_t *)malloc(rep_len);
        if (rep) {
            vphone_usb_rpc_xfer_rep_t xrep = { .transferred = transferred };
            memcpy(rep, &xrep, sizeof(xrep));
            if (rep_data_len > 0 && xfer_buf) memcpy(rep + sizeof(xrep), xfer_buf, rep_data_len);
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, rep, rep_len);
            free(rep);
        } else {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
        }
        free(xfer_buf);
        break;
    }
    case VPHONE_USB_OP_RESET: {
        uint32_t tmo = 2000;
        if (hdr.payload_len >= sizeof(uint32_t)) memcpy(&tmo, body, sizeof(uint32_t));
        int32_t st = usb_do_bus_reset(usb, tmo);
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, NULL, 0);
        break;
    }
    case VPHONE_USB_OP_SET_CONFIGURATION: {
        if (hdr.payload_len < sizeof(vphone_usb_rpc_set_cfg_req_t)) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        vphone_usb_rpc_set_cfg_req_t req;
        memcpy(&req, body, sizeof(req));
        int32_t st = usb_do_control_transfer(usb, 0x00, 0x09,
                                             (uint16_t)req.configuration, 0,
                                             NULL, 0, req.timeout_ms, NULL);
        if (st == VPHONE_USB_STATUS_OK) {
            pthread_mutex_lock(&usb->lock);
            usb->cur_config = (uint8_t)req.configuration;
            pthread_mutex_unlock(&usb->lock);
        }
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, NULL, 0);
        break;
    }
    case VPHONE_USB_OP_SET_INTERFACE: {
        if (hdr.payload_len < sizeof(vphone_usb_rpc_set_intf_req_t)) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
            break;
        }
        vphone_usb_rpc_set_intf_req_t req;
        memcpy(&req, body, sizeof(req));
        int32_t st = usb_do_control_transfer(usb, 0x01, 0x0b,
                                             (uint16_t)req.alt_setting,
                                             (uint16_t)req.interface_num,
                                             NULL, 0, req.timeout_ms, NULL);
        if (st == VPHONE_USB_STATUS_PIPE_STALL &&
            req.interface_num == 0 && req.alt_setting == 0) {
            /* Single-alt DFU interfaces may stall SET_INTERFACE(0,0); treat as OK. */
            st = VPHONE_USB_STATUS_OK;
        }
        if (st == VPHONE_USB_STATUS_OK) {
            pthread_mutex_lock(&usb->lock);
            usb->cur_interface = (uint8_t)req.interface_num;
            usb->cur_alt_setting = (uint8_t)req.alt_setting;
            pthread_mutex_unlock(&usb->lock);
        }
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, NULL, 0);
        break;
    }
    default:
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_UNSUPPORTED, NULL, 0);
        break;
    }

    free(body);
    return true;
}

typedef struct {
    vphone_usb_t *usb;
    int           cfd;
    int           slot;
} usb_rpc_client_arg_t;

static void *usb_rpc_client_thread(void *arg) {
    usb_rpc_client_arg_t *ca = (usb_rpc_client_arg_t *)arg;
    vphone_usb_t *usb = ca->usb;
    int cfd = ca->cfd;
    int slot = ca->slot;
    free(ca);

    while (!atomic_load(&usb->stop)) {
        struct pollfd pfd = { .fd = cfd, .events = POLLIN };
        int pr = poll(&pfd, 1, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) continue;
        if (pfd.revents & (POLLHUP | POLLERR | POLLNVAL)) {
            if (!(pfd.revents & POLLIN)) break;
        }
        if (!usb_rpc_handle_one(usb, cfd)) break;
    }

    /* Detach FD from tracking table before close so teardown cannot shutdown a reused FD */
    pthread_mutex_lock(&usb->lock);
    if (slot >= 0 && slot < USB_MAX_RPC_CLIENTS && usb->rpc_client_fds[slot] == cfd) {
        usb->rpc_client_fds[slot] = -1;
    }
    pthread_mutex_unlock(&usb->lock);

    close(cfd);

    pthread_mutex_lock(&usb->lock);
    if (usb->active_rpc_workers > 0) {
        usb->active_rpc_workers--;
    }
    if (usb->active_rpc_workers == 0) {
        pthread_cond_broadcast(&usb->rpc_workers_cv);
    }
    pthread_mutex_unlock(&usb->lock);
    return NULL;
}

static void *usb_rpc_server_main(void *arg) {
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    while (!atomic_load(&usb->stop)) {
        struct pollfd pfds[2] = {
            { .fd = usb->usb_wakeup_pipe[0], .events = POLLIN },
            { .fd = usb->usb_listen_fd,      .events = POLLIN },
        };
        int pr = poll(pfds, 2, 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pfds[0].revents & POLLIN) {
            wakeup_pipe_drain(usb->usb_wakeup_pipe[0]);
        }
        if (pfds[1].revents & POLLIN) {
            int cfd = accept(usb->usb_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                set_nosigpipe(cfd);
                usb_rpc_client_arg_t *ca = (usb_rpc_client_arg_t *)malloc(sizeof(*ca));
                if (!ca) {
                    close(cfd);
                    continue;
                }
                pthread_mutex_lock(&usb->lock);
                int slot = -1;
                if (!atomic_load(&usb->stop)) {
                    for (int i = 0; i < USB_MAX_RPC_CLIENTS; i++) {
                        if (usb->rpc_client_fds[i] < 0) {
                            slot = i;
                            break;
                        }
                    }
                }
                if (slot >= 0) {
                    usb->rpc_client_fds[slot] = cfd;
                    usb->active_rpc_workers++;
                }
                pthread_mutex_unlock(&usb->lock);

                if (slot < 0) {
                    free(ca);
                    close(cfd);
                    continue;
                }

                ca->usb = usb;
                ca->cfd = cfd;
                ca->slot = slot;
                pthread_t th;
                if (pthread_create(&th, NULL, usb_rpc_client_thread, ca) == 0) {
                    pthread_detach(th);
                } else {
                    pthread_mutex_lock(&usb->lock);
                    if (usb->rpc_client_fds[slot] == cfd) usb->rpc_client_fds[slot] = -1;
                    if (usb->active_rpc_workers > 0) usb->active_rpc_workers--;
                    if (usb->active_rpc_workers == 0) pthread_cond_broadcast(&usb->rpc_workers_cv);
                    pthread_mutex_unlock(&usb->lock);
                    free(ca);
                    close(cfd);
                }
            }
        }
    }
    return NULL;
}

/* ---------- User-Space usbmuxd Plist Server & AppleUSBDeviceMux Bridge ---------- */

static bool usbmux_client_queue_bytes_locked(usbmux_client_t *cli, const void *data, size_t len) {
    if (!cli->active || cli->fd < 0) return false;
    if (!data || len == 0) return true;
    if (cli->out_off == cli->out_len) {
        cli->out_off = 0;
        cli->out_len = 0;
    } else if (cli->out_off > 0 && cli->out_len + len > cli->out_cap) {
        size_t rem = cli->out_len - cli->out_off;
        memmove(cli->out_buf, cli->out_buf + cli->out_off, rem);
        cli->out_off = 0;
        cli->out_len = rem;
    }
    if (len > USBMUX_CLIENT_MAX_OUT || cli->out_len > USBMUX_CLIENT_MAX_OUT - len) {
        cli->close_after_flush = true;
        return false;
    }
    size_t need = cli->out_len + len;
    if (need > cli->out_cap) {
        size_t ncap = cli->out_cap ? cli->out_cap : 4096U;
        while (ncap < need) ncap *= 2U;
        if (ncap > USBMUX_CLIENT_MAX_OUT) ncap = USBMUX_CLIENT_MAX_OUT;
        uint8_t *nb = (uint8_t *)realloc(cli->out_buf, ncap);
        if (!nb) {
            cli->close_after_flush = true;
            return false;
        }
        cli->out_buf = nb;
        cli->out_cap = ncap;
    }
    memcpy(cli->out_buf + cli->out_len, data, len);
    cli->out_len += len;
    return true;
}

static bool usbmux_client_queue_plist_locked(usbmux_client_t *cli, uint32_t tag, const char *xml) {
    size_t xml_len = strlen(xml);
    usbmuxd_hdr_t hdr;
    hdr.length = (uint32_t)(sizeof(hdr) + xml_len);
    hdr.version = USBMUX_VERSION_PLIST;
    hdr.message = USBMUX_MSG_PLIST;
    hdr.tag = tag;
    return usbmux_client_queue_bytes_locked(cli, &hdr, sizeof(hdr)) &&
           usbmux_client_queue_bytes_locked(cli, xml, xml_len);
}

static void usbmux_client_queue_result_locked(usbmux_client_t *cli, uint32_t tag, int number) {
    char xml[512];
    snprintf(xml, sizeof(xml),
             "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
             "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
             "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
             "<plist version=\"1.0\">\n"
             "<dict>\n"
             "\t<key>MessageType</key>\n"
             "\t<string>Result</string>\n"
             "\t<key>Number</key>\n"
             "\t<integer>%d</integer>\n"
             "</dict>\n"
             "</plist>\n",
             number);
    (void)usbmux_client_queue_plist_locked(cli, tag, xml);
}

static void usbmux_client_close_if_match(vphone_usb_t *usb, usbmux_client_t *cli, int expected_fd) {
    int fd_to_close = -1;
    uint8_t *buf_to_free = NULL;
    pthread_mutex_lock(&usb->lock);
    if (cli->active && cli->fd == expected_fd) {
        fd_to_close = cli->fd;
        buf_to_free = cli->out_buf;
        cli->fd = -1;
        cli->out_buf = NULL;
        cli->out_len = 0;
        cli->out_off = 0;
        cli->out_cap = 0;
        cli->close_after_flush = false;
        cli->active = false;
    }
    pthread_mutex_unlock(&usb->lock);
    free(buf_to_free);
    if (fd_to_close >= 0) close(fd_to_close);
}

/* Flush queued outbound bytes non-blocking (ONLY called on usbmuxd_server_main thread). */
static bool usbmux_try_flush_client(vphone_usb_t *usb, usbmux_client_t *cli, int cfd) {
    uint8_t tmp[16384];
    for (;;) {
        pthread_mutex_lock(&usb->lock);
        if (!cli->active || cli->fd != cfd) {
            pthread_mutex_unlock(&usb->lock);
            return false;
        }
        size_t avail = cli->out_len - cli->out_off;
        if (avail == 0) {
            bool should_close = cli->close_after_flush;
            pthread_mutex_unlock(&usb->lock);
            if (should_close) {
                usbmux_client_close_if_match(usb, cli, cfd);
                return false;
            }
            return true;
        }
        size_t chunk = avail < sizeof(tmp) ? avail : sizeof(tmp);
        memcpy(tmp, cli->out_buf + cli->out_off, chunk);
        pthread_mutex_unlock(&usb->lock);

        ssize_t n = send(cfd, tmp, chunk, MSG_DONTWAIT);
        if (n > 0) {
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                cli->out_off += (size_t)n;
                if (cli->out_off >= cli->out_len) {
                    cli->out_off = 0;
                    cli->out_len = 0;
                }
            }
            pthread_mutex_unlock(&usb->lock);
            if ((size_t)n < chunk) return true; /* Socket buffer full; retry on next POLLOUT */
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            return true;
        }
        return false; /* Fatal write error */
    }
}

static void xml_escape_copy(const char *src, char *dst, size_t dst_sz) {
    if (!dst || dst_sz == 0) return;
    size_t pos = 0;
    for (const char *p = src ? src : ""; *p != '\0' && pos + 1U < dst_sz; p++) {
        const char *rep = NULL;
        switch (*p) {
        case '&':  rep = "&amp;";  break;
        case '<':  rep = "&lt;";   break;
        case '>':  rep = "&gt;";   break;
        case '"':  rep = "&quot;"; break;
        case '\'': rep = "&apos;"; break;
        default:   break;
        }
        if (rep) {
            size_t rlen = strlen(rep);
            if (pos + rlen >= dst_sz) break;
            memcpy(dst + pos, rep, rlen);
            pos += rlen;
        } else {
            dst[pos++] = *p;
        }
    }
    dst[pos] = '\0';
}

static bool plist_extract_string(const char *xml, const char *key, char *out, size_t out_sz) {
    if (!xml || !key || !out || out_sz == 0) return false;
    out[0] = '\0';
    char pat[128];
    snprintf(pat, sizeof(pat), "<key>%s</key>", key);
    const char *p = strstr(xml, pat);
    if (!p) return false;
    p += strlen(pat);
    const char *s = strstr(p, "<string>");
    if (!s) return false;
    s += 8;
    const char *e = strstr(s, "</string>");
    if (!e) return false;
    size_t n = (size_t)(e - s);
    if (n >= out_sz) n = out_sz - 1U;
    memcpy(out, s, n);
    out[n] = '\0';
    return true;
}

static bool plist_extract_int(const char *xml, const char *key, int64_t *out_val) {
    if (!xml || !key || !out_val) return false;
    char pat[128];
    snprintf(pat, sizeof(pat), "<key>%s</key>", key);
    const char *p = strstr(xml, pat);
    if (!p) return false;
    p += strlen(pat);
    const char *s = strstr(p, "<integer>");
    if (!s) return false;
    s += 9;
    char *endp = NULL;
    long long v = strtoll(s, &endp, 10);
    if (endp == s) return false;
    *out_val = (int64_t)v;
    return true;
}

static void format_device_dict_xml(const vphone_usb_t *usb, char *buf, size_t buf_sz) {
    char raw_udid[256];
    char udid[512];
    if (usb->serial_string[0] != '\0' && !strstr(usb->serial_string, "CPID:")) {
        snprintf(raw_udid, sizeof(raw_udid), "%s", usb->serial_string);
    } else {
        uint64_t ecid = usb->ecid ? usb->ecid : usb->fallback_ecid;
        snprintf(raw_udid, sizeof(raw_udid), "0000FE01-%016" PRIX64, ecid);
    }
    xml_escape_copy(raw_udid, udid, sizeof(udid));
    snprintf(buf, buf_sz,
             "\t<dict>\n"
             "\t\t<key>DeviceID</key>\n"
             "\t\t<integer>1</integer>\n"
             "\t\t<key>MessageType</key>\n"
             "\t\t<string>Attached</string>\n"
             "\t\t<key>Properties</key>\n"
             "\t\t<dict>\n"
             "\t\t\t<key>ConnectionSpeed</key>\n"
             "\t\t\t<integer>480000000</integer>\n"
             "\t\t\t<key>ConnectionType</key>\n"
             "\t\t\t<string>USB</string>\n"
             "\t\t\t<key>DeviceID</key>\n"
             "\t\t\t<integer>1</integer>\n"
             "\t\t\t<key>LocationID</key>\n"
             "\t\t\t<integer>336592896</integer>\n"
             "\t\t\t<key>ProductID</key>\n"
             "\t\t\t<integer>%u</integer>\n"
             "\t\t\t<key>SerialNumber</key>\n"
             "\t\t\t<string>%s</string>\n"
             "\t\t\t<key>UDID</key>\n"
             "\t\t\t<string>%s</string>\n"
             "\t\t</dict>\n"
             "\t</dict>\n",
             (unsigned)usb->pid, udid, udid);
}

static bool mux_send_version_packet(vphone_usb_t *usb, uint8_t ep_out) {
    struct __attribute__((packed)) {
        mux_v2_hdr_t       hdr;
        mux_version_body_t ver;
    } pkt;
    memset(&pkt, 0, sizeof(pkt));
    pkt.hdr.protocol = htonl(MUX_PROTO_VERSION);
    pkt.hdr.length = htonl((uint32_t)sizeof(pkt));
    pkt.hdr.magic = htonl(MUX_MAGIC);
    pkt.ver.major = htonl(2U);
    pkt.ver.minor = htonl(0U);
    uint32_t sent = 0;
    pthread_mutex_lock(&usb->mux_tx_lock);
    int32_t st = usb_do_bulk_transfer(
        usb,
        ep_out,
        (uint8_t *)&pkt,
        (uint32_t)sizeof(pkt),
        10000,
        &sent
    );
    pthread_mutex_unlock(&usb->mux_tx_lock);
    return st == VPHONE_USB_STATUS_OK;
}

/*
 * Send a TCP-over-usbmux packet.
 *
 * When `cli` is non-NULL, `th.seq` and `th.ack` are sampled atomically under
 * `mux_tx_lock` + `usb->lock` and `cli->tx_seq` is advanced by `payload_len`
 * before releasing `mux_tx_lock`. This guarantees strictly monotonic `th.seq`
 * across concurrent data bursts (usbmuxd_server_main) and ACKs (mux_rx_worker_main),
 * preventing AppleUSBDeviceMux from dropping out-of-order `th_seq` packets.
 * When `cli` is NULL (initial SYN), `th.seq` and `th.ack` are sent as 0.
 */
static bool mux_send_tcp_packet(
    vphone_usb_t *usb,
    uint8_t ep_out,
    usbmux_client_t *cli,
    int expected_fd,
    uint16_t sport,
    uint16_t dport,
    uint8_t flags,
    const uint8_t *payload,
    uint32_t payload_len
) {
    uint32_t total = (uint32_t)(sizeof(mux_v2_hdr_t) + sizeof(mux_tcp_hdr_t)) + payload_len;
    uint8_t stack_buf[16384];
    uint8_t *heap_buf = NULL;
    uint8_t *buf = stack_buf;
    if (total > sizeof(stack_buf)) {
        heap_buf = (uint8_t *)malloc(total);
        if (!heap_buf) return false;
        buf = heap_buf;
    }
    memset(buf, 0, sizeof(mux_v2_hdr_t) + sizeof(mux_tcp_hdr_t));

    mux_v2_hdr_t *mh = (mux_v2_hdr_t *)buf;
    mux_tcp_hdr_t *th = (mux_tcp_hdr_t *)(buf + sizeof(*mh));
    uint32_t seq = 0U;
    uint32_t ack = 0U;

    pthread_mutex_lock(&usb->mux_tx_lock);

    pthread_mutex_lock(&usb->lock);
    if (cli) {
        if (!cli->active || (expected_fd >= 0 && cli->fd != expected_fd) ||
            cli->local_port != sport || cli->remote_port != dport) {
            pthread_mutex_unlock(&usb->lock);
            pthread_mutex_unlock(&usb->mux_tx_lock);
            free(heap_buf);
            return false;
        }
        seq = cli->tx_seq;
        ack = cli->rx_seq;
    }
    uint16_t tx_seq = usb->mux_tx_pkt_seq;
    uint16_t rx_seq = usb->mux_rx_pkt_seq;
    pthread_mutex_unlock(&usb->lock);

    mh->protocol = htonl(MUX_PROTO_TCP);
    mh->length = htonl(total);
    mh->magic = htonl(MUX_MAGIC);
    mh->tx_seq = htons(tx_seq);
    mh->rx_seq = htons(rx_seq);

    th->sport = htons(sport);
    th->dport = htons(dport);
    th->seq = htonl(seq);
    th->ack = htonl(ack);
    th->off_res = (uint8_t)((sizeof(mux_tcp_hdr_t) / 4U) << 4);
    th->flags = flags;
    th->window = htons(0x8000U);

    if (payload && payload_len > 0) {
        memcpy(buf + sizeof(*mh) + sizeof(*th), payload, payload_len);
    }

    uint32_t sent = 0;
    int32_t st = usb_do_bulk_transfer(usb, ep_out, buf, total, 10000, &sent);
    if (st == VPHONE_USB_STATUS_OK) {
        pthread_mutex_lock(&usb->lock);
        usb->mux_tx_pkt_seq++;
        if (cli && payload_len > 0 && cli->active &&
            (expected_fd < 0 || cli->fd == expected_fd) &&
            cli->local_port == sport && cli->remote_port == dport) {
            cli->tx_seq += payload_len;
        }
        pthread_mutex_unlock(&usb->lock);
    }
    pthread_mutex_unlock(&usb->mux_tx_lock);

    free(heap_buf);
    return st == VPHONE_USB_STATUS_OK;
}

static void *mux_rx_worker_main(void *arg) {
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    uint8_t *rx = (uint8_t *)malloc(MUX_BULK_BUF_SZ);
    if (!rx) return NULL;

    while (!atomic_load(&usb->stop)) {
        pthread_mutex_lock(&usb->lock);
        bool want_enum = (usb->transport == USB_TRANSPORT_PCI) &&
                         usb->guest_present && !usb->disabled && !usb->connected;
        uint8_t ep_in = usb->mux_ep_in;
        uint8_t ep_out = usb->mux_ep_out;
        bool has_stream = false;
        for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
            if (usb->usbmux_clients[i].active &&
                usb->usbmux_clients[i].mode == USBMUX_CLI_STREAM &&
                !usb->usbmux_clients[i].close_after_flush) {
                has_stream = true;
                break;
            }
        }
        bool active = is_usbmux_device_locked(usb) && ep_in != 0 && ep_out != 0 &&
                      (has_stream || (usb->mux_config_val != 0 && usb->cur_config == usb->mux_config_val));
        if (!want_enum && !active) {
            struct timespec ts;
            abs_timeout_ms(&ts, 200);
            pthread_cond_timedwait(&usb->mux_rx_cv, &usb->lock, &ts);
            pthread_mutex_unlock(&usb->lock);
            continue;
        }
        pthread_mutex_unlock(&usb->lock);

        if (want_enum) {
            if (!usb_ensure_enumerated(usb)) {
                pthread_mutex_lock(&usb->lock);
                if (!atomic_load(&usb->stop) && !usb->connected) {
                    struct timespec ts;
                    abs_timeout_ms(&ts, 250);
                    pthread_cond_timedwait(&usb->mux_rx_cv, &usb->lock, &ts);
                }
                pthread_mutex_unlock(&usb->lock);
            }
            continue;
        }

        uint32_t got = 0;
        /* Keep a persistent bulk IN transfer posted while connected (no 5s PAUSE_ENDPOINT
         * churn that could drop an in-flight AppleUSBDeviceMux ACK/window update).
         * usb_disconnect_locked() and vphone_usb_destroy() abort in-flight slots cleanly. */
        int32_t st = usb_do_bulk_transfer(usb, ep_in, rx, MUX_BULK_BUF_SZ, UINT32_MAX, &got);
        if (st != VPHONE_USB_STATUS_OK || got < sizeof(mux_v2_hdr_t)) {
            continue;
        }

        mux_v2_hdr_t mh;
        memcpy(&mh, rx, sizeof(mh));
        uint32_t proto = ntohl(mh.protocol);
        uint32_t pkt_len = ntohl(mh.length);
        if (pkt_len > got) pkt_len = got;

        pthread_mutex_lock(&usb->lock);
        usb->mux_rx_pkt_seq = ntohs(mh.tx_seq);
        if (proto == MUX_PROTO_VERSION) {
            usb->mux_version_negotiated = true;
            pthread_mutex_unlock(&usb->lock);
            continue;
        }
        if (proto != MUX_PROTO_TCP || pkt_len < sizeof(mux_v2_hdr_t) + sizeof(mux_tcp_hdr_t)) {
            pthread_mutex_unlock(&usb->lock);
            continue;
        }

        mux_tcp_hdr_t th;
        memcpy(&th, rx + sizeof(mh), sizeof(th));
        uint16_t dport = ntohs(th.dport);
        uint16_t sport = ntohs(th.sport);
        uint32_t hdr_bytes = (uint32_t)(th.off_res >> 4) * 4U;
        if (hdr_bytes < sizeof(mux_tcp_hdr_t) || sizeof(mh) + hdr_bytes > pkt_len) {
            pthread_mutex_unlock(&usb->lock);
            continue;
        }
        const uint8_t *payload = rx + sizeof(mh) + hdr_bytes;
        uint32_t payload_len = pkt_len - (uint32_t)(sizeof(mh) + hdr_bytes);

        bool send_ack = false;
        bool need_wakeup = false;
        usbmux_client_t *ack_cli = NULL;
        int ack_fd = -1;

        for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
            usbmux_client_t *c = &usb->usbmux_clients[i];
            if (!c->active || c->mode != USBMUX_CLI_STREAM || c->close_after_flush) continue;
            if (c->local_port != dport || c->remote_port != sport) continue;

            if (th.flags & MUX_TCP_RST) {
                if (!c->established && c->connect_tag != 0) {
                    usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_CONNREFUSED);
                    c->connect_tag = 0;
                }
                c->close_after_flush = true;
                need_wakeup = true;
            } else if ((th.flags & (MUX_TCP_SYN | MUX_TCP_ACK)) == (MUX_TCP_SYN | MUX_TCP_ACK) &&
                       !c->established) {
                c->rx_seq = ntohl(th.seq) + 1U;
                c->peer_ack = ntohl(th.ack);
                c->peer_wnd = (uint32_t)ntohs(th.window) << 8;
                c->established = true;
                usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_OK);
                c->connect_tag = 0;
                send_ack = true;
                ack_cli = c;
                ack_fd = c->fd;
                need_wakeup = true;
            } else if (c->established) {
                if (th.flags & MUX_TCP_ACK) {
                    uint32_t new_ack = ntohl(th.ack);
                    uint32_t new_wnd = (uint32_t)ntohs(th.window) << 8;
                    if (new_ack != c->peer_ack || new_wnd != c->peer_wnd) {
                        c->peer_ack = new_ack;
                        c->peer_wnd = new_wnd;
                        need_wakeup = true;
                    }
                }
                if (payload_len > 0) {
                    c->rx_seq += payload_len;
                    (void)usbmux_client_queue_bytes_locked(c, payload, payload_len);
                    send_ack = true;
                    ack_cli = c;
                    ack_fd = c->fd;
                    need_wakeup = true;
                }
                if (th.flags & MUX_TCP_FIN) {
                    c->rx_seq += 1U;
                    send_ack = true;
                    ack_cli = c;
                    ack_fd = c->fd;
                    c->close_after_flush = true;
                    need_wakeup = true;
                }
            }
            break;
        }
        pthread_mutex_unlock(&usb->lock);

        if (send_ack && ack_cli) {
            (void)mux_send_tcp_packet(
                usb,
                ep_out,
                ack_cli,
                ack_fd,
                dport,
                sport,
                MUX_TCP_ACK,
                NULL,
                0
            );
        }
        if (need_wakeup) {
            wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
        }
    }

    free(rx);
    return NULL;
}

static void usbmux_handle_plist_request(vphone_usb_t *usb, usbmux_client_t *cli, int cfd,
                                        uint32_t tag, const char *xml) {
    atomic_fetch_add_explicit(&usb->stat_usbmux, 1ULL, memory_order_relaxed);
    char msg_type[64];
    if (!plist_extract_string(xml, "MessageType", msg_type, sizeof(msg_type))) {
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd) {
            usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    if (strcmp(msg_type, "ReadBUID") == 0) {
        char resp[512];
        snprintf(resp, sizeof(resp),
                 "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                 "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                 "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                 "<plist version=\"1.0\">\n"
                 "<dict>\n"
                 "\t<key>BUID</key>\n"
                 "\t<string>%s</string>\n"
                 "</dict>\n"
                 "</plist>\n",
                 usb->buid);
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd) {
            (void)usbmux_client_queue_plist_locked(cli, tag, resp);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    if (strcmp(msg_type, "ListDevices") == 0) {
        (void)usb_ensure_enumerated(usb);
        char dev_xml[2048];
        dev_xml[0] = '\0';
        pthread_mutex_lock(&usb->lock);
        if (is_usbmux_device_locked(usb)) {
            format_device_dict_xml(usb, dev_xml, sizeof(dev_xml));
        }

        char resp[3072];
        if (dev_xml[0] != '\0') {
            snprintf(resp, sizeof(resp),
                     "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                     "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                     "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                     "<plist version=\"1.0\">\n"
                     "<dict>\n"
                     "\t<key>DeviceList</key>\n"
                     "\t<array>\n"
                     "%s"
                     "\t</array>\n"
                     "</dict>\n"
                     "</plist>\n",
                     dev_xml);
        } else {
            snprintf(resp, sizeof(resp),
                     "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                     "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                     "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                     "<plist version=\"1.0\">\n"
                     "<dict>\n"
                     "\t<key>DeviceList</key>\n"
                     "\t<array/>\n"
                     "</dict>\n"
                     "</plist>\n");
        }
        if (cli->active && cli->fd == cfd) {
            (void)usbmux_client_queue_plist_locked(cli, tag, resp);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    if (strcmp(msg_type, "Listen") == 0) {
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd) {
            usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_OK);
            cli->mode = USBMUX_CLI_LISTENER;
            cli->notified_attached = false;
        }
        pthread_mutex_unlock(&usb->lock);

        (void)usb_ensure_enumerated(usb);
        char dev_xml[2048];
        dev_xml[0] = '\0';
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd &&
            is_usbmux_device_locked(usb) && !cli->notified_attached) {
            format_device_dict_xml(usb, dev_xml, sizeof(dev_xml));
            cli->notified_attached = true;
            char ev_xml[2560];
            snprintf(ev_xml, sizeof(ev_xml),
                     "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                     "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                     "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                     "<plist version=\"1.0\">\n"
                     "%s"
                     "</plist>\n",
                     dev_xml);
            (void)usbmux_client_queue_plist_locked(cli, 0, ev_xml);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    if (strcmp(msg_type, "Connect") == 0) {
        int64_t dev_id = 0;
        int64_t raw_port = 0;
        if (!plist_extract_int(xml, "DeviceID", &dev_id) ||
            !plist_extract_int(xml, "PortNumber", &raw_port) || dev_id != 1) {
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADDEV);
            }
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        uint16_t dport = ntohs((uint16_t)(raw_port & 0xffff));

        pthread_mutex_lock(&usb->lock);
        bool mux_ready = cli->active && cli->fd == cfd &&
                         is_usbmux_device_locked(usb) &&
                         usb->mux_ep_in != 0 && usb->mux_ep_out != 0;
        uint8_t ep_out = usb->mux_ep_out;
        uint8_t mux_cfg = usb->mux_config_val;
        bool need_cfg = (mux_cfg != 0 && usb->cur_config != mux_cfg);
        bool need_ver = !usb->mux_version_negotiated;
        uint16_t sport = usb->next_mux_sport++;
        if (usb->next_mux_sport < 1024U) usb->next_mux_sport = 1024U;
        if (mux_ready) {
            cli->mode = USBMUX_CLI_STREAM;
            cli->local_port = sport;
            cli->remote_port = dport;
            cli->tx_seq = 1U;
            cli->rx_seq = 0U;
            cli->connect_tag = tag;
            cli->syn_sent = true;
            cli->established = false;
        } else if (cli->active && cli->fd == cfd) {
            usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_CONNREFUSED);
        }
        pthread_mutex_unlock(&usb->lock);

        if (!mux_ready) return;

        if (need_cfg) {
            (void)usb_do_control_transfer(usb, 0x00, 0x09, mux_cfg, 0, NULL, 0, 2000, NULL);
            pthread_mutex_lock(&usb->lock);
            usb->cur_config = mux_cfg;
            pthread_cond_broadcast(&usb->mux_rx_cv);
            pthread_mutex_unlock(&usb->lock);
        } else {
            pthread_mutex_lock(&usb->lock);
            pthread_cond_broadcast(&usb->mux_rx_cv);
            pthread_mutex_unlock(&usb->lock);
        }
        if (need_ver) {
            (void)mux_send_version_packet(usb, ep_out);
        }
        if (!mux_send_tcp_packet(usb, ep_out, NULL, -1, sport, dport, MUX_TCP_SYN, NULL, 0)) {
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                cli->mode = USBMUX_CLI_CONTROL;
                cli->syn_sent = false;
                cli->connect_tag = 0;
                usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_CONNREFUSED);
            }
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        /* Result(0) is queued by mux_rx_worker_main upon guest SYN-ACK. */
        return;
    }

    if (strcmp(msg_type, "ReadPairRecord") == 0) {
        char pair_id[128];
        if (!plist_extract_string(xml, "PairRecordID", pair_id, sizeof(pair_id))) {
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
            }
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        pthread_mutex_lock(&usb->lock);
        bool sent = false;
        for (int i = 0; i < USBMUX_MAX_PAIR_RECORDS; i++) {
            if (usb->pair_records[i].used &&
                strcmp(usb->pair_records[i].udid, pair_id) == 0) {
                char *copy = (char *)malloc(usb->pair_records[i].len + 1U);
                if (copy) {
                    memcpy(copy, usb->pair_records[i].data, usb->pair_records[i].len);
                    copy[usb->pair_records[i].len] = '\0';
                    if (cli->active && cli->fd == cfd) {
                        (void)usbmux_client_queue_plist_locked(cli, tag, copy);
                    }
                    free(copy);
                    sent = true;
                }
                break;
            }
        }
        if (!sent && cli->active && cli->fd == cfd) {
            usbmux_client_queue_result_locked(cli, tag, 2); /* ENOENT */
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    if (strcmp(msg_type, "DeletePairRecord") == 0) {
        char pair_id[128];
        bool has_id = plist_extract_string(xml, "PairRecordID", pair_id, sizeof(pair_id));
        pthread_mutex_lock(&usb->lock);
        if (has_id) {
            for (int i = 0; i < USBMUX_MAX_PAIR_RECORDS; i++) {
                if (usb->pair_records[i].used &&
                    strcmp(usb->pair_records[i].udid, pair_id) == 0) {
                    free(usb->pair_records[i].data);
                    usb->pair_records[i].data = NULL;
                    usb->pair_records[i].len = 0;
                    usb->pair_records[i].used = false;
                }
            }
        }
        if (cli->active && cli->fd == cfd) {
            usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_OK);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    pthread_mutex_lock(&usb->lock);
    if (cli->active && cli->fd == cfd) {
        usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
    }
    pthread_mutex_unlock(&usb->lock);
}

static void usbmux_broadcast_device_state(vphone_usb_t *usb) {
    char dev_xml[2048];
    char ev_xml[2560];
    dev_xml[0] = '\0';
    ev_xml[0] = '\0';

    static const char k_det_xml[] =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\">\n"
        "<dict>\n"
        "\t<key>DeviceID</key>\n"
        "\t<integer>1</integer>\n"
        "\t<key>MessageType</key>\n"
        "\t<string>Detached</string>\n"
        "</dict>\n"
        "</plist>\n";

    pthread_mutex_lock(&usb->lock);
    bool attached = is_usbmux_device_locked(usb);
    if (attached) {
        format_device_dict_xml(usb, dev_xml, sizeof(dev_xml));
        snprintf(ev_xml, sizeof(ev_xml),
                 "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                 "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
                 "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                 "<plist version=\"1.0\">\n"
                 "%s"
                 "</plist>\n",
                 dev_xml);
    }

    for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
        usbmux_client_t *c = &usb->usbmux_clients[i];
        if (!c->active || c->close_after_flush) continue;
        if (c->mode == USBMUX_CLI_LISTENER) {
            if (attached && !c->notified_attached) {
                c->notified_attached = true;
                (void)usbmux_client_queue_plist_locked(c, 0, ev_xml);
            } else if (!attached && c->notified_attached) {
                c->notified_attached = false;
                (void)usbmux_client_queue_plist_locked(c, 0, k_det_xml);
            }
        } else if (!attached && c->mode == USBMUX_CLI_STREAM) {
            if (!c->established && c->connect_tag != 0) {
                usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_CONNREFUSED);
                c->connect_tag = 0;
            }
            c->close_after_flush = true;
        }
    }
    pthread_mutex_unlock(&usb->lock);
}

static inline int32_t usbmux_client_wnd_avail_locked(const usbmux_client_t *cli) {
    return (int32_t)((cli->peer_ack + cli->peer_wnd) - cli->tx_seq);
}

static void usbmux_reset_and_close_client(vphone_usb_t *usb, usbmux_client_t *cli, int cfd) {
    pthread_mutex_lock(&usb->lock);
    bool send_rst = cli->active && cli->fd == cfd &&
                    cli->mode == USBMUX_CLI_STREAM &&
                    cli->established && !cli->close_after_flush;
    uint16_t sport = cli->local_port;
    uint16_t dport = cli->remote_port;
    uint8_t ep_out = usb->mux_ep_out;
    pthread_mutex_unlock(&usb->lock);
    if (send_rst && ep_out != 0) {
        (void)mux_send_tcp_packet(
            usb,
            ep_out,
            cli,
            cfd,
            sport,
            dport,
            MUX_TCP_RST,
            NULL,
            0
        );
    }
    usbmux_client_close_if_match(usb, cli, cfd);
}

static void *usbmuxd_server_main(void *arg) {
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    int zwp_backoff_ms = 1;

    while (!atomic_load(&usb->stop)) {
        struct pollfd pfds[2 + USBMUX_MAX_CLIENTS];
        int cli_map[USBMUX_MAX_CLIENTS];
        int cli_fds[USBMUX_MAX_CLIENTS];
        nfds_t nfds = 0;

        pfds[nfds].fd = usb->usbmuxd_wakeup_pipe[0];
        pfds[nfds].events = POLLIN;
        nfds++;

        pfds[nfds].fd = usb->usbmuxd_listen_fd;
        pfds[nfds].events = POLLIN;
        nfds++;

        int close_fds[USBMUX_MAX_CLIENTS];
        uint8_t *close_bufs[USBMUX_MAX_CLIENTS];
        int n_close = 0;

        pthread_mutex_lock(&usb->lock);
        int n_cli = 0;
        bool any_zero_wnd = false;
        for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
            usbmux_client_t *c = &usb->usbmux_clients[i];
            if (!c->active || c->fd < 0) continue;
            if (c->close_after_flush && c->out_len == c->out_off) {
                close_fds[n_close] = c->fd;
                close_bufs[n_close] = c->out_buf;
                n_close++;
                c->fd = -1;
                c->out_buf = NULL;
                c->out_len = c->out_off = c->out_cap = 0;
                c->close_after_flush = false;
                c->active = false;
                continue;
            }
            short ev = 0;
            if (c->out_len > c->out_off) {
                ev |= POLLOUT;
            }
            if (!c->close_after_flush) {
                if (c->mode != USBMUX_CLI_STREAM) {
                    ev |= POLLIN;
                } else if (c->established) {
                    if (usbmux_client_wnd_avail_locked(c) > 0) {
                        ev |= POLLIN;
                    } else {
                        any_zero_wnd = true;
                    }
                }
            }
            if (ev != 0) {
                pfds[nfds].fd = c->fd;
                pfds[nfds].events = ev;
                cli_map[n_cli] = i;
                cli_fds[n_cli] = c->fd;
                n_cli++;
                nfds++;
            }
        }
        pthread_mutex_unlock(&usb->lock);

        for (int i = 0; i < n_close; i++) {
            free(close_bufs[i]);
            if (close_fds[i] >= 0) close(close_fds[i]);
        }

        int pr = poll(pfds, nfds, any_zero_wnd ? zwp_backoff_ms : 250);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr > 0) {
            zwp_backoff_ms = 1;
        } else if (any_zero_wnd) {
            /* Zero-window probe with bounded backoff (2ms..50ms): when host fills
             * AppleUSBDeviceMux's remaining window with a sub-threshold write,
             * AppleUSBDeviceMux may defer its ACK indefinitely unless nudged by
             * a 0-byte TH_ACK window probe. */
            struct { usbmux_client_t *cli; int fd; uint16_t sport, dport; } probes[USBMUX_MAX_CLIENTS];
            int n_probes = 0;
            uint8_t ep_out = 0;
            pthread_mutex_lock(&usb->lock);
            ep_out = usb->mux_ep_out;
            for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
                usbmux_client_t *c = &usb->usbmux_clients[i];
                if (c->active && c->mode == USBMUX_CLI_STREAM && c->established && !c->close_after_flush) {
                    if (usbmux_client_wnd_avail_locked(c) <= 0) {
                        probes[n_probes].cli = c;
                        probes[n_probes].fd = c->fd;
                        probes[n_probes].sport = c->local_port;
                        probes[n_probes].dport = c->remote_port;
                        n_probes++;
                    }
                }
            }
            pthread_mutex_unlock(&usb->lock);
            if (ep_out != 0) {
                for (int pi = 0; pi < n_probes; pi++) {
                    (void)mux_send_tcp_packet(
                        usb,
                        ep_out,
                        probes[pi].cli,
                        probes[pi].fd,
                        probes[pi].sport,
                        probes[pi].dport,
                        MUX_TCP_ACK,
                        NULL,
                        0
                    );
                }
            }
            if (zwp_backoff_ms < 50) {
                zwp_backoff_ms *= 2;
                if (zwp_backoff_ms > 50) zwp_backoff_ms = 50;
            }
        }

        if (pfds[0].revents & POLLIN) {
            wakeup_pipe_drain(usb->usbmuxd_wakeup_pipe[0]);
            usbmux_broadcast_device_state(usb);
        }

        if (pfds[1].revents & POLLIN) {
            int cfd = accept(usb->usbmuxd_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                set_nosigpipe(cfd);
                set_nonblock(cfd);
                pthread_mutex_lock(&usb->lock);
                int slot = -1;
                for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
                    if (!usb->usbmux_clients[i].active) {
                        slot = i;
                        break;
                    }
                }
                if (slot >= 0) {
                    memset(&usb->usbmux_clients[slot], 0, sizeof(usb->usbmux_clients[slot]));
                    usb->usbmux_clients[slot].active = true;
                    usb->usbmux_clients[slot].fd = cfd;
                    usb->usbmux_clients[slot].mode = USBMUX_CLI_CONTROL;
                } else {
                    close(cfd);
                }
                pthread_mutex_unlock(&usb->lock);
            }
        }

        for (int ci = 0; ci < n_cli; ci++) {
            short rev = pfds[2 + ci].revents;
            if (!rev) continue;
            int idx = cli_map[ci];
            int cfd = cli_fds[ci];
            usbmux_client_t *cli = &usb->usbmux_clients[idx];

            if (rev & POLLOUT) {
                if (!usbmux_try_flush_client(usb, cli, cfd)) {
                    usbmux_reset_and_close_client(usb, cli, cfd);
                    continue;
                }
            }

            if ((rev & (POLLERR | POLLNVAL)) || ((rev & POLLHUP) && !(rev & POLLIN))) {
                usbmux_reset_and_close_client(usb, cli, cfd);
                continue;
            }

            if (!(rev & POLLIN)) continue;

            pthread_mutex_lock(&usb->lock);
            if (!cli->active || cli->fd != cfd || cli->close_after_flush) {
                pthread_mutex_unlock(&usb->lock);
                continue;
            }
            usbmux_cli_mode_t mode = cli->mode;
            bool established = cli->established;
            uint16_t sport = cli->local_port;
            uint16_t dport = cli->remote_port;
            int32_t wnd_avail = usbmux_client_wnd_avail_locked(cli);
            uint8_t ep_out = usb->mux_ep_out;
            pthread_mutex_unlock(&usb->lock);

            if (mode == USBMUX_CLI_STREAM) {
                if (!established || wnd_avail <= 0) continue;
                /* Match AppleUSBDeviceMux TCP MSS (16332B; total mux+tcp+payload = 16368B <= 16 KiB). */
                uint8_t chunk[16332];
                for (int burst = 0; burst < 32 && wnd_avail > 0; burst++) {
                    size_t want = (size_t)wnd_avail < sizeof(chunk) ? (size_t)wnd_avail : sizeof(chunk);
                    ssize_t n = recv(cfd, chunk, want, MSG_DONTWAIT);
                    if (n > 0) {
                        bool sent_ok = (ep_out != 0) && mux_send_tcp_packet(
                            usb,
                            ep_out,
                            cli,
                            cfd,
                            sport,
                            dport,
                            MUX_TCP_ACK,
                            chunk,
                            (uint32_t)n
                        );
                        if (sent_ok) {
                            pthread_mutex_lock(&usb->lock);
                            if (cli->active && cli->fd == cfd) {
                                wnd_avail = usbmux_client_wnd_avail_locked(cli);
                                ep_out = usb->mux_ep_out;
                            } else {
                                wnd_avail = 0;
                            }
                            pthread_mutex_unlock(&usb->lock);
                        } else {
                            usbmux_client_close_if_match(usb, cli, cfd);
                            break;
                        }
                    } else if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                        if (ep_out != 0) {
                            (void)mux_send_tcp_packet(
                                usb,
                                ep_out,
                                cli,
                                cfd,
                                sport,
                                dport,
                                MUX_TCP_RST,
                                NULL,
                                0
                            );
                        }
                        usbmux_client_close_if_match(usb, cli, cfd);
                        break;
                    } else {
                        break;
                    }
                }
                continue;
            }

            /* Control / Listener socket: framed usbmuxd_hdr_t + payload */
            usbmuxd_hdr_t hdr;
            if (!fd_read_exact(cfd, &hdr, sizeof(hdr), 2000) ||
                hdr.length < sizeof(hdr) || hdr.length > USBMUX_MAX_MSG) {
                usbmux_client_close_if_match(usb, cli, cfd);
                continue;
            }
            uint32_t body_len = hdr.length - (uint32_t)sizeof(hdr);
            char *body = (char *)malloc(body_len + 1U);
            if (!body) {
                usbmux_client_close_if_match(usb, cli, cfd);
                continue;
            }
            if (body_len > 0 && !fd_read_exact(cfd, body, body_len, 2000)) {
                free(body);
                usbmux_client_close_if_match(usb, cli, cfd);
                continue;
            }
            body[body_len] = '\0';

            if (hdr.version == USBMUX_VERSION_PLIST && hdr.message == USBMUX_MSG_PLIST) {
                usbmux_handle_plist_request(usb, cli, cfd, hdr.tag, body);
            } else {
                pthread_mutex_lock(&usb->lock);
                if (cli->active && cli->fd == cfd) {
                    usbmux_client_queue_result_locked(cli, hdr.tag, USBMUX_RESULT_BADVERSION);
                }
                pthread_mutex_unlock(&usb->lock);
            }
            free(body);

            if (!usbmux_try_flush_client(usb, cli, cfd)) {
                usbmux_client_close_if_match(usb, cli, cfd);
            }
        }
    }

    pthread_mutex_lock(&usb->lock);
    for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
        usbmux_client_t *c = &usb->usbmux_clients[i];
        if (c->active) {
            if (c->fd >= 0) {
                close(c->fd);
                c->fd = -1;
            }
            free(c->out_buf);
            c->out_buf = NULL;
            c->out_len = c->out_off = c->out_cap = 0;
            c->close_after_flush = false;
            c->active = false;
        }
    }
    pthread_mutex_unlock(&usb->lock);
    return NULL;
}

/* ---------- Public Lifecycle & Memory API ---------- */

vphone_usb_t *vphone_usb_create(const char *usb_sock_path,
                                const char *usbmuxd_sock_path,
                                uint64_t ecid,
                                const vphone_usb_vq_ops_t *vq_ops,
                                void *vq_ctx) {
    vphone_usb_t *usb = (vphone_usb_t *)calloc(1, sizeof(*usb));
    if (!usb) return NULL;

    pthread_mutex_init(&usb->lock, NULL);
    pthread_mutex_init(&usb->xfer_lock, NULL);
    pthread_mutex_init(&usb->vq0_drain_lock, NULL);
    pthread_mutex_init(&usb->mux_tx_lock, NULL);
    pthread_cond_init(&usb->reset_cv, NULL);
    pthread_cond_init(&usb->rpc_workers_cv, NULL);
    pthread_cond_init(&usb->mux_rx_cv, NULL);
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) {
        pthread_cond_init(&usb->eps[i].done_cv, NULL);
    }
    for (int i = 0; i < USB_MAX_RPC_CLIENTS; i++) {
        usb->rpc_client_fds[i] = -1;
    }

    usb->fallback_ecid = ecid;
    usb->ecid = ecid;
    usb->usb_listen_fd = -1;
    usb->usb_wakeup_pipe[0] = usb->usb_wakeup_pipe[1] = -1;
    usb->usbmuxd_listen_fd = -1;
    usb->usbmuxd_wakeup_pipe[0] = usb->usbmuxd_wakeup_pipe[1] = -1;
    usb->next_mux_sport = 1024U;

    snprintf(usb->buid, sizeof(usb->buid),
             "VPHONE00-0000-4000-8000-%012" PRIX64, ecid & 0xffffffffffffULL);

    if (vq_ops && vq_ops->pop_vq && vq_ops->push_vq) {
        usb->vq_ops = *vq_ops;
        usb->vq_ctx = vq_ctx;
        usb->has_vq_ops = true;
    }

    if (usb_sock_path && usb_sock_path[0] != '\0') {
        usb->usb_sock_path = strdup(usb_sock_path);
        if (!usb->usb_sock_path) goto fail;
        usb->usb_listen_fd = bind_unix_socket(usb_sock_path);
        if (usb->usb_listen_fd < 0) goto fail;
        if (pipe(usb->usb_wakeup_pipe) != 0) goto fail;
        set_nonblock(usb->usb_wakeup_pipe[0]);
        set_nonblock(usb->usb_wakeup_pipe[1]);
        if (pthread_create(&usb->usb_thread, NULL, usb_rpc_server_main, usb) != 0) goto fail;
        usb->usb_thread_running = true;
    }

    if (usbmuxd_sock_path && usbmuxd_sock_path[0] != '\0') {
        usb->usbmuxd_sock_path = strdup(usbmuxd_sock_path);
        if (!usb->usbmuxd_sock_path) goto fail;
        usb->usbmuxd_listen_fd = bind_unix_socket(usbmuxd_sock_path);
        if (usb->usbmuxd_listen_fd < 0) goto fail;
        if (pipe(usb->usbmuxd_wakeup_pipe) != 0) goto fail;
        set_nonblock(usb->usbmuxd_wakeup_pipe[0]);
        set_nonblock(usb->usbmuxd_wakeup_pipe[1]);
        if (pthread_create(&usb->usbmuxd_thread, NULL, usbmuxd_server_main, usb) != 0) goto fail;
        usb->usbmuxd_thread_running = true;
        if (pthread_create(&usb->mux_rx_thread, NULL, mux_rx_worker_main, usb) == 0) {
            usb->mux_rx_thread_running = true;
        }
    }

    return usb;

fail:
    vphone_usb_destroy(usb);
    return NULL;
}

void vphone_usb_destroy(vphone_usb_t *usb) {
    if (!usb) return;

    atomic_store(&usb->stop, true);
    pthread_mutex_lock(&usb->lock);
    abort_all_inflight_locked(usb, VPHONE_USB_STATUS_NO_DEVICE);
    pthread_mutex_unlock(&usb->lock);

    wakeup_pipe_signal(usb->usb_wakeup_pipe[1]);
    wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);

    if (usb->usb_thread_running) pthread_join(usb->usb_thread, NULL);

    /* Unblock and drain all detached RPC client worker threads before freeing `usb` */
    pthread_mutex_lock(&usb->lock);
    for (int i = 0; i < USB_MAX_RPC_CLIENTS; i++) {
        if (usb->rpc_client_fds[i] >= 0) {
            (void)shutdown(usb->rpc_client_fds[i], SHUT_RDWR);
        }
    }
    abort_all_inflight_locked(usb, VPHONE_USB_STATUS_NO_DEVICE);
    while (usb->active_rpc_workers > 0) {
        pthread_cond_wait(&usb->rpc_workers_cv, &usb->lock);
    }
    pthread_mutex_unlock(&usb->lock);

    if (usb->usbmuxd_thread_running) pthread_join(usb->usbmuxd_thread, NULL);
    if (usb->mux_rx_thread_running) pthread_join(usb->mux_rx_thread, NULL);

    if (usb->usb_listen_fd >= 0) close(usb->usb_listen_fd);
    if (usb->usb_wakeup_pipe[0] >= 0) close(usb->usb_wakeup_pipe[0]);
    if (usb->usb_wakeup_pipe[1] >= 0) close(usb->usb_wakeup_pipe[1]);
    if (usb->usb_sock_path) {
        unlink(usb->usb_sock_path);
        free(usb->usb_sock_path);
    }

    if (usb->usbmuxd_listen_fd >= 0) close(usb->usbmuxd_listen_fd);
    if (usb->usbmuxd_wakeup_pipe[0] >= 0) close(usb->usbmuxd_wakeup_pipe[0]);
    if (usb->usbmuxd_wakeup_pipe[1] >= 0) close(usb->usbmuxd_wakeup_pipe[1]);
    if (usb->usbmuxd_sock_path) {
        unlink(usb->usbmuxd_sock_path);
        free(usb->usbmuxd_sock_path);
    }

    pthread_mutex_lock(&usb->lock);
    free_pending_events_locked(usb);
    for (int i = 0; i < USBMUX_MAX_PAIR_RECORDS; i++) {
        free(usb->pair_records[i].data);
    }
    pthread_mutex_unlock(&usb->lock);

    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) {
        pthread_cond_destroy(&usb->eps[i].done_cv);
    }
    pthread_cond_destroy(&usb->mux_rx_cv);
    pthread_cond_destroy(&usb->rpc_workers_cv);
    pthread_cond_destroy(&usb->reset_cv);
    pthread_mutex_destroy(&usb->mux_tx_lock);
    pthread_mutex_destroy(&usb->vq0_drain_lock);
    pthread_mutex_destroy(&usb->xfer_lock);
    pthread_mutex_destroy(&usb->lock);
    free(usb);
}

void vphone_usb_set_guest_ram(vphone_usb_t *usb, uint8_t *ram,
                              uint64_t dram_base, uint64_t dram_size) {
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    usb->guest_ram = ram;
    usb->dram_base = dram_base;
    usb->dram_size = ram ? dram_size : 0ULL;
    pthread_mutex_unlock(&usb->lock);
}

int vphone_usb_add_mem_region(vphone_usb_t *usb, uint8_t *host_ptr,
                              uint64_t ipa_base, uint64_t size) {
    if (!usb || !host_ptr || size == 0) return -1;
    pthread_mutex_lock(&usb->lock);
    for (uint32_t i = 0; i < usb->num_mem_regions; i++) {
        if (usb->mem_regions[i].ipa_base == ipa_base) {
            usb->mem_regions[i].host_ptr = host_ptr;
            usb->mem_regions[i].size = size;
            pthread_mutex_unlock(&usb->lock);
            return 0;
        }
    }
    if (usb->num_mem_regions >= USB_MAX_MEM_REGIONS) {
        pthread_mutex_unlock(&usb->lock);
        return -1;
    }
    uint32_t idx = usb->num_mem_regions++;
    usb->mem_regions[idx].host_ptr = host_ptr;
    usb->mem_regions[idx].ipa_base = ipa_base;
    usb->mem_regions[idx].size = size;
    pthread_mutex_unlock(&usb->lock);
    return 0;
}

void vphone_usb_reset(vphone_usb_t *usb) {
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    usb->simple_enable = 0U;
    usb->simple_status = 0U;
    usb->simple_qsel = 0U;
    usb->disabled = 0U;
    usb->transport = USB_TRANSPORT_NONE;
    usb_disconnect_locked(usb);
    pthread_mutex_unlock(&usb->lock);
}

/* ---------- SimpleVirtioDevice MMIO (0x30100000) ---------- */

uint64_t vphone_usb_mmio_read(vphone_usb_t *usb, uint64_t off, uint32_t size) {
    if (!usb) return 0ULL;
    (void)size;
    uint64_t val = 0ULL;
    pthread_mutex_lock(&usb->lock);
    switch (off) {
    case 0x000:
        val = 1ULL; /* SimpleVirtioDevice version */
        break;
    case 0x004:
        val = VPHONE_USB_PCI_DEVICE_ID; /* 0x1a01 */
        break;
    case 0x008:
        val = 0x420ULL; /* device config offset */
        break;
    case 0x010:
        /* Queue idle status for simple_qsel (1 = idle, 0 = busy) */
        if (usb->simple_qsel == 0U) {
            val = (usb->simple_vq0_count == 0U) ? 1ULL : 0ULL;
        } else {
            val = 1ULL;
        }
        break;
    case 0x014:
        val = VPHONE_USB_NUM_QUEUES; /* 2 */
        break;
    case 0x400:
        val = usb->simple_enable;
        break;
    case 0x404:
        val = usb->simple_status;
        break;
    case 0x410:
        val = usb->simple_qsel;
        break;
    case 0x420:
        val = usb->disabled;
        break;
    default:
        val = 0ULL;
        break;
    }
    pthread_mutex_unlock(&usb->lock);
    return val;
}

static void usb_handle_simple_vq1_submit(vphone_usb_t *usb, uint64_t desc_gpa) {
    uint8_t stack_buf[4096];
    uint8_t *heap_buf = NULL;
    uint8_t *buf = stack_buf;
    uint32_t total = 0;

    pthread_mutex_lock(&usb->lock);
    simple_virtio_desc_t snap[VPHONE_USB_MAX_IOV];
    uint32_t n_desc = 0;
    simple_virtio_desc_t *first_desc = NULL;
    uint64_t cur_gpa = desc_gpa;

    /* First pass: snapshot descriptor chain and measure total readable length */
    for (uint32_t i = 0; i < VPHONE_USB_MAX_IOV; i++) {
        simple_virtio_desc_t *d = (simple_virtio_desc_t *)usb_gpa_to_host_locked(
            usb, cur_gpa, sizeof(simple_virtio_desc_t));
        if (!d) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        if (i == 0) first_desc = d;
        simple_virtio_desc_t s;
        memcpy(&s, d, sizeof(s));
        snap[n_desc++] = s;
        if (!(s.flags & USB_SIMPLE_DESC_WRITE) && s.len > 0) {
            if (s.len > VPHONE_USB_RPC_MAX_BODY || total > VPHONE_USB_RPC_MAX_BODY - s.len) {
                pthread_mutex_unlock(&usb->lock);
                return;
            }
            total += s.len;
        }
        if (!(s.flags & USB_SIMPLE_DESC_NEXT)) break;
        cur_gpa += sizeof(simple_virtio_desc_t);
    }

    if (total > sizeof(stack_buf)) {
        heap_buf = (uint8_t *)malloc(total);
        if (!heap_buf) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        buf = heap_buf;
    }

    /* Second pass: copy payload using snapshotted descriptors only */
    uint32_t copied = 0;
    for (uint32_t i = 0; i < n_desc; i++) {
        const simple_virtio_desc_t *s = &snap[i];
        if (!(s->flags & USB_SIMPLE_DESC_WRITE) && s->len > 0) {
            const uint8_t *src = (const uint8_t *)usb_gpa_to_host_locked(usb, s->addr, s->len);
            if (src && s->len <= total - copied) {
                memcpy(buf + copied, src, s->len);
                copied += s->len;
            }
        }
    }

    if (first_desc) {
        first_desc->len = 0;
        atomic_thread_fence(memory_order_release);
        first_desc->flags = USB_SIMPLE_DESC_COMPLETE;
    }
    pthread_mutex_unlock(&usb->lock);

    if (copied >= sizeof(usb_vq1_cmd_hdr_t)) {
        usb_handle_vq1_packet(usb, buf, copied);
    }
    free(heap_buf);
}

void vphone_usb_mmio_write(vphone_usb_t *usb, uint64_t off, uint32_t size, uint64_t val) {
    if (!usb) return;
    (void)size;

    switch (off) {
    case 0x400: {
        pthread_mutex_lock(&usb->lock);
        uint32_t nv = (uint32_t)val;
        usb->simple_enable = nv;
        if (nv == 0U) {
            usb_disconnect_locked(usb);
        } else {
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_SIMPLE;
            if (usb->simple_status != 0U) {
                usb->guest_present = true;
            }
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x404: {
        pthread_mutex_lock(&usb->lock);
        uint32_t nv = (uint32_t)val;
        usb->simple_status = nv;
        if (nv == 0U) {
            /* OpenAVB writes +0x404 = 0, +0x400 = 0 before jumping to iBSS. */
            usb_disconnect_locked(usb);
        } else if (usb->simple_enable != 0U) {
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_SIMPLE;
            usb->guest_present = true;
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x408: {
        pthread_mutex_lock(&usb->lock);
        uint32_t qsel = usb->simple_qsel;
        bool active = (usb->simple_enable != 0U) && (usb->simple_status != 0U) && !usb->disabled;
        if (!active) {
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        usb->transport = USB_TRANSPORT_SIMPLE;
        usb->guest_present = true;
        if (qsel == 0U) {
            if (usb->simple_vq0_count < USB_SIMPLE_VQ_CAP) {
                usb->simple_vq0[usb->simple_vq0_tail] = val;
                usb->simple_vq0_tail = (usb->simple_vq0_tail + 1U) % USB_SIMPLE_VQ_CAP;
                usb->simple_vq0_count++;
            }
            pthread_mutex_unlock(&usb->lock);
            usb_drain_vq0(usb);
        } else if (qsel == 1U) {
            pthread_mutex_unlock(&usb->lock);
            usb_handle_simple_vq1_submit(usb, val);
        } else {
            pthread_mutex_unlock(&usb->lock);
        }
        break;
    }
    case 0x410: {
        pthread_mutex_lock(&usb->lock);
        if (val < VPHONE_USB_NUM_QUEUES) {
            usb->simple_qsel = (uint32_t)val;
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    case 0x420: {
        pthread_mutex_lock(&usb->lock);
        if ((val & 0xffU) != 0U) {
            usb->disabled = 1U;
            usb_disconnect_locked(usb);
        } else {
            usb->disabled = 0U;
        }
        pthread_mutex_unlock(&usb->lock);
        break;
    }
    default:
        break;
    }
}

/* ---------- VirtIO-PCI Device Config & Queue Notify ---------- */

uint32_t vphone_usb_pci_cfg_read(vphone_usb_t *usb, uint32_t off, uint32_t size) {
    if (!usb || off >= 4U) return 0U;
    pthread_mutex_lock(&usb->lock);
    uint32_t d = usb->disabled;
    pthread_mutex_unlock(&usb->lock);
    uint32_t shifted = d >> (off * 8U);
    if (size == 1U) return shifted & 0xffU;
    if (size == 2U) return shifted & 0xffffU;
    return shifted;
}

void vphone_usb_pci_cfg_write(vphone_usb_t *usb, uint32_t off, uint32_t size, uint32_t val) {
    if (!usb || off != 0U || size == 0U) return;
    pthread_mutex_lock(&usb->lock);
    if ((val & 0xffU) != 0U) {
        usb->disabled = 1U;
        usb_disconnect_locked(usb);
    } else {
        usb->disabled = 0U;
        if (usb->guest_present) {
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_pci_status_change(vphone_usb_t *usb, uint8_t status) {
    if (!usb) return;
    bool driver_ok = false;
    pthread_mutex_lock(&usb->lock);
    if ((status & 0x04U) != 0U && usb->has_vq_ops) {
        if (usb->transport != USB_TRANSPORT_PCI) {
            /* Clean handoff from SimpleVirtioDevice (OpenAVB/iBSS/iBEC) to PCI Restore OS. */
            usb_disconnect_locked(usb);
            usb->disabled = 0U;
            usb->transport = USB_TRANSPORT_PCI;
        }
        if (!usb->disabled) {
            usb->guest_present = true;
            driver_ok = true;
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    pthread_mutex_unlock(&usb->lock);
    if (driver_ok) {
        usb_drain_vq0(usb);
    }
}

void vphone_usb_vq_notify(vphone_usb_t *usb, uint16_t qidx) {
    if (!usb) return;

    pthread_mutex_lock(&usb->lock);
    bool has_ops = usb->has_vq_ops;
    vphone_usb_vq_ops_t ops = usb->vq_ops;
    void *vq_ctx = usb->vq_ctx;
    if (has_ops && !usb->disabled) {
        bool was_present = usb->guest_present;
        usb->transport = USB_TRANSPORT_PCI;
        usb->guest_present = true;
        if (!was_present || !usb->connected) {
            pthread_cond_broadcast(&usb->mux_rx_cv);
        }
    }
    bool disabled = usb->disabled != 0U;
    pthread_mutex_unlock(&usb->lock);

    if (!has_ops || disabled) return;

    if (qidx == 0U) {
        usb_drain_vq0(usb);
        return;
    }

    if (qidx == 1U) {
        for (;;) {
            uint16_t head = 0;
            vphone_usb_iov_t r[VPHONE_USB_MAX_IOV];
            vphone_usb_iov_t w[VPHONE_USB_MAX_IOV];
            uint32_t nr = VPHONE_USB_MAX_IOV;
            uint32_t nw = VPHONE_USB_MAX_IOV;
            if (!ops.pop_vq(vq_ctx, 1, &head, r, &nr, w, &nw)) break;

            uint32_t total = 0;
            for (uint32_t i = 0; i < nr; i++) {
                if (r[i].len > VPHONE_USB_RPC_MAX_BODY ||
                    total > VPHONE_USB_RPC_MAX_BODY - r[i].len) {
                    total = 0;
                    break;
                }
                total += r[i].len;
            }

            uint8_t stack_buf[4096];
            uint8_t *heap_buf = NULL;
            uint8_t *buf = stack_buf;
            if (total > sizeof(stack_buf)) {
                heap_buf = (uint8_t *)malloc(total);
                if (!heap_buf) {
                    ops.push_vq(vq_ctx, 1, head, 0);
                    continue;
                }
                buf = heap_buf;
            }

            uint32_t off = 0;
            for (uint32_t i = 0; i < nr; i++) {
                if (r[i].base && r[i].len > 0 && r[i].len <= total - off) {
                    memcpy(buf + off, r[i].base, r[i].len);
                    off += r[i].len;
                }
            }
            ops.push_vq(vq_ctx, 1, head, 0);

            if (off >= sizeof(usb_vq1_cmd_hdr_t)) {
                usb_handle_vq1_packet(usb, buf, off);
            }
            free(heap_buf);
        }
    }
}

void vphone_usb_get_stats(const vphone_usb_t *usb, vphone_usb_stats_t *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!usb) return;
    out->ctrl_transfers = atomic_load_explicit(&usb->stat_ctrl, memory_order_relaxed);
    out->bulk_transfers = atomic_load_explicit(&usb->stat_bulk, memory_order_relaxed);
    out->resets = atomic_load_explicit(&usb->stat_resets, memory_order_relaxed);
    out->vq0_events = atomic_load_explicit(&usb->stat_vq0, memory_order_relaxed);
    out->vq1_responses = atomic_load_explicit(&usb->stat_vq1, memory_order_relaxed);
    out->usbmux_requests = atomic_load_explicit(&usb->stat_usbmux, memory_order_relaxed);
    pthread_mutex_lock((pthread_mutex_t *)&usb->lock);
    out->connected = usb->connected;
    out->vid = usb->vid;
    out->pid = usb->pid;
    out->generation = usb->generation;
    pthread_mutex_unlock((pthread_mutex_t *)&usb->lock);
}

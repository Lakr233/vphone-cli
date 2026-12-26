#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"
#include "vphone_hv_usb_ip.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/*
 * Serves the guest's USB device to one USB/IP client on this Mac. One thread owns the sockets,
 * one thread per endpoint waits for the guest, and vphone_hv_usb_ip.c speaks the protocol.
 *
 * Lock order: vphone_usb_export.lock, then vphone_usb.lock.
 */

enum {
    EXPORT_LISTEN_MS          = 30000,
    EXPORT_REQUEST_MS         = 2000,  /* a silent connection must not keep the next one waiting */
    EXPORT_RESET_TIMEOUT_MS   = 2000,
    EXPORT_WRITE_GRACE_MS     = 1000,  /* the guest may have taken half of a write: let it finish */
    EXPORT_QUIET_TIMEOUT_MS   = 3000,
    EXPORT_READ_SIZE          = 64 * 1024,
    EXPORT_MAX_UNSENT         = 64 * 1024 * 1024, /* a client that stops reading is dropped */
};

typedef struct {
    struct vphone_usb_export *owner;
    pthread_t                 thread;
    bool                      running;
    pthread_cond_t            wake;
    bool                      busy;
    /* The transfer, while busy */
    bool                      is_reset;
    uint8_t                   endpoint;
    uint8_t                   setup[8];
    uint8_t                  *data;
    uint32_t                  length;
    vphone_usb_ip_done_t      done;
    void                     *token;
} export_pump_t;

struct vphone_usb_export {
    vphone_usb_t              *usb;
    int                        listen_fd;
    int                        wake_pipe[2];
    pthread_t                  thread;
    _Atomic bool               end;      /* asked to stop, or the guest's device is gone */
    bool                       claimed;  /* socket thread only */

    /* Under vphone_usb.lock */
    vphone_usb_export_status_t status;
    bool                       finished;

    pthread_mutex_t            lock;     /* everything below, and every call into `client` */
    pthread_cond_t             idle;     /* a transfer ended */
    vphone_usb_ip_t           *client;
    uint8_t                   *out;
    size_t                     out_len;
    size_t                     out_off;
    size_t                     out_cap;
    bool                       out_failed;
    bool                       pumps_stop;
    uint32_t                   endpoints; /* the device's, one bit for each slot */
    export_pump_t              pumps[USB_MAX_EP_SLOTS];
};

static int remaining_ms(uint64_t deadline_ns) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    return now_ns >= deadline_ns ? 0 : (int)((deadline_ns - now_ns) / 1000000ULL) + 1;
}

#ifndef VPHONE_USB_EXPORT_CONTROL_TIMEOUT_MS /* the tests shorten it */
#define VPHONE_USB_EXPORT_CONTROL_TIMEOUT_MS 5000
#endif

/* ---------- Transfers ---------- */

static vphone_usb_ip_result_t transfer_result(int32_t status) {
    if (status == VPHONE_USB_STATUS_OK) return VPHONE_USB_IP_MOVED;
    return status == VPHONE_USB_STATUS_PIPE_STALL ? VPHONE_USB_IP_STALLED : VPHONE_USB_IP_ABORTED;
}

/*
 * Under x->lock. Waits until the pumps from `first_slot` on are free. The guest gives back reads
 * at once, and writes after they had time to finish.
 */
static void end_transfers_locked(struct vphone_usb_export *x, uint32_t first_slot) {
    enum { STEP_MS = 20 };
    for (uint32_t waited_ms = 0;;) {
        bool busy = false;
        for (uint32_t i = first_slot; i < USB_MAX_EP_SLOTS; i++) busy |= x->pumps[i].busy;
        if (!busy) return;
        pthread_mutex_lock(&x->usb->lock);
        vphone_usb_int_cancel_bulk_transfers_locked(x->usb, waited_ms >= EXPORT_WRITE_GRACE_MS);
        if (!x->usb->guest_paused) waited_ms += STEP_MS;
        pthread_mutex_unlock(&x->usb->lock);
        struct timespec wait = { .tv_nsec = STEP_MS * 1000 * 1000 };
        (void)pthread_cond_timedwait_relative_np(&x->idle, &x->lock, &wait);
    }
}

static void *pump_main(void *arg) {
    export_pump_t *pump = arg;
    struct vphone_usb_export *x = pump->owner;
    pthread_setname_np("vphone-usb-ip-endpoint");
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    pthread_mutex_lock(&x->lock);
    for (;;) {
        while (!pump->busy && !x->pumps_stop) pthread_cond_wait(&pump->wake, &x->lock);
        if (!pump->busy) break;
        /* The guest must not have a transfer from before the reset. The client's next ones wait. */
        if (pump->is_reset) end_transfers_locked(x, 1);
        pthread_mutex_unlock(&x->lock);

        uint32_t moved = 0;
        int32_t status;
        if (pump->is_reset) {
            status = vphone_usb_int_export_bus_reset(x->usb, EXPORT_RESET_TIMEOUT_MS);
        } else if (pump->endpoint == 0) {
            status = vphone_usb_int_export_control_transfer(x->usb, pump->setup, pump->data,
                                                            VPHONE_USB_EXPORT_CONTROL_TIMEOUT_MS, &moved);
        } else {
            status = vphone_usb_int_export_bulk_transfer(x->usb, pump->endpoint, pump->data,
                                                         pump->length, &moved);
        }

        pthread_mutex_lock(&x->lock);
        pump->busy = false;
        pump->done(pump->token, transfer_result(status), moved); /* may start the next one */
        pthread_cond_broadcast(&x->idle);
        if (x->out_len > x->out_off) vphone_usb_int_wakeup_pipe_signal(x->wake_pipe[1]);
    }
    pthread_mutex_unlock(&x->lock);
    return NULL;
}

/* The pump for `endpoint`, which is free: the client's requests for one endpoint come one by one.
 * NULL if it cannot run. The caller fills in the transfer and calls pump_start(). */
static export_pump_t *free_pump(struct vphone_usb_export *x, uint8_t endpoint) {
    export_pump_t *pump = &x->pumps[vphone_usb_int_ep_to_slot(endpoint)];
    if (!pump->running) {
        pump->owner = x;
        if (pthread_create(&pump->thread, NULL, pump_main, pump) != 0) return NULL;
        pump->running = true;
    }
    pump->endpoint = endpoint;
    pump->is_reset = false;
    return pump;
}

static void pump_start(export_pump_t *pump, vphone_usb_ip_done_t done, void *token) {
    pump->done = done;
    pump->token = token;
    pump->busy = true;
    pthread_cond_signal(&pump->wake);
}

static bool device_control(void *ctx, const uint8_t setup[8], uint8_t *data,
                           vphone_usb_ip_done_t done, void *token) {
    bool set_address = setup[0] == 0x00 && setup[1] == 0x05; /* the bus here has no addresses */
    export_pump_t *pump = set_address ? NULL : free_pump(ctx, 0);
    if (!pump) {
        done(token, set_address ? VPHONE_USB_IP_STALLED : VPHONE_USB_IP_ABORTED, 0);
        return true;
    }
    memcpy(pump->setup, setup, sizeof(pump->setup));
    pump->data = data;
    pump_start(pump, done, token);
    return true;
}

static bool device_transfer(void *ctx, uint8_t endpoint, uint8_t *data, uint32_t length,
                            vphone_usb_ip_done_t done, void *token) {
    struct vphone_usb_export *x = ctx;
    bool exists = (x->endpoints & (1U << vphone_usb_int_ep_to_slot(endpoint))) != 0;
    export_pump_t *pump = exists ? free_pump(x, endpoint) : NULL;
    if (!pump) {
        done(token, exists ? VPHONE_USB_IP_ABORTED : VPHONE_USB_IP_STALLED, 0);
        return true;
    }
    pump->data = data;
    pump->length = length;
    pump_start(pump, done, token);
    return true;
}

static bool device_reset(void *ctx, vphone_usb_ip_done_t done, void *token) {
    export_pump_t *pump = free_pump(ctx, 0);
    if (!pump) {
        done(token, VPHONE_USB_IP_ABORTED, 0);
        return true;
    }
    pump->is_reset = true;
    pump_start(pump, done, token);
    return true;
}

/* ---------- Taking the Device from the Per-Machine usbmuxd ---------- */

static uint32_t find_endpoints(const uint8_t *config, uint32_t length) {
    uint32_t endpoints = 0;
    for (uint32_t off = 0; off + 2 <= length && config[off] >= 2 && off + config[off] <= length; off += config[off]) {
        if (config[off + 1] == 0x05 && config[off] >= 7) {
            endpoints |= 1U << vphone_usb_int_ep_to_slot(config[off + 2]);
        }
    }
    return endpoints;
}

static bool device_describe(void *ctx, vphone_usb_ip_device_t *out) {
    struct vphone_usb_export *x = ctx;
    vphone_usb_t *usb = x->usb;
    if (!vphone_usb_int_ensure_enumerated(usb)) return false;
    pthread_mutex_lock(&usb->lock);
    bool normal = vphone_usb_int_is_usbmux_device_locked(usb);
    pthread_mutex_unlock(&usb->lock);
    if (!normal) return false;

    uint32_t got = 0;
    if (vphone_usb_int_do_control_transfer(usb, 0x80, 0x06, 0x0100, 0, out->device_descriptor,
                                           sizeof(out->device_descriptor), 2000, &got) != VPHONE_USB_STATUS_OK ||
        got < sizeof(out->device_descriptor)) {
        return false;
    }
    if (vphone_usb_int_do_control_transfer(usb, 0x80, 0x06, 0x0200, 0, out->config_descriptor,
                                           sizeof(out->config_descriptor), 2000,
                                           &out->config_len) != VPHONE_USB_STATUS_OK) {
        return false;
    }
    x->endpoints = find_endpoints(out->config_descriptor, out->config_len);
    return true;
}

static void forget_configuration_locked(vphone_usb_t *usb) {
    usb->cur_config = 0;
    usb->cur_interface = 0;
    usb->cur_alt_setting = 0;
    usb->mux_tx_pkt_seq = 0;
    usb->mux_rx_pkt_seq = 0;
    usb->mux_version_negotiated = false;
}

static vphone_usb_ip_claim_t device_claim(void *ctx) {
    struct vphone_usb_export *x = ctx;
    vphone_usb_t *usb = x->usb;
    pthread_mutex_lock(&usb->lock);
    bool free_device = vphone_usb_int_is_usbmux_device_locked(usb);
    if (free_device) usb->exported = true;
    pthread_mutex_unlock(&usb->lock);
    if (!free_device) return VPHONE_USB_IP_IN_USE;
    x->claimed = true;
    /* The usbmuxd of this machine now reports the device as detached and ends its connections. */
    vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);

    /* The guest panics on a second transfer for an endpoint, so the old ones have to be over. */
    uint64_t write_deadline_ns = vphone_usb_int_monotonic_deadline_ns(EXPORT_WRITE_GRACE_MS);
    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(EXPORT_QUIET_TIMEOUT_MS);
    bool quiet = false;
    while (!quiet && !atomic_load(&x->end) && remaining_ms(deadline_ns) > 0) {
        pthread_mutex_lock(&usb->lock);
        vphone_usb_int_cancel_bulk_transfers_locked(usb, remaining_ms(write_deadline_ns) == 0);
        quiet = vphone_usb_int_bulk_idle_locked(usb);
        pthread_mutex_unlock(&usb->lock);
        if (!quiet) usleep(5000);
    }
    if (!quiet || vphone_usb_int_export_bus_reset(usb, EXPORT_RESET_TIMEOUT_MS) != VPHONE_USB_STATUS_OK) {
        fprintf(stderr, "[USB/IP] the guest did not let go of its USB device (quiet=%d)\n", quiet ? 1 : 0);
        return VPHONE_USB_IP_IN_USE;
    }
    pthread_mutex_lock(&usb->lock);
    forget_configuration_locked(usb);
    pthread_mutex_unlock(&usb->lock);
    return VPHONE_USB_IP_CLAIMED;
}

static void release_device(struct vphone_usb_export *x) {
    vphone_usb_t *usb = x->usb;
    x->claimed = false;
    bool unanswered = vphone_usb_int_export_bus_reset(usb, EXPORT_RESET_TIMEOUT_MS) == VPHONE_USB_STATUS_TIMEOUT;
    if (unanswered) fprintf(stderr, "[USB/IP] the guest did not answer the bus reset\n");
    pthread_mutex_lock(&usb->lock);
    usb->exported = false;
    if (unanswered && usb->guest_present) usb->restore_reset = USB_RESTORE_RESET_PENDING; /* before the next use */
    forget_configuration_locked(usb);
    pthread_cond_broadcast(&usb->mux_rx_cv);
    pthread_mutex_unlock(&usb->lock);
    vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
}

/* ---------- Connection ---------- */

static void queue_output(void *ctx, const void *bytes, size_t length) {
    struct vphone_usb_export *x = ctx;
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
        uint8_t *grown = cap <= EXPORT_MAX_UNSENT ? realloc(x->out, cap) : NULL;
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
static bool send_output(struct vphone_usb_export *x, int fd) {
    bool ok = true;
    pthread_mutex_lock(&x->lock);
    while (ok && x->out_off < x->out_len) {
        ssize_t n = send(fd, x->out + x->out_off, x->out_len - x->out_off, MSG_DONTWAIT);
        if (n > 0) x->out_off += (size_t)n;
        else if (n < 0 && errno == EINTR) continue;
        else if (n < 0 && errno == EAGAIN) break;
        else ok = false;
    }
    pthread_mutex_unlock(&x->lock);
    return ok;
}

/*
 * USB/IP has no authentication, and any process on the Mac can connect to 127.0.0.1. The other
 * end of the connection must be a socket of a process that runs as the same user.
 */
bool vphone_usb_int_is_own_client(int fd) {
    struct sockaddr_in peer, self;
    socklen_t peer_len = sizeof(peer), self_len = sizeof(self);
    if (getpeername(fd, (struct sockaddr *)&peer, &peer_len) != 0 ||
        getsockname(fd, (struct sockaddr *)&self, &self_len) != 0) {
        return false;
    }
    int bytes = proc_listpids(PROC_UID_ONLY, geteuid(), NULL, 0);
    if (bytes <= 0) return false;
    size_t pids_size = (size_t)bytes + 256 * sizeof(pid_t); /* room for processes that start now */
    pid_t *pids = calloc(1, pids_size);
    if (!pids) return false;
    int count = proc_listpids(PROC_UID_ONLY, geteuid(), pids, (int)pids_size) / (int)sizeof(pid_t);
    bool found = false;
    for (int i = 0; i < count && !found; i++) {
        if (pids[i] <= 0) continue;
        bytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, NULL, 0);
        if (bytes <= 0) continue;
        struct proc_fdinfo *fds = calloc(1, (size_t)bytes);
        if (!fds) break;
        bytes = proc_pidinfo(pids[i], PROC_PIDLISTFDS, 0, fds, bytes);
        for (int j = 0; j < bytes / (int)sizeof(*fds) && !found; j++) {
            struct socket_fdinfo info;
            if (fds[j].proc_fdtype != PROX_FDTYPE_SOCKET ||
                proc_pidfdinfo(pids[i], fds[j].proc_fd, PROC_PIDFDSOCKETINFO, &info, sizeof(info)) < (int)sizeof(info) ||
                info.psi.soi_kind != SOCKINFO_TCP) {
                continue;
            }
            const struct in_sockinfo *in = &info.psi.soi_proto.pri_tcp.tcpsi_ini;
            found = (in_port_t)in->insi_lport == peer.sin_port && (in_port_t)in->insi_fport == self.sin_port;
        }
        free(fds);
    }
    free(pids);
    return found;
}

static void set_status(struct vphone_usb_export *x, bool listening, bool attached) {
    pthread_mutex_lock(&x->usb->lock);
    x->status.listening = listening;
    x->status.attached = attached;
    if (!listening) x->status.port = 0;
    pthread_mutex_unlock(&x->usb->lock);
}

static void close_listener(struct vphone_usb_export *x) {
    if (x->listen_fd >= 0) close(x->listen_fd);
    x->listen_fd = -1;
}

/* Runs one connection to its end. True if that client had the device. */
static bool serve_client(struct vphone_usb_export *x, int fd, uint8_t *buf, uint64_t deadline_ns) {
    static const vphone_usb_ip_ops_t k_ops = {
        .send = queue_output,
        .describe = device_describe,
        .claim = device_claim,
        .control = device_control,
        .transfer = device_transfer,
        .reset = device_reset,
        /* No cancel: taking a read back from the guest can lose data that is on its way. */
    };
    pthread_mutex_lock(&x->lock);
    x->client = vphone_usb_ip_create(&k_ops, x);
    x->out_len = x->out_off = 0;
    x->out_failed = false;
    pthread_mutex_unlock(&x->lock);
    if (!x->client) return false;

    uint64_t request_deadline_ns = vphone_usb_int_monotonic_deadline_ns(EXPORT_REQUEST_MS);
    if (request_deadline_ns < deadline_ns) deadline_ns = request_deadline_ns;
    bool reading = true, attached = false, paused = false;
    const char *reason = NULL;
    while (!reason) {
        pthread_mutex_lock(&x->usb->lock);
        bool guest_paused = x->usb->guest_paused;
        pthread_mutex_unlock(&x->usb->lock);
        pthread_mutex_lock(&x->lock);
        if (guest_paused != paused) vphone_usb_ip_pause(x->client, guest_paused);
        paused = guest_paused;
        bool unsent = x->out_len > x->out_off;
        bool failed = x->out_failed;
        pthread_mutex_unlock(&x->lock);
        if (failed) { reason = "the client does not read its data"; break; }
        if (!reading && !unsent) { reason = "the request is answered"; break; }

        struct pollfd pfds[2] = {
            { .fd = fd, .events = (short)((reading ? POLLIN : 0) | (unsent ? POLLOUT : 0)) },
            { .fd = x->wake_pipe[0], .events = POLLIN },
        };
        int n = poll(pfds, 2, attached ? -1 : remaining_ms(deadline_ns));
        if (n < 0 && errno != EINTR) { reason = strerror(errno); break; }
        if (n == 0) { reason = "the client asked for nothing"; break; }
        if (n < 0) continue;
        if (pfds[1].revents) vphone_usb_int_wakeup_pipe_drain(x->wake_pipe[0]);
        if (atomic_load(&x->end)) { reason = "the device was withdrawn"; break; }
        if ((pfds[0].revents & POLLOUT) && !send_output(x, fd)) { reason = "the client closed the connection"; break; }
        if (!reading) {
            if (pfds[0].revents & (POLLHUP | POLLERR)) reason = "the client closed the connection";
            continue;
        }
        if (!(pfds[0].revents & (POLLIN | POLLHUP | POLLERR))) continue;
        ssize_t got = recv(fd, buf, EXPORT_READ_SIZE, MSG_DONTWAIT);
        if (got < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (got <= 0) { reason = "the client closed the connection"; break; }
        pthread_mutex_lock(&x->lock);
        reading = vphone_usb_ip_receive(x->client, buf, (size_t)got);
        bool imported = vphone_usb_ip_imported(x->client);
        pthread_mutex_unlock(&x->lock);
        if (imported && !attached) {
            attached = true;
            close_listener(x);
            set_status(x, false, true);
            fprintf(stderr, "[USB/IP] a client took the guest's USB device\n");
        }
    }

    (void)shutdown(fd, SHUT_RDWR);
    pthread_mutex_lock(&x->lock);
    vphone_usb_ip_close(x->client);
    end_transfers_locked(x, 0);
    vphone_usb_ip_destroy(x->client);
    x->client = NULL;
    pthread_mutex_unlock(&x->lock);
    if (x->claimed) release_device(x);
    if (attached) fprintf(stderr, "[USB/IP] the client no longer has the guest's USB device: %s\n", reason);
    return attached;
}

static void end_pumps(struct vphone_usb_export *x) {
    pthread_mutex_lock(&x->lock);
    x->pumps_stop = true;
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) pthread_cond_broadcast(&x->pumps[i].wake);
    pthread_mutex_unlock(&x->lock);
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) {
        if (x->pumps[i].running) pthread_join(x->pumps[i].thread, NULL);
        x->pumps[i].running = false;
    }
}

static void *export_main(void *arg) {
    struct vphone_usb_export *x = arg;
    pthread_setname_np("vphone-usb-ip");
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(EXPORT_LISTEN_MS);
    uint8_t *buf = malloc(EXPORT_READ_SIZE);
    bool served = false;
    while (buf && !served && !atomic_load(&x->end)) {
        struct pollfd pfds[2] = {
            { .fd = x->listen_fd,    .events = POLLIN },
            { .fd = x->wake_pipe[0], .events = POLLIN },
        };
        int n = poll(pfds, 2, remaining_ms(deadline_ns));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        if (pfds[1].revents) vphone_usb_int_wakeup_pipe_drain(x->wake_pipe[0]);
        if (!(pfds[0].revents & POLLIN)) continue;
        int fd = accept(x->listen_fd, NULL, NULL);
        if (fd < 0) continue;
        int one = 1;
        (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        vphone_usb_int_set_nosigpipe(fd);
        if (vphone_usb_int_is_own_client(fd)) {
            served = serve_client(x, fd, buf, deadline_ns);
        } else {
            fprintf(stderr, "[USB/IP] refused a client that does not run as this user\n");
        }
        close(fd);
    }
    if (!served && !atomic_load(&x->end)) fprintf(stderr, "[USB/IP] no client took the guest's USB device\n");
    free(buf);
    close_listener(x);
    end_pumps(x);
    set_status(x, false, false);
    pthread_mutex_lock(&x->usb->lock);
    x->finished = true;
    pthread_mutex_unlock(&x->usb->lock);
    return NULL;
}

/* ---------- Public ---------- */

static void export_free(struct vphone_usb_export *x, bool joinable) {
    if (joinable) {
        atomic_store(&x->end, true);
        vphone_usb_int_wakeup_pipe_signal(x->wake_pipe[1]);
        pthread_join(x->thread, NULL);
    }
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) pthread_cond_destroy(&x->pumps[i].wake);
    close_listener(x);
    if (x->wake_pipe[0] >= 0) close(x->wake_pipe[0]);
    if (x->wake_pipe[1] >= 0) close(x->wake_pipe[1]);
    pthread_cond_destroy(&x->idle);
    pthread_mutex_destroy(&x->lock);
    free(x->out);
    free(x);
}

/* Takes the export out of `usb`, unless it is in use and `only_ended` is set. */
static struct vphone_usb_export *take_export(vphone_usb_t *usb, bool only_ended) {
    pthread_mutex_lock(&usb->lock);
    struct vphone_usb_export *x = usb->usb_export;
    if (x && only_ended && !x->finished && !atomic_load(&x->end)) x = NULL;
    if (x) usb->usb_export = NULL;
    pthread_mutex_unlock(&usb->lock);
    return x;
}

static bool open_listener(struct vphone_usb_export *x) {
    struct sockaddr_in address = { .sin_len = sizeof(address), .sin_family = AF_INET };
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t length = sizeof(address);
    x->listen_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (x->listen_fd < 0 ||
        bind(x->listen_fd, (struct sockaddr *)&address, sizeof(address)) != 0 ||
        listen(x->listen_fd, 4) != 0 ||
        getsockname(x->listen_fd, (struct sockaddr *)&address, &length) != 0 ||
        pipe(x->wake_pipe) != 0) {
        return false;
    }
    (void)fcntl(x->listen_fd, F_SETFD, FD_CLOEXEC);
    vphone_usb_int_set_nonblock(x->listen_fd);
    for (int i = 0; i < 2; i++) {
        (void)fcntl(x->wake_pipe[i], F_SETFD, FD_CLOEXEC);
        vphone_usb_int_set_nonblock(x->wake_pipe[i]);
    }
    x->status.port = ntohs(address.sin_port);
    return true;
}

bool vphone_usb_export_start(vphone_usb_t *usb, char *err_buf, size_t err_cap) {
    if (err_buf && err_cap > 0) err_buf[0] = '\0';
    if (!usb) {
        if (err_buf) snprintf(err_buf, err_cap, "the machine has no USB controller");
        return false;
    }
    pthread_mutex_lock(&usb->export_lock);
    struct vphone_usb_export *old = take_export(usb, true);
    if (old) export_free(old, true);

    pthread_mutex_lock(&usb->lock);
    bool running = usb->usb_export != NULL;
    bool present = vphone_usb_int_is_usbmux_device_locked(usb);
    pthread_mutex_unlock(&usb->lock);
    if (running) {
        pthread_mutex_unlock(&usb->export_lock);
        return true;
    }
    if (!present) {
        pthread_mutex_unlock(&usb->export_lock);
        if (err_buf) snprintf(err_buf, err_cap, "the guest's USB device is not ready");
        return false;
    }

    struct vphone_usb_export *x = calloc(1, sizeof(*x));
    if (!x) {
        pthread_mutex_unlock(&usb->export_lock);
        if (err_buf) snprintf(err_buf, err_cap, "out of memory");
        return false;
    }
    x->usb = usb;
    x->listen_fd = x->wake_pipe[0] = x->wake_pipe[1] = -1;
    pthread_mutex_init(&x->lock, NULL);
    pthread_cond_init(&x->idle, NULL);
    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) pthread_cond_init(&x->pumps[i].wake, NULL);
    errno = 0;
    bool ok = open_listener(x);
    uint16_t port = x->status.port;
    if (ok) {
        x->status.listening = true;
        pthread_mutex_lock(&usb->lock);
        usb->usb_export = x;
        pthread_mutex_unlock(&usb->lock);
        ok = pthread_create(&x->thread, NULL, export_main, x) == 0;
        if (!ok) (void)take_export(usb, false);
    }
    if (ok) {
        fprintf(stderr, "[USB/IP] listening on 127.0.0.1:%u for %d seconds\n", (unsigned)port, EXPORT_LISTEN_MS / 1000);
    } else {
        if (err_buf) snprintf(err_buf, err_cap, "cannot listen on 127.0.0.1: %s", strerror(errno ? errno : EAGAIN));
        export_free(x, false);
    }
    pthread_mutex_unlock(&usb->export_lock);
    return ok;
}

void vphone_usb_export_stop(vphone_usb_t *usb) {
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    vphone_usb_int_export_device_gone_locked(usb);
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_int_export_destroy(vphone_usb_t *usb) {
    pthread_mutex_lock(&usb->export_lock);
    struct vphone_usb_export *x = take_export(usb, false);
    if (x) export_free(x, true);
    pthread_mutex_unlock(&usb->export_lock);
}

void vphone_usb_export_status(vphone_usb_t *usb, vphone_usb_export_status_t *out) {
    memset(out, 0, sizeof(*out));
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    if (usb->usb_export) *out = usb->usb_export->status;
    out->ready = usb->exported || vphone_usb_int_is_usbmux_device_locked(usb);
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_set_guest_paused(vphone_usb_t *usb, bool paused) {
    if (!usb) return;
    pthread_mutex_lock(&usb->lock);
    usb->guest_paused = paused;
    if (!paused) usb->guest_resumed_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (usb->usb_export) vphone_usb_int_wakeup_pipe_signal(usb->usb_export->wake_pipe[1]);
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_int_export_device_gone_locked(vphone_usb_t *usb) {
    struct vphone_usb_export *x = usb->usb_export;
    if (!x) return;
    atomic_store(&x->end, true);
    vphone_usb_int_wakeup_pipe_signal(x->wake_pipe[1]);
}

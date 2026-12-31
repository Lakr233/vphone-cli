#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"
#include "vphone_hv_unix.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

/* ---------- Utility Helpers ---------- */

void vphone_usb_int_set_nosigpipe(int fd) {
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
}

void vphone_usb_int_set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) (void)fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

void vphone_usb_int_wakeup_pipe_signal(int wfd) {
    if (wfd >= 0) {
        uint8_t b = 1;
        ssize_t r = write(wfd, &b, 1);
        (void)r;
    }
}

void vphone_usb_int_wakeup_pipe_drain(int rfd) {
    if (rfd < 0) return;
    uint8_t tmp[32];
    while (read(rfd, tmp, sizeof(tmp)) > 0) {
    }
}

static int bind_unix_socket(const char *path) {
    if (!path || path[0] == '\0') return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    vphone_usb_int_set_nosigpipe(fd);
    unlink(path);
    if (vphone_hv_unix_bind(fd, path) != 0) {
        close(fd);
        return -1;
    }
    (void)chmod(path, 0777);
    if (listen(fd, 32) != 0) {
        unlink(path);
        close(fd);
        return -1;
    }
    vphone_usb_int_set_nonblock(fd);
    return fd;
}

static int clamp_poll_timeout(uint32_t timeout_ms) {
    return (timeout_ms > (uint32_t)INT_MAX) ? INT_MAX : (int)timeout_ms;
}

bool vphone_usb_int_fd_read_exact(int fd, void *buf, size_t len, uint32_t timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    int tmo = clamp_poll_timeout(timeout_ms);
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, MSG_DONTWAIT);
        if (n > 0) {
            got += (size_t)n;
            continue;
        }
        if (n == 0) return false;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return false;
        struct pollfd pfd = { .fd = fd, .events = POLLIN };
        int pr = poll(&pfd, 1, tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) return false;
    }
    return true;
}

bool vphone_usb_int_fd_write_exact(int fd, const void *buf, size_t len, uint32_t timeout_ms) {
    struct iovec iov = { .iov_base = (void *)buf, .iov_len = len };
    return vphone_usb_int_fd_writev_exact(fd, &iov, 1, timeout_ms);
}

bool vphone_usb_int_fd_writev_exact(int fd, struct iovec *iov, int iovcnt, uint32_t timeout_ms) {
    int idx = 0;
    int tmo = clamp_poll_timeout(timeout_ms);
    while (idx < iovcnt) {
        if (iov[idx].iov_len == 0) {
            idx++;
            continue;
        }
        ssize_t n = writev(fd, iov + idx, iovcnt - idx);
        if (n > 0) {
            size_t adv = (size_t)n;
            while (idx < iovcnt && adv > 0) {
                if (adv >= iov[idx].iov_len) {
                    adv -= iov[idx].iov_len;
                    idx++;
                } else {
                    iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + adv;
                    iov[idx].iov_len -= adv;
                    adv = 0;
                }
            }
            continue;
        }
        if (n == 0) return false;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return false;
        struct pollfd pfd = { .fd = fd, .events = POLLOUT };
        int pr = poll(&pfd, 1, tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) return false;
    }
    return true;
}

usb_pending_evt_t *vphone_usb_int_evt_alloc_locked(vphone_usb_t *usb) {
    usb_pending_evt_t *ev = NULL;
    if (usb->evt_pool_head) {
        ev = usb->evt_pool_head;
        usb->evt_pool_head = ev->next;
        if (usb->evt_pool_count > 0) usb->evt_pool_count--;
        memset(ev, 0, offsetof(usb_pending_evt_t, inline_buf));
        ev->from_pool = true;
        return ev;
    }
    ev = (usb_pending_evt_t *)malloc(sizeof(*ev));
    if (!ev) return NULL;
    memset(ev, 0, offsetof(usb_pending_evt_t, inline_buf));
    ev->from_pool = true;
    return ev;
}

void vphone_usb_int_evt_free_locked(vphone_usb_t *usb, usb_pending_evt_t *ev) {
    if (!ev) return;
    if (ev->payload && ev->payload != ev->inline_buf) {
        free(ev->payload);
    }
    ev->payload = NULL;
    ev->payload_len = 0;
    if (usb && ev->from_pool && usb->evt_pool_count < USB_EVT_POOL_CAP) {
        ev->next = usb->evt_pool_head;
        usb->evt_pool_head = ev;
        usb->evt_pool_count++;
        return;
    }
    free(ev);
}

void vphone_usb_int_evt_free(vphone_usb_t *usb, usb_pending_evt_t *ev) {
    if (!ev) return;
    if (ev->payload && ev->payload != ev->inline_buf) {
        free(ev->payload);
        ev->payload = NULL;
    }
    if (!usb) {
        free(ev);
        return;
    }
    pthread_mutex_lock(&usb->lock);
    vphone_usb_int_evt_free_locked(usb, ev);
    pthread_mutex_unlock(&usb->lock);
}

uint64_t vphone_usb_int_monotonic_deadline_ns(uint32_t timeout_ms) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t delta_ns = (uint64_t)timeout_ms * 1000000ULL;
    return (UINT64_MAX - now_ns < delta_ns) ? UINT64_MAX : (now_ns + delta_ns);
}

int vphone_usb_int_cond_timedwait_until(pthread_cond_t *cv,
                                        pthread_mutex_t *mtx,
                                        uint64_t deadline_ns) {
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    if (now_ns >= deadline_ns) {
        return ETIMEDOUT;
    }
    uint64_t rem_ns = deadline_ns - now_ns;
    const uint64_t max_rel_ns = 3600ULL * 1000000000ULL;
    bool capped = false;
    if (rem_ns > max_rel_ns) {
        rem_ns = max_rel_ns;
        capped = true;
    }
    struct timespec rel;
    rel.tv_sec = (time_t)(rem_ns / 1000000000ULL);
    rel.tv_nsec = (long)(rem_ns % 1000000000ULL);
    int rc = pthread_cond_timedwait_relative_np(cv, mtx, &rel);
    if (capped && rc == ETIMEDOUT) {
        return 0;
    }
    return rc;
}

bool vphone_usb_int_is_boot_mode_pid(uint16_t pid) {
    return pid == USB_PID_WTF || pid == USB_PID_DFU || pid == USB_PID_PORT_DFU ||
           (pid >= USB_PID_RECOVERY_1 && pid <= USB_PID_RECOVERY_4);
}

bool vphone_usb_int_is_usbmux_device_locked(const vphone_usb_t *usb) {
    if (!usb->connected || usb->disabled || usb->exported) return false;
    if (usb->vid != USB_APPLE_VID) return false;
    if (usb->mux_ep_in != 0 && usb->mux_ep_out != 0) return true;
    return (usb->pid != 0 && !vphone_usb_int_is_boot_mode_pid(usb->pid));
}

static void free_pending_events_locked(vphone_usb_t *usb) {
    usb_pending_evt_t *cur = usb->evt_head;
    usb->evt_head = usb->evt_tail = NULL;
    while (cur) {
        usb_pending_evt_t *next = cur->next;
        vphone_usb_int_evt_free_locked(usb, cur);
        cur = next;
    }
}

static void destroy_evt_pool_locked(vphone_usb_t *usb) {
    usb_pending_evt_t *cur = usb->evt_pool_head;
    usb->evt_pool_head = NULL;
    usb->evt_pool_count = 0;
    while (cur) {
        usb_pending_evt_t *next = cur->next;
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

void vphone_usb_int_disconnect_locked(vphone_usb_t *usb) {
    bool prev_connected = usb->connected;
    uint16_t prev_pid = usb->pid;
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
    usb->restore_reset = USB_RESTORE_RESET_NONE;
    free_pending_events_locked(usb);
    abort_all_inflight_locked(usb, VPHONE_USB_STATUS_NO_DEVICE);
    vphone_usb_int_export_device_gone_locked(usb);
    if (was_connected) {
        fprintf(stderr, "[USB] guest disconnected (was_connected=%d, pid=0x%04x)\n",
                prev_connected ? 1 : 0, (unsigned)prev_pid);
        usb->generation++;
        vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
    }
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
    pthread_mutex_init(&usb->vq1_drain_lock, NULL);
    pthread_mutex_init(&usb->mux_tx_lock, NULL);
    pthread_mutex_init(&usb->export_lock, NULL);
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
        vphone_usb_int_set_nonblock(usb->usb_wakeup_pipe[0]);
        vphone_usb_int_set_nonblock(usb->usb_wakeup_pipe[1]);
        if (pthread_create(&usb->usb_thread, NULL, vphone_usb_int_rpc_server_main, usb) != 0) goto fail;
        usb->usb_thread_running = true;
    }

    if (usbmuxd_sock_path && usbmuxd_sock_path[0] != '\0') {
        usb->usbmuxd_sock_path = strdup(usbmuxd_sock_path);
        if (!usb->usbmuxd_sock_path) goto fail;
        usb->usbmuxd_listen_fd = bind_unix_socket(usbmuxd_sock_path);
        if (usb->usbmuxd_listen_fd < 0) goto fail;
        if (pipe(usb->usbmuxd_wakeup_pipe) != 0) goto fail;
        vphone_usb_int_set_nonblock(usb->usbmuxd_wakeup_pipe[0]);
        vphone_usb_int_set_nonblock(usb->usbmuxd_wakeup_pipe[1]);
        if (pthread_create(&usb->usbmuxd_thread, NULL, vphone_usb_int_usbmuxd_server_main, usb) != 0) goto fail;
        usb->usbmuxd_thread_running = true;
        if (pthread_create(&usb->mux_rx_thread, NULL, vphone_usb_int_mux_rx_worker_main, usb) == 0) {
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

    vphone_usb_int_export_destroy(usb);

    vphone_usb_int_wakeup_pipe_signal(usb->usb_wakeup_pipe[1]);
    vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);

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
    for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
        if (usb->usbmux_clients[i].active && usb->usbmux_clients[i].fd >= 0) {
            (void)shutdown(usb->usbmux_clients[i].fd, SHUT_RDWR);
        }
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
    destroy_evt_pool_locked(usb);
    pthread_mutex_unlock(&usb->lock);

    for (uint32_t i = 0; i < USB_MAX_EP_SLOTS; i++) {
        pthread_cond_destroy(&usb->eps[i].done_cv);
    }
    pthread_cond_destroy(&usb->mux_rx_cv);
    pthread_cond_destroy(&usb->rpc_workers_cv);
    pthread_cond_destroy(&usb->reset_cv);
    pthread_mutex_destroy(&usb->export_lock);
    pthread_mutex_destroy(&usb->mux_tx_lock);
    pthread_mutex_destroy(&usb->vq1_drain_lock);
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
    vphone_usb_int_disconnect_locked(usb);
    pthread_mutex_unlock(&usb->lock);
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

void vphone_usb_quiesce(vphone_usb_t *usb) {
    if (!usb) return;
    pthread_mutex_lock(&usb->vq0_drain_lock);
    pthread_mutex_lock(&usb->vq1_drain_lock);
    pthread_mutex_lock(&usb->lock);
}

bool vphone_usb_quiesced_disabled(const vphone_usb_t *usb) {
    return usb && usb->disabled != 0U;
}

void vphone_usb_resume(vphone_usb_t *usb) {
    if (!usb) return;
    pthread_mutex_unlock(&usb->lock);
    pthread_mutex_unlock(&usb->vq1_drain_lock);
    pthread_mutex_unlock(&usb->vq0_drain_lock);
}

#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"
#include "vphone_hv_main_internal.h"
#include "vphone_hv_unix.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

/* ---- VirtIO-vsock Backend ---- */
void vphone_pci_int_vsock_log_flush(const vsock_credit_log_t *logs, uint32_t count) {
    for (uint32_t i = 0U; i < count; i++) {
        const vsock_credit_log_t *l = &logs[i];
        if (l->requesting) {
            fprintf(stderr, "[vsock] requesting credit port=%u:%u tx=%u fwd=%u alloc=%u\n",
                    l->peer_port, l->local_port, l->tx_cnt, l->peer_fwd_cnt, l->peer_buf_alloc);
        } else {
            fprintf(stderr, "[vsock] credit port=%u:%u tx=%u fwd=%u alloc=%u requests=%u piggyback=%u\n",
                    l->peer_port, l->local_port, l->tx_cnt, l->peer_fwd_cnt, l->peer_buf_alloc,
                    l->credit_requests, l->piggyback_updates);
        }
    }
}

bool vphone_pci_int_vsock_close_conn_locked(vsock_conn_t *c, vsock_credit_log_t *log_out) {
    bool logged = false;
    if (c->active && !c->is_loopback && (c->credit_requests || c->tx_cnt >= 512U * 1024U)) {
        if (log_out) {
            *log_out = (vsock_credit_log_t){
                .requesting = false,
                .peer_port = c->peer_port,
                .local_port = c->local_port,
                .tx_cnt = c->tx_cnt,
                .peer_fwd_cnt = c->peer_fwd_cnt,
                .peer_buf_alloc = c->peer_buf_alloc,
                .credit_requests = c->credit_requests,
                .piggyback_updates = c->piggyback_updates,
            };
            logged = true;
        }
    }
    if (c->active && c->fd >= 0) { close(c->fd); c->fd = -1; }
    free(c->out_buf);
    c->out_buf = NULL;
    c->out_len = c->out_off = c->out_cap = 0U;
    c->pending_shut_wr = false;
    c->credit_pending = false;
    c->credit_requested = false;
    c->credit_requests = 0U;
    c->piggyback_updates = 0U;
    c->reply_deadline = 0ULL;
    c->active = false;
    return logged;
}

static void vsock_record_close_log(vsock_conn_t *c, vsock_credit_log_t *logs, uint32_t *nlog, uint32_t max_logs) {
    vsock_credit_log_t entry;
    if (vphone_pci_int_vsock_close_conn_locked(c, &entry) && logs && nlog && *nlog < max_logs)
        logs[(*nlog)++] = entry;
}

static bool vsock_enqueue_out_locked(vsock_conn_t *c, const uint8_t *data, uint32_t len) {
    if (!len) return true;
    uint32_t pending = c->out_len - c->out_off;
    if (pending == 0U) {
        c->out_off = c->out_len = 0U;
    } else if (c->out_off > 0U && c->out_len + len > c->out_cap) {
        memmove(c->out_buf, c->out_buf + c->out_off, pending);
        c->out_off = 0U;
        c->out_len = pending;
    }
    if (pending + len > VSOCK_OUT_MAX_CAP) return false;
    if (c->out_len + len > c->out_cap) {
        uint32_t ncap = c->out_cap ? c->out_cap * 2U : 16384U;
        while (ncap < c->out_len + len) {
            if (ncap >= VSOCK_OUT_MAX_CAP) { ncap = VSOCK_OUT_MAX_CAP; break; }
            ncap *= 2U;
        }
        if (ncap < c->out_len + len) return false;
        uint8_t *nb = realloc(c->out_buf, ncap);
        if (!nb) return false;
        c->out_buf = nb;
        c->out_cap = ncap;
    }
    memcpy(c->out_buf + c->out_len, data, len);
    c->out_len += len;
    return true;
}

static inline uint32_t vsock_fwd_cnt_locked(const vsock_conn_t *c) {
    return (uint32_t)(c->rx_cnt - (c->out_len - c->out_off));
}

static uint32_t vsock_peer_space(const vsock_conn_t *c) {
    /* Byte counters wrap independently. A shrunken window must not underflow. */
    uint32_t inflight = (uint32_t)(c->tx_cnt - c->peer_fwd_cnt);
    return inflight < c->peer_buf_alloc ? c->peer_buf_alloc - inflight : 0U;
}

static bool vsock_flush_out_locked(vsock_conn_t *c) {
    while (c->fd >= 0 && c->out_off < c->out_len) {
        ssize_t w = write(c->fd, c->out_buf + c->out_off, c->out_len - c->out_off);
        if (w > 0) {
            c->out_off += (uint32_t)w;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            return true;
        } else {
            return false;
        }
    }
    if (c->out_off >= c->out_len) {
        c->out_off = c->out_len = 0U;
        if (c->pending_shut_wr && c->fd >= 0) {
            c->pending_shut_wr = false;
            shutdown(c->fd, SHUT_WR);
        }
    }
    return true;
}

static bool vsock_send_reply_locked(vphone_pci_dev_t *dev, uint64_t sc, uint64_t dc, uint32_t sp,
                                    uint32_t dp, uint16_t op, uint32_t flags, uint32_t fwd,
                                    const void *payload, uint32_t len, pending_irq_t *irqs, uint32_t *nirq,
                                    uint32_t max_irqs) {
    virtq_t *rxq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain;
    if (!vphone_pci_int_vq_pop(dev->bus, rxq, &head, &chain)) return false;
    struct virtio_vsock_hdr rhdr = { sc, dc, sp, dp, len, VSOCK_STREAM, op, flags, VSOCK_BUF_ALLOC, fwd };
    uint32_t total = (uint32_t)sizeof(rhdr) + len;
    if (chain.w_bytes < total) {
        total = 0U;
    } else {
        vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
        if (len > 0 && payload)
            vphone_pci_int_iov_copy(chain.w, chain.nw, (uint32_t)sizeof(rhdr), (void *)(uintptr_t)payload, len, true);
    }
    bool notify = false;
    if (!vphone_pci_int_vq_push(dev->bus, rxq, head, total, &notify)) return false;
    if (notify && *nirq < max_irqs) {
        pending_irq_t irq = {0}; vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
    return total != 0U;
}

// Credit is cumulative. Keep one outstanding update per connection and recompute
// it on the next RX kick, even when the host socket has already drained.
static void vsock_credit_locked(vphone_pci_dev_t *dev, vsock_conn_t *c, pending_irq_t *irqs,
                                uint32_t *nirq, uint32_t max_irqs) {
    if (dev->u.vsock.stop) return;
    uint32_t fwd = vsock_fwd_cnt_locked(c);
    c->credit_pending = !vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                                  VSOCK_OP_CRED_UPD, 0U, fwd, NULL, 0U, irqs, nirq, max_irqs);
    if (!c->credit_pending) c->last_cred_rx = fwd;
}

void vphone_pci_int_vsock_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.vsock.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.vsock.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static uint64_t vsock_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)ts.tv_nsec / 1000000ULL;
}

static void *vsock_worker_main(void *arg) {
    const bool track_requests = vphone_hv_qos_tracks_vphoned();
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_pci_dev_t *dev = arg;
    const size_t rxbuf_sz = 65536U;
    uint8_t *buf = malloc(rxbuf_sz);
    if (!buf) return NULL;
    /* Restore binds the listener before loading the virtqueues. Keep the
     * first vphoned connection in the kernel backlog until PCI workers
     * resume. Bound this delay even for a snapshot with no vsock driver. */
    uint64_t defer_until = vphone_hv_g_snap_restoring ? vsock_now_ms() + 1400ULL : 0;
    if (track_requests) vphone_hv_qos_register_preview(dev->u.vsock.wakeup_pipe[1]);
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        struct pollfd pfds[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        int conn_idx[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        nfds_t nfds = 0;
        pending_irq_t ready_irqs[VSOCK_MAX_CONNS]; uint32_t ready_nirq = 0;
        vsock_credit_log_t ready_logs[VSOCK_MAX_CONNS]; uint32_t ready_nlog = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.vsock.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.wakeup_pipe[0], .events = POLLIN }; conn_idx[nfds++] = -1;
        bool rx_ready = (dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable &&
                        vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0]);
        uint64_t now_ms = vsock_now_ms();
        /* Time out stale connecting handshakes so host clients never block for 120s on a dropped early REQ. */
        int poll_timeout = -1;
        uint64_t reply_deadline = 0;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (rx_ready && c->active && c->credit_pending) {
                uint16_t before = dev->vqs[0].last_avail_idx;
                vsock_credit_locked(dev, c, ready_irqs, &ready_nirq, VSOCK_MAX_CONNS);
                rx_ready = vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0]);
                // A short chain can be followed by a usable one on the same kick.
                if (c->credit_pending && rx_ready && before != dev->vqs[0].last_avail_idx) poll_timeout = 0;
            }
            if (c->active && c->connecting && !c->is_loopback && c->connect_ms > 0ULL) {
                uint64_t deadline_ms = c->connect_ms + 2000ULL;
                if (now_ms >= deadline_ms) {
                    if (rx_ready && ready_nirq < VSOCK_MAX_CONNS) {
                        vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                                VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U,
                                                ready_irqs, &ready_nirq, VSOCK_MAX_CONNS);
                        rx_ready = vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0]);
                    }
                    vsock_record_close_log(c, ready_logs, &ready_nlog, VSOCK_MAX_CONNS);
                } else {
                    uint64_t rem = deadline_ms - now_ms;
                    int rem_ms = (rem > (uint64_t)INT_MAX) ? INT_MAX : (int)rem;
                    if (rem_ms < 1) rem_ms = 1;
                    if (poll_timeout < 0 || rem_ms < poll_timeout) poll_timeout = rem_ms;
                }
            }
        }
        /* Poll listeners when guest RX is ready OR before guest DRIVER_OK (so pre-boot connections fail fast instead of hanging in backlog).
         * When guest is running with a momentarily full RX VQ, skip polling listeners rather than stalling all active connections in usleep(). */
        bool guest_up = (dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable;
        if (guest_up || now_ms >= defer_until) defer_until = 0;
        if (!guest_up || rx_ready) {
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].listen_fd >= 0) {
                    if (defer_until && dev->u.vsock.listeners[li].guest_port == 1339U) {
                        int remain = (int)(defer_until - now_ms);
                        if (poll_timeout < 0 || remain < poll_timeout) poll_timeout = remain;
                        continue;
                    }
                    pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.listeners[li].listen_fd, .events = POLLIN };
                    conn_idx[nfds++] = -2 - li;
                }
            }
        }
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (!c->active || c->is_loopback || c->fd < 0) continue;
            if (c->reply_deadline > reply_deadline) reply_deadline = c->reply_deadline;
            if (c->connecting) continue;
            short ev = 0;
            /* With pending host bytes, ask once for credit before parking. */
            if (rx_ready && !c->credit_requested) ev |= POLLIN;
            if (c->out_len > c->out_off) ev |= POLLOUT;
            if (ev) {
                pfds[nfds] = (struct pollfd){ .fd = c->fd, .events = ev };
                conn_idx[nfds++] = i;
            }
        }
        pthread_mutex_unlock(&dev->lock);
        if (ready_nlog > 0U) vphone_pci_int_vsock_log_flush(ready_logs, ready_nlog);
        if (ready_nirq > 0U) vphone_pci_int_dispatch_irqs(dev->bus, ready_irqs, ready_nirq);
        if (track_requests) poll_timeout = vphone_hv_qos_poll_timeout(poll_timeout, reply_deadline, false);
        if (poll(pfds, nfds, poll_timeout) <= 0) continue;
        if (pfds[0].revents & POLLIN) { uint8_t d[32]; while (read(dev->u.vsock.wakeup_pipe[0], d, sizeof(d)) > 0) {} }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) continue;
        pending_irq_t irqs[VSOCK_MAX_CONNS * 2]; uint32_t nirq = 0;
        const uint32_t max_irqs = VSOCK_MAX_CONNS * 2;
        vsock_credit_log_t logs[VSOCK_MAX_CONNS * 2]; uint32_t nlog = 0;
        const uint32_t max_logs = VSOCK_MAX_CONNS * 2;
        pthread_mutex_lock(&dev->lock);
        for (nfds_t p = 1; p < nfds; p++) {
            if (!(pfds[p].revents & (POLLIN | POLLOUT | POLLHUP | POLLERR))) continue;
            if (conn_idx[p] <= -2) {
                int li = -(conn_idx[p] + 2);
                if (li < 0 || li >= VSOCK_MAX_LISTENERS) continue;
                vsock_listener_t *ls = &dev->u.vsock.listeners[li];
                if (!ls->active || ls->listen_fd < 0) continue;
                /* Another completion may have consumed the last RX buffer
                 * since poll. Leave clients queued until the next RX kick. */
                if ((dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable &&
                    !vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) continue;
                int cfd = accept(ls->listen_fd, NULL, NULL);
                if (cfd >= 0) {
                    uint32_t gport = ls->guest_port;
                    int fl = fcntl(cfd, F_GETFL, 0); if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                    int nosig = 1; setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
                    vsock_conn_t *nc = NULL;
                    bool guest_ready = !dev->u.vsock.stop && (dev->device_status & 0x04U) &&
                                       dev->vqs[0].enable && dev->vqs[1].enable &&
                                       vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0]);
                    if (guest_ready) {
                        for (int i = 0; i < VSOCK_MAX_CONNS; i++)
                            if (!dev->u.vsock.conns[i].active) { nc = &dev->u.vsock.conns[i]; break; }
                    }
                    if (nc) {
                        uint64_t deadline = 0ULL;
                        if (track_requests) {
                            deadline = vphone_hv_qos_note_request(gport);
                            if (deadline) {
                                uint64_t cap = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 2000000000ULL;
                                if (deadline > cap) deadline = cap;
                            }
                        }
                        uint32_t hport = 40000U + (dev->u.vsock.next_host_port++ & 0x3fffU);
                        *nc = (vsock_conn_t){ .active = true, .connecting = true, .fd = cfd,
                                              .local_cid = dev->u.vsock.cfg.guest_cid, .peer_cid = 2ULL,
                                              .connect_ms = vsock_now_ms(), .reply_deadline = deadline,
                                              .local_port = gport, .peer_port = hport };
                        vsock_send_reply_locked(dev, 2ULL, nc->local_cid, hport, nc->local_port,
                                                VSOCK_OP_REQ, 0U, 0U, NULL, 0U, irqs, &nirq, max_irqs);
                    } else close(cfd);
                }
                continue;
            }
            vsock_conn_t *c = &dev->u.vsock.conns[conn_idx[p]];
            if (!c->active || c->connecting || c->fd < 0) continue;
            if ((pfds[p].revents & POLLOUT) && c->out_len > c->out_off) {
                if (!vsock_flush_out_locked(c)) {
                    vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                            VSOCK_OP_RST, 0U, vsock_fwd_cnt_locked(c), NULL, 0U, irqs, &nirq, max_irqs);
                    vsock_record_close_log(c, logs, &nlog, max_logs);
                    continue;
                }
                uint32_t fwd = vsock_fwd_cnt_locked(c);
                if ((uint32_t)(fwd - c->last_cred_rx) >= 32768U ||
                    (c->out_len == c->out_off && fwd != c->last_cred_rx)) {
                    vsock_credit_locked(dev, c, irqs, &nirq, max_irqs);
                }
            }
            if (pfds[p].revents & (POLLIN | POLLHUP | POLLERR)) {
                virtq_t *rxq = &dev->vqs[0];
                for (int burst = 0; burst < 8 && vphone_pci_int_vq_has_avail(dev->bus, rxq); burst++) {
                    uint32_t space = vsock_peer_space(c);
                    if (!space) {
                        /* Only request credit on burst 0 where poll() confirmed pending host data. */
                        if (burst == 0 && !c->credit_requested &&
                            vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                                    VSOCK_OP_CRED_REQ, 0U, vsock_fwd_cnt_locked(c), NULL, 0U,
                                                    irqs, &nirq, max_irqs)) {
                            c->credit_requested = true;
                            if (++c->credit_requests == 1U && nlog < max_logs) {
                                logs[nlog++] = (vsock_credit_log_t){
                                    .requesting = true,
                                    .peer_port = c->peer_port,
                                    .local_port = c->local_port,
                                    .tx_cnt = c->tx_cnt,
                                    .peer_fwd_cnt = c->peer_fwd_cnt,
                                    .peer_buf_alloc = c->peer_buf_alloc,
                                };
                            }
                        }
                        break;
                    }
                    size_t credit = space < rxbuf_sz ? space : rxbuf_sz;
                    uint16_t saved_avail = rxq->last_avail_idx;
                    uint16_t head = 0;
                    vq_chain_t chain;
                    if (!vphone_pci_int_vq_pop(dev->bus, rxq, &head, &chain)) break;
                    if (chain.w_bytes <= sizeof(struct virtio_vsock_hdr)) {
                        vphone_pci_int_vq_push(dev->bus, rxq, head, 0U, NULL);
                        break;
                    }
                    size_t max_payload = chain.w_bytes - sizeof(struct virtio_vsock_hdr);
                    size_t want = (credit < max_payload) ? credit : max_payload;
                    ssize_t n = read(c->fd, buf, want);
                    if (n > 0) {
                        if (track_requests) c->reply_deadline = vphone_hv_qos_note_request(c->local_port);
                        c->tx_cnt += (uint32_t)n;
                        struct virtio_vsock_hdr rhdr = {
                            c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                            (uint32_t)n, VSOCK_STREAM, VSOCK_OP_RW, 0U, VSOCK_BUF_ALLOC, vsock_fwd_cnt_locked(c)
                        };
                        uint32_t total = (uint32_t)sizeof(rhdr) + (uint32_t)n;
                        vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
                        vphone_pci_int_iov_copy(chain.w, chain.nw, (uint32_t)sizeof(rhdr), buf, (uint32_t)n, true);
                        bool notify = false;
                        vphone_pci_int_vq_push(dev->bus, rxq, head, total, &notify);
                        if (notify && nirq < max_irqs) {
                            pending_irq_t irq = {0};
                            vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
                            if (irq.fire) irqs[nirq++] = irq;
                        }
                        if ((size_t)n < want) break;
                    } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                        struct virtio_vsock_hdr rhdr = {
                            c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                            0U, VSOCK_STREAM, (uint16_t)((n == 0) ? VSOCK_OP_SHUT : VSOCK_OP_RST),
                            (n == 0) ? 3U : 0U, VSOCK_BUF_ALLOC, vsock_fwd_cnt_locked(c)
                        };
                        vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
                        bool notify = false;
                        vphone_pci_int_vq_push(dev->bus, rxq, head, (uint32_t)sizeof(rhdr), &notify);
                        if (notify && nirq < max_irqs) {
                            pending_irq_t irq = {0};
                            vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
                            if (irq.fire) irqs[nirq++] = irq;
                        }
                        vsock_record_close_log(c, logs, &nlog, max_logs);
                        break;
                    } else {
                        rxq->last_avail_idx = saved_avail;
                        break;
                    }
                }
            }
        }
        pthread_mutex_unlock(&dev->lock);
        if (nlog > 0U) vphone_pci_int_vsock_log_flush(logs, nlog);
        vphone_pci_int_dispatch_irqs(dev->bus, irqs, nirq);
    }
    if (track_requests) (void)vphone_hv_qos_poll_timeout(-1, 0, true);
    free(buf);
    return NULL;
}

void vphone_pci_int_vsock_handle_tx_locked(
    vphone_pci_dev_t *dev,
    pending_irq_t *irqs,
    uint32_t *nirq,
    uint32_t max_irqs,
    vsock_credit_log_t *logs,
    uint32_t *nlog,
    uint32_t max_logs
) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify_tx = false;
    while (vphone_pci_int_vq_pop(dev->bus, txq, &head, &chain)) {
        if (chain.r_bytes < sizeof(struct virtio_vsock_hdr)) {
            vphone_pci_int_vq_push(dev->bus, txq, head, 0U, &notify_tx);
            continue;
        }
        struct virtio_vsock_hdr hdr;
        vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
        uint32_t pavail = chain.r_bytes - (uint32_t)sizeof(hdr), plen = hdr.len < pavail ? hdr.len : pavail;
        vsock_conn_t *c = NULL;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *it = &dev->u.vsock.conns[i];
            if (it->active && it->local_port == hdr.src_port && it->peer_port == hdr.dst_port) { c = it; break; }
        }
        /* A busy guest can return all its credit on ordinary data packets
         * without ever sending a standalone CREDIT_UPDATE. */
        if (c && !c->is_loopback && (hdr.op == VSOCK_OP_RESP || hdr.op == VSOCK_OP_RW ||
                                     hdr.op == VSOCK_OP_CRED_UPD || hdr.op == VSOCK_OP_CRED_REQ ||
                                     hdr.op == VSOCK_OP_SHUT)) {
            if ((hdr.op == VSOCK_OP_RW || hdr.op == VSOCK_OP_SHUT) && c->peer_fwd_cnt != hdr.fwd_cnt)
                ++c->piggyback_updates;
            c->peer_buf_alloc = hdr.buf_alloc;
            c->peer_fwd_cnt = hdr.fwd_cnt;
            if (c->credit_requested && vsock_peer_space(c)) {
                c->credit_requested = false;
                vphone_pci_int_vsock_wakeup_worker(dev);
            }
        }
        if (hdr.op == VSOCK_OP_REQ) {
            if (c) {
                if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
                vsock_record_close_log(c, logs, nlog, max_logs);
            }
            for (int i = 0; i < VSOCK_MAX_CONNS && !c; i++)
                if (!dev->u.vsock.conns[i].active) c = &dev->u.vsock.conns[i];
            bool ok = false;
            if (c && hdr.dst_cid == hdr.src_cid) {
                *c = (vsock_conn_t){ .active = true, .fd = -1, .is_loopback = true,
                                     .local_cid = hdr.src_cid, .peer_cid = hdr.dst_cid,
                                     .local_port = hdr.src_port, .peer_port = hdr.dst_port,
                                     .peer_buf_alloc = hdr.buf_alloc, .peer_fwd_cnt = hdr.fwd_cnt };
                ok = true;
            }
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    ok ? VSOCK_OP_RESP : VSOCK_OP_RST, 0U, 0U, NULL, 0U, irqs, nirq, max_irqs);
        } else if (hdr.op == VSOCK_OP_RESP && c) {
            c->connecting = false;
            vphone_pci_int_vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RW && c && plen > 0) {
            /* First response byte ends the wait. Credit-only packets do not. */
            c->reply_deadline = 0;
            if (plen > (1U << 20)) plen = (1U << 20);
            uint8_t sbuf[4096], *tmp = (plen <= sizeof(sbuf)) ? sbuf : malloc(plen);
            if (tmp) {
                vphone_pci_int_iov_copy(chain.r, chain.nr, (uint32_t)sizeof(hdr), tmp, plen, false);
                if (c->is_loopback) {
                    c->rx_cnt += plen;
                    vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                            VSOCK_OP_RW, 0U, c->rx_cnt, tmp, plen, irqs, nirq, max_irqs);
                } else if (c->fd >= 0) {
                    uint32_t written = 0U;
                    bool fatal = false;
                    if (c->out_len == c->out_off) {
                        while (written < plen) {
                            ssize_t w = write(c->fd, tmp + written, plen - written);
                            if (w > 0) { written += (uint32_t)w; continue; }
                            if (w < 0 && errno == EINTR) continue;
                            if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
                            fatal = true;
                            break;
                        }
                    }
                    c->rx_cnt += written;
                    if (!fatal && written < plen) {
                        if (!vsock_enqueue_out_locked(c, tmp + written, plen - written)) {
                            fatal = true;
                        } else {
                            c->rx_cnt += plen - written;
                            vphone_pci_int_vsock_wakeup_worker(dev);
                        }
                    }
                    if (fatal) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_RST, 0U, vsock_fwd_cnt_locked(c), NULL, 0U, irqs, nirq, max_irqs);
                        vphone_pci_int_vsock_wakeup_worker(dev);
                        vsock_record_close_log(c, logs, nlog, max_logs);
                    } else {
                        uint32_t fwd = vsock_fwd_cnt_locked(c);
                        if ((uint32_t)(fwd - c->last_cred_rx) >= 32768U) {
                            vsock_credit_locked(dev, c, irqs, nirq, max_irqs);
                            if (c->credit_pending) vphone_pci_int_vsock_wakeup_worker(dev);
                        }
                    }
                }
                if (tmp != sbuf) free(tmp);
            }
        } else if (hdr.op == VSOCK_OP_CRED_UPD && c) {
            vphone_pci_int_vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_CRED_REQ && c) {
            vsock_credit_locked(dev, c, irqs, nirq, max_irqs);
            if (c->credit_pending) vphone_pci_int_vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_SHUT && c) {
            c->shutdown_flags |= hdr.flags;
            if (c->fd >= 0 && (hdr.flags & 2U)) {
                if (c->out_len > c->out_off) { c->pending_shut_wr = true; vphone_pci_int_vsock_wakeup_worker(dev); }
                else shutdown(c->fd, SHUT_WR);
            }
            if ((c->shutdown_flags & 3U) == 3U && c->out_len == c->out_off) {
                vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                        VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U, irqs, nirq, max_irqs);
                if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
                vsock_record_close_log(c, logs, nlog, max_logs);
            }
        } else if (hdr.op == VSOCK_OP_RST && c) {
            if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
            vsock_record_close_log(c, logs, nlog, max_logs);
        }
        if (txq->enable) vphone_pci_int_vq_push(dev->bus, txq, head, 0U, &notify_tx);
    }
    if (notify_tx && *nirq < max_irqs) {
        pending_irq_t irq = {0}; vphone_pci_int_dev_prepare_irq_locked(dev, txq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

static int vsock_bind_unix(const char *unix_sock) {
    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return -1;
    unlink(unix_sock);
    if (vphone_hv_unix_bind(lfd, unix_sock) == 0 && listen(lfd, 32) == 0) {
        int fl = fcntl(lfd, F_GETFL, 0);
        if (fl >= 0) fcntl(lfd, F_SETFL, fl | O_NONBLOCK);
        return lfd;
    }
    close(lfd);
    return -1;
}

int vphone_pci_attach_vsock(vphone_pci_bus_t *bus, uint64_t guest_cid, const char *unix_sock) {
    if (!bus || guest_cid < 3ULL) return -1;
    vphone_pci_int_dev_init_common(bus, 2U, DEV_KIND_VSOCK, VIRTIO_DEV_VSOCK, VIRTIO_SUB_VSOCK, VIRTIO_CLASS_VSOCK,
                                   0x50020000U, 0x50030000U, VPHONE_GICM_SPI_BASE + 1U, 3U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[2];
    dev->u.vsock.cfg.guest_cid = guest_cid;
    dev->dev_cfg = &dev->u.vsock.cfg; dev->dev_cfg_len = sizeof(dev->u.vsock.cfg);
    dev->u.vsock.wakeup_pipe[0] = dev->u.vsock.wakeup_pipe[1] = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) dev->u.vsock.listeners[li].listen_fd = -1;
    if (unix_sock) {
        char *dup_path = strdup(unix_sock);
        if (!dup_path) goto fail;
        int lfd = vsock_bind_unix(unix_sock);
        if (lfd < 0) {
            fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s: %s\n", unix_sock, strerror(errno));
            free(dup_path);
            goto fail;
        }
        dev->u.vsock.listeners[0].active = true;
        dev->u.vsock.listeners[0].guest_port = 1339U;
        dev->u.vsock.listeners[0].unix_sock_path = dup_path;
        dev->u.vsock.listeners[0].listen_fd = lfd;
    }
    if (pipe(dev->u.vsock.wakeup_pipe) < 0) goto fail;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev->u.vsock.wakeup_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(dev->u.vsock.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
    }
    if (pthread_create(&dev->u.vsock.thread, NULL, vsock_worker_main, dev) != 0) goto fail;
    dev->u.vsock.thread_running = true;
    return 0;
fail:
    if (dev->u.vsock.listeners[0].listen_fd >= 0) close(dev->u.vsock.listeners[0].listen_fd);
    if (dev->u.vsock.listeners[0].unix_sock_path) {
        unlink(dev->u.vsock.listeners[0].unix_sock_path);
        free(dev->u.vsock.listeners[0].unix_sock_path);
        dev->u.vsock.listeners[0].unix_sock_path = NULL;
    }
    if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
    if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock) {
    if (!bus || guest_port == 0U || !unix_sock) return -1;
    vphone_pci_dev_t *dev = &bus->slots[2];
    if (!dev->attached || dev->kind != DEV_KIND_VSOCK) return -1;
    char *dup_path = strdup(unix_sock);
    if (!dup_path) return -1;
    int lfd = vsock_bind_unix(unix_sock);
    if (lfd < 0) {
        fprintf(
            stderr, "[PCI] vsock failed to bind Unix socket %s (port %u): %s\n",
            unix_sock, guest_port, strerror(errno)
        );
        free(dup_path);
        return -1;
    }

    pthread_mutex_lock(&dev->lock);
    int slot = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
        if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].guest_port == guest_port) {
            slot = li;
            break;
        }
        if (!dev->u.vsock.listeners[li].active && slot < 0) slot = li;
    }
    if (slot < 0) {
        pthread_mutex_unlock(&dev->lock);
        close(lfd); unlink(dup_path); free(dup_path);
        return -1;
    }
    vsock_listener_t *ls = &dev->u.vsock.listeners[slot];
    if (ls->listen_fd >= 0) close(ls->listen_fd);
    if (ls->unix_sock_path) {
        if (strcmp(ls->unix_sock_path, dup_path) != 0) unlink(ls->unix_sock_path);
        free(ls->unix_sock_path);
    }
    ls->active = true;
    ls->guest_port = guest_port;
    ls->listen_fd = lfd;
    ls->unix_sock_path = dup_path;
    vphone_pci_int_vsock_wakeup_worker(dev);
    pthread_mutex_unlock(&dev->lock);
    return 0;
}


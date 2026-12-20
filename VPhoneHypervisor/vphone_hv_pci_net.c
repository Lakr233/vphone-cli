#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"
#include "vphone_hv_unix.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

/* ---- VirtIO-vsock Backend ---- */
void vphone_pci_int_vsock_close_conn_locked(vsock_conn_t *c) {
    if (c->active && c->fd >= 0) { close(c->fd); c->fd = -1; }
    free(c->out_buf);
    c->out_buf = NULL;
    c->out_len = c->out_off = c->out_cap = 0U;
    c->pending_shut_wr = false;
    c->active = false;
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

static void vsock_send_reply_locked(vphone_pci_dev_t *dev, uint64_t sc, uint64_t dc, uint32_t sp,
                                    uint32_t dp, uint16_t op, uint32_t flags, uint32_t fwd,
                                    const void *payload, uint32_t len, pending_irq_t *irqs, uint32_t *nirq,
                                    uint32_t max_irqs) {
    virtq_t *rxq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain;
    if (!vphone_pci_int_vq_pop(dev->bus, rxq, &head, &chain)) return;
    struct virtio_vsock_hdr rhdr = { sc, dc, sp, dp, len, VSOCK_STREAM, op, flags, VSOCK_BUF_ALLOC, fwd };
    uint32_t total = (uint32_t)sizeof(rhdr) + len;
    if (chain.w_bytes < total) { vphone_pci_int_vq_push(dev->bus, rxq, head, 0U, NULL); return; }
    vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
    if (len > 0 && payload) vphone_pci_int_iov_copy(chain.w, chain.nw, (uint32_t)sizeof(rhdr), (void *)(uintptr_t)payload, len, true);
    bool notify = false;
    vphone_pci_int_vq_push(dev->bus, rxq, head, total, &notify);
    if (notify && *nirq < max_irqs) {
        pending_irq_t irq = {0}; vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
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
    vphone_pci_dev_t *dev = arg;
    const size_t rxbuf_sz = 65536U;
    uint8_t *buf = malloc(rxbuf_sz);
    if (!buf) return NULL;
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        struct pollfd pfds[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        int conn_idx[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        nfds_t nfds = 0;
        pending_irq_t timeout_irqs[VSOCK_MAX_CONNS]; uint32_t timeout_nirq = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.vsock.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.wakeup_pipe[0], .events = POLLIN }; conn_idx[nfds++] = -1;
        bool rx_ready = (dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable &&
                        vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0]);
        uint64_t now_ms = vsock_now_ms();
        /* Time out stale connecting handshakes so host clients never block for 120s on a dropped early REQ. */
        int poll_timeout = -1;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (c->active && c->connecting && !c->is_loopback && c->connect_ms > 0ULL) {
                uint64_t deadline_ms = c->connect_ms + 2000ULL;
                if (now_ms >= deadline_ms) {
                    if (rx_ready && timeout_nirq < VSOCK_MAX_CONNS) {
                        vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                                VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U,
                                                timeout_irqs, &timeout_nirq, VSOCK_MAX_CONNS);
                    }
                    vphone_pci_int_vsock_close_conn_locked(c);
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
        if (!guest_up || rx_ready) {
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].listen_fd >= 0) {
                    pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.listeners[li].listen_fd, .events = POLLIN };
                    conn_idx[nfds++] = -2 - li;
                }
            }
        }
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *c = &dev->u.vsock.conns[i];
            if (!c->active || c->is_loopback || c->connecting || c->fd < 0) continue;
            short ev = 0;
            if (rx_ready) {
                bool has_credit = (c->peer_buf_alloc == 0U) ||
                                  ((uint32_t)(c->tx_cnt - c->peer_fwd_cnt) < c->peer_buf_alloc);
                if (has_credit) ev |= POLLIN;
            }
            if (c->out_len > c->out_off) ev |= POLLOUT;
            if (ev) {
                pfds[nfds] = (struct pollfd){ .fd = c->fd, .events = ev };
                conn_idx[nfds++] = i;
            }
        }
        pthread_mutex_unlock(&dev->lock);
        if (timeout_nirq > 0U) vphone_pci_int_dispatch_irqs(dev->bus, timeout_irqs, timeout_nirq);
        if (poll(pfds, nfds, poll_timeout) <= 0) continue;
        if (pfds[0].revents & POLLIN) { uint8_t d[32]; while (read(dev->u.vsock.wakeup_pipe[0], d, sizeof(d)) > 0) {} }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) continue;
        pending_irq_t irqs[VSOCK_MAX_CONNS * 2]; uint32_t nirq = 0;
        const uint32_t max_irqs = VSOCK_MAX_CONNS * 2;
        pthread_mutex_lock(&dev->lock);
        for (nfds_t p = 1; p < nfds; p++) {
            if (!(pfds[p].revents & (POLLIN | POLLOUT | POLLHUP | POLLERR))) continue;
            if (conn_idx[p] <= -2) {
                int li = -(conn_idx[p] + 2);
                if (li < 0 || li >= VSOCK_MAX_LISTENERS) continue;
                vsock_listener_t *ls = &dev->u.vsock.listeners[li];
                if (!ls->active || ls->listen_fd < 0) continue;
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
                        for (int i = 0; i < VSOCK_MAX_CONNS; i++) if (!dev->u.vsock.conns[i].active) { nc = &dev->u.vsock.conns[i]; break; }
                    }
                    if (nc) {
                        uint32_t hport = 40000U + (dev->u.vsock.next_host_port++ & 0x3fffU);
                        *nc = (vsock_conn_t){ .active = true, .connecting = true, .fd = cfd,
                                              .local_cid = dev->u.vsock.cfg.guest_cid, .peer_cid = 2ULL,
                                              .connect_ms = vsock_now_ms(),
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
                                            VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U, irqs, &nirq, max_irqs);
                    vphone_pci_int_vsock_close_conn_locked(c);
                    continue;
                }
            }
            if (pfds[p].revents & (POLLIN | POLLHUP | POLLERR)) {
                virtq_t *rxq = &dev->vqs[0];
                for (int burst = 0; burst < 8 && vphone_pci_int_vq_has_avail(dev->bus, rxq); burst++) {
                    size_t credit = rxbuf_sz;
                    if (c->peer_buf_alloc > 0U) {
                        uint32_t inflight = (uint32_t)(c->tx_cnt - c->peer_fwd_cnt);
                        if (inflight >= c->peer_buf_alloc) break;
                        uint32_t avail = c->peer_buf_alloc - inflight;
                        if (avail < credit) credit = avail;
                    }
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
                        c->tx_cnt += (uint32_t)n;
                        struct virtio_vsock_hdr rhdr = {
                            c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                            (uint32_t)n, VSOCK_STREAM, VSOCK_OP_RW, 0U, VSOCK_BUF_ALLOC, c->rx_cnt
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
                            (n == 0) ? 3U : 0U, VSOCK_BUF_ALLOC, c->rx_cnt
                        };
                        vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
                        bool notify = false;
                        vphone_pci_int_vq_push(dev->bus, rxq, head, (uint32_t)sizeof(rhdr), &notify);
                        if (notify && nirq < max_irqs) {
                            pending_irq_t irq = {0};
                            vphone_pci_int_dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
                            if (irq.fire) irqs[nirq++] = irq;
                        }
                        vphone_pci_int_vsock_close_conn_locked(c);
                        break;
                    } else {
                        rxq->last_avail_idx = saved_avail;
                        break;
                    }
                }
            }
        }
        pthread_mutex_unlock(&dev->lock);
        vphone_pci_int_dispatch_irqs(dev->bus, irqs, nirq);
    }
    free(buf);
    return NULL;
}

void vphone_pci_int_vsock_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq, uint32_t max_irqs) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify_tx = false;
    while (vphone_pci_int_vq_pop(dev->bus, txq, &head, &chain)) {
        if (chain.r_bytes < sizeof(struct virtio_vsock_hdr)) { vphone_pci_int_vq_push(dev->bus, txq, head, 0U, &notify_tx); continue; }
        struct virtio_vsock_hdr hdr;
        vphone_pci_int_iov_copy(chain.r, chain.nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
        uint32_t pavail = chain.r_bytes - (uint32_t)sizeof(hdr), plen = hdr.len < pavail ? hdr.len : pavail;
        vsock_conn_t *c = NULL;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *it = &dev->u.vsock.conns[i];
            if (it->active && it->local_port == hdr.src_port && it->peer_port == hdr.dst_port) { c = it; break; }
        }
        if (hdr.op == VSOCK_OP_REQ) {
            if (c) {
                if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
                vphone_pci_int_vsock_close_conn_locked(c);
            }
            for (int i = 0; i < VSOCK_MAX_CONNS && !c; i++) if (!dev->u.vsock.conns[i].active) c = &dev->u.vsock.conns[i];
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
            c->connecting = false; c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vphone_pci_int_vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RW && c && plen > 0) {
            if (plen > (1U << 20)) plen = (1U << 20);
            uint8_t sbuf[4096], *tmp = (plen <= sizeof(sbuf)) ? sbuf : malloc(plen);
            if (tmp) {
                vphone_pci_int_iov_copy(chain.r, chain.nr, (uint32_t)sizeof(hdr), tmp, plen, false);
                c->rx_cnt += plen;
                uint32_t cur_rx = c->rx_cnt;
                bool send_cred = false;
                if (!c->is_loopback && cur_rx - c->last_cred_rx >= 32768U) {
                    c->last_cred_rx = cur_rx;
                    send_cred = true;
                }
                if (c->is_loopback) {
                    vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                            VSOCK_OP_RW, 0U, cur_rx, tmp, plen, irqs, nirq, max_irqs);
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
                    if (!fatal && written < plen) {
                        if (!vsock_enqueue_out_locked(c, tmp + written, plen - written)) {
                            fatal = true;
                        } else {
                            vphone_pci_int_vsock_wakeup_worker(dev);
                        }
                    }
                    if (fatal) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_RST, 0U, cur_rx, NULL, 0U, irqs, nirq, max_irqs);
                        if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
                        vphone_pci_int_vsock_close_conn_locked(c);
                    } else if (send_cred && !dev->u.vsock.stop && dev->vqs[0].enable) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_CRED_UPD, 0U, cur_rx, NULL, 0U, irqs, nirq, max_irqs);
                    }
                }
                if (tmp != sbuf) free(tmp);
            }
        } else if (hdr.op == VSOCK_OP_CRED_UPD && c) {
            c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vphone_pci_int_vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_CRED_REQ && c) {
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    VSOCK_OP_CRED_UPD, 0U, c->rx_cnt, NULL, 0U, irqs, nirq, max_irqs);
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
                vphone_pci_int_vsock_close_conn_locked(c);
            }
        } else if (hdr.op == VSOCK_OP_RST && c) {
            if (!c->is_loopback) vphone_pci_int_vsock_wakeup_worker(dev);
            vphone_pci_int_vsock_close_conn_locked(c);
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
        fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s (port %u): %s\n", unix_sock, guest_port, strerror(errno));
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

/* ---- VirtIO-net Backend ---- */
void vphone_pci_int_net_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.net.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.net.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static void *net_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    uint8_t *rxbuf = malloc(65536U);
    if (!rxbuf) return NULL;
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.net.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.wakeup_pipe[0], .events = POLLIN };
        if (dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
            dev->vqs[0].enable && vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) {
            pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.dgram_fd, .events = POLLIN };
        }
        pthread_mutex_unlock(&dev->lock);
        if (poll(pfds, nfds, -1) <= 0) continue;
        if (pfds[0].revents & POLLIN) {
            uint8_t drain[32];
            while (read(dev->u.net.wakeup_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) continue;
        if (nfds > 1 && (pfds[1].revents & POLLIN)) {
            pending_irq_t irq = {0};
            bool notify = false;
            pthread_mutex_lock(&dev->lock);
            while (!dev->u.net.stop && dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
                   dev->vqs[0].enable && vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) {
                ssize_t n = recv(dev->u.net.dgram_fd, rxbuf, 65536U, MSG_DONTWAIT);
                if (n <= 0) break;
                if (!(dev->u.net.cfg.status & NET_S_LINK_UP)) continue;
                uint32_t flen = (uint32_t)n;
                bool mrg = (dev->driver_features & VIRTIO_NET_F_MRG_RXBUF) != 0ULL;
                uint16_t head = 0; vq_chain_t chain;
                if (!vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &head, &chain)) break;
                struct virtio_net_hdr_v1 hdr;
                memset(&hdr, 0, sizeof(hdr));
                uint32_t hlen = (uint32_t)sizeof(hdr);
                if (chain.w_bytes >= hlen + flen) {
                    if (mrg) hdr.num_buffers = 1U;
                    vphone_pci_int_iov_copy(chain.w, chain.nw, 0U, &hdr, hlen, true);
                    vphone_pci_int_iov_copy(chain.w, chain.nw, hlen, rxbuf, flen, true);
                    vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], head, hlen + flen, &notify);
                    dev->u.net.rx_packets++;
                } else if (mrg && chain.w_bytes >= hlen) {
                    uint16_t heads[32]; vq_chain_t chains[32];
                    uint32_t nbuf = 0, cap = 0;
                    heads[nbuf] = head; chains[nbuf] = chain; cap += chain.w_bytes; nbuf++;
                    while (cap < hlen + flen && nbuf < 32U &&
                           vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &heads[nbuf], &chains[nbuf])) {
                        cap += chains[nbuf].w_bytes;
                        nbuf++;
                    }
                    if (cap >= hlen + flen) {
                        hdr.num_buffers = (uint16_t)nbuf;
                        vphone_pci_int_iov_copy(chains[0].w, chains[0].nw, 0U, &hdr, hlen, true);
                        uint32_t foff = 0;
                        for (uint32_t b = 0; b < nbuf; b++) {
                            uint32_t boff = (b == 0U) ? hlen : 0U;
                            uint32_t space = chains[b].w_bytes - boff;
                            uint32_t chunk = (flen - foff < space) ? (flen - foff) : space;
                            if (chunk > 0U) {
                                vphone_pci_int_iov_copy(chains[b].w, chains[b].nw, boff, rxbuf + foff, chunk, true);
                                foff += chunk;
                            }
                            vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], heads[b], boff + chunk, &notify);
                        }
                        dev->u.net.rx_packets++;
                    } else {
                        for (uint32_t b = 0; b < nbuf; b++) vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], heads[b], 0U, &notify);
                    }
                } else {
                    vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], head, 0U, &notify);
                }
            }
            if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
        }
    }
    free(rxbuf);
    return NULL;
}

void vphone_pci_int_net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    struct iovec iovs[VIRTIO_MAX_IOV];
    while (vphone_pci_int_vq_pop(dev->bus, txq, &head, &chain)) {
        dev->u.net.tx_packets++;
        if ((dev->u.net.cfg.status & NET_S_LINK_UP) &&
            dev->u.net.dgram_fd >= 0 && chain.r_bytes > sizeof(struct virtio_net_hdr_v1)) {
            uint32_t skip = (uint32_t)sizeof(struct virtio_net_hdr_v1);
            uint32_t flen = chain.r_bytes - skip;
            if (flen <= 65536U) {
                int niov = 0;
                for (uint32_t i = 0; i < chain.nr && niov < VIRTIO_MAX_IOV; i++) {
                    uint32_t slen = chain.r[i].len;
                    if (skip >= slen) { skip -= slen; continue; }
                    iovs[niov].iov_base = chain.r[i].base + skip;
                    iovs[niov].iov_len = slen - skip;
                    niov++;
                    skip = 0U;
                }
                if (niov > 0) {
                    struct msghdr msg;
                    memset(&msg, 0, sizeof(msg));
                    msg.msg_iov = iovs;
                    msg.msg_iovlen = niov;
                    ssize_t ignored = sendmsg(dev->u.net.dgram_fd, &msg, MSG_DONTWAIT);
                    (void)ignored;
                }
            }
        }
        vphone_pci_int_vq_push(dev->bus, txq, head, 0U, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

int vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, 3U, DEV_KIND_NET, VIRTIO_DEV_NET, VIRTIO_SUB_NET, VIRTIO_CLASS_NET,
                                   0x50040000U, 0x50050000U, VPHONE_GICM_SPI_BASE + 2U, 2U,
                                   VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MRG_RXBUF);
    vphone_pci_dev_t *dev = &bus->slots[3];
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(dev->u.net.cfg.mac, mac ? mac : def_mac, 6);
    dev->u.net.cfg.status = NET_S_LINK_UP;
    dev->u.net.cfg.max_virtqueue_pairs = 1U; dev->u.net.cfg.mtu = 1500U;
    dev->dev_cfg = &dev->u.net.cfg; dev->dev_cfg_len = sizeof(dev->u.net.cfg);
    dev->u.net.dgram_fd = -1;
    dev->u.net.wakeup_pipe[0] = dev->u.net.wakeup_pipe[1] = -1;
    if (dgram_fd >= 0) {
        int dfd = dup(dgram_fd);
        if (dfd < 0) goto fail;
        dev->u.net.dgram_fd = dfd;
        if (pipe(dev->u.net.wakeup_pipe) < 0) goto fail;
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(dev->u.net.wakeup_pipe[i], F_GETFL, 0);
            if (fl >= 0) fcntl(dev->u.net.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
        }
        if (pthread_create(&dev->u.net.thread, NULL, net_worker_main, dev) != 0) goto fail;
        dev->u.net.thread_running = true;
    }
    return 0;
fail:
    if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
    if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
    if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]) {
    return vphone_pci_attach_net_fd(bus, mac, -1);
}

int vphone_pci_net_set_link(vphone_pci_bus_t *bus, bool up) {
    if (!bus) return -1;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return -1;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    uint16_t ns = up ? (uint16_t)(dev->u.net.cfg.status | NET_S_LINK_UP)
                     : (uint16_t)(dev->u.net.cfg.status & ~NET_S_LINK_UP);
    if (ns != dev->u.net.cfg.status) {
        dev->u.net.cfg.status = ns;
        dev->config_generation++;
        vphone_pci_int_dev_prepare_irq_locked(dev, dev->msix_config_vec, 2U, &irq);
        vphone_pci_int_net_wakeup_worker(dev);
    }
    pthread_mutex_unlock(&dev->lock);
    vphone_pci_int_dispatch_irqs(bus, &irq, 1U);
    return 0;
}

bool vphone_pci_net_get_link(vphone_pci_bus_t *bus) {
    if (!bus) return false;
    vphone_pci_dev_t *dev = &bus->slots[3];
    if (!dev->attached || dev->kind != DEV_KIND_NET) return false;
    pthread_mutex_lock(&dev->lock);
    bool up = (dev->u.net.cfg.status & NET_S_LINK_UP) != 0U;
    pthread_mutex_unlock(&dev->lock);
    return up;
}

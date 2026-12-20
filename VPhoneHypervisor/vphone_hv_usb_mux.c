#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* ---------- User-Space usbmuxd Server & AppleUSBDeviceMux Bridge ---------- */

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

bool vphone_usb_int_mux_send_version_packet(vphone_usb_t *usb, uint8_t ep_out) {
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
    int32_t st = vphone_usb_int_do_bulk_transfer(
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
bool vphone_usb_int_mux_send_tcp_packet(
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
    int32_t st = vphone_usb_int_do_bulk_transfer(usb, ep_out, buf, total, 10000, &sent);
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

void *vphone_usb_int_mux_rx_worker_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    uint8_t *rx = (uint8_t *)malloc(MUX_BULK_BUF_SZ);
    if (!rx) return NULL;

    while (!atomic_load(&usb->stop)) {
        pthread_mutex_lock(&usb->lock);
        bool want_enum = false;
        bool active = false;
        uint8_t ep_in = 0;
        uint8_t ep_out = 0;
        while (!atomic_load(&usb->stop)) {
            want_enum = (usb->transport == USB_TRANSPORT_PCI) &&
                        usb->guest_present && !usb->disabled && !usb->connected;
            ep_in = usb->mux_ep_in;
            ep_out = usb->mux_ep_out;
            bool has_stream = false;
            for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
                if (usb->usbmux_clients[i].active &&
                    usb->usbmux_clients[i].mode == USBMUX_CLI_STREAM &&
                    !usb->usbmux_clients[i].close_after_flush) {
                    has_stream = true;
                    break;
                }
            }
            active = vphone_usb_int_is_usbmux_device_locked(usb) && ep_in != 0 && ep_out != 0 &&
                     (has_stream || (usb->mux_config_val != 0 && usb->cur_config == usb->mux_config_val));
            if (want_enum || active) break;
            pthread_cond_wait(&usb->mux_rx_cv, &usb->lock);
        }
        bool stopping = atomic_load(&usb->stop);
        pthread_mutex_unlock(&usb->lock);
        if (stopping) break;

        if (want_enum) {
            if (!vphone_usb_int_ensure_enumerated(usb)) {
                pthread_mutex_lock(&usb->lock);
                if (!atomic_load(&usb->stop) && !usb->connected) {
                    struct timespec ts;
                    vphone_usb_int_abs_timeout_ms(&ts, 250);
                    pthread_cond_timedwait(&usb->mux_rx_cv, &usb->lock, &ts);
                }
                pthread_mutex_unlock(&usb->lock);
            }
            continue;
        }

        uint32_t got = 0;
        /* Keep a persistent bulk IN transfer posted while connected (no 5s PAUSE_ENDPOINT
         * churn that could drop an in-flight AppleUSBDeviceMux ACK/window update).
         * vphone_usb_int_disconnect_locked() and vphone_usb_destroy() abort in-flight slots cleanly. */
        int32_t st = vphone_usb_int_do_bulk_transfer(usb, ep_in, rx, MUX_BULK_BUF_SZ, UINT32_MAX, &got);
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
                    vphone_usb_int_usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_CONNREFUSED);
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
                vphone_usb_int_usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_OK);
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
                    (void)vphone_usb_int_usbmux_client_queue_bytes_locked(c, payload, payload_len);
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
            (void)vphone_usb_int_mux_send_tcp_packet(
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
            vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
        }
    }

    free(rx);
    return NULL;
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
        (void)vphone_usb_int_mux_send_tcp_packet(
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

void *vphone_usb_int_usbmuxd_server_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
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

        int pr = poll(pfds, nfds, any_zero_wnd ? zwp_backoff_ms : -1);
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
                    (void)vphone_usb_int_mux_send_tcp_packet(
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
            vphone_usb_int_wakeup_pipe_drain(usb->usbmuxd_wakeup_pipe[0]);
            vphone_usb_int_usbmux_broadcast_device_state(usb);
        }

        if (pfds[1].revents & POLLIN) {
            int cfd = accept(usb->usbmuxd_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                vphone_usb_int_set_nosigpipe(cfd);
                vphone_usb_int_set_nonblock(cfd);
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
                        bool sent_ok = (ep_out != 0) && vphone_usb_int_mux_send_tcp_packet(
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
                            (void)vphone_usb_int_mux_send_tcp_packet(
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
            if (!vphone_usb_int_fd_read_exact(cfd, &hdr, sizeof(hdr), 2000) ||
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
            if (body_len > 0 && !vphone_usb_int_fd_read_exact(cfd, body, body_len, 2000)) {
                free(body);
                usbmux_client_close_if_match(usb, cli, cfd);
                continue;
            }
            body[body_len] = '\0';

            if (hdr.version == USBMUX_VERSION_PLIST && hdr.message == USBMUX_MSG_PLIST) {
                vphone_usb_int_usbmux_handle_plist_request(usb, cli, cfd, hdr.tag, body);
            } else {
                pthread_mutex_lock(&usb->lock);
                if (cli->active && cli->fd == cfd) {
                    vphone_usb_int_usbmux_client_queue_result_locked(cli, hdr.tag, USBMUX_RESULT_BADVERSION);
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

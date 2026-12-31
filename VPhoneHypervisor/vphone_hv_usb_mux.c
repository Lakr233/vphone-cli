#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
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
        cli->pending_ack = false;
        cli->active = false;
    }
    pthread_mutex_unlock(&usb->lock);
    free(buf_to_free);
    if (fd_to_close >= 0) close(fd_to_close);
}

/* Flush queued outbound bytes non-blocking (ONLY called on usbmuxd_server_main thread). */
static bool usbmux_try_flush_client(vphone_usb_t *usb, usbmux_client_t *cli, int cfd) {
    uint8_t tmp[65536];
    for (;;) {
        pthread_mutex_lock(&usb->lock);
        if (!cli->active || cli->fd != cfd) {
            pthread_mutex_unlock(&usb->lock);
            return false;
        }
        size_t avail = cli->out_len - cli->out_off;
        if (avail == 0) {
            bool should_close = cli->close_after_flush && !cli->pending_ack;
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

static inline int32_t usbmux_client_wnd_avail_locked(const usbmux_client_t *cli) {
    return (int32_t)((cli->peer_ack + cli->peer_wnd) - cli->tx_seq);
}

static void usbmux_reset_and_close_client(vphone_usb_t *usb, usbmux_client_t *cli, int cfd) {
    pthread_mutex_lock(&usb->lock);
    bool send_rst = cli->active && cli->fd == cfd &&
                    cli->mode == USBMUX_CLI_STREAM &&
                    cli->established && !cli->close_after_flush && !cli->rst_after_ack;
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

static void usbmux_eof_close_client(vphone_usb_t *usb, usbmux_client_t *cli, int cfd) {
    int close_fd = -1;
    uint8_t *free_buf = NULL;
    bool deferred = false;
    pthread_mutex_lock(&usb->lock);
    if (!cli->active || cli->fd != cfd) {
        pthread_mutex_unlock(&usb->lock);
        return;
    }
    if (cli->mode == USBMUX_CLI_STREAM && cli->established &&
        !cli->close_after_flush && !cli->rst_after_ack &&
        cli->tx_seq != cli->peer_ack && usb->mux_ep_out != 0) {
        close_fd = cli->fd;
        cli->fd = -1;
        free_buf = cli->out_buf;
        cli->out_buf = NULL;
        cli->out_len = cli->out_off = cli->out_cap = 0;
        cli->rst_after_ack = true;
        cli->rst_deadline_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 200000000ULL;
        deferred = true;
    }
    pthread_mutex_unlock(&usb->lock);
    if (deferred) {
        free(free_buf);
        if (close_fd >= 0) close(close_fd);
        return;
    }
    usbmux_reset_and_close_client(usb, cli, cfd);
}

static void usbmux_drain_pending_rsts(vphone_usb_t *usb) {
    struct {
        usbmux_client_t *cli;
        uint16_t         sport;
        uint16_t         dport;
        bool             send_rst;
    } rsts[USBMUX_MAX_CLIENTS];
    int n_rsts = 0;
    uint8_t ep_out = 0;
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);

    pthread_mutex_lock(&usb->lock);
    ep_out = usb->mux_ep_out;
    for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
        usbmux_client_t *c = &usb->usbmux_clients[i];
        if (!c->active || !c->rst_after_ack) continue;
        if (c->close_after_flush || c->tx_seq == c->peer_ack || now_ns >= c->rst_deadline_ns || ep_out == 0) {
            rsts[n_rsts].cli = c;
            rsts[n_rsts].sport = c->local_port;
            rsts[n_rsts].dport = c->remote_port;
            rsts[n_rsts].send_rst = (!c->close_after_flush && ep_out != 0);
            n_rsts++;
        }
    }
    pthread_mutex_unlock(&usb->lock);

    for (int i = 0; i < n_rsts; i++) {
        if (rsts[i].send_rst) {
            (void)vphone_usb_int_mux_send_tcp_packet(
                usb,
                ep_out,
                rsts[i].cli,
                -1,
                rsts[i].sport,
                rsts[i].dport,
                MUX_TCP_RST,
                NULL,
                0
            );
        }
        pthread_mutex_lock(&usb->lock);
        usbmux_client_t *c = rsts[i].cli;
        if (c->active && c->rst_after_ack && c->local_port == rsts[i].sport && c->remote_port == rsts[i].dport) {
            c->rst_after_ack = false;
            c->close_after_flush = false;
            c->pending_ack = false;
            c->active = false;
        }
        pthread_mutex_unlock(&usb->lock);
    }
}

static void usbmux_drain_pending_acks(vphone_usb_t *usb) {
    struct {
        usbmux_client_t *cli;
        int              fd;
        uint16_t         sport;
        uint16_t         dport;
    } acks[USBMUX_MAX_CLIENTS];
    int n_acks = 0;
    uint8_t ep_out = 0;

    pthread_mutex_lock(&usb->lock);
    ep_out = usb->mux_ep_out;
    for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
        usbmux_client_t *c = &usb->usbmux_clients[i];
        if (!c->active || !c->pending_ack) continue;
        c->pending_ack = false;
        if (c->mode == USBMUX_CLI_STREAM && ep_out != 0) {
            acks[n_acks].cli = c;
            acks[n_acks].fd = c->fd;
            acks[n_acks].sport = c->local_port;
            acks[n_acks].dport = c->remote_port;
            n_acks++;
        }
    }
    pthread_mutex_unlock(&usb->lock);

    for (int i = 0; i < n_acks; i++) {
        int32_t st = vphone_usb_int_mux_send_tcp_packet(
            usb,
            ep_out,
            acks[i].cli,
            acks[i].fd,
            acks[i].sport,
            acks[i].dport,
            MUX_TCP_ACK,
            NULL,
            0
        );
        if (st == VPHONE_USB_STATUS_TIMEOUT || st == VPHONE_USB_STATUS_NO_DEVICE) {
            break;
        }
    }
}

void *vphone_usb_int_usbmuxd_server_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    uint32_t zwp_backoff_ms = 2;
    uint64_t zwp_next_ns = 0;

    while (!atomic_load(&usb->stop)) {
        usbmux_drain_pending_acks(usb);
        usbmux_drain_pending_rsts(usb);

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
        bool any_pending_ack = false;
        uint64_t next_rst_ns = 0;
        for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
            usbmux_client_t *c = &usb->usbmux_clients[i];
            if (!c->active) continue;
            if (c->rst_after_ack) {
                if (next_rst_ns == 0 || c->rst_deadline_ns < next_rst_ns) {
                    next_rst_ns = c->rst_deadline_ns;
                }
                continue;
            }
            if (c->fd < 0) continue;
            if (c->pending_ack) {
                any_pending_ack = true;
            }
            if (c->close_after_flush && !c->pending_ack && c->out_len == c->out_off) {
                close_fds[n_close] = c->fd;
                close_bufs[n_close] = c->out_buf;
                n_close++;
                c->fd = -1;
                c->out_buf = NULL;
                c->out_len = c->out_off = c->out_cap = 0;
                c->close_after_flush = false;
                c->pending_ack = false;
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

        int poll_timeout_ms = -1;
        if (any_zero_wnd) {
            uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            if (zwp_next_ns == 0) {
                zwp_next_ns = now_ns + (uint64_t)zwp_backoff_ms * 1000000ULL;
            }
            if (now_ns >= zwp_next_ns) {
                poll_timeout_ms = 0;
            } else {
                uint64_t rem_ns = zwp_next_ns - now_ns;
                uint64_t rem_ms = (rem_ns + 999999ULL) / 1000000ULL;
                poll_timeout_ms = (rem_ms > 50ULL) ? 50 : (int)rem_ms;
            }
        } else {
            zwp_backoff_ms = 2;
            zwp_next_ns = 0;
        }
        if (next_rst_ns != 0) {
            uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            int rst_ms = 0;
            if (now_ns < next_rst_ns) {
                uint64_t rem_ms = ((next_rst_ns - now_ns) + 999999ULL) / 1000000ULL;
                rst_ms = (rem_ms > 50ULL) ? 50 : (int)rem_ms;
                if (rst_ms < 1) rst_ms = 1;
            }
            if (poll_timeout_ms < 0 || rst_ms < poll_timeout_ms) {
                poll_timeout_ms = rst_ms;
            }
        }
        if (any_pending_ack) {
            poll_timeout_ms = 0;
        }

        int pr = poll(pfds, nfds, poll_timeout_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }

        if (pfds[0].revents & POLLIN) {
            vphone_usb_int_wakeup_pipe_drain(usb->usbmuxd_wakeup_pipe[0]);
            vphone_usb_int_usbmux_broadcast_device_state(usb);
        }

        usbmux_drain_pending_acks(usb);
        usbmux_drain_pending_rsts(usb);

        if (any_zero_wnd) {
            uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            if (now_ns >= zwp_next_ns) {
                /* Zero-window probe with bounded backoff (2ms..50ms): when host fills
                 * AppleUSBDeviceMux's remaining window with a sub-threshold write,
                 * AppleUSBDeviceMux may defer its ACK indefinitely unless nudged by
                 * a 0-byte TH_ACK window probe. Driven by monotonic clock so busy
                 * sibling streams cannot starve probing. */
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
                if (ep_out != 0 && n_probes > 0) {
                    for (int pi = 0; pi < n_probes; pi++) {
                        int32_t st = vphone_usb_int_mux_send_tcp_packet(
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
                        if (st == VPHONE_USB_STATUS_TIMEOUT || st == VPHONE_USB_STATUS_NO_DEVICE) {
                            break;
                        }
                    }
                }
                if (n_probes > 0) {
                    if (zwp_backoff_ms < 50U) {
                        zwp_backoff_ms *= 2U;
                        if (zwp_backoff_ms > 50U) zwp_backoff_ms = 50U;
                    }
                    zwp_next_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC) +
                                  (uint64_t)zwp_backoff_ms * 1000000ULL;
                } else {
                    zwp_backoff_ms = 2;
                    zwp_next_ns = 0;
                }
            }
        }

        if (pfds[1].revents & POLLIN) {
            int cfd = accept(usb->usbmuxd_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                vphone_usb_int_set_nosigpipe(cfd);
                vphone_usb_int_set_nonblock(cfd);
                int sock_buf = 2 * 1024 * 1024;
                (void)setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &sock_buf, sizeof(sock_buf));
                (void)setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sock_buf, sizeof(sock_buf));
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

            if (rev & (POLLERR | POLLNVAL)) {
                usbmux_reset_and_close_client(usb, cli, cfd);
                continue;
            }
            if ((rev & POLLHUP) && !(rev & POLLIN)) {
                usbmux_eof_close_client(usb, cli, cfd);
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
                for (int burst = 0; burst < 256 && wnd_avail > 0; burst++) {
                    size_t want = (size_t)wnd_avail < sizeof(chunk) ? (size_t)wnd_avail : sizeof(chunk);
                    ssize_t n = recv(cfd, chunk, want, MSG_DONTWAIT);
                    if (n > 0) {
                        int32_t tx_st = (ep_out != 0) ? vphone_usb_int_mux_send_tcp_packet(
                            usb,
                            ep_out,
                            cli,
                            cfd,
                            sport,
                            dport,
                            MUX_TCP_ACK,
                            chunk,
                            (uint32_t)n
                        ) : VPHONE_USB_STATUS_NO_DEVICE;
                        if (tx_st == VPHONE_USB_STATUS_OK) {
                            bool has_ack = false;
                            pthread_mutex_lock(&usb->lock);
                            if (cli->active && cli->fd == cfd && !cli->close_after_flush) {
                                wnd_avail = usbmux_client_wnd_avail_locked(cli);
                                ep_out = usb->mux_ep_out;
                                has_ack = cli->pending_ack;
                            } else {
                                wnd_avail = 0;
                            }
                            pthread_mutex_unlock(&usb->lock);
                            if (has_ack) break;
                        } else {
                            pthread_mutex_lock(&usb->lock);
                            bool closing_gracefully = cli->active && cli->fd == cfd &&
                                                      cli->close_after_flush &&
                                                      (cli->pending_ack || cli->out_len > cli->out_off);
                            bool guest_conn = tx_st != VPHONE_USB_STATUS_TIMEOUT &&
                                              tx_st != VPHONE_USB_STATUS_NO_DEVICE &&
                                              usb->connected && !usb->disabled && usb->mux_ep_out != 0 &&
                                              cli->active && cli->fd == cfd && !cli->close_after_flush;
                            uint8_t rst_ep = usb->mux_ep_out;
                            pthread_mutex_unlock(&usb->lock);
                            if (closing_gracefully) {
                                break;
                            }
                            fprintf(stderr,
                                    "[USB] WARN: usbmux TX failed (st=%d, sport=%u, dport=%u, len=%u), closing client\n",
                                    tx_st, (unsigned)sport, (unsigned)dport, (unsigned)n);
                            if (guest_conn) {
                                (void)vphone_usb_int_mux_send_tcp_packet(
                                    usb,
                                    rst_ep,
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
                        }
                    } else if (n == 0) {
                        usbmux_eof_close_client(usb, cli, cfd);
                        break;
                    } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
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
            c->pending_ack = false;
            c->active = false;
        }
    }
    pthread_mutex_unlock(&usb->lock);
    return NULL;
}

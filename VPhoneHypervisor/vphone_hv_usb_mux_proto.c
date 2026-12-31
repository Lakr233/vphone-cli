#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

/* ---------- AppleUSBDeviceMux Wire Framing & RX Worker ---------- */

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
 * across data bursts and deferred ACKs, preventing AppleUSBDeviceMux from
 * dropping out-of-order `th_seq` packets.
 * When `cli` is NULL (initial SYN), `th.seq` and `th.ack` are sent as 0.
 * Returns a VPHONE_USB_STATUS_* code (VPHONE_USB_STATUS_OK on success).
 */
int32_t vphone_usb_int_mux_send_tcp_packet(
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
        if (!heap_buf) return VPHONE_USB_STATUS_IO_ERROR;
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
            cli->local_port != sport || cli->remote_port != dport ||
            (payload_len > 0 && cli->close_after_flush)) {
            pthread_mutex_unlock(&usb->lock);
            pthread_mutex_unlock(&usb->mux_tx_lock);
            free(heap_buf);
            return VPHONE_USB_STATUS_INVALID;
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
    int32_t st = vphone_usb_int_do_bulk_transfer(usb, ep_out, buf, total, 30000, &sent);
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
    return st;
}

void *vphone_usb_int_mux_rx_worker_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    uint8_t *rx = (uint8_t *)malloc(MUX_BULK_BUF_SZ);
    if (!rx) return NULL;
    uint64_t last_err_log_ns = 0;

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
                    uint64_t deadline_ns = vphone_usb_int_monotonic_deadline_ns(250);
                    (void)vphone_usb_int_cond_timedwait_until(&usb->mux_rx_cv, &usb->lock, deadline_ns);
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
        if (st != VPHONE_USB_STATUS_OK) {
            if (!atomic_load(&usb->stop) && st != VPHONE_USB_STATUS_NO_DEVICE) {
                uint64_t now_ns = clock_gettime_nsec_np(CLOCK_MONOTONIC);
                if (last_err_log_ns == 0 || now_ns - last_err_log_ns >= 1000000000ULL) {
                    fprintf(stderr, "[USB] WARN: mux_rx ep_in transfer failed (st=%d)\n", st);
                    last_err_log_ns = now_ns;
                }
                usleep(5000);
            }
            continue;
        }
        last_err_log_ns = 0;
        if (got < sizeof(mux_v2_hdr_t)) {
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

        bool need_wakeup = false;
        bool log_rst = false;

        for (int i = 0; i < USBMUX_MAX_CLIENTS; i++) {
            usbmux_client_t *c = &usb->usbmux_clients[i];
            if (!c->active || c->mode != USBMUX_CLI_STREAM || c->close_after_flush) continue;
            if (c->local_port != dport || c->remote_port != sport) continue;

            if (th.flags & MUX_TCP_RST) {
                if (!c->established && c->connect_tag != 0) {
                    vphone_usb_int_usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_CONNREFUSED);
                    c->connect_tag = 0;
                }
                c->pending_ack = false;
                c->close_after_flush = true;
                need_wakeup = true;
                log_rst = true;
            } else if ((th.flags & (MUX_TCP_SYN | MUX_TCP_ACK)) == (MUX_TCP_SYN | MUX_TCP_ACK) &&
                       !c->established) {
                c->rx_seq = ntohl(th.seq) + 1U;
                c->peer_ack = ntohl(th.ack);
                c->peer_wnd = (uint32_t)ntohs(th.window) << 8;
                c->established = true;
                vphone_usb_int_usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_OK);
                c->connect_tag = 0;
                c->pending_ack = true;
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
                    if (c->fd >= 0) {
                        (void)vphone_usb_int_usbmux_client_queue_bytes_locked(c, payload, payload_len);
                    }
                    c->pending_ack = true;
                    need_wakeup = true;
                }
                if (th.flags & MUX_TCP_FIN) {
                    c->rx_seq += 1U;
                    c->pending_ack = true;
                    c->close_after_flush = true;
                    need_wakeup = true;
                }
            }
            break;
        }
        pthread_mutex_unlock(&usb->lock);

        if (log_rst) {
            fprintf(stderr, "[USB] mux_rx: guest sent RST (sport=%u dport=%u)\n",
                    (unsigned)sport, (unsigned)dport);
        }
        if (need_wakeup) {
            vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
        }
    }

    free(rx);
    return NULL;
}

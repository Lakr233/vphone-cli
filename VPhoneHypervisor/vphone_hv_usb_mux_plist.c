#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <arpa/inet.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------- User-Space usbmuxd Plist Formatting & Request Handling ---------- */

bool vphone_usb_int_usbmux_client_queue_bytes_locked(usbmux_client_t *cli,
                                                     const void *data, size_t len) {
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
    return vphone_usb_int_usbmux_client_queue_bytes_locked(cli, &hdr, sizeof(hdr)) &&
           vphone_usb_int_usbmux_client_queue_bytes_locked(cli, xml, xml_len);
}

void vphone_usb_int_usbmux_client_queue_result_locked(usbmux_client_t *cli,
                                                      uint32_t tag, int number) {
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

void vphone_usb_int_usbmux_handle_plist_request(vphone_usb_t *usb, usbmux_client_t *cli,
                                                int cfd, uint32_t tag, const char *xml) {
    atomic_fetch_add_explicit(&usb->stat_usbmux, 1ULL, memory_order_relaxed);
    char msg_type[64];
    if (!plist_extract_string(xml, "MessageType", msg_type, sizeof(msg_type))) {
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd) {
            vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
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
        (void)vphone_usb_int_ensure_enumerated(usb);
        char dev_xml[2048];
        dev_xml[0] = '\0';
        pthread_mutex_lock(&usb->lock);
        if (vphone_usb_int_is_usbmux_device_locked(usb)) {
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
            vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_OK);
            cli->mode = USBMUX_CLI_LISTENER;
            cli->notified_attached = false;
        }
        pthread_mutex_unlock(&usb->lock);

        (void)vphone_usb_int_ensure_enumerated(usb);
        char dev_xml[2048];
        dev_xml[0] = '\0';
        pthread_mutex_lock(&usb->lock);
        if (cli->active && cli->fd == cfd &&
            vphone_usb_int_is_usbmux_device_locked(usb) && !cli->notified_attached) {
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
                vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADDEV);
            }
            pthread_mutex_unlock(&usb->lock);
            return;
        }
        uint16_t dport = ntohs((uint16_t)(raw_port & 0xffff));

        pthread_mutex_lock(&usb->lock);
        bool mux_ready = cli->active && cli->fd == cfd &&
                         vphone_usb_int_is_usbmux_device_locked(usb) &&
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
            cli->pending_ack = false;
        } else if (cli->active && cli->fd == cfd) {
            vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_CONNREFUSED);
        }
        pthread_mutex_unlock(&usb->lock);

        if (!mux_ready) return;

        if (need_cfg) {
            (void)vphone_usb_int_do_control_transfer(usb, 0x00, 0x09, mux_cfg, 0, NULL, 0, 2000, NULL);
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
            (void)vphone_usb_int_mux_send_version_packet(usb, ep_out);
        }
        if (vphone_usb_int_mux_send_tcp_packet(usb, ep_out, NULL, -1, sport, dport, MUX_TCP_SYN, NULL, 0) != VPHONE_USB_STATUS_OK) {
            bool need_wakeup = false;
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                cli->pending_ack = false;
                if (cli->established || cli->close_after_flush) {
                    cli->close_after_flush = true;
                    need_wakeup = true;
                } else {
                    cli->mode = USBMUX_CLI_CONTROL;
                    cli->syn_sent = false;
                    cli->connect_tag = 0;
                    vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_CONNREFUSED);
                }
            }
            pthread_mutex_unlock(&usb->lock);
            if (need_wakeup) {
                vphone_usb_int_wakeup_pipe_signal(usb->usbmuxd_wakeup_pipe[1]);
            }
            return;
        }
        /* Result(0) is queued by vphone_usb_int_mux_rx_worker_main upon guest SYN-ACK. */
        return;
    }

    if (strcmp(msg_type, "ReadPairRecord") == 0) {
        char pair_id[128];
        if (!plist_extract_string(xml, "PairRecordID", pair_id, sizeof(pair_id))) {
            pthread_mutex_lock(&usb->lock);
            if (cli->active && cli->fd == cfd) {
                vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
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
            vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, 2); /* ENOENT */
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
            vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_OK);
        }
        pthread_mutex_unlock(&usb->lock);
        return;
    }

    pthread_mutex_lock(&usb->lock);
    if (cli->active && cli->fd == cfd) {
        vphone_usb_int_usbmux_client_queue_result_locked(cli, tag, USBMUX_RESULT_BADCOMMAND);
    }
    pthread_mutex_unlock(&usb->lock);
}

void vphone_usb_int_usbmux_broadcast_device_state(vphone_usb_t *usb) {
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
    bool attached = vphone_usb_int_is_usbmux_device_locked(usb);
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
                vphone_usb_int_usbmux_client_queue_result_locked(c, c->connect_tag, USBMUX_RESULT_CONNREFUSED);
                c->connect_tag = 0;
            }
            c->pending_ack = false;
            c->close_after_flush = true;
        }
    }
    pthread_mutex_unlock(&usb->lock);
}

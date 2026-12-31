#define _DARWIN_C_SOURCE
#include "vphone_hv_usb_internal.h"

#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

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
    struct iovec iov[2];
    int n = 1;
    iov[0].iov_base = &hdr;
    iov[0].iov_len = sizeof(hdr);
    if (payload && payload_len > 0) {
        iov[1].iov_base = (void *)payload;
        iov[1].iov_len = payload_len;
        n = 2;
    }
    (void)vphone_usb_int_fd_writev_exact(fd, iov, n, 5000);
}

typedef struct {
    uint8_t *body;
    size_t   body_cap;
    uint8_t *xfer;
    size_t   xfer_cap;
    uint8_t *rep;
    size_t   rep_cap;
} usb_rpc_scratch_t;

static uint8_t *usb_rpc_scratch_ensure(uint8_t **buf, size_t *cap, size_t need) {
    if (need == 0) return *buf;
    if (*cap >= need && *buf != NULL) return *buf;
    size_t next = (*cap == 0) ? 4096U : *cap;
    while (next < need) {
        if (next > SIZE_MAX / 2U) {
            next = need;
            break;
        }
        next *= 2U;
    }
    uint8_t *grown = (uint8_t *)realloc(*buf, next);
    if (!grown) return NULL;
    *buf = grown;
    *cap = next;
    return grown;
}

static void usb_rpc_scratch_free(usb_rpc_scratch_t *s) {
    free(s->body);
    free(s->xfer);
    free(s->rep);
    memset(s, 0, sizeof(*s));
}

static bool usb_rpc_handle_one(vphone_usb_t *usb, int cfd, usb_rpc_scratch_t *scratch) {
    vphone_usb_rpc_hdr_t hdr;
    if (!vphone_usb_int_fd_read_exact(cfd, &hdr, sizeof(hdr), 30000)) return false;
    if (hdr.magic != VPHONE_USB_RPC_MAGIC || hdr.version != VPHONE_USB_RPC_VERSION ||
        hdr.payload_len > VPHONE_USB_RPC_MAX_BODY) {
        usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_INVALID, NULL, 0);
        return false;
    }

    uint8_t *body = NULL;
    if (hdr.payload_len > 0) {
        body = usb_rpc_scratch_ensure(&scratch->body, &scratch->body_cap, hdr.payload_len);
        if (!body) {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
            return false;
        }
        if (!vphone_usb_int_fd_read_exact(cfd, body, hdr.payload_len, 10000)) {
            return false;
        }
    }

    switch (hdr.op) {
    case VPHONE_USB_OP_GET_INFO: {
        (void)vphone_usb_int_ensure_enumerated(usb);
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
            xfer_buf = usb_rpc_scratch_ensure(&scratch->xfer, &scratch->xfer_cap, req.w_length);
            if (!xfer_buf) {
                usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
                break;
            }
            if (is_in) memset(xfer_buf, 0, req.w_length);
            else memcpy(xfer_buf, body + sizeof(req), req.w_length);
        }
        uint32_t transferred = 0;
        int32_t st = vphone_usb_int_do_control_transfer(usb, req.bm_request_type, req.b_request,
                                                        req.w_value, req.w_index,
                                                        xfer_buf, req.w_length, req.timeout_ms,
                                                        &transferred);
        uint32_t rep_data_len = (st == VPHONE_USB_STATUS_OK && is_in) ? transferred : 0U;
        uint32_t rep_len = (uint32_t)sizeof(vphone_usb_rpc_xfer_rep_t) + rep_data_len;
        uint8_t *rep = usb_rpc_scratch_ensure(&scratch->rep, &scratch->rep_cap, rep_len);
        if (rep) {
            vphone_usb_rpc_xfer_rep_t xrep = { .transferred = transferred };
            memcpy(rep, &xrep, sizeof(xrep));
            if (rep_data_len > 0 && xfer_buf) memcpy(rep + sizeof(xrep), xfer_buf, rep_data_len);
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, rep, rep_len);
        } else {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
        }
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
            if (!is_in) {
                xfer_buf = body + sizeof(req);
            } else {
                xfer_buf = usb_rpc_scratch_ensure(&scratch->xfer, &scratch->xfer_cap, req.length);
                if (!xfer_buf) {
                    usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
                    break;
                }
                memset(xfer_buf, 0, req.length);
            }
        }
        uint32_t transferred = 0;
        int32_t st = vphone_usb_int_do_bulk_transfer(usb, req.endpoint, xfer_buf,
                                                     req.length, req.timeout_ms, &transferred);
        uint32_t rep_data_len = (st == VPHONE_USB_STATUS_OK && is_in) ? transferred : 0U;
        uint32_t rep_len = (uint32_t)sizeof(vphone_usb_rpc_xfer_rep_t) + rep_data_len;
        uint8_t *rep = usb_rpc_scratch_ensure(&scratch->rep, &scratch->rep_cap, rep_len);
        if (rep) {
            vphone_usb_rpc_xfer_rep_t xrep = { .transferred = transferred };
            memcpy(rep, &xrep, sizeof(xrep));
            if (rep_data_len > 0 && xfer_buf) memcpy(rep + sizeof(xrep), xfer_buf, rep_data_len);
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, st, rep, rep_len);
        } else {
            usb_rpc_send_reply(cfd, hdr.op, hdr.seq, VPHONE_USB_STATUS_IO_ERROR, NULL, 0);
        }
        break;
    }
    case VPHONE_USB_OP_RESET: {
        uint32_t tmo = 2000;
        if (hdr.payload_len >= sizeof(uint32_t)) memcpy(&tmo, body, sizeof(uint32_t));
        int32_t st = vphone_usb_int_do_bus_reset(usb, tmo);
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
        int32_t st = vphone_usb_int_do_control_transfer(usb, 0x00, 0x09,
                                                        (uint16_t)req.configuration, 0,
                                                        NULL, 0, req.timeout_ms, NULL);
        if (st == VPHONE_USB_STATUS_OK) {
            pthread_mutex_lock(&usb->lock);
            usb->cur_config = (uint8_t)req.configuration;
            pthread_cond_broadcast(&usb->mux_rx_cv);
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
        int32_t st = vphone_usb_int_do_control_transfer(usb, 0x01, 0x0b,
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

    return true;
}

typedef struct {
    vphone_usb_t *usb;
    int           cfd;
    int           slot;
} usb_rpc_client_arg_t;

static void *usb_rpc_client_thread(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    usb_rpc_client_arg_t *ca = (usb_rpc_client_arg_t *)arg;
    vphone_usb_t *usb = ca->usb;
    int cfd = ca->cfd;
    int slot = ca->slot;
    free(ca);

    usb_rpc_scratch_t scratch;
    memset(&scratch, 0, sizeof(scratch));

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
        if (!usb_rpc_handle_one(usb, cfd, &scratch)) break;
    }

    usb_rpc_scratch_free(&scratch);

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

void *vphone_usb_int_rpc_server_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_usb_t *usb = (vphone_usb_t *)arg;
    while (!atomic_load(&usb->stop)) {
        struct pollfd pfds[2] = {
            { .fd = usb->usb_wakeup_pipe[0], .events = POLLIN },
            { .fd = usb->usb_listen_fd,      .events = POLLIN },
        };
        int pr = poll(pfds, 2, -1);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pfds[0].revents & POLLIN) {
            vphone_usb_int_wakeup_pipe_drain(usb->usb_wakeup_pipe[0]);
        }
        if (pfds[1].revents & POLLIN) {
            int cfd = accept(usb->usb_listen_fd, NULL, NULL);
            if (cfd >= 0) {
                vphone_usb_int_set_nosigpipe(cfd);
                int sock_buf = 512 * 1024;
                (void)setsockopt(cfd, SOL_SOCKET, SO_RCVBUF, &sock_buf, sizeof(sock_buf));
                (void)setsockopt(cfd, SOL_SOCKET, SO_SNDBUF, &sock_buf, sizeof(sock_buf));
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

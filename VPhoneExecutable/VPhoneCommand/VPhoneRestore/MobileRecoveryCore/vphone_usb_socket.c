#include "vphone_usb_socket.h"

#include <errno.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <unistd.h>

#define VPHONE_USB_SOCKET_PATH_MAX 1024U

static pthread_mutex_t g_usb_socket_path_mutex = PTHREAD_MUTEX_INITIALIZER;
static char g_usb_socket_override[VPHONE_USB_SOCKET_PATH_MAX];

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t op;
    uint32_t seq;
    int32_t  status;
    uint32_t payload_len;
} vpus_hdr_t;

typedef struct __attribute__((packed)) {
    uint8_t  bm_request_type;
    uint8_t  b_request;
    uint16_t w_value;
    uint16_t w_index;
    uint16_t w_length;
    uint32_t timeout_ms;
} vpus_ctrl_req_t;

typedef struct __attribute__((packed)) {
    uint8_t  endpoint;
    uint8_t  reserved[3];
    uint32_t length;
    uint32_t timeout_ms;
} vpus_bulk_req_t;

typedef struct __attribute__((packed)) {
    uint32_t transferred;
} vpus_xfer_rep_t;

typedef struct __attribute__((packed)) {
    uint32_t configuration;
    uint32_t timeout_ms;
} vpus_set_cfg_req_t;

typedef struct __attribute__((packed)) {
    uint32_t interface_num;
    uint32_t alt_setting;
    uint32_t timeout_ms;
} vpus_set_intf_req_t;

static irecv_error_t map_status(int32_t st) {
    switch (st) {
    case VPHONE_USB_SOCK_STATUS_OK:          return IRECV_E_SUCCESS;
    case VPHONE_USB_SOCK_STATUS_NO_DEVICE:   return IRECV_E_NO_DEVICE;
    case VPHONE_USB_SOCK_STATUS_PIPE_STALL:  return IRECV_E_PIPE;
    case VPHONE_USB_SOCK_STATUS_TIMEOUT:     return IRECV_E_TIMEOUT;
    case VPHONE_USB_SOCK_STATUS_INVALID:     return IRECV_E_INVALID_INPUT;
    case VPHONE_USB_SOCK_STATUS_UNSUPPORTED: return IRECV_E_UNSUPPORTED;
    default:                                 return IRECV_E_UNKNOWN_ERROR;
    }
}

static int clamp_poll_timeout_ms(uint64_t timeout_ms) {
    if (timeout_ms > (uint64_t)INT_MAX) {
        return INT_MAX;
    }
    return (int)timeout_ms;
}

static int sock_writev_all(int fd, struct iovec *iov, int iovcnt, unsigned int timeout_ms) {
    int idx = 0;
    int poll_tmo = clamp_poll_timeout_ms(timeout_ms ? (uint64_t)timeout_ms : 5000ULL);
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
        if (n == 0) return -1;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return -1;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLOUT;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, poll_tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) return -2;
    }
    return 0;
}

static int sock_read_all(int fd, void *buf, size_t len, unsigned int timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    int poll_tmo = clamp_poll_timeout_ms(timeout_ms ? (uint64_t)timeout_ms : 5000ULL);
    while (got < len) {
        ssize_t n = recv(fd, p + got, len - got, MSG_DONTWAIT);
        if (n > 0) {
            got += (size_t)n;
            continue;
        }
        if (n == 0) return -1;
        if (errno == EINTR) continue;
        if (errno != EAGAIN && errno != EWOULDBLOCK) return -1;
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, poll_tmo);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (pr == 0) return -2;
    }
    return 0;
}

static irecv_error_t rpc_roundtrip(int fd, uint32_t *seq, uint32_t op,
                                   const void *req_a, uint32_t req_a_len,
                                   const void *req_b, uint32_t req_b_len,
                                   unsigned int timeout_ms,
                                   int32_t *out_status,
                                   uint8_t **out_body, uint32_t *out_body_len) {
    if (fd < 0) return IRECV_E_NO_DEVICE;
    if (out_body) *out_body = NULL;
    if (out_body_len) *out_body_len = 0;

    uint32_t cur_seq = seq ? ++(*seq) : 1U;
    uint32_t total_req = req_a_len + req_b_len;
    if (total_req > VPHONE_USB_SOCK_MAX_BODY) return IRECV_E_INVALID_INPUT;

    vpus_hdr_t hdr;
    hdr.magic = VPHONE_USB_SOCK_MAGIC;
    hdr.version = VPHONE_USB_SOCK_VERSION;
    hdr.op = op;
    hdr.seq = cur_seq;
    hdr.status = 0;
    hdr.payload_len = total_req;

    uint64_t io_tmo_u64 = timeout_ms ? ((uint64_t)timeout_ms + 2000ULL) : 10000ULL;
    unsigned int io_tmo = (unsigned int)clamp_poll_timeout_ms(io_tmo_u64);
    struct iovec iov[3];
    int iovcnt = 0;
    iov[iovcnt].iov_base = &hdr;
    iov[iovcnt].iov_len = sizeof(hdr);
    iovcnt++;
    if (req_a && req_a_len > 0) {
        iov[iovcnt].iov_base = (void *)req_a;
        iov[iovcnt].iov_len = req_a_len;
        iovcnt++;
    }
    if (req_b && req_b_len > 0) {
        iov[iovcnt].iov_base = (void *)req_b;
        iov[iovcnt].iov_len = req_b_len;
        iovcnt++;
    }
    int wr = sock_writev_all(fd, iov, iovcnt, io_tmo);
    if (wr == -2) return IRECV_E_TIMEOUT;
    if (wr < 0) return IRECV_E_NO_DEVICE;

    vpus_hdr_t rhdr;
    int rr = sock_read_all(fd, &rhdr, sizeof(rhdr), io_tmo);
    if (rr == -2) return IRECV_E_TIMEOUT;
    if (rr < 0) return IRECV_E_NO_DEVICE;
    if (rhdr.magic != VPHONE_USB_SOCK_MAGIC ||
        rhdr.version != VPHONE_USB_SOCK_VERSION ||
        rhdr.op != op ||
        rhdr.seq != cur_seq ||
        rhdr.payload_len > VPHONE_USB_SOCK_MAX_BODY) {
        return IRECV_E_UNKNOWN_ERROR;
    }

    uint8_t *body = NULL;
    if (rhdr.payload_len > 0) {
        body = (uint8_t *)malloc(rhdr.payload_len);
        if (!body) return IRECV_E_OUT_OF_MEMORY;
        rr = sock_read_all(fd, body, rhdr.payload_len, io_tmo);
        if (rr < 0) {
            free(body);
            return (rr == -2) ? IRECV_E_TIMEOUT : IRECV_E_NO_DEVICE;
        }
    }

    if (out_status) *out_status = rhdr.status;
    if (out_body) {
        *out_body = body;
    } else {
        free(body);
    }
    if (out_body_len) *out_body_len = rhdr.payload_len;
    return IRECV_E_SUCCESS;
}

void vphone_usb_socket_set_path(const char *path) {
    pthread_mutex_lock(&g_usb_socket_path_mutex);
    if (path && path[0] != '\0') {
        size_t len = strlen(path);
        if (len < sizeof(g_usb_socket_override)) {
            memcpy(g_usb_socket_override, path, len + 1);
        } else {
            g_usb_socket_override[0] = '\0';
        }
    } else {
        g_usb_socket_override[0] = '\0';
    }
    pthread_mutex_unlock(&g_usb_socket_path_mutex);
}

bool vphone_usb_socket_copy_override_path(char *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) {
        return false;
    }
    out_buf[0] = '\0';

    pthread_mutex_lock(&g_usb_socket_path_mutex);
    bool copied = false;
    if (g_usb_socket_override[0] != '\0') {
        size_t len = strlen(g_usb_socket_override);
        if (len > 0 && len < out_cap) {
            memcpy(out_buf, g_usb_socket_override, len + 1);
            copied = true;
        }
    }
    pthread_mutex_unlock(&g_usb_socket_path_mutex);
    return copied;
}

bool vphone_usb_socket_copy_path(char *out_buf, size_t out_cap) {
    if (!out_buf || out_cap == 0) {
        return false;
    }
    out_buf[0] = '\0';

    pthread_mutex_lock(&g_usb_socket_path_mutex);
    const char *src = (g_usb_socket_override[0] != '\0') ? g_usb_socket_override : NULL;
    if (!src) {
        const char *env = getenv("VPHONE_USB_SOCKET");
        if (env && env[0] != '\0') {
            src = env;
        }
    }
    bool copied = false;
    if (src) {
        size_t len = strlen(src);
        if (len > 0 && len < out_cap) {
            memcpy(out_buf, src, len + 1);
            copied = true;
        }
    }
    pthread_mutex_unlock(&g_usb_socket_path_mutex);
    return copied;
}

const char *vphone_usb_socket_get_path(void) {
    static _Thread_local char tls_path[VPHONE_USB_SOCKET_PATH_MAX];
    return vphone_usb_socket_copy_path(tls_path, sizeof(tls_path)) ? tls_path : NULL;
}

/*
 * Connects `fd` to the socket at `path`. A path that does not fit `sun_path`
 * is reached through a symbolic link to its folder, made in a private (0700)
 * folder under /tmp and removed right after the call; the kernel follows the
 * link. A machine in a template build lives in
 * `.templates/.building-<key>-<uuid>/<key>/`, past the 104 bytes, and its
 * VirtualUSB socket is there. vphone-hv binds it the same way
 * (`vphone_hv_unix_bind`), as the Swift side does in
 * `VPhoneUnixSocket.withAddressablePath`.
 */
static int vphone_usb_socket_connect_path(int fd, const char *path) {
    struct sockaddr_un sa;
    memset(&sa, 0, sizeof(sa));
    sa.sun_family = AF_UNIX;
    size_t length = strlen(path);
    if (length < sizeof(sa.sun_path)) {
        memcpy(sa.sun_path, path, length + 1U);
        return connect(fd, (struct sockaddr *)&sa, sizeof(sa));
    }
    const char *slash = strrchr(path, '/');
    if (!slash || slash == path || slash[1] == '\0') return -1;
    char *folder_path = strndup(path, (size_t)(slash - path));
    if (!folder_path) return -1;
    char scratch[] = "/tmp/vphone.XXXXXX";
    int rc = -1;
    if (mkdtemp(scratch)) {
        char link[sizeof(scratch) + 2U];
        snprintf(link, sizeof(link), "%s/d", scratch);
        if (symlink(folder_path, link) == 0) {
            int n = snprintf(sa.sun_path, sizeof(sa.sun_path), "%s%s", link, slash);
            if (n > 0 && (size_t)n < sizeof(sa.sun_path)) {
                rc = connect(fd, (struct sockaddr *)&sa, sizeof(sa));
            }
            unlink(link);
        }
        rmdir(scratch);
    }
    free(folder_path);
    return rc;
}

int vphone_usb_socket_connect(const char *path) {
    if (!path || path[0] == '\0') return -1;

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
#ifdef SO_NOSIGPIPE
    int one = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
    int sock_buf = 512 * 1024;
    (void)setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sock_buf, sizeof(sock_buf));
    (void)setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &sock_buf, sizeof(sock_buf));
    if (vphone_usb_socket_connect_path(fd, path) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

void vphone_usb_socket_close(int fd) {
    if (fd >= 0) close(fd);
}

irecv_error_t vphone_usb_socket_get_info(int fd, uint32_t *seq, vphone_usb_sock_info_t *out_info) {
    if (!out_info) return IRECV_E_INVALID_INPUT;
    memset(out_info, 0, sizeof(*out_info));

    int32_t st = 0;
    uint8_t *body = NULL;
    uint32_t body_len = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_GET_INFO,
                                      NULL, 0, NULL, 0, 5000,
                                      &st, &body, &body_len);
    if (err != IRECV_E_SUCCESS) return err;
    if (st != VPHONE_USB_SOCK_STATUS_OK || !body || body_len < sizeof(*out_info)) {
        free(body);
        return (st != VPHONE_USB_SOCK_STATUS_OK) ? map_status(st) : IRECV_E_UNKNOWN_ERROR;
    }
    memcpy(out_info, body, sizeof(*out_info));
    out_info->serial_string[sizeof(out_info->serial_string) - 1U] = '\0';
    out_info->product_string[sizeof(out_info->product_string) - 1U] = '\0';
    free(body);
    return IRECV_E_SUCCESS;
}

int vphone_usb_socket_control_transfer(int fd, uint32_t *seq,
                                       uint8_t bm_request_type, uint8_t b_request,
                                       uint16_t w_value, uint16_t w_index,
                                       unsigned char *data, uint16_t w_length,
                                       unsigned int timeout_ms) {
    if (data == NULL) w_length = 0;
    int is_in = (bm_request_type & 0x80U) != 0U;

    vpus_ctrl_req_t req;
    req.bm_request_type = bm_request_type;
    req.b_request = b_request;
    req.w_value = w_value;
    req.w_index = w_index;
    req.w_length = w_length;
    req.timeout_ms = timeout_ms ? timeout_ms : 5000U;

    const void *out_ptr = (!is_in && w_length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && w_length > 0) ? (uint32_t)w_length : 0U;

    int32_t st = 0;
    uint8_t *body = NULL;
    uint32_t body_len = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_CONTROL_TRANSFER,
                                      &req, (uint32_t)sizeof(req), out_ptr, out_len,
                                      req.timeout_ms, &st, &body, &body_len);
    if (err != IRECV_E_SUCCESS) return (int)err;
    if (st != VPHONE_USB_SOCK_STATUS_OK) {
        free(body);
        return (int)map_status(st);
    }
    if (!body || body_len < sizeof(vpus_xfer_rep_t)) {
        free(body);
        return (int)IRECV_E_UNKNOWN_ERROR;
    }

    vpus_xfer_rep_t rep;
    memcpy(&rep, body, sizeof(rep));
    uint32_t transferred = rep.transferred;
    if (is_in && data && w_length > 0) {
        uint32_t avail = body_len - (uint32_t)sizeof(rep);
        if (transferred > avail) transferred = avail;
        if (transferred > w_length) transferred = w_length;
        if (transferred > 0) memcpy(data, body + sizeof(rep), transferred);
    }
    free(body);
    return (int)transferred;
}

irecv_error_t vphone_usb_socket_bulk_transfer(int fd, uint32_t *seq,
                                              unsigned char endpoint,
                                              unsigned char *data, int length,
                                              int *transferred, unsigned int timeout_ms) {
    if (transferred) *transferred = 0;
    if (length < 0) return IRECV_E_INVALID_INPUT;
    if (data == NULL && length > 0) return IRECV_E_INVALID_INPUT;
    int is_in = (endpoint & 0x80U) != 0U;

    vpus_bulk_req_t req;
    memset(&req, 0, sizeof(req));
    req.endpoint = endpoint;
    req.length = (uint32_t)length;
    req.timeout_ms = timeout_ms ? timeout_ms : 10000U;

    const void *out_ptr = (!is_in && length > 0) ? data : NULL;
    uint32_t out_len = (!is_in && length > 0) ? (uint32_t)length : 0U;

    int32_t st = 0;
    uint8_t *body = NULL;
    uint32_t body_len = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_BULK_TRANSFER,
                                      &req, (uint32_t)sizeof(req), out_ptr, out_len,
                                      req.timeout_ms, &st, &body, &body_len);
    if (err != IRECV_E_SUCCESS) return err;
    if (st != VPHONE_USB_SOCK_STATUS_OK) {
        free(body);
        return map_status(st);
    }
    if (!body || body_len < sizeof(vpus_xfer_rep_t)) {
        free(body);
        return IRECV_E_UNKNOWN_ERROR;
    }

    vpus_xfer_rep_t rep;
    memcpy(&rep, body, sizeof(rep));
    uint32_t xferred = rep.transferred;
    if (is_in && data && length > 0) {
        uint32_t avail = body_len - (uint32_t)sizeof(rep);
        if (xferred > avail) xferred = avail;
        if (xferred > (uint32_t)length) xferred = (uint32_t)length;
        if (xferred > 0) memcpy(data, body + sizeof(rep), xferred);
    }
    if (transferred) *transferred = (int)xferred;
    free(body);
    return IRECV_E_SUCCESS;
}

irecv_error_t vphone_usb_socket_reset(int fd, uint32_t *seq, unsigned int timeout_ms) {
    uint32_t tmo = timeout_ms ? timeout_ms : 2000U;
    int32_t st = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_RESET,
                                      &tmo, (uint32_t)sizeof(tmo), NULL, 0,
                                      tmo, &st, NULL, NULL);
    if (err != IRECV_E_SUCCESS) return err;
    return map_status(st);
}

irecv_error_t vphone_usb_socket_set_configuration(int fd, uint32_t *seq,
                                                  int configuration, unsigned int timeout_ms) {
    vpus_set_cfg_req_t req;
    req.configuration = (uint32_t)configuration;
    req.timeout_ms = timeout_ms ? timeout_ms : 5000U;
    int32_t st = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_SET_CONFIGURATION,
                                      &req, (uint32_t)sizeof(req), NULL, 0,
                                      req.timeout_ms, &st, NULL, NULL);
    if (err != IRECV_E_SUCCESS) return err;
    return (st == VPHONE_USB_SOCK_STATUS_OK) ? IRECV_E_SUCCESS : IRECV_E_USB_CONFIGURATION;
}

irecv_error_t vphone_usb_socket_set_interface(int fd, uint32_t *seq,
                                              int usb_interface, int usb_alt_interface,
                                              unsigned int timeout_ms) {
    vpus_set_intf_req_t req;
    req.interface_num = (uint32_t)usb_interface;
    req.alt_setting = (uint32_t)usb_alt_interface;
    req.timeout_ms = timeout_ms ? timeout_ms : 5000U;
    int32_t st = 0;
    irecv_error_t err = rpc_roundtrip(fd, seq, VPHONE_USB_SOCK_OP_SET_INTERFACE,
                                      &req, (uint32_t)sizeof(req), NULL, 0,
                                      req.timeout_ms, &st, NULL, NULL);
    if (err != IRECV_E_SUCCESS) return err;
    return (st == VPHONE_USB_SOCK_STATUS_OK) ? IRECV_E_SUCCESS : IRECV_E_USB_INTERFACE;
}

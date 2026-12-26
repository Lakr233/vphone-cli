#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_nbd_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* ---- URLs ---- */

static int hex_digit(char ch) {
    if (ch >= '0' && ch <= '9') return ch - '0';
    if (ch >= 'a' && ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' && ch <= 'F') return ch - 'A' + 10;
    return -1;
}

static bool url_decode(const char *s, size_t len, char *out, size_t cap) {
    size_t o = 0;
    for (size_t i = 0; i < len; i++) {
        char ch = s[i];
        if (ch == '%') {
            int hi = i + 2U < len ? hex_digit(s[i + 1U]) : -1;
            int lo = i + 2U < len ? hex_digit(s[i + 2U]) : -1;
            if (hi < 0 || lo < 0) return false;
            ch = (char)(hi * 16 + lo);
            i += 2U;
        }
        if (ch == '\0' || o + 1U >= cap) return false;
        out[o++] = ch;
    }
    out[o] = '\0';
    return true;
}

bool blkio_nbd_parse_endpoint(const char *s, size_t len, struct nbd_ep *ep) {
    static const char k_tcp[] = "nbd://", k_unix[] = "nbd+unix://";
    memset(ep, 0, sizeof(*ep));
    if (len > sizeof(k_unix) - 1U && memcmp(s, k_unix, sizeof(k_unix) - 1U) == 0) {
        s += sizeof(k_unix) - 1U;
        len -= sizeof(k_unix) - 1U;
        static const char k_sock[] = "?socket=";
        const char *q = memchr(s, '?', len);
        if (!q || *s != '/') return false;
        size_t qlen = len - (size_t)(q - s);
        if (qlen <= sizeof(k_sock) - 1U || memcmp(q, k_sock, sizeof(k_sock) - 1U) != 0) return false;
        if (!url_decode(s + 1, (size_t)(q - s) - 1U, ep->name, sizeof(ep->name))) return false;
        if (!url_decode(q + sizeof(k_sock) - 1U, qlen - (sizeof(k_sock) - 1U), ep->sock, sizeof(ep->sock)))
            return false;
        snprintf(ep->label, sizeof(ep->label), "unix:%s", ep->sock);
        return true;
    }
    if (len <= sizeof(k_tcp) - 1U || memcmp(s, k_tcp, sizeof(k_tcp) - 1U) != 0) return false;
    s += sizeof(k_tcp) - 1U;
    len -= sizeof(k_tcp) - 1U;
    const char *slash = memchr(s, '/', len);
    size_t auth = slash ? (size_t)(slash - s) : len;
    const char *host = s, *port = NULL;
    size_t hlen = auth, plen = 0;
    if (auth > 0U && s[0] == '[') {
        const char *end = memchr(s, ']', auth);
        if (!end) return false;
        host = s + 1;
        hlen = (size_t)(end - host);
        if (end + 1 < s + auth) {
            if (end[1] != ':') return false;
            port = end + 2;
        }
    } else {
        const char *colon = memchr(s, ':', auth);
        if (colon) {
            hlen = (size_t)(colon - s);
            port = colon + 1;
        }
    }
    if (port) plen = (size_t)(s + auth - port);
    if (hlen == 0U || (port && (plen == 0U || plen >= sizeof(ep->port)))) return false;
    if (!url_decode(host, hlen, ep->host, sizeof(ep->host))) return false;
    if (port) memcpy(ep->port, port, plen);
    else memcpy(ep->port, "10809", 6);
    if (slash && !url_decode(slash + 1, len - auth - 1U, ep->name, sizeof(ep->name))) return false;
    snprintf(ep->label, sizeof(ep->label), "%s:%s", ep->host, ep->port);
    return true;
}

/* ---- Connecting & Handshake ---- */

int blkio_nbd_wait_fd(int fd, short events, uint64_t deadline) {
    for (;;) {
        uint64_t now = blkio_now_ns();
        if (now >= deadline) return ETIMEDOUT;
        struct pollfd p = { .fd = fd, .events = events };
        int r = poll(&p, 1, (int)((deadline - now) / 1000000ULL) + 1);
        if (r > 0) return 0;
        if (r < 0 && errno != EINTR) return errno;
    }
}

static int io_exact(int fd, void *buf, size_t len, bool do_write, uint64_t deadline) {
    for (size_t done = 0; done < len;) {
        ssize_t r = do_write ? send(fd, (uint8_t *)buf + done, len - done, 0)
                             : recv(fd, (uint8_t *)buf + done, len - done, 0);
        if (r > 0) { done += (size_t)r; continue; }
        if (r == 0) return ECONNRESET;
        if (errno == EINTR) continue;
        if (errno != EAGAIN) return errno;
        int e = blkio_nbd_wait_fd(fd, do_write ? POLLOUT : POLLIN, deadline);
        if (e) return e;
    }
    return 0;
}

static int connect_fd(int fd, const struct sockaddr *sa, socklen_t salen, uint64_t deadline) {
    int one = 1, buf = NBD_SOCKBUF;
    (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (fcntl(fd, F_SETFL, O_NONBLOCK) != 0) return errno;
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    while (buf >= 256 * 1024 && setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buf, sizeof(buf)) != 0) buf /= 2;
    buf = NBD_SOCKBUF;
    while (buf >= 256 * 1024 && setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buf, sizeof(buf)) != 0) buf /= 2;
    if (sa->sa_family != AF_UNIX) {
        int idle = 3, intvl = 1, cnt = 4, drop = 6;
        (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
        (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof(idle));
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &intvl, sizeof(intvl));
        (void)setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &cnt, sizeof(cnt));
        /* A pulled cable must not cost the usual minutes of retransmission. */
        (void)setsockopt(fd, IPPROTO_TCP, TCP_RXT_CONNDROPTIME, &drop, sizeof(drop));
    }
    if (connect(fd, sa, salen) == 0) return 0;
    if (errno != EINPROGRESS) return errno;
    int e = blkio_nbd_wait_fd(fd, POLLOUT, deadline);
    if (e) return e;
    socklen_t l = sizeof(e);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &e, &l) != 0) return errno;
    return e;
}

static int ep_connect(const struct nbd_ep *ep, uint64_t deadline, int *out_fd) {
    if (ep->sock[0]) {
        struct sockaddr_un un = { .sun_family = AF_UNIX };
        memcpy(un.sun_path, ep->sock, strlen(ep->sock) + 1U);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return errno;
        int e = connect_fd(fd, (const struct sockaddr *)&un, (socklen_t)sizeof(un), deadline);
        if (e) close(fd);
        else *out_fd = fd;
        return e;
    }
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM }, *res = NULL;
    if (getaddrinfo(ep->host, ep->port, &hints, &res) != 0) return EHOSTUNREACH;
    int e = EHOSTUNREACH;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0) { e = errno; continue; }
        e = connect_fd(fd, ai->ai_addr, ai->ai_addrlen, deadline);
        if (e == 0) { *out_fd = fd; break; }
        close(fd);
    }
    freeaddrinfo(res);
    return e;
}

static int handshake(int fd, const char *name, struct nbd_info *out, uint64_t deadline) {
    uint8_t b[64];
    int e = io_exact(fd, b, 18, false, deadline);
    if (e) return e;
    uint16_t sflags = blkio_nbd_get16(b + 16);
    if (blkio_nbd_get64(b) != NBD_MAGIC || blkio_nbd_get64(b + 8) != NBD_OPTS_MAGIC ||
        !(sflags & NBD_FLAG_FIXED_NEWSTYLE)) {
        return EPROTO;
    }
    blkio_nbd_put32(b, NBD_FLAG_FIXED_NEWSTYLE | (sflags & NBD_FLAG_NO_ZEROES));
    if ((e = io_exact(fd, b, 4, true, deadline))) return e;

    /* Negotiate structured replies when supported so sparse servers can send OFFSET_HOLE descriptors
     * instead of zero-filled read payloads; fall back cleanly to simple replies on NBD_REP_ERR_UNSUP. */
    uint8_t sropt[16];
    blkio_nbd_put64(sropt, NBD_OPTS_MAGIC);
    blkio_nbd_put32(sropt + 8, NBD_OPT_STRUCTURED_REPLY);
    blkio_nbd_put32(sropt + 12, 0U);
    if ((e = io_exact(fd, sropt, sizeof(sropt), true, deadline))) return e;
    if ((e = io_exact(fd, b, 20, false, deadline))) return e;
    uint32_t sr_type = blkio_nbd_get32(b + 12), sr_len = blkio_nbd_get32(b + 16);
    if (blkio_nbd_get64(b) != NBD_REP_MAGIC || blkio_nbd_get32(b + 8) != NBD_OPT_STRUCTURED_REPLY || sr_len > 4096U) {
        return EPROTO;
    }
    uint8_t sr_data[4096];
    if ((e = io_exact(fd, sr_data, sr_len, false, deadline))) return e;
    bool structured = false;
    if (sr_type == NBD_REP_ACK) {
        if (sr_len != 0U) return EPROTO;
        structured = true;
    } else if (!(sr_type & 0x80000000U)) {
        return EPROTO;
    }

    /* No information request: in particular not BLOCK_SIZE, which would oblige us to align every
     * request to the server's preferred minimum. Without it the server has to take 512-byte I/O. */
    uint32_t nlen = (uint32_t)strlen(name);
    uint8_t opt[16 + 4 + NBD_NAME_MAX + 2];
    blkio_nbd_put64(opt, NBD_OPTS_MAGIC);
    blkio_nbd_put32(opt + 8, NBD_OPT_GO);
    blkio_nbd_put32(opt + 12, 4U + nlen + 2U);
    blkio_nbd_put32(opt + 16, nlen);
    memcpy(opt + 20, name, nlen);
    blkio_nbd_put16(opt + 20 + nlen, 0);
    if ((e = io_exact(fd, opt, 22U + nlen, true, deadline))) return e;

    bool have_export = false;
    *out = (struct nbd_info){ .max_block = 32U << 20, .structured_reply = structured };
    for (uint32_t replies = 0; replies < 64U; replies++) {
        if ((e = io_exact(fd, b, 20, false, deadline))) return e;
        uint32_t type = blkio_nbd_get32(b + 12), len = blkio_nbd_get32(b + 16);
        if (blkio_nbd_get64(b) != NBD_REP_MAGIC || blkio_nbd_get32(b + 8) != NBD_OPT_GO || len > 4096U) return EPROTO;
        uint8_t data[4096];
        if ((e = io_exact(fd, data, len, false, deadline))) return e;
        if (type & 0x80000000U) return ENOENT; /* The server refuses this export */
        if (type == NBD_REP_ACK) return have_export ? 0 : EPROTO;
        if (type != NBD_REP_INFO || len < 2U) return EPROTO;
        uint16_t info = blkio_nbd_get16(data);
        if (info == NBD_INFO_EXPORT) {
            if (len != 12U) return EPROTO;
            out->size = blkio_nbd_get64(data + 2);
            out->flags = blkio_nbd_get16(data + 10);
            have_export = true;
        } else if (info == NBD_INFO_BLOCK_SIZE) {
            if (len != 14U) return EPROTO;
            if (blkio_nbd_get32(data + 2) > BLKIO_SECTOR) return ENOTSUP;
            out->max_block = blkio_nbd_get32(data + 10);
        }
    }
    return EPROTO;
}

int blkio_nbd_open_conn(const struct nbd_ep *ep, struct nbd_info *info, uint64_t step_ms, int *out_fd) {
    int fd = -1, e = ep_connect(ep, blkio_now_ns() + step_ms * 1000000ULL, &fd);
    if (e) return e;
    e = handshake(fd, ep->name, info, blkio_now_ns() + step_ms * 1000000ULL);
    if (!e && (info->size < BLKIO_SECTOR || info->size > (1ULL << 46) || info->max_block < BLKIO_CHUNK_SIZE)) {
        e = EPROTO;
    }
    if (e) close(fd);
    else *out_fd = fd;
    return e;
}

#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

/*
 * NBD client: fixed newstyle handshake with NBD_OPT_GO, simple replies.
 *
 * A session is one connection, or several when the server advertises CAN_MULTI_CONN. Losing any of
 * them ends the whole session: everything unanswered goes back to the engine as BLKIO_RETRY and the
 * engine decides what to send again, and in which order, once the next session is up. This file
 * never reorders or repeats an operation by itself.
 *
 * Nothing read from the server is used as a length, an index or a pointer before it was checked.
 * Payload sizes come from our own request, never from the reply.
 */

#define NBD_MAGIC          0x4e42444d41474943ULL
#define NBD_OPTS_MAGIC     0x49484156454f5054ULL
#define NBD_REP_MAGIC      0x0003e889045565a9ULL
#define NBD_REQUEST_MAGIC  0x25609513U
#define NBD_REPLY_MAGIC    0x67446698U
enum {
    NBD_FLAG_FIXED_NEWSTYLE = 1, NBD_FLAG_NO_ZEROES = 2,
    NBD_OPT_GO = 7, NBD_REP_ACK = 1, NBD_REP_INFO = 3, NBD_INFO_EXPORT = 0, NBD_INFO_BLOCK_SIZE = 3,
    NBD_FLAG_HAS_FLAGS = 1, NBD_FLAG_READ_ONLY = 2, NBD_FLAG_SEND_FLUSH = 4, NBD_FLAG_SEND_FUA = 8,
    NBD_FLAG_SEND_TRIM = 32, NBD_FLAG_SEND_WRITE_ZEROES = 64, NBD_FLAG_CAN_MULTI_CONN = 256,
    NBD_CMD_READ = 0, NBD_CMD_WRITE = 1, NBD_CMD_DISC = 2, NBD_CMD_FLUSH = 3, NBD_CMD_TRIM = 4,
    NBD_CMD_WRITE_ZEROES = 6, NBD_CMD_FLAG_FUA = 1,
    NBD_EPERM = 1, NBD_EIO = 5, NBD_ENOMEM = 12, NBD_EINVAL = 22, NBD_ENOSPC = 28, NBD_ENOTSUP = 95,
    NBD_ESHUTDOWN = 108,
};

#define NBD_MAX_CONNS   8U
#define NBD_MAX_EPS     4U
#define NBD_SLOTS       256U
#define NBD_RX_BUF      (256U * 1024U)
#define NBD_NAME_MAX    1024U
#define NBD_SOCKBUF     (4 * 1024 * 1024)
#define NBD_STEP_MS     3000  /* One connect attempt or handshake step */
#define NBD_RETIRE_MS   250
#define NBD_EARLY_REPLY_MS 1000U /* How long a sender may take to note that a request has gone out */
#define NS_PER_S        1000000000ULL

struct nbd_ep {
    char host[256], port[16], sock[sizeof(((struct sockaddr_un *)0)->sun_path)], name[NBD_NAME_MAX];
    char label[320];
};

struct nbd_info {
    uint64_t size;
    uint16_t flags;
    uint32_t max_block;
};

struct nbd_slot {
    blkio_op_t *op;
    uint32_t    serial;
    bool        sent; /* Every byte of the request was handed to the kernel */
};

struct nbd;
struct nbd_conn {
    struct nbd     *n;
    int             fd, wake[2];
    pthread_t       rx, tx;
    pthread_cond_t  cond;
    struct nbd_slot slots[NBD_SLOTS];
    uint16_t        free_slots[NBD_SLOTS];
    uint32_t        nfree, serial;
    blkio_op_list_t queue[2]; /* [0]: requests without payload, [1]: writes */
    blkio_op_t     *cur;      /* Being sent */
    uint32_t        cur_slot;
    uint8_t         hdr[28];
    size_t          cur_sent;
    bool            tx_busy, tx_stalled;
    uint32_t        outstanding;
    uint64_t        busy_since, last_reply;
    uint8_t        *rxbuf;
    uint32_t        rx_head, rx_tail;
};

struct nbd {
    blkio_backend_t base;
    blkio_events_t  ev;
    pthread_mutex_t lock;
    pthread_cond_t  mgr_cond;
    pthread_t       mgr;
    bool            mgr_running, stopping, closing, up, broken;
    uint64_t        gen, outage_start, closing_at, session_start, session_replies, reconnects;
    uint64_t        connect_timeout_ns, reconnect_timeout_ns, io_timeout_ns;
    uint16_t        need_flags;
    uint32_t        want_conns;
    struct nbd_ep   eps[NBD_MAX_EPS];
    uint32_t        neps, cur_ep;
    struct nbd_conn conns[NBD_MAX_CONNS];
    uint32_t        nconns;
};

static void     put16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void     put32(uint8_t *p, uint32_t v) { put16(p, (uint16_t)(v >> 16)); put16(p + 2, (uint16_t)v); }
static void     put64(uint8_t *p, uint64_t v) { put32(p, (uint32_t)(v >> 32)); put32(p + 4, (uint32_t)v); }
static uint16_t get16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t get32(const uint8_t *p) { return ((uint32_t)get16(p) << 16) | get16(p + 2); }
static uint64_t get64(const uint8_t *p) { return ((uint64_t)get32(p) << 32) | get32(p + 4); }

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

static bool parse_endpoint(const char *s, size_t len, struct nbd_ep *ep) {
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
        if (!url_decode(q + sizeof(k_sock) - 1U, qlen - (sizeof(k_sock) - 1U), ep->sock, sizeof(ep->sock))) return false;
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

/* ---- Connecting ---- */

static int wait_fd(int fd, short events, uint64_t deadline) {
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
        int e = wait_fd(fd, do_write ? POLLOUT : POLLIN, deadline);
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
    int e = wait_fd(fd, POLLOUT, deadline);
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
    uint16_t sflags = get16(b + 16);
    if (get64(b) != NBD_MAGIC || get64(b + 8) != NBD_OPTS_MAGIC || !(sflags & NBD_FLAG_FIXED_NEWSTYLE)) return EPROTO;
    put32(b, NBD_FLAG_FIXED_NEWSTYLE | (sflags & NBD_FLAG_NO_ZEROES));
    if ((e = io_exact(fd, b, 4, true, deadline))) return e;

    /* No information request: in particular not BLOCK_SIZE, which would oblige us to align every
     * request to the server's preferred minimum. Without it the server has to take 512-byte I/O. */
    uint32_t nlen = (uint32_t)strlen(name);
    uint8_t opt[16 + 4 + NBD_NAME_MAX + 2];
    put64(opt, NBD_OPTS_MAGIC);
    put32(opt + 8, NBD_OPT_GO);
    put32(opt + 12, 4U + nlen + 2U);
    put32(opt + 16, nlen);
    memcpy(opt + 20, name, nlen);
    put16(opt + 20 + nlen, 0);
    if ((e = io_exact(fd, opt, 22U + nlen, true, deadline))) return e;

    bool have_export = false;
    *out = (struct nbd_info){ .max_block = 32U << 20 };
    for (uint32_t replies = 0; replies < 64U; replies++) {
        if ((e = io_exact(fd, b, 20, false, deadline))) return e;
        uint32_t type = get32(b + 12), len = get32(b + 16);
        if (get64(b) != NBD_REP_MAGIC || get32(b + 8) != NBD_OPT_GO || len > 4096U) return EPROTO;
        uint8_t data[4096];
        if ((e = io_exact(fd, data, len, false, deadline))) return e;
        if (type & 0x80000000U) return ENOENT; /* The server refuses this export */
        if (type == NBD_REP_ACK) return have_export ? 0 : EPROTO;
        if (type != NBD_REP_INFO || len < 2U) return EPROTO;
        uint16_t info = get16(data);
        if (info == NBD_INFO_EXPORT) {
            if (len != 12U) return EPROTO;
            out->size = get64(data + 2);
            out->flags = get16(data + 10);
            have_export = true;
        } else if (info == NBD_INFO_BLOCK_SIZE) {
            if (len != 14U) return EPROTO;
            if (get32(data + 2) > BLKIO_SECTOR) return ENOTSUP;
            out->max_block = get32(data + 10);
        }
    }
    return EPROTO;
}

static int open_conn(const struct nbd_ep *ep, struct nbd_info *info, uint64_t step_ms, int *out_fd) {
    int fd = -1, e = ep_connect(ep, blkio_now_ns() + step_ms * 1000000ULL, &fd);
    if (e) return e;
    e = handshake(fd, ep->name, info, blkio_now_ns() + step_ms * 1000000ULL);
    if (!e && (info->size < BLKIO_SECTOR || info->size > (1ULL << 46) || info->max_block < BLKIO_CHUNK_SIZE)) e = EPROTO;
    if (e) close(fd);
    else *out_fd = fd;
    return e;
}

/* ---- Sending ---- */

static void conn_wake(struct nbd_conn *c) {
    ssize_t r = write(c->wake[1], "", 1);
    (void)r;
}

static void session_break_locked(struct nbd *n, const char *why) {
    if (n->broken || !n->up) return;
    n->broken = true;
    if (!n->stopping) BLKIO_LOG("connection to %s lost: %s\n", n->eps[n->cur_ep].label, why);
    for (uint32_t i = 0; i < n->nconns; i++) {
        pthread_cond_broadcast(&n->conns[i].cond);
        conn_wake(&n->conns[i]);
    }
    pthread_cond_broadcast(&n->mgr_cond);
}

static bool tx_pick_locked(struct nbd_conn *c) {
    if (c->cur) return true;
    blkio_op_t *op = TAILQ_FIRST(&c->queue[0]);
    uint32_t q = op ? 0U : 1U;
    if (!op) op = TAILQ_FIRST(&c->queue[1]);
    if (!op || c->nfree == 0U) return false;
    TAILQ_REMOVE(&c->queue[q], op, link);
    uint32_t s = c->free_slots[--c->nfree];
    c->slots[s] = (struct nbd_slot){ .op = op, .serial = ++c->serial };
    static const uint8_t k_cmd[] = {
        [VPHONE_BLKIO_READ] = NBD_CMD_READ, [VPHONE_BLKIO_WRITE] = NBD_CMD_WRITE,
        [VPHONE_BLKIO_FLUSH] = NBD_CMD_FLUSH, [VPHONE_BLKIO_TRIM] = NBD_CMD_TRIM,
        [VPHONE_BLKIO_WRITE_ZEROES] = NBD_CMD_WRITE_ZEROES,
    };
    put32(c->hdr, NBD_REQUEST_MAGIC);
    put16(c->hdr + 4, op->fua ? NBD_CMD_FLAG_FUA : 0);
    put16(c->hdr + 6, k_cmd[op->kind]);
    put64(c->hdr + 8, ((uint64_t)c->slots[s].serial << 32) | s);
    put64(c->hdr + 16, op->kind == VPHONE_BLKIO_FLUSH ? 0ULL : op->offset);
    put32(c->hdr + 24, op->kind == VPHONE_BLKIO_FLUSH ? 0U : op->length);
    c->cur = op;
    c->cur_slot = s;
    c->cur_sent = 0;
    return true;
}

/* Sends queued requests. Only one thread at a time owns the socket's send side (tx_busy). A thread
 * that may not block leaves the rest to the connection's sender thread. */
static void tx_run_locked(struct nbd_conn *c, bool may_block) {
    struct nbd *n = c->n;
    if (c->tx_busy) return;
    c->tx_busy = true;
    while (!n->broken && tx_pick_locked(c)) {
        blkio_op_t *op = c->cur;
        struct iovec v[BLKIO_OP_PARTS + 1U];
        uint32_t nv = 0;
        size_t skip = c->cur_sent, total = sizeof(c->hdr);
        if (skip < sizeof(c->hdr)) v[nv++] = (struct iovec){ c->hdr + skip, sizeof(c->hdr) - skip };
        skip = skip > sizeof(c->hdr) ? skip - sizeof(c->hdr) : 0U;
        if (op->kind == VPHONE_BLKIO_WRITE) {
            total += op->length;
            for (uint32_t i = 0; i < op->iovcnt; i++) {
                size_t l = op->iov[i].iov_len;
                if (skip >= l) { skip -= l; continue; }
                v[nv++] = (struct iovec){ (uint8_t *)op->iov[i].iov_base + skip, l - skip };
                skip = 0;
            }
        }
        pthread_mutex_unlock(&n->lock);
        ssize_t r = writev(c->fd, v, (int)nv);
        int e = r < 0 ? errno : 0;
        if (e == EAGAIN && may_block) {
            struct pollfd p = { .fd = c->fd, .events = POLLOUT };
            (void)poll(&p, 1, 200); /* Short, so that a broken session is noticed */
        }
        pthread_mutex_lock(&n->lock);
        if (r > 0) {
            c->cur_sent += (size_t)r;
            if (c->cur_sent == total) {
                c->slots[c->cur_slot].sent = true;
                c->cur = NULL;
            }
        } else if (e == EAGAIN) {
            if (!may_block) { c->tx_stalled = true; break; }
        } else if (e != EINTR) {
            session_break_locked(n, strerror(e ? e : EPIPE));
        }
        pthread_cond_broadcast(&c->cond); /* A receiver may be waiting for "sent" */
    }
    c->tx_busy = false;
    pthread_cond_broadcast(&c->cond);
}

static bool tx_has_work_locked(const struct nbd_conn *c) {
    return c->cur || (c->nfree > 0U && (TAILQ_FIRST(&c->queue[0]) || TAILQ_FIRST(&c->queue[1])));
}

static void *tx_main(void *arg) {
    struct nbd_conn *c = arg;
    struct nbd *n = c->n;
    blkio_thread_setup("vphone-nbd-tx");
    pthread_mutex_lock(&n->lock);
    while (!n->broken) {
        if (c->tx_busy || !tx_has_work_locked(c)) {
            pthread_cond_wait(&c->cond, &n->lock);
            continue;
        }
        c->tx_stalled = false;
        tx_run_locked(c, true);
    }
    pthread_mutex_unlock(&n->lock);
    return NULL;
}

static void nbd_submit(blkio_backend_t *be, blkio_op_t *op) {
    struct nbd *n = (struct nbd *)be;
    pthread_mutex_lock(&n->lock);
    if (!n->up || n->broken || op->gen != n->gen) {
        pthread_mutex_unlock(&n->lock);
        n->ev.op_done(n->ev.ctx, op, BLKIO_RETRY);
        return;
    }
    struct nbd_conn *c = &n->conns[0];
    for (uint32_t i = 1; i < n->nconns; i++) {
        if (n->conns[i].outstanding < c->outstanding) c = &n->conns[i];
    }
    bool payload = op->kind == VPHONE_BLKIO_WRITE;
    TAILQ_INSERT_TAIL(&c->queue[payload ? 1 : 0], op, link);
    if (c->outstanding++ == 0U) c->busy_since = blkio_now_ns();
    if (!payload && !c->tx_busy && !c->tx_stalled) tx_run_locked(c, false);
    if (tx_has_work_locked(c)) pthread_cond_broadcast(&c->cond);
    pthread_mutex_unlock(&n->lock);
}

/* ---- Receiving ---- */

static void drain_wake(struct nbd_conn *c) {
    uint8_t junk[64];
    while (read(c->wake[0], junk, sizeof(junk)) > 0) {}
}

/* Waits until the socket is readable. Returns false when the session ended. */
static bool rx_wait(struct nbd_conn *c) {
    struct nbd *n = c->n;
    for (;;) {
        pthread_mutex_lock(&n->lock);
        bool busy = c->outstanding > 0U, broken = n->broken;
        if (!broken && busy) {
            uint64_t now = blkio_now_ns(), since = c->last_reply > c->busy_since ? c->last_reply : c->busy_since;
            if (now > since && now - since > n->io_timeout_ns) {
                session_break_locked(n, "no reply within the I/O timeout");
                broken = true;
            }
        }
        pthread_mutex_unlock(&n->lock);
        if (broken) return false;
        struct pollfd p[2] = { { .fd = c->fd, .events = POLLIN }, { .fd = c->wake[0], .events = POLLIN } };
        int r = poll(p, 2, busy ? 1000 : 5000);
        if (r > 0 && p[1].revents) drain_wake(c);
        if (r > 0 && p[0].revents) return true;
    }
}

static bool rx_some(struct nbd_conn *c, void *buf, size_t cap, size_t *got) {
    for (;;) {
        ssize_t r = recv(c->fd, buf, cap, 0);
        if (r > 0) { *got = (size_t)r; return true; }
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && errno == EAGAIN) {
            if (!rx_wait(c)) return false;
            continue;
        }
        const char *why = r == 0 ? "closed by the server" : strerror(errno);
        pthread_mutex_lock(&c->n->lock);
        session_break_locked(c->n, why);
        pthread_mutex_unlock(&c->n->lock);
        return false;
    }
}

static bool rx_exact(struct nbd_conn *c, uint8_t *dst, size_t len) {
    while (len > 0U) {
        uint32_t avail = c->rx_tail - c->rx_head;
        if (avail > 0U) {
            size_t k = avail < len ? avail : len;
            memcpy(dst, c->rxbuf + c->rx_head, k);
            c->rx_head += (uint32_t)k;
            dst += k;
            len -= k;
            continue;
        }
        size_t got = 0;
        if (len >= 32U * 1024U) { /* Large payload: straight into its buffer */
            if (!rx_some(c, dst, len, &got)) return false;
            dst += got;
            len -= got;
        } else {
            if (!rx_some(c, c->rxbuf, NBD_RX_BUF, &got)) return false;
            c->rx_head = 0U;
            c->rx_tail = (uint32_t)got;
        }
    }
    return true;
}

static int reply_errno(uint32_t v) {
    switch (v) {
    case 0U: return 0;
    case NBD_EPERM: return EPERM;
    case NBD_ENOMEM: return ENOMEM;
    case NBD_EINVAL: return EINVAL;
    case NBD_ENOSPC: return ENOSPC;
    case NBD_ENOTSUP: return ENOTSUP;
    default: return EIO;
    }
}

static void *rx_main(void *arg) {
    struct nbd_conn *c = arg;
    struct nbd *n = c->n;
    blkio_thread_setup("vphone-nbd-rx");
    uint8_t h[16];
    while (rx_exact(c, h, sizeof(h))) {
        uint64_t cookie = get64(h + 8);
        uint32_t s = (uint32_t)cookie, code = get32(h + 4);
        pthread_mutex_lock(&n->lock);
        struct nbd_slot *sl = s < NBD_SLOTS ? &c->slots[s] : NULL;
        bool known = get32(h) == NBD_REPLY_MAGIC && sl && sl->op && sl->serial == (uint32_t)(cookie >> 32);
        /* A reply may overtake the sender's bookkeeping, but never the request itself. The condition is
         * shared, so being woken says nothing about the sender; only time does. */
        uint64_t limit = 0ULL;
        while (known && !sl->sent && c->tx_busy && c->cur_slot == s && c->cur == sl->op && !n->broken) {
            uint64_t now = blkio_now_ns();
            if (limit == 0ULL) limit = now + NBD_EARLY_REPLY_MS * 1000000ULL;
            if (now >= limit) break;
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 50L * 1000000L };
            (void)pthread_cond_timedwait_relative_np(&c->cond, &n->lock, &ts);
        }
        if (n->broken || !known || !sl->sent) {
            session_break_locked(n, "malformed reply");
            pthread_mutex_unlock(&n->lock);
            break;
        }
        blkio_op_t *op = sl->op;
        if (code == NBD_ESHUTDOWN) {
            session_break_locked(n, "server is shutting down");
            pthread_mutex_unlock(&n->lock);
            break;
        }
        pthread_mutex_unlock(&n->lock);
        bool ok = true;
        if (op->kind == VPHONE_BLKIO_READ && code == 0U) {
            for (uint32_t i = 0; ok && i < op->iovcnt; i++) ok = rx_exact(c, op->iov[i].iov_base, op->iov[i].iov_len);
        }
        if (!ok) break;
        pthread_mutex_lock(&n->lock);
        sl->op = NULL;
        bool starved = c->nfree == 0U;
        c->free_slots[c->nfree++] = (uint16_t)s;
        c->outstanding--;
        c->last_reply = blkio_now_ns();
        n->session_replies++;
        if (starved) pthread_cond_broadcast(&c->cond);
        pthread_mutex_unlock(&n->lock);
        n->ev.op_done(n->ev.ctx, op, reply_errno(code));
    }
    /* The server executes what it already received. Let it finish and close, so that nothing from
     * this connection can land after the same writes are sent again on the next one. */
    (void)shutdown(c->fd, SHUT_WR);
    uint64_t deadline = blkio_now_ns() + NBD_RETIRE_MS * 1000000ULL;
    for (;;) {
        ssize_t r = recv(c->fd, c->rxbuf, NBD_RX_BUF, 0);
        if (r > 0 && blkio_now_ns() < deadline) continue;
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && errno == EAGAIN && wait_fd(c->fd, POLLIN, deadline) == 0) continue;
        break;
    }
    return NULL;
}

/* ---- Sessions ---- */

static void conn_init(struct nbd *n, struct nbd_conn *c, int fd) {
    /* serial keeps counting across sessions, so a cookie of an old one never matches. */
    c->n = n;
    c->fd = fd;
    c->cur = NULL;
    c->cur_sent = 0;
    c->tx_busy = c->tx_stalled = false;
    c->outstanding = c->rx_head = c->rx_tail = c->nfree = 0U;
    c->busy_since = c->last_reply = 0ULL;
    memset(c->slots, 0, sizeof(c->slots));
    drain_wake(c);
    for (uint32_t i = 0; i < NBD_SLOTS; i++) c->free_slots[c->nfree++] = (uint16_t)(NBD_SLOTS - 1U - i);
    TAILQ_INIT(&c->queue[0]);
    TAILQ_INIT(&c->queue[1]);
}

static void close_hard(int fd) {
    /* Unsent data must not be retransmitted behind the back of the next session. */
    struct linger lg = { .l_onoff = 1, .l_linger = 0 };
    (void)setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
    close(fd);
}

static int session_open(struct nbd *n, bool first) {
    const struct nbd_ep *ep = &n->eps[n->cur_ep];
    struct nbd_info info;
    int fds[NBD_MAX_CONNS];
    int e = open_conn(ep, &info, NBD_STEP_MS, &fds[0]);
    if (e) return e;
    uint32_t nc = 1;
    uint16_t f = info.flags;
    if (first) {
        n->base.size = info.size;
        n->base.max_io = info.max_block;
        n->base.read_only = (f & NBD_FLAG_READ_ONLY) != 0;
        n->base.can_flush = (f & NBD_FLAG_SEND_FLUSH) != 0;
        n->base.can_fua = (f & NBD_FLAG_SEND_FUA) != 0;
        n->base.can_trim = (f & NBD_FLAG_SEND_TRIM) != 0;
        n->base.can_zero = (f & NBD_FLAG_SEND_WRITE_ZEROES) != 0;
        n->need_flags = f & (NBD_FLAG_SEND_FLUSH | NBD_FLAG_SEND_FUA | NBD_FLAG_SEND_TRIM | NBD_FLAG_SEND_WRITE_ZEROES);
    } else if (info.size != n->base.size || (f & n->need_flags) != n->need_flags || info.max_block < n->base.max_io ||
               ((f & NBD_FLAG_READ_ONLY) && !n->base.read_only)) {
        BLKIO_LOG("%s serves a different export (size or capabilities changed), not using it\n", ep->label);
        close(fds[0]);
        return EPROTO;
    }
    if (n->want_conns > 1U && !(f & NBD_FLAG_CAN_MULTI_CONN)) {
        if (first) BLKIO_LOG("%s does not advertise CAN_MULTI_CONN, using one connection\n", ep->label);
    } else {
        for (; nc < n->want_conns; nc++) {
            struct nbd_info more;
            if (open_conn(ep, &more, 1500, &fds[nc]) != 0) break;
            if (more.size != info.size || more.flags != info.flags) { close(fds[nc]); break; }
        }
        if (nc < n->want_conns) BLKIO_LOG("%s accepted %u of %u connections\n", ep->label, nc, n->want_conns);
    }
    for (uint32_t i = 0; i < nc; i++) conn_init(n, &n->conns[i], fds[i]);
    n->nconns = nc;
    n->base.nconn = nc;
    return 0;
}

static void session_run(struct nbd *n) {
    pthread_mutex_lock(&n->lock);
    n->broken = false;
    n->up = true;
    n->gen++;
    n->session_start = blkio_now_ns();
    n->session_replies = 0U;
    uint64_t gen = n->gen;
    for (uint32_t i = 0; i < n->nconns; i++) {
        struct nbd_conn *c = &n->conns[i];
        if (pthread_create(&c->rx, NULL, rx_main, c) != 0 || pthread_create(&c->tx, NULL, tx_main, c) != 0) {
            BLKIO_LOG("cannot start a connection thread\n");
            abort();
        }
    }
    pthread_mutex_unlock(&n->lock);
    n->ev.up(n->ev.ctx, gen);
}

static void session_teardown(struct nbd *n) {
    n->ev.down(n->ev.ctx);
    blkio_op_list_t back = TAILQ_HEAD_INITIALIZER(back);
    for (uint32_t i = 0; i < n->nconns; i++) {
        struct nbd_conn *c = &n->conns[i];
        pthread_join(c->tx, NULL);
        pthread_join(c->rx, NULL);
        pthread_mutex_lock(&n->lock);
        while (c->tx_busy) pthread_cond_wait(&c->cond, &n->lock);
        close_hard(c->fd);
        c->fd = -1;
        for (uint32_t s = 0; s < NBD_SLOTS; s++) {
            if (c->slots[s].op) TAILQ_INSERT_TAIL(&back, c->slots[s].op, link);
            c->slots[s].op = NULL;
        }
        TAILQ_CONCAT(&back, &c->queue[0], link);
        TAILQ_CONCAT(&back, &c->queue[1], link);
        pthread_mutex_unlock(&n->lock);
    }
    blkio_op_t *op;
    while ((op = TAILQ_FIRST(&back))) {
        TAILQ_REMOVE(&back, op, link);
        n->ev.op_done(n->ev.ctx, op, BLKIO_RETRY);
    }
}

static void sleep_locked(struct nbd *n, uint64_t ms) {
    struct timespec ts = { .tv_sec = (time_t)(ms / 1000ULL), .tv_nsec = (long)(ms % 1000ULL) * 1000000L };
    (void)pthread_cond_timedwait_relative_np(&n->mgr_cond, &n->lock, &ts);
}

static bool outage_over_limit_locked(struct nbd *n) {
    uint64_t limit = n->reconnect_timeout_ns, since = n->outage_start;
    if (limit == UINT64_MAX && n->closing) {
        limit = 120ULL * NS_PER_S;
        since = n->closing_at > since ? n->closing_at : since;
    }
    return limit != UINT64_MAX && blkio_now_ns() - since > limit;
}

static void *mgr_main(void *arg) {
    struct nbd *n = arg;
    pthread_setname_np("vphone-nbd-mgr");
    session_run(n);
    pthread_mutex_lock(&n->lock);
    for (;;) {
        while (!n->broken && !n->stopping) pthread_cond_wait(&n->mgr_cond, &n->lock);
        if (n->stopping) break;
        uint64_t now = blkio_now_ns();
        /* A session that never answered anything does not end the outage before it. */
        bool useful = n->session_replies > 0U || now - n->session_start > 5ULL * NS_PER_S;
        if (useful || n->outage_start == 0ULL) n->outage_start = now;
        if (!useful) n->cur_ep = (n->cur_ep + 1U) % n->neps;
        n->up = false;
        pthread_mutex_unlock(&n->lock);
        session_teardown(n);
        pthread_mutex_lock(&n->lock);
        uint32_t tries = 0;
        uint64_t delay = useful ? 0ULL : 100ULL;
        bool connected = false;
        while (!n->stopping && !outage_over_limit_locked(n)) {
            if (delay) sleep_locked(n, delay);
            if (n->stopping) break;
            pthread_mutex_unlock(&n->lock);
            int e = session_open(n, false);
            pthread_mutex_lock(&n->lock);
            if (!e) { connected = true; break; }
            if (tries < n->neps) BLKIO_LOG("cannot connect to %s: %s\n", n->eps[n->cur_ep].label, strerror(e));
            n->cur_ep = (n->cur_ep + 1U) % n->neps;
            /* Every endpoint gets one immediate attempt before any waiting. */
            if (++tries >= n->neps) delay = delay == 0ULL ? 50ULL : (delay < 1000ULL ? delay * 2ULL : 1000ULL);
        }
        if (!connected) {
            bool gave_up = !n->stopping;
            pthread_mutex_unlock(&n->lock);
            if (gave_up) {
                BLKIO_LOG("no server for %llu s, giving up\n",
                          (unsigned long long)((blkio_now_ns() - n->outage_start) / NS_PER_S));
                n->ev.failed(n->ev.ctx, ETIMEDOUT);
            }
            pthread_mutex_lock(&n->lock);
            while (!n->stopping) pthread_cond_wait(&n->mgr_cond, &n->lock);
            break;
        }
        n->reconnects++;
        BLKIO_LOG("connected to %s after %llu ms\n", n->eps[n->cur_ep].label,
                  (unsigned long long)((blkio_now_ns() - n->outage_start) / 1000000ULL));
        pthread_mutex_unlock(&n->lock);
        session_run(n);
        pthread_mutex_lock(&n->lock);
    }
    bool up = n->up;
    if (up) {
        for (uint32_t i = 0; i < n->nconns && !n->broken; i++) {
            struct nbd_conn *c = &n->conns[i];
            if (c->outstanding || c->tx_busy || c->cur) continue;
            uint8_t disc[28] = { 0 };
            put32(disc, NBD_REQUEST_MAGIC);
            put16(disc + 6, NBD_CMD_DISC);
            (void)send(c->fd, disc, sizeof(disc), 0);
        }
        session_break_locked(n, "closing");
        n->up = false;
    }
    pthread_mutex_unlock(&n->lock);
    if (up) session_teardown(n);
    return NULL;
}

/* ---- Backend interface ---- */

static void nbd_start(blkio_backend_t *be, const blkio_events_t *ev) {
    struct nbd *n = (struct nbd *)be;
    n->ev = *ev;
    if (pthread_create(&n->mgr, NULL, mgr_main, n) != 0) {
        BLKIO_LOG("cannot start the connection thread\n");
        abort();
    }
    n->mgr_running = true;
}

static void nbd_closing(blkio_backend_t *be) {
    struct nbd *n = (struct nbd *)be;
    pthread_mutex_lock(&n->lock);
    n->closing = true;
    n->closing_at = blkio_now_ns();
    pthread_cond_broadcast(&n->mgr_cond);
    pthread_mutex_unlock(&n->lock);
}

static uint64_t nbd_reconnects(blkio_backend_t *be) {
    struct nbd *n = (struct nbd *)be;
    pthread_mutex_lock(&n->lock);
    uint64_t v = n->reconnects;
    pthread_mutex_unlock(&n->lock);
    return v;
}

static void nbd_destroy(blkio_backend_t *be) {
    struct nbd *n = (struct nbd *)be;
    if (n->mgr_running) {
        pthread_mutex_lock(&n->lock);
        n->stopping = true;
        pthread_cond_broadcast(&n->mgr_cond);
        pthread_mutex_unlock(&n->lock);
        pthread_join(n->mgr, NULL);
    } else {
        for (uint32_t i = 0; i < n->nconns; i++) close(n->conns[i].fd);
    }
    for (uint32_t i = 0; i < NBD_MAX_CONNS; i++) {
        if (n->conns[i].wake[0] >= 0) { close(n->conns[i].wake[0]); close(n->conns[i].wake[1]); }
        free(n->conns[i].rxbuf);
        pthread_cond_destroy(&n->conns[i].cond);
    }
    pthread_cond_destroy(&n->mgr_cond);
    pthread_mutex_destroy(&n->lock);
    free(n);
}

blkio_backend_t *blkio_nbd_open(const char *url, bool read_only, const vphone_blkio_options_t *o,
                                char *err, size_t err_cap) {
    struct nbd *n = blkio_xcalloc(sizeof(*n));
    pthread_mutex_init(&n->lock, NULL);
    pthread_cond_init(&n->mgr_cond, NULL);
    for (uint32_t i = 0; i < NBD_MAX_CONNS; i++) {
        pthread_cond_init(&n->conns[i].cond, NULL);
        n->conns[i].wake[0] = n->conns[i].wake[1] = -1;
    }
    n->want_conns = o->nbd_connections ? o->nbd_connections : 1U;
    if (n->want_conns > NBD_MAX_CONNS) n->want_conns = NBD_MAX_CONNS;
    n->connect_timeout_ns = (o->connect_timeout_s ? o->connect_timeout_s : 10U) * NS_PER_S;
    n->reconnect_timeout_ns = o->reconnect_timeout_s == UINT32_MAX ? UINT64_MAX
                            : (o->reconnect_timeout_s ? o->reconnect_timeout_s : 120U) * NS_PER_S;
    n->io_timeout_ns = (o->io_timeout_s ? o->io_timeout_s : 30U) * NS_PER_S;

    for (const char *p = url; *p;) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        if (n->neps == NBD_MAX_EPS || !parse_endpoint(p, len, &n->eps[n->neps])) {
            snprintf(err, err_cap, "invalid NBD address '%.*s'", (int)len, p);
            goto fail;
        }
        n->neps++;
        p += len + (comma ? 1U : 0U);
    }
    if (n->neps == 0U) {
        snprintf(err, err_cap, "no NBD address");
        goto fail;
    }
    for (uint32_t i = 0; i < n->want_conns; i++) {
        n->conns[i].rxbuf = malloc(NBD_RX_BUF);
        if (!n->conns[i].rxbuf || pipe(n->conns[i].wake) != 0) {
            snprintf(err, err_cap, "out of resources");
            goto fail;
        }
        for (int k = 0; k < 2; k++) {
            (void)fcntl(n->conns[i].wake[k], F_SETFL, O_NONBLOCK);
            (void)fcntl(n->conns[i].wake[k], F_SETFD, FD_CLOEXEC);
        }
    }
    uint64_t deadline = blkio_now_ns() + n->connect_timeout_ns;
    int e = 0;
    for (;;) {
        e = session_open(n, true);
        if (!e || blkio_now_ns() >= deadline) break;
        n->cur_ep = (n->cur_ep + 1U) % n->neps;
        if (n->cur_ep == 0U) usleep(100000);
    }
    if (e) {
        snprintf(err, err_cap, "cannot open %s: %s", url, strerror(e));
        goto fail;
    }
    if (n->base.read_only && !read_only) {
        snprintf(err, err_cap, "%s is read-only", n->eps[n->cur_ep].label);
        goto fail;
    }
    n->base.read_only = read_only;
    n->base.submit = nbd_submit;
    n->base.start = nbd_start;
    n->base.closing = nbd_closing;
    n->base.reconnects = nbd_reconnects;
    n->base.destroy = nbd_destroy;
    return &n->base;

fail:
    nbd_destroy(&n->base);
    return NULL;
}

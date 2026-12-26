#define _DARWIN_C_SOURCE
#include "vphone_hv_blkio_nbd_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/*
 * NBD client: fixed newstyle handshake with NBD_OPT_STRUCTURED_REPLY and NBD_OPT_GO.
 *
 * A session is one connection, or several when the server advertises CAN_MULTI_CONN. Losing any of
 * them ends the whole session: everything unanswered goes back to the engine as BLKIO_RETRY and the
 * engine decides what to send again, and in which order, once the next session is up. This file
 * never reorders or repeats an operation by itself.
 *
 * Nothing read from the server is used as a length, an index or a pointer before it was checked.
 * Payload sizes come from our own request, never from the reply.
 */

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

static bool tx_has_work_locked(const struct nbd_conn *c) {
    return c->tx_done_items < c->tx_nitems ||
           (c->nfree > 0U && (TAILQ_FIRST(&c->queue[0]) || TAILQ_FIRST(&c->queue[1])));
}

/* Packs up to NBD_TX_BATCH queued requests into one contiguous header slab + scatter-gather vector
 * so that requests submitted together go out in a single writev() call. */
static bool tx_pick_locked(struct nbd_conn *c, bool allow_writes) {
    if (c->tx_done_items < c->tx_nitems) return true;
    c->tx_nitems = c->tx_done_items = c->tx_niov = c->tx_iov_idx = 0U;
    c->tx_sent = c->tx_total = 0U;
    static const uint8_t k_cmd[] = {
        [VPHONE_BLKIO_READ] = NBD_CMD_READ, [VPHONE_BLKIO_WRITE] = NBD_CMD_WRITE,
        [VPHONE_BLKIO_FLUSH] = NBD_CMD_FLUSH, [VPHONE_BLKIO_TRIM] = NBD_CMD_TRIM,
        [VPHONE_BLKIO_WRITE_ZEROES] = NBD_CMD_WRITE_ZEROES,
    };
    while (c->tx_nitems < NBD_TX_BATCH && c->nfree > 0U) {
        blkio_op_t *op = TAILQ_FIRST(&c->queue[0]);
        uint32_t q = 0U;
        if (!op && allow_writes) {
            op = TAILQ_FIRST(&c->queue[1]);
            q = 1U;
        }
        if (!op) break;
        bool is_write = op->kind == VPHONE_BLKIO_WRITE;
        uint32_t need_iov = 1U + (is_write ? op->iovcnt : 0U);
        if (c->tx_nitems > 0U &&
            (c->tx_niov + need_iov > NBD_TX_MAX_IOV || (is_write && c->tx_total >= NBD_TX_COAL_BYTES))) {
            break;
        }
        TAILQ_REMOVE(&c->queue[q], op, link);
        uint32_t s = c->free_slots[--c->nfree];
        c->slots[s] = (struct nbd_slot){ .op = op, .serial = ++c->serial, .sending = true };
        uint8_t *hdr = c->tx_hdrs[c->tx_nitems];
        blkio_nbd_put32(hdr, NBD_REQUEST_MAGIC);
        blkio_nbd_put16(hdr + 4, op->fua ? NBD_CMD_FLAG_FUA : 0);
        blkio_nbd_put16(hdr + 6, k_cmd[op->kind]);
        blkio_nbd_put64(hdr + 8, ((uint64_t)c->slots[s].serial << 32) | s);
        blkio_nbd_put64(hdr + 16, op->kind == VPHONE_BLKIO_FLUSH ? 0ULL : op->offset);
        blkio_nbd_put32(hdr + 24, op->kind == VPHONE_BLKIO_FLUSH ? 0U : op->length);
        if (c->tx_niov > 0U &&
            (uint8_t *)c->tx_iov[c->tx_niov - 1U].iov_base + c->tx_iov[c->tx_niov - 1U].iov_len == hdr) {
            c->tx_iov[c->tx_niov - 1U].iov_len += 28U;
        } else {
            c->tx_iov[c->tx_niov++] = (struct iovec){ hdr, 28U };
        }
        c->tx_total += 28U;
        if (is_write) {
            for (uint32_t i = 0; i < op->iovcnt; i++) {
                c->tx_iov[c->tx_niov++] = op->iov[i];
                c->tx_total += op->iov[i].iov_len;
            }
        }
        c->tx_items[c->tx_nitems++] = (struct nbd_tx_item){ .slot = (uint16_t)s, .end_off = c->tx_total };
    }
    return c->tx_nitems > 0U;
}

/* Sends queued requests. Only one thread at a time owns the socket's send side (tx_busy). A thread
 * that may not block sends header-only batches inline and leaves the rest to the sender thread. */
static void tx_run_locked(struct nbd_conn *c, bool may_block) {
    struct nbd *n = c->n;
    if (c->tx_busy) return;
    c->tx_busy = true;
    while (!n->broken && tx_pick_locked(c, may_block)) {
        struct iovec *v = &c->tx_iov[c->tx_iov_idx];
        int nv = (int)(c->tx_niov - c->tx_iov_idx);
        pthread_mutex_unlock(&n->lock);
        ssize_t r = writev(c->fd, v, nv);
        int e = r < 0 ? errno : 0;
        if (e == EAGAIN && may_block) {
            struct pollfd p = { .fd = c->fd, .events = POLLOUT };
            (void)poll(&p, 1, 200); /* Short, so that a broken session is noticed */
        }
        pthread_mutex_lock(&n->lock);
        if (r > 0) {
            size_t rem = (size_t)r;
            c->tx_sent += rem;
            while (rem > 0U && c->tx_iov_idx < c->tx_niov) {
                struct iovec *iv = &c->tx_iov[c->tx_iov_idx];
                if (rem < iv->iov_len) {
                    iv->iov_base = (uint8_t *)iv->iov_base + rem;
                    iv->iov_len -= rem;
                    break;
                }
                rem -= iv->iov_len;
                c->tx_iov_idx++;
            }
            bool marked = false;
            while (c->tx_done_items < c->tx_nitems && c->tx_sent >= c->tx_items[c->tx_done_items].end_off) {
                uint16_t s = c->tx_items[c->tx_done_items++].slot;
                c->slots[s].sent = true;
                c->slots[s].sending = false;
                marked = true;
            }
            if (marked && c->rx_waiting > 0U) pthread_cond_broadcast(&c->cond);
        } else if (e == EAGAIN) {
            if (!may_block) { c->tx_stalled = true; break; }
        } else if (e != EINTR) {
            session_break_locked(n, strerror(e ? e : EPIPE));
        }
    }
    c->tx_busy = false;
    if (c->rx_waiting > 0U || n->broken || !n->up) pthread_cond_broadcast(&c->cond);
    else if (tx_has_work_locked(c)) pthread_cond_signal(&c->cond);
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
    uint32_t best = 0U;
    for (uint32_t i = 1; i < n->nconns; i++) {
        if (n->conns[i].outstanding < n->conns[best].outstanding) best = i;
    }
    struct nbd_conn *c = &n->conns[best];
    bool payload = op->kind == VPHONE_BLKIO_WRITE;
    TAILQ_INSERT_TAIL(&c->queue[payload ? 1 : 0], op, link);
    if (c->outstanding++ == 0U) c->busy_since = blkio_now_ns();
    n->kick_mask |= 1U << best;
    pthread_mutex_unlock(&n->lock);
}

static void nbd_kick(blkio_backend_t *be) {
    struct nbd *n = (struct nbd *)be;
    pthread_mutex_lock(&n->lock);
    uint32_t mask = n->kick_mask;
    n->kick_mask = 0U;
    if (n->up && !n->broken) {
        for (uint32_t i = 0; i < n->nconns; i++) {
            if (!(mask & (1U << i))) continue;
            struct nbd_conn *c = &n->conns[i];
            if (!c->tx_busy && !c->tx_stalled && !TAILQ_EMPTY(&c->queue[0])) tx_run_locked(c, false);
            if (!c->tx_busy && tx_has_work_locked(c)) pthread_cond_signal(&c->cond);
        }
    }
    pthread_mutex_unlock(&n->lock);
}

/* ---- Receiving ---- */

static void drain_wake(struct nbd_conn *c) {
    uint8_t junk[64];
    while (read(c->wake[0], junk, sizeof(junk)) > 0) {}
}

static void fault_note_locked(struct nbd *n, int err) {
    n->refused_at = blkio_now_ns();
    n->fault_err = err;
    if (n->fault_since == 0ULL) n->fault_since = n->refused_at;
}

/* How long a connection that owes answers may stay silent. Once every endpoint was given up for its
 * silence they may all be merely slow, and leaving again as early would get nowhere: each round is
 * twice as patient. The outage still ends on time, give or take one plain timeout. */
static uint64_t silence_limit_locked(const struct nbd *n, uint64_t since) {
    uint64_t base = n->io_timeout_ns, limit = base << (n->stalls / n->neps < 6U ? n->stalls / n->neps : 6U);
    if (n->fault_since == 0ULL || n->reconnect_timeout_ns == UINT64_MAX) return limit;
    uint64_t end = n->fault_since + n->reconnect_timeout_ns, left = end > since ? end - since : 0ULL;
    if (limit > left) limit = left;
    return limit > base ? limit : base;
}

/* With another endpoint to turn to, silence is as good as a storage error. */
static void stall_note_locked(struct nbd_conn *c) {
    struct nbd *n = c->n;
    if (n->neps < 2U) return;
    for (uint32_t s = 0; s < NBD_SLOTS; s++) {
        if (c->slots[s].op) c->slots[s].op->refused = true;
    }
    n->stalls++;
    fault_note_locked(n, ETIMEDOUT);
}

/* Waits until the socket is readable. Returns false when the session ended. */
static bool rx_wait(struct nbd_conn *c) {
    struct nbd *n = c->n;
    for (;;) {
        pthread_mutex_lock(&n->lock);
        bool busy = c->outstanding > 0U, broken = n->broken;
        if (!broken && busy) {
            uint64_t now = blkio_now_ns(), since = c->last_reply > c->busy_since ? c->last_reply : c->busy_since;
            if (now > since && now - since > silence_limit_locked(n, since)) {
                stall_note_locked(c);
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

/* With another endpoint to turn to, a server whose storage fails is as good as gone. The operation
 * stays in its slot and goes back to the engine with everything else that is unanswered. */
static bool storage_refused_locked(struct nbd *n, blkio_op_t *op, uint32_t code) {
    bool trim = op->kind == VPHONE_BLKIO_TRIM;
    if (trim && code == 0U) n->trim_refusals = 0U;
    if (n->neps < 2U || (code != NBD_EIO && code != NBD_ESHUTDOWN)) return false;
    /* Storage that cannot trim at all may say EIO too. A hint is not worth the disk: once every
     * endpoint had its chance, the engine gets the error and forgets the trim. */
    if (trim && code == NBD_EIO && n->trim_refusals++ >= n->neps) return false;
    op->refused = true;
    fault_note_locked(n, code == NBD_EIO ? EIO : ESHUTDOWN);
    return true;
}

static void slot_reset_ranges(struct nbd_slot *sl) {
    free(sl->ranges);
    sl->ranges = NULL;
    sl->nranges = sl->rcap = 0U;
}

/* Records a non-overlapping [lo, hi) read chunk on sl. Keeps the in-order case allocation-free. */
static bool slot_cover_range(struct nbd_slot *sl, uint32_t lo, uint32_t hi) {
    if (lo >= hi || lo < sl->covered) return false;
    if (lo == sl->covered) {
        sl->covered = hi;
        if (sl->nranges > 0U && sl->ranges[0].lo < sl->covered) return false;
        if (sl->nranges > 0U && sl->ranges[0].lo == sl->covered) {
            sl->covered = sl->ranges[0].hi;
            memmove(&sl->ranges[0], &sl->ranges[1], (size_t)(--sl->nranges) * sizeof(*sl->ranges));
        }
        return true;
    }
    uint32_t pos = 0U;
    while (pos < sl->nranges && sl->ranges[pos].hi <= lo) pos++;
    if (pos < sl->nranges && sl->ranges[pos].lo < hi) return false; /* Overlap */
    bool touch_prev = pos > 0U && sl->ranges[pos - 1U].hi == lo;
    bool touch_next = pos < sl->nranges && sl->ranges[pos].lo == hi;
    if (touch_prev && touch_next) {
        sl->ranges[pos - 1U].hi = sl->ranges[pos].hi;
        memmove(&sl->ranges[pos], &sl->ranges[pos + 1U], (size_t)(--sl->nranges - pos) * sizeof(*sl->ranges));
    } else if (touch_prev) {
        sl->ranges[pos - 1U].hi = hi;
    } else if (touch_next) {
        sl->ranges[pos].lo = lo;
    } else {
        if (sl->nranges == sl->rcap) {
            uint32_t ncap = sl->rcap ? sl->rcap * 2U : 8U;
            struct nbd_range *nr = realloc(sl->ranges, (size_t)ncap * sizeof(*nr));
            if (!nr) abort();
            sl->ranges = nr;
            sl->rcap = ncap;
        }
        memmove(&sl->ranges[pos + 1U], &sl->ranges[pos], (size_t)(sl->nranges - pos) * sizeof(*sl->ranges));
        sl->ranges[pos] = (struct nbd_range){ lo, hi };
        sl->nranges++;
    }
    return true;
}

static bool rx_iov_range(struct nbd_conn *c, blkio_op_t *op, uint32_t rel, uint32_t len) {
    uint32_t skip = rel;
    for (uint32_t i = 0; i < op->iovcnt && len > 0U; i++) {
        uint32_t ilen = (uint32_t)op->iov[i].iov_len;
        if (skip >= ilen) { skip -= ilen; continue; }
        uint32_t take = ilen - skip < len ? ilen - skip : len;
        if (!rx_exact(c, (uint8_t *)op->iov[i].iov_base + skip, take)) return false;
        skip = 0U;
        len -= take;
    }
    return len == 0U;
}

static void zero_iov_range(blkio_op_t *op, uint32_t rel, uint32_t len) {
    uint32_t skip = rel;
    for (uint32_t i = 0; i < op->iovcnt && len > 0U; i++) {
        uint32_t ilen = (uint32_t)op->iov[i].iov_len;
        if (skip >= ilen) { skip -= ilen; continue; }
        uint32_t take = ilen - skip < len ? ilen - skip : len;
        memset((uint8_t *)op->iov[i].iov_base + skip, 0, take);
        skip = 0U;
        len -= take;
    }
}

static struct nbd_slot *rx_lookup_slot_locked(struct nbd_conn *c, uint64_t cookie) {
    struct nbd *n = c->n;
    uint32_t s = (uint32_t)cookie;
    struct nbd_slot *sl = s < NBD_SLOTS ? &c->slots[s] : NULL;
    bool known = sl && sl->op && sl->serial == (uint32_t)(cookie >> 32);
    /* A reply may overtake the sender's bookkeeping, but never the request itself. The condition is
     * shared, so being woken says nothing about the sender; only time does. */
    uint64_t limit = 0ULL;
    while (known && !sl->sent && sl->sending && !n->broken) {
        uint64_t now = blkio_now_ns();
        if (limit == 0ULL) limit = now + NBD_EARLY_REPLY_MS * 1000000ULL;
        if (now >= limit) break;
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 50L * 1000000L };
        c->rx_waiting++;
        (void)pthread_cond_timedwait_relative_np(&c->cond, &n->lock, &ts);
        c->rx_waiting--;
    }
    if (n->broken || !known || !sl->sent) return NULL;
    return sl;
}

static void rx_finish_slot(struct nbd_conn *c, uint32_t s, uint32_t code) {
    struct nbd *n = c->n;
    pthread_mutex_lock(&n->lock);
    struct nbd_slot *sl = &c->slots[s];
    blkio_op_t *op = sl->op;
    sl->op = NULL;
    slot_reset_ranges(sl);
    bool starved = c->nfree == 0U;
    c->free_slots[c->nfree++] = (uint16_t)s;
    c->outstanding--;
    c->last_reply = blkio_now_ns();
    n->session_replies++;
    if (starved) pthread_cond_broadcast(&c->cond);
    pthread_mutex_unlock(&n->lock);
    n->ev.op_done(n->ev.ctx, op, reply_errno(code));
}

static bool rx_break_malformed(struct nbd *n) {
    pthread_mutex_lock(&n->lock);
    session_break_locked(n, "malformed reply");
    pthread_mutex_unlock(&n->lock);
    return false;
}

static bool rx_structured_chunk(struct nbd_conn *c, uint8_t h[20]) {
    struct nbd *n = c->n;
    if (!rx_exact(c, h + 16, 4)) return false;
    uint16_t flags = blkio_nbd_get16(h + 4), type = blkio_nbd_get16(h + 6);
    uint64_t cookie = blkio_nbd_get64(h + 8);
    uint32_t len = blkio_nbd_get32(h + 16), s = (uint32_t)cookie;
    bool done = (flags & NBD_REPLY_FLAG_DONE) != 0U;
    if ((flags & ~NBD_REPLY_FLAG_DONE) != 0U) return rx_break_malformed(n);

    pthread_mutex_lock(&n->lock);
    struct nbd_slot *sl = rx_lookup_slot_locked(c, cookie);
    if (!sl || ++sl->chunks > NBD_MAX_CHUNKS) {
        session_break_locked(n, "malformed reply");
        pthread_mutex_unlock(&n->lock);
        return false;
    }
    blkio_op_t *op = sl->op;
    c->last_reply = blkio_now_ns();
    pthread_mutex_unlock(&n->lock);

    if (type == NBD_REPLY_TYPE_NONE) {
        if (!done || len != 0U) return rx_break_malformed(n);
    } else if (type == NBD_REPLY_TYPE_OFFSET_DATA) {
        uint8_t b[8];
        if (op->kind != VPHONE_BLKIO_READ || len <= 8U || len - 8U > op->length) return rx_break_malformed(n);
        if (!rx_exact(c, b, sizeof(b))) return false;
        uint64_t chunk_off = blkio_nbd_get64(b);
        uint32_t dlen = len - 8U;
        if (chunk_off < op->offset || chunk_off - op->offset > op->length - dlen) return rx_break_malformed(n);
        uint32_t rel = (uint32_t)(chunk_off - op->offset);
        pthread_mutex_lock(&n->lock);
        bool ok_range = slot_cover_range(sl, rel, rel + dlen);
        pthread_mutex_unlock(&n->lock);
        if (!ok_range) return rx_break_malformed(n);
        if (!rx_iov_range(c, op, rel, dlen)) return false;
    } else if (type == NBD_REPLY_TYPE_OFFSET_HOLE) {
        uint8_t b[12];
        if (op->kind != VPHONE_BLKIO_READ || len != sizeof(b)) return rx_break_malformed(n);
        if (!rx_exact(c, b, sizeof(b))) return false;
        uint64_t chunk_off = blkio_nbd_get64(b);
        uint32_t hlen = blkio_nbd_get32(b + 8);
        if (hlen == 0U || chunk_off < op->offset || hlen > op->length || chunk_off - op->offset > op->length - hlen) {
            return rx_break_malformed(n);
        }
        uint32_t rel = (uint32_t)(chunk_off - op->offset);
        pthread_mutex_lock(&n->lock);
        bool ok_range = slot_cover_range(sl, rel, rel + hlen);
        pthread_mutex_unlock(&n->lock);
        if (!ok_range) return rx_break_malformed(n);
        zero_iov_range(op, rel, hlen);
    } else if (type & NBD_REPLY_TYPE_ERR_BIT) {
        uint8_t eb[4096];
        if (len < 6U || len > sizeof(eb)) return rx_break_malformed(n);
        if (!rx_exact(c, eb, len)) return false;
        uint32_t code = blkio_nbd_get32(eb);
        uint16_t mlen = blkio_nbd_get16(eb + 4);
        if (code == 0U || 6U + (uint32_t)mlen > len ||
            (type == NBD_REPLY_TYPE_ERROR && 6U + (uint32_t)mlen != len) ||
            (type == NBD_REPLY_TYPE_ERROR_OFFSET && 6U + (uint32_t)mlen + 8U != len)) {
            return rx_break_malformed(n);
        }
        pthread_mutex_lock(&n->lock);
        if (storage_refused_locked(n, op, code)) {
            session_break_locked(n, code == NBD_EIO ? "server reports an I/O error" : "server is shutting down");
            pthread_mutex_unlock(&n->lock);
            return false;
        }
        if (code == NBD_ESHUTDOWN) {
            session_break_locked(n, "server is shutting down");
            pthread_mutex_unlock(&n->lock);
            return false;
        }
        if (sl->err_code == 0U) sl->err_code = code;
        pthread_mutex_unlock(&n->lock);
    } else {
        return rx_break_malformed(n);
    }

    if (!done) return true;
    pthread_mutex_lock(&n->lock);
    uint32_t err_code = sl->err_code;
    bool complete = err_code != 0U || op->kind != VPHONE_BLKIO_READ ||
                    (sl->covered == op->length && sl->nranges == 0U);
    if (!complete) {
        session_break_locked(n, "malformed reply");
        pthread_mutex_unlock(&n->lock);
        return false;
    }
    if (op->kind == VPHONE_BLKIO_TRIM && err_code == 0U) n->trim_refusals = 0U;
    pthread_mutex_unlock(&n->lock);
    rx_finish_slot(c, s, err_code);
    return true;
}

static void *rx_main(void *arg) {
    struct nbd_conn *c = arg;
    struct nbd *n = c->n;
    blkio_thread_setup("vphone-nbd-rx");
    uint8_t h[20];
    while (rx_exact(c, h, 16)) {
        uint32_t magic = blkio_nbd_get32(h);
        if (magic == NBD_STRUCTURED_REPLY_MAGIC && c->structured_reply) {
            if (!rx_structured_chunk(c, h)) break;
            continue;
        }
        uint64_t cookie = blkio_nbd_get64(h + 8);
        uint32_t s = (uint32_t)cookie, code = blkio_nbd_get32(h + 4);
        pthread_mutex_lock(&n->lock);
        struct nbd_slot *sl = magic == NBD_REPLY_MAGIC ? rx_lookup_slot_locked(c, cookie) : NULL;
        if (!sl || (c->structured_reply && sl->op->kind == VPHONE_BLKIO_READ && code == 0U) ||
            sl->covered != 0U || sl->nranges != 0U || sl->chunks != 0U) {
            session_break_locked(n, "malformed reply");
            pthread_mutex_unlock(&n->lock);
            break;
        }
        blkio_op_t *op = sl->op;
        if (storage_refused_locked(n, op, code)) {
            session_break_locked(n, code == NBD_EIO ? "server reports an I/O error" : "server is shutting down");
            pthread_mutex_unlock(&n->lock);
            break;
        }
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
        rx_finish_slot(c, s, code);
    }
    /* The server executes what it already received. Let it finish and close, so that nothing from
     * this connection can land after the same writes are sent again on the next one. */
    (void)shutdown(c->fd, SHUT_WR);
    uint64_t deadline = blkio_now_ns() + NBD_RETIRE_MS * 1000000ULL;
    for (;;) {
        ssize_t r = recv(c->fd, c->rxbuf, NBD_RX_BUF, 0);
        if (r > 0 && blkio_now_ns() < deadline) continue;
        if (r < 0 && errno == EINTR) continue;
        if (r < 0 && errno == EAGAIN && blkio_nbd_wait_fd(c->fd, POLLIN, deadline) == 0) continue;
        break;
    }
    return NULL;
}

/* ---- Sessions ---- */

static void conn_init(struct nbd *n, struct nbd_conn *c, int fd, bool structured_reply) {
    /* serial keeps counting across sessions, so a cookie of an old one never matches. */
    c->n = n;
    c->fd = fd;
    c->tx_nitems = c->tx_done_items = c->tx_niov = c->tx_iov_idx = c->rx_waiting = 0U;
    c->tx_sent = c->tx_total = 0U;
    c->tx_busy = c->tx_stalled = false;
    c->structured_reply = structured_reply;
    c->outstanding = c->rx_head = c->rx_tail = c->nfree = 0U;
    c->busy_since = c->last_reply = 0ULL;
    for (uint32_t s = 0; s < NBD_SLOTS; s++) slot_reset_ranges(&c->slots[s]);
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
    int e = blkio_nbd_open_conn(ep, &info, NBD_STEP_MS, &fds[0]);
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
            if (blkio_nbd_open_conn(ep, &more, 1500, &fds[nc]) != 0) break;
            if (more.size != info.size || more.flags != info.flags ||
                more.structured_reply != info.structured_reply) {
                close(fds[nc]);
                break;
            }
        }
        if (nc < n->want_conns) BLKIO_LOG("%s accepted %u of %u connections\n", ep->label, nc, n->want_conns);
    }
    for (uint32_t i = 0; i < nc; i++) conn_init(n, &n->conns[i], fds[i], info.structured_reply);
    n->nconns = nc;
    n->base.nconn = nc;
    return 0;
}

static void session_run(struct nbd *n) {
    pthread_mutex_lock(&n->lock);
    n->broken = false;
    n->up = true;
    n->kick_mask = 0U;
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
            slot_reset_ranges(&c->slots[s]);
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
        uint64_t delay = useful ? 0ULL : 100ULL;
        if (useful || n->outage_start == 0ULL) n->outage_start = now;
        if (n->fault_since) {
            /* Such a server shakes hands and answers other requests as if nothing were wrong. Neither
             * may restart the clock or the backoff. */
            uint32_t k = n->fault_sessions++;
            n->outage_start = n->fault_since;
            delay = k + 1U < n->neps ? 0ULL : (k + 1U - n->neps < 5U ? 50ULL << (k + 1U - n->neps) : 1000ULL);
        }
        if (!useful || n->fault_since) n->cur_ep = (n->cur_ep + 1U) % n->neps;
        n->up = false;
        pthread_mutex_unlock(&n->lock);
        session_teardown(n);
        pthread_mutex_lock(&n->lock);
        n->refused_at = 0ULL; /* The engine knows of it now */
        uint32_t tries = 0;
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
            int err = n->fault_since ? n->fault_err : ETIMEDOUT;
            pthread_mutex_unlock(&n->lock);
            if (gave_up) {
                BLKIO_LOG("no working server for %llu s (%s), giving up\n",
                          (unsigned long long)((blkio_now_ns() - n->outage_start) / NS_PER_S), strerror(err));
                n->ev.failed(n->ev.ctx, err);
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
            if (c->outstanding || c->tx_busy || c->tx_done_items < c->tx_nitems) continue;
            uint8_t disc[28] = { 0 };
            blkio_nbd_put32(disc, NBD_REQUEST_MAGIC);
            blkio_nbd_put16(disc + 6, NBD_CMD_DISC);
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

static void nbd_recovered(blkio_backend_t *be) {
    struct nbd *n = (struct nbd *)be;
    pthread_mutex_lock(&n->lock);
    /* An error this session has just answered is not known to the engine yet. */
    n->fault_since = n->refused_at;
    n->fault_sessions = n->stalls = 0U;
    blkio_test_recovered();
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
        if (n->neps == NBD_MAX_EPS || !blkio_nbd_parse_endpoint(p, len, &n->eps[n->neps])) {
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
    n->base.kick = nbd_kick;
    n->base.start = nbd_start;
    n->base.closing = nbd_closing;
    n->base.recovered = nbd_recovered;
    n->base.reconnects = nbd_reconnects;
    n->base.destroy = nbd_destroy;
    return &n->base;

fail:
    nbd_destroy(&n->base);
    return NULL;
}

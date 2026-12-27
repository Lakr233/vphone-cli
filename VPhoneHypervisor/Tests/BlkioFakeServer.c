#define _DARWIN_C_SOURCE
#include "BlkioFakeServer.h"

#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/queue.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define WORKERS 6U

struct fake_op {
    STAILQ_ENTRY(fake_op) link;
    uint16_t flags, type;
    uint64_t cookie, off;
    uint32_t len;
    int      busy_slot;
    uint8_t  data[];
};

struct fake_conn {
    struct fake_conn *next;
    fake_server_t    *s;
    int               fd;
    uint32_t          session;
    pthread_t         reader, workers[WORKERS];
    pthread_mutex_t   lock, wlock;
    pthread_cond_t    cond;
    STAILQ_HEAD(, fake_op) ops;
    uint8_t           rbuf[65536];
    size_t            rhead, rtail;
    bool              eof, structured;
    _Atomic bool      dead;
};

static void     p16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)(v >> 8); p[1] = (uint8_t)v; }
static void     p32(uint8_t *p, uint32_t v) { p16(p, (uint16_t)(v >> 16)); p16(p + 2, (uint16_t)v); }
static void     p64(uint8_t *p, uint64_t v) { p32(p, (uint32_t)(v >> 32)); p32(p + 4, (uint32_t)v); }
static uint16_t g16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static uint32_t g32(const uint8_t *p) { return ((uint32_t)g16(p) << 16) | g16(p + 2); }
static uint64_t g64(const uint8_t *p) { return ((uint64_t)g32(p) << 32) | g32(p + 4); }

static uint64_t rnd_locked(fake_store_t *st) {
    st->rng ^= st->rng << 13;
    st->rng ^= st->rng >> 7;
    st->rng ^= st->rng << 17;
    return st->rng;
}

static uint64_t rnd(fake_store_t *st) {
    pthread_mutex_lock(&st->lock);
    uint64_t v = rnd_locked(st);
    pthread_mutex_unlock(&st->lock);
    return v;
}

void fake_store_init(fake_store_t *s, uint64_t size) {
    memset(s, 0, sizeof(*s));
    pthread_mutex_init(&s->lock, NULL);
    s->size = size;
    s->vol = calloc(1, size);
    s->stable = calloc(1, size);
    s->dirty = calloc(1, size / 512U + 1U);
    s->rng = 0x9e3779b97f4a7c15ULL;
}

void fake_store_free(fake_store_t *s) {
    free(s->vol);
    free(s->stable);
    free(s->dirty);
    pthread_mutex_destroy(&s->lock);
}

static bool rd(int fd, void *buf, size_t len) {
    for (size_t d = 0; d < len;) {
        ssize_t r = read(fd, (uint8_t *)buf + d, len - d);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        d += (size_t)r;
    }
    return true;
}

static bool wr(int fd, const void *buf, size_t len) {
    for (size_t d = 0; d < len;) {
        ssize_t r = write(fd, (const uint8_t *)buf + d, len - d);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        d += (size_t)r;
    }
    return true;
}

static int take_mode(fake_server_t *s, int lo, int hi) {
    int m = atomic_load(&s->mode);
    if (m >= lo && m <= hi) return m;
    m = atomic_load(&s->mode_once);
    if (m >= lo && m <= hi && atomic_compare_exchange_strong(&s->mode_once, &m, FAKE_OK)) return m;
    return FAKE_OK;
}

static bool opt_reply_ex(int fd, uint32_t opt_code, uint32_t type, const void *data, uint32_t len, uint32_t claim) {
    uint8_t h[20];
    p64(h, 0x0003e889045565a9ULL);
    p32(h + 8, opt_code);
    p32(h + 12, type);
    p32(h + 16, claim);
    return wr(fd, h, sizeof(h)) && wr(fd, data, len);
}

static bool opt_reply(int fd, uint32_t type, const void *data, uint32_t len, uint32_t claim) {
    return opt_reply_ex(fd, 7U, type, data, len, claim);
}

static bool handshake(struct fake_conn *c) {
    fake_server_t *s = c->s;
    int m = take_mode(s, FAKE_HS_BAD_MAGIC, FAKE_HS_BAD_INFO);
    uint8_t b[64];
    if (m == FAKE_HS_CLOSE) return false;
    p64(b, m == FAKE_HS_BAD_MAGIC ? 0x1122334455667788ULL : 0x4e42444d41474943ULL);
    p64(b + 8, 0x49484156454f5054ULL);
    p16(b + 16, 3U);
    if (!wr(c->fd, b, 18) || !rd(c->fd, b, 4)) return false;
    uint8_t opt[4096];
    for (;;) {
        if (!rd(c->fd, b, 16)) return false;
        uint32_t code = g32(b + 8), len = g32(b + 12);
        if (g64(b) != 0x49484156454f5054ULL || len > 4096U) return false;
        if (!rd(c->fd, opt, len)) return false;
        if (code == 8U) {
            bool ack = len == 0U && atomic_load(&s->structured_reply);
            if (!opt_reply_ex(c->fd, 8U, ack ? 1U : 0x80000001U, "", 0, 0)) return false;
            c->structured = ack;
            continue;
        }
        if (code != 7U) return false;
        break;
    }
    if (m == FAKE_HS_REFUSED) {
        (void)opt_reply(c->fd, 0x80000006U, "", 0, 0);
        return false;
    }
    if (m == FAKE_HS_HUGE_REPLY) {
        (void)opt_reply(c->fd, 3U, b, 16, 0xfffffff0U);
        (void)rd(c->fd, b, 1);
        return false;
    }
    while (m == FAKE_HS_ENDLESS) {
        uint8_t other[2] = { 0, 1 };
        if (!opt_reply(c->fd, 3U, other, 2, 2)) return false;
    }
    if (m == FAKE_HS_BAD_INFO) {
        uint8_t bad[4] = { 0 };
        (void)opt_reply(c->fd, 3U, bad, 4, 4);
        return false;
    }
    uint8_t ex[12];
    uint16_t flags = s->flags;
    uint64_t size = s->store->size;
    if (m == FAKE_HS_TINY) size = 100;
    if (m == FAKE_HS_OTHER_SIZE) size -= 4096U;
    if (m == FAKE_HS_NO_FLUSH) flags &= (uint16_t)~4U;
    p16(ex, 0);
    p64(ex + 2, size);
    p16(ex + 10, flags);
    if (m != FAKE_HS_NO_EXPORT && !opt_reply(c->fd, 3U, ex, 12, 12)) return false;
    uint8_t bs[14];
    p16(bs, 3);
    p32(bs + 2, m == FAKE_HS_BLOCK_4K ? 4096U : 1U);
    p32(bs + 6, 4096U);
    p32(bs + 10, 32U << 20);
    if (!opt_reply(c->fd, 3U, bs, 14, 14)) return false;
    return opt_reply(c->fd, 1U, "", 0, 0);
}

static void pause_random(fake_server_t *s) {
    if (!s->delay_us) return;
    uint64_t r = rnd(s->store);
    if ((r & 3U) != 0U) usleep((useconds_t)((r >> 8) % s->delay_us));
}

static void stabilize_locked(fake_store_t *st, uint64_t off, uint64_t len) {
    for (uint64_t k = off / 512U; k < (off + len) / 512U; k++) {
        if (!st->dirty[k]) continue;
        memcpy(st->stable + k * 512U, st->vol + k * 512U, 512U);
        st->dirty[k] = 0;
    }
}

static uint32_t bad_storage_locked(fake_server_t *s, const struct fake_op *op) {
    fake_store_t *st = s->store;
    uint32_t err = (uint32_t)atomic_load(op->type == 0U ? &s->bad_read : op->type == 3U ? &s->bad_flush
                                         : op->type == 4U ? &s->bad_trim : &s->bad_write);
    if (err && op->type == 3U) { /* Nothing to write, nothing to go wrong */
        err = memchr(st->dirty, 1, st->size / 512U + 1U) ? err : 0U;
    }
    if (!err) return 0;
    atomic_fetch_add(&s->refused, 1U);
    if (op->type == 1U) {
        uint32_t half = op->len / 1024U * 512U;
        memcpy(st->vol + op->off, op->data, half);
        memset(st->dirty + op->off / 512U, 1, half / 512U);
    } else if (op->type == 3U) {
        memset(st->dirty, 0, st->size / 512U + 1U);
    }
    return err;
}

static uint32_t execute(struct fake_conn *c, struct fake_op *op) {
    fake_store_t *st = c->s->store;
    pthread_mutex_lock(&st->lock);
    uint32_t err = bad_storage_locked(c->s, op);
    if (err) {
        pthread_mutex_unlock(&st->lock);
        return err;
    }
    switch (op->type) {
    case 0: /* READ */
        if ((err = (uint32_t)atomic_exchange(&c->s->fail_read, 0))) break;
        memcpy(op->data, st->vol + op->off, op->len);
        st->reads++;
        st->read_bytes += op->len;
        break;
    case 1: /* WRITE */
    case 6: /* WRITE_ZEROES */
    case 4: /* TRIM */
        if (op->type == 4U && (err = (uint32_t)atomic_exchange(&c->s->fail_trim, 0))) break;
        if (op->type != 4U && (err = (uint32_t)atomic_exchange(&c->s->fail_write, 0))) break;
        if (op->type == 1U) memcpy(st->vol + op->off, op->data, op->len);
        else memset(st->vol + op->off, op->type == 4U ? 0xdb : 0, op->len); /* Trimmed data is garbage */
        memset(st->dirty + op->off / 512U, 1, op->len / 512U);
        if (op->type == 4U) st->trims++;
        else st->writes++;
        st->write_bytes += op->type == 1U ? op->len : 0U;
        if (st->on_write && op->type != 4U) st->on_write(st->ctx, op->off, op->len, st->vol + op->off);
        if (st->on_trim && op->type == 4U) st->on_trim(st->ctx, op->off, op->len);
        if (op->flags & 1U) stabilize_locked(st, op->off, op->len);
        break;
    case 3: /* FLUSH */
        if ((err = (uint32_t)atomic_exchange(&c->s->fail_flush, 0))) break;
        stabilize_locked(st, 0, st->size);
        st->flushes++;
        if (st->on_flush) st->on_flush(st->ctx);
        break;
    default:
        err = 22U;
    }
    pthread_mutex_unlock(&st->lock);
    return err;
}

static void unbusy(fake_store_t *st, struct fake_op *op) {
    if (op->busy_slot < 0) return;
    pthread_mutex_lock(&st->lock);
    st->busy[op->busy_slot].used = false;
    pthread_mutex_unlock(&st->lock);
    op->busy_slot = -1;
}

static bool is_zero_block(const uint8_t *p, uint32_t len) {
    for (uint32_t i = 0; i < len; i++) {
        if (p[i] != 0U) return false;
    }
    return true;
}

static bool send_sr_chunk(int fd, uint16_t flags, uint16_t type, uint64_t cookie, const void *hdr_ext, uint32_t ext_len,
                          const void *payload, uint32_t plen) {
    uint8_t h[20];
    p32(h, 0x668e33efU);
    p16(h + 4, flags);
    p16(h + 6, type);
    p64(h + 8, cookie);
    p32(h + 16, ext_len + plen);
    return wr(fd, h, sizeof(h)) && (!ext_len || wr(fd, hdr_ext, ext_len)) && (!plen || wr(fd, payload, plen));
}

static void reply_structured(struct fake_conn *c, struct fake_op *op, uint32_t err, int m) {
    uint64_t cookie = op->cookie;
    pthread_mutex_lock(&c->wlock);
    if (err != 0U) {
        uint8_t eb[6];
        p32(eb, err);
        p16(eb + 4, 0U);
        (void)send_sr_chunk(c->fd, 1U, (1U << 15) | 1U, cookie, eb, sizeof(eb), NULL, 0U);
        pthread_mutex_unlock(&c->wlock);
        return;
    }
    if (op->type != 0U || op->len == 0U) {
        /* Alternate between NONE structured replies and simple replies for non-READ commands. */
        if (cookie & 1ULL) {
            (void)send_sr_chunk(c->fd, 1U, 0U, cookie, NULL, 0U, NULL, 0U);
        } else {
            uint8_t sh[16];
            p32(sh, 0x67446698U);
            p32(sh + 4, 0U);
            p64(sh + 8, cookie);
            (void)wr(c->fd, sh, sizeof(sh));
        }
        pthread_mutex_unlock(&c->wlock);
        return;
    }
    if (m == FAKE_SR_TRUNCATED_COVER) {
        uint8_t ext[12];
        p64(ext, op->off);
        p32(ext + 8, op->len > 512U ? op->len - 512U : op->len);
        if (op->len > 512U) (void)send_sr_chunk(c->fd, 1U, 2U, cookie, ext, sizeof(ext), NULL, 0U);
        else (void)send_sr_chunk(c->fd, 1U, 0U, cookie, NULL, 0U, NULL, 0U);
        pthread_mutex_unlock(&c->wlock);
        return;
    }
    if (m == FAKE_SR_OVERLAP) {
        uint32_t half = op->len >= 1024U ? op->len / 2U : op->len;
        uint8_t ext[12];
        p64(ext, op->off);
        p32(ext + 8, half);
        (void)send_sr_chunk(c->fd, 0U, 2U, cookie, ext, sizeof(ext), NULL, 0U);
        (void)send_sr_chunk(c->fd, 1U, 2U, cookie, ext, sizeof(ext), NULL, 0U);
        pthread_mutex_unlock(&c->wlock);
        return;
    }
    if (m == FAKE_SR_OUT_OF_BOUNDS) {
        uint8_t ext[12];
        p64(ext, op->off + 512U);
        p32(ext + 8, op->len);
        (void)send_sr_chunk(c->fd, 1U, 2U, cookie, ext, sizeof(ext), NULL, 0U);
        pthread_mutex_unlock(&c->wlock);
        return;
    }

    /* Partition [0, op->len) into maximal runs of 4 KiB zero holes vs data chunks. */
    struct sr_seg { uint32_t off, len; bool hole; } segs[1024];
    uint32_t nsegs = 0U, pos = 0U;
    while (pos < op->len) {
        uint32_t step = op->len - pos >= 4096U ? 4096U : op->len - pos;
        bool hole = is_zero_block(op->data + pos, step);
        if (nsegs > 0U && segs[nsegs - 1U].hole == hole && nsegs < 1024U) {
            segs[nsegs - 1U].len += step;
        } else {
            segs[nsegs++] = (struct sr_seg){ pos, step, hole };
        }
        pos += step;
    }
    bool rev = atomic_load(&c->s->sr_reverse_chunks);
    for (uint32_t k = 0U; k < nsegs; k++) {
        uint32_t idx = rev ? (nsegs - 1U - k) : k;
        uint16_t flags = k + 1U == nsegs ? 1U : 0U;
        if (segs[idx].hole) {
            uint8_t ext[12];
            p64(ext, op->off + segs[idx].off);
            p32(ext + 8, segs[idx].len);
            atomic_fetch_add(&c->s->hole_chunks, 1U);
            atomic_fetch_add(&c->s->wire_read_bytes, sizeof(ext));
            if (!send_sr_chunk(c->fd, flags, 2U, cookie, ext, sizeof(ext), NULL, 0U)) break;
        } else {
            uint8_t ext[8];
            p64(ext, op->off + segs[idx].off);
            atomic_fetch_add(&c->s->data_chunks, 1U);
            atomic_fetch_add(&c->s->wire_read_bytes, sizeof(ext) + segs[idx].len);
            if (!send_sr_chunk(c->fd, flags, 1U, cookie, ext, sizeof(ext), op->data + segs[idx].off, segs[idx].len)) {
                break;
            }
        }
    }
    pthread_mutex_unlock(&c->wlock);
}

static void reply(struct fake_conn *c, struct fake_op *op, uint32_t err) {
    int m = take_mode(c->s, FAKE_BAD_MAGIC, FAKE_SR_OUT_OF_BOUNDS);
    uint8_t h[16];
    uint64_t cookie = op->cookie;
    if (m == FAKE_HANG) return;
    if (c->structured && (m == FAKE_OK || (m >= FAKE_SR_TRUNCATED_COVER && m <= FAKE_SR_OUT_OF_BOUNDS))) {
        reply_structured(c, op, err, m);
        return;
    }
    if (m == FAKE_BAD_SERIAL) cookie ^= 1ULL << 40;
    if (m == FAKE_BAD_SLOT) cookie |= 0xffffff00ULL;
    p32(h, m == FAKE_BAD_MAGIC ? 0x12345678U : m == FAKE_STRUCTURED ? 0x668e33efU : 0x67446698U);
    p32(h + 4, m == FAKE_SHUTDOWN_ERROR ? 108U : err);
    p64(h + 8, cookie);
    bool payload = op->type == 0U && err == 0U && m != FAKE_SHUTDOWN_ERROR;
    pthread_mutex_lock(&c->wlock);
    if (m == FAKE_GARBAGE) {
        uint8_t junk[512];
        arc4random_buf(junk, sizeof(junk));
        (void)wr(c->fd, junk, sizeof(junk));
    } else if (m == FAKE_TRUNCATED) {
        (void)wr(c->fd, h, payload ? sizeof(h) : 9U);
        if (payload) (void)wr(c->fd, op->data, op->len / 2U + 1U);
        (void)shutdown(c->fd, SHUT_RDWR);
    } else {
        for (int n = m == FAKE_DUPLICATE ? 2 : 1; n > 0; n--) {
            if (!wr(c->fd, h, sizeof(h))) break;
            if (payload && !wr(c->fd, op->data, op->len)) break;
        }
    }
    pthread_mutex_unlock(&c->wlock);
}

/* Returns false when the client left first: such an operation is not carried out any more. */
static bool wait_turn(struct fake_conn *c, const struct fake_op *op) {
    fake_server_t *s = c->s;
    uint32_t kind = op->type == 0U ? 1U : op->type == 3U ? 4U : op->type == 4U ? 8U : 2U;
    bool (*hold)(void *, uint32_t, uint16_t, uint64_t) = atomic_load(&s->hold);
    while ((atomic_load(&s->stall) & kind) || (hold && hold(s->hold_ctx, c->session, op->type, op->off))) {
        pthread_mutex_lock(&c->lock);
        bool eof = c->eof;
        pthread_mutex_unlock(&c->lock);
        if (eof) return false;
        usleep(200);
    }
    if (kind == 4U) usleep(atomic_load(&s->slow_flush_ms) * 1000U);
    return true;
}

static void *worker_main(void *arg) {
    struct fake_conn *c = arg;
    fake_store_t *st = c->s->store;
    for (;;) {
        pthread_mutex_lock(&c->lock);
        while (STAILQ_EMPTY(&c->ops) && !c->eof) pthread_cond_wait(&c->cond, &c->lock);
        struct fake_op *op = STAILQ_FIRST(&c->ops);
        if (op) STAILQ_REMOVE_HEAD(&c->ops, link);
        pthread_mutex_unlock(&c->lock);
        if (!op) return NULL;
        while (op->type == 4U && atomic_load(&c->s->hold_trims) && !atomic_load(&c->dead)) usleep(200);
        if (!wait_turn(c, op)) {
            unbusy(st, op);
            free(op);
            continue;
        }
        pause_random(c->s);
        bool dead = atomic_load(&c->dead);
        /* A dying server has carried out some of what it received, in no particular order. */
        if (dead && (rnd(st) & 1U)) {
            unbusy(st, op);
            free(op);
            continue;
        }
        uint32_t err = execute(c, op);
        pause_random(c->s);
        unbusy(st, op);
        if (!atomic_load(&c->dead)) reply(c, op, err);
        free(op);
    }
}

static void mark_busy(fake_store_t *st, struct fake_op *op) {
    op->busy_slot = -1;
    if (op->type != 1U && op->type != 4U && op->type != 6U) return;
    pthread_mutex_lock(&st->lock);
    for (uint32_t i = 0; i < 512U; i++) {
        if (!st->busy[i].used) {
            if (op->busy_slot < 0) op->busy_slot = (int)i;
        } else if (op->off < st->busy[i].off + st->busy[i].len && st->busy[i].off < op->off + op->len) {
            st->overlaps++;
        }
    }
    if (op->busy_slot >= 0) {
        st->busy[op->busy_slot].off = op->off;
        st->busy[op->busy_slot].len = op->len;
        st->busy[op->busy_slot].used = true;
    }
    pthread_mutex_unlock(&st->lock);
}

static bool conn_rd(struct fake_conn *c, void *buf, size_t len) {
    uint8_t *dst = buf;
    while (len > 0U) {
        size_t avail = c->rtail - c->rhead;
        if (avail > 0U) {
            size_t k = avail < len ? avail : len;
            memcpy(dst, c->rbuf + c->rhead, k);
            c->rhead += k;
            dst += k;
            len -= k;
            continue;
        }
        if (len >= sizeof(c->rbuf)) return rd(c->fd, dst, len);
        ssize_t r = read(c->fd, c->rbuf, sizeof(c->rbuf));
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return false;
        atomic_fetch_add(&c->s->recv_calls, 1U);
        uint32_t prev = atomic_load(&c->s->max_recv_bytes);
        while ((uint32_t)r > prev && !atomic_compare_exchange_weak(&c->s->max_recv_bytes, &prev, (uint32_t)r)) {}
        c->rhead = 0U;
        c->rtail = (size_t)r;
    }
    return true;
}

static void *reader_main(void *arg) {
    struct fake_conn *c = arg;
    uint8_t h[28];
    if (handshake(c)) {
        while (conn_rd(c, h, sizeof(h))) {
            uint16_t type = g16(h + 6);
            uint64_t off = g64(h + 16);
            uint32_t len = g32(h + 24);
            if (g32(h) != 0x25609513U || type == 2U) break;
            if (off > c->s->store->size || len > c->s->store->size - off || (type <= 1U && len > (32U << 20))) {
                fprintf(stderr, "fake server: request out of range\n");
                abort();
            }
            struct fake_op *op = calloc(1, sizeof(*op) + (type <= 1U ? len : 0U));
            op->flags = g16(h + 4);
            op->type = type;
            op->cookie = g64(h + 8);
            op->off = off;
            op->len = len;
            if (type == 1U && !conn_rd(c, op->data, len)) {
                free(op);
                break;
            }
            mark_busy(c->s->store, op);
            pthread_mutex_lock(&c->lock);
            STAILQ_INSERT_TAIL(&c->ops, op, link);
            pthread_cond_signal(&c->cond);
            pthread_mutex_unlock(&c->lock);
        }
    }
    pthread_mutex_lock(&c->lock);
    c->eof = true;
    pthread_cond_broadcast(&c->cond);
    pthread_mutex_unlock(&c->lock);
    for (uint32_t i = 0; i < WORKERS; i++) pthread_join(c->workers[i], NULL);
    (void)shutdown(c->fd, SHUT_RDWR); /* Only now: everything received has been dealt with */
    return NULL;
}

static void *accept_main(void *arg) {
    fake_server_t *s = arg;
    while (!atomic_load(&s->stop)) {
        pthread_mutex_lock(&s->lock);
        struct pollfd p = { .fd = s->lfd, .events = POLLIN };
        pthread_mutex_unlock(&s->lock);
        if (poll(&p, 1, 20) <= 0) continue;
        pthread_mutex_lock(&s->lock);
        if (atomic_load(&s->paused)) {
            pthread_mutex_unlock(&s->lock);
            usleep(2000);
            continue;
        }
        int fd = accept(s->lfd, NULL, NULL);
        if (fd >= 0) {
            int one = 1;
            (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            struct fake_conn *c = calloc(1, sizeof(*c));
            c->s = s;
            c->fd = fd;
            pthread_mutex_init(&c->lock, NULL);
            pthread_mutex_init(&c->wlock, NULL);
            pthread_cond_init(&c->cond, NULL);
            STAILQ_INIT(&c->ops);
            c->next = s->conns;
            s->conns = c;
            c->session = atomic_fetch_add(&s->accepted, 1U) + 1U;
            for (uint32_t i = 0; i < WORKERS; i++) pthread_create(&c->workers[i], NULL, worker_main, c);
            pthread_create(&c->reader, NULL, reader_main, c);
        }
        pthread_mutex_unlock(&s->lock);
    }
    return NULL;
}

static int listen_on(const char *sock) {
    struct sockaddr_un un = { .sun_family = AF_UNIX };
    strlcpy(un.sun_path, sock, sizeof(un.sun_path));
    (void)unlink(sock);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0 || bind(fd, (struct sockaddr *)&un, sizeof(un)) != 0 || listen(fd, 16) != 0) {
        perror(sock);
        abort();
    }
    return fd;
}

fake_server_t *fake_server_start(fake_store_t *store, const char *sock, uint16_t flags, uint32_t delay_us) {
    fake_server_t *s = calloc(1, sizeof(*s));
    s->store = store;
    s->flags = flags;
    s->delay_us = delay_us;
    strlcpy(s->sock, sock, sizeof(s->sock));
    snprintf(s->url, sizeof(s->url), "nbd+unix:///disk?socket=%s", sock);
    pthread_mutex_init(&s->lock, NULL);
    s->lfd = listen_on(sock);
    pthread_create(&s->thread, NULL, accept_main, s);
    return s;
}

void fake_server_kill(fake_server_t *s, bool lose, bool stay_down) {
    pthread_mutex_lock(&s->lock);
    atomic_store(&s->paused, true);
    for (struct fake_conn *c = s->conns; c; c = c->next) {
        atomic_store(&c->dead, true);
        (void)shutdown(c->fd, SHUT_RD);
    }
    while (s->conns) {
        struct fake_conn *c = s->conns;
        s->conns = c->next;
        pthread_join(c->reader, NULL);
        close(c->fd);
        pthread_mutex_destroy(&c->lock);
        pthread_mutex_destroy(&c->wlock);
        pthread_cond_destroy(&c->cond);
        free(c);
    }
    if (lose) {
        fake_store_t *st = s->store;
        pthread_mutex_lock(&st->lock);
        uint64_t keep = rnd_locked(st) % 3U; /* Nothing, about half, or all of it */
        for (uint64_t k = 0; k < st->size / 512U; k++) {
            if (!st->dirty[k]) continue;
            if (keep == 2U || (keep == 1U && (rnd_locked(st) & 1U))) memcpy(st->stable + k * 512U, st->vol + k * 512U, 512U);
            else memcpy(st->vol + k * 512U, st->stable + k * 512U, 512U);
            st->dirty[k] = 0;
        }
        pthread_mutex_unlock(&st->lock);
    }
    atomic_store(&s->paused, stay_down);
    if (stay_down) { /* Connections are refused, not left waiting */
        close(s->lfd);
        (void)unlink(s->sock);
        s->lfd = -1;
    }
    pthread_mutex_unlock(&s->lock);
}

void fake_server_revive(fake_server_t *s) {
    pthread_mutex_lock(&s->lock);
    if (s->lfd < 0) s->lfd = listen_on(s->sock);
    atomic_store(&s->paused, false);
    pthread_mutex_unlock(&s->lock);
}

void fake_server_stop(fake_server_t *s) {
    atomic_store(&s->stop, true);
    pthread_join(s->thread, NULL);
    fake_server_kill(s, false, false);
    if (s->lfd >= 0) close(s->lfd);
    (void)unlink(s->sock);
    pthread_mutex_destroy(&s->lock);
    free(s);
}

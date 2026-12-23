#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include "vphone_hv_blkio_internal.h"
#include "vphone_hv_embed.h"

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

/*
 * VirtIO-blk on top of the asynchronous engine (vphone_hv_blkio.h).
 *
 * One worker pops requests and submits them; completions arrive on any thread and in any order.
 * Everything here is protected by the device lock. A device reset makes the guest's buffers its own
 * again while requests may still be on their way for minutes (a lost server), so every request
 * carries the generation it belongs to and touches guest memory only while that is current.
 */

#define REQ_CTXS      VIRTIO_Q_MAX_SZ
#define BATCH_MAX     32U
#define WINDOW_SPAN   (2ULL * 1024ULL * 1024ULL)
#define DISCARD_SEGS  256U
/* Requests with an extended header, sent to devices with Apple's vendor id. */
#define T_APPLE_IN_EXT  0x100U
#define T_APPLE_OUT_EXT 0x101U
#define EXT_HDR_MAX     96U
#define EXT_HDR_CRYPT   0x11U

struct discard_seg { uint64_t sector; uint32_t num_sectors, flags; } __attribute__((packed));

struct blk_ctx {
    TAILQ_ENTRY(blk_ctx) link;
    vphone_blkio_req_t   req;
    vphone_blkio_req_t  *extra;    /* Further segments of a discard */
    struct vphone_pci_blkio *b;
    uint64_t             gen;
    uint32_t             data_off; /* Where the data starts in the chain's readable or writable part */
    uint32_t             parts, used_len;
    uint16_t             head;
    uint8_t              status;
    vq_chain_t           chain;
};

struct vphone_pci_blkio {
    vphone_blkio_t   *engine;
    vphone_pci_dev_t *dev;
    uint64_t          base_offset; /* Added to every guest offset */
    uint64_t          gen;
    uint32_t          copies;      /* Threads touching guest memory right now */
    uint32_t          inflight;    /* VirtIO contexts currently popped and not yet completed */
    bool              plugged, completing;
    pthread_cond_t    cond;        /* copies fell to zero, or a context became free */
    struct blk_ctx   *ctxs;
    TAILQ_HEAD(, blk_ctx) free, completed;
};

static atomic_int g_last_error;

int vphone_hv_last_disk_error(void) { return atomic_load(&g_last_error); }

/* ---- Guest memory ---- */

struct guest_seg { uint64_t rel; uint32_t len; };

static void window_copy(vphone_pci_bus_t *bus, const struct guest_seg *s, uint32_t n, uint8_t *host, bool to_guest) {
    for (uint32_t i = 0; i < n;) {
        uint64_t lo = s[i].rel, hi = lo + s[i].len;
        uint32_t j = i + 1U;
        for (; j < n; j++) {
            uint64_t a = s[j].rel < lo ? s[j].rel : lo, z = s[j].rel + s[j].len > hi ? s[j].rel + s[j].len : hi;
            if (z - (a & ~(VPHONE_PAGE_SZ - 1ULL)) > WINDOW_SPAN) break;
            lo = a;
            hi = z;
        }
        /* As for local images: a short-lived alias of the shared RAM object, so that host mappings of
         * guest pages do not count twice in the footprint. */
        uint64_t base = lo & ~(VPHONE_PAGE_SZ - 1ULL);
        uint8_t *win = MAP_FAILED;
        if (bus->ram_fd >= 0) {
            win = mmap(NULL, (size_t)(hi - base), PROT_READ | PROT_WRITE, MAP_SHARED, bus->ram_fd, (off_t)base);
        }
        uint8_t *g = win != MAP_FAILED ? win : bus->guest_ram + base;
        for (; i < j; i++) {
            uint8_t *p = g + (s[i].rel - base);
            memcpy(to_guest ? p : host, to_guest ? host : p, s[i].len);
            host += s[i].len;
        }
        if (win != MAP_FAILED) (void)munmap(win, (size_t)(hi - base));
    }
}

static bool ctx_copy(vphone_blkio_req_t *req, uint64_t off, void *host, size_t len, bool to_caller) {
    struct blk_ctx *c = req->user;
    struct vphone_pci_blkio *b = c->b;
    vphone_pci_bus_t *bus = b->dev->bus;
    const iov_seg_t *v = to_caller ? c->chain.w : c->chain.r;
    uint32_t nv = to_caller ? c->chain.nw : c->chain.nr, n = 0;
    struct guest_seg segs[VIRTIO_MAX_IOV];
    uint64_t skip = c->data_off + off, left = len;
    for (uint32_t i = 0; i < nv && left > 0ULL; i++) {
        if (skip >= v[i].len) { skip -= v[i].len; continue; }
        uint64_t k = v[i].len - skip;
        if (k > left) k = left;
        /* vq_pop only lets pointers into guest RAM through. */
        segs[n++] = (struct guest_seg){ (uint64_t)(v[i].base - bus->guest_ram) + skip, (uint32_t)k };
        left -= k;
        skip = 0ULL;
    }
    if (left > 0ULL) return false;
    pthread_mutex_lock(&b->dev->lock);
    bool current = c->gen == b->gen;
    if (current) b->copies++;
    pthread_mutex_unlock(&b->dev->lock);
    if (!current) return false;
    window_copy(bus, segs, n, host, to_caller);
    pthread_mutex_lock(&b->dev->lock);
    if (--b->copies == 0U) pthread_cond_broadcast(&b->cond);
    pthread_mutex_unlock(&b->dev->lock);
    return true;
}

/* ---- Completion ---- */

/* Pushes finished requests to the used ring. Completions that arrive while the interrupt of the
 * previous ones is being raised are collected and share the next one. */
static void complete_locked(struct vphone_pci_blkio *b) {
    vphone_pci_dev_t *dev = b->dev;
    if (b->completing || b->plugged) return;
    b->completing = true;
    while (!TAILQ_EMPTY(&b->completed)) {
        virtq_t *vq = &dev->vqs[0];
        bool notify = false;
        struct blk_ctx *c;
        while ((c = TAILQ_FIRST(&b->completed))) {
            TAILQ_REMOVE(&b->completed, c, link);
            if (c->gen == b->gen && !dev->u.blk.stop && vq->enable) {
                if (c->chain.w_bytes >= 1U) {
                    vphone_pci_int_iov_copy(c->chain.w, c->chain.nw, c->chain.w_bytes - 1U, &c->status, 1U, true);
                }
                vphone_pci_int_vq_push(dev->bus, vq, c->head, c->used_len, &notify);
            }
            free(c->extra);
            c->extra = NULL;
            bool wake = TAILQ_EMPTY(&b->free);
            TAILQ_INSERT_HEAD(&b->free, c, link);
            if (--b->inflight == 0U || wake) pthread_cond_broadcast(&b->cond);
        }
        pending_irq_t irq = {0};
        if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, vq->msix_vector, 1U, &irq);
        if (irq.fire) {
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
            pthread_mutex_lock(&dev->lock);
        }
    }
    b->completing = false;
    if (b->inflight == 0U) pthread_cond_broadcast(&b->cond);
}

static void ctx_part_done(struct blk_ctx *c, uint8_t status) {
    struct vphone_pci_blkio *b = c->b;
    pthread_mutex_lock(&b->dev->lock);
    if (status != BLK_S_OK) c->status = status;
    if (--c->parts == 0U) {
        TAILQ_INSERT_TAIL(&b->completed, c, link);
        complete_locked(b);
    }
    pthread_mutex_unlock(&b->dev->lock);
}

static void ctx_done(vphone_blkio_req_t *req, int status) {
    ctx_part_done(req->user, status ? BLK_S_IOERR : BLK_S_OK);
}

/* ---- Submission ---- */

static bool range_ok(uint64_t size, uint64_t sector, uint64_t len) {
    return (len & 511ULL) == 0ULL && sector <= size / 512ULL && len <= size - sector * 512ULL;
}

static void submit_op(struct blk_ctx *c, vphone_blkio_req_t *req, uint8_t op, uint64_t off, uint64_t len) {
    *req = (vphone_blkio_req_t){ .op = op, .offset = off, .length = len, .copy = ctx_copy, .done = ctx_done, .user = c };
    vphone_blkio_submit(c->b->engine, req);
}

static uint8_t submit_discard(struct blk_ctx *c, uint32_t hdr_len) {
    struct vphone_pci_blkio *b = c->b;
    uint64_t size = b->dev->u.blk.size_bytes;
    uint32_t n = (c->chain.r_bytes - hdr_len) / (uint32_t)sizeof(struct discard_seg);
    if (b->dev->u.blk.read_only || n > DISCARD_SEGS) return BLK_S_IOERR;
    if (n > 1U && !(c->extra = calloc(n - 1U, sizeof(*c->extra)))) return BLK_S_IOERR;
    c->parts += n;
    uint32_t skipped = 0;
    for (uint32_t i = 0; i < n; i++) {
        struct discard_seg s;
        vphone_pci_int_iov_copy(c->chain.r, c->chain.nr, hdr_len + i * (uint32_t)sizeof(s), &s, (uint32_t)sizeof(s), false);
        uint64_t len = (uint64_t)s.num_sectors * 512ULL;
        uint64_t from = (b->base_offset + s.sector * 512ULL + 4095ULL) & ~4095ULL;
        uint64_t to = (b->base_offset + s.sector * 512ULL + len) & ~4095ULL;
        /* Discard is a hint: segments that are out of range or too small are ignored. */
        if (!range_ok(size, s.sector, len) || to <= from) { skipped++; continue; }
        submit_op(c, i == 0U ? &c->req : &c->extra[i - 1U], VPHONE_BLKIO_TRIM, from, to - from);
    }
    for (; skipped > 0U; skipped--) ctx_part_done(c, BLK_S_OK);
    return BLK_S_OK;
}

/* Starts one request. The context holds an extra part, so it cannot complete before this returns. */
static bool ctx_start(struct blk_ctx *c) {
    struct vphone_pci_blkio *b = c->b;
    vphone_pci_dev_t *dev = b->dev;
    const vq_chain_t *ch = &c->chain;
    struct virtio_blk_req_hdr hdr;
    uint64_t size = dev->u.blk.size_bytes;
    uint8_t status = BLK_S_OK;
    bool read = false;
    c->parts = 1U;
    c->status = BLK_S_OK;
    c->used_len = ch->w_bytes >= 1U ? 1U : 0U;
    if (ch->r_bytes < sizeof(hdr) || ch->w_bytes < 1U) {
        ctx_part_done(c, BLK_S_IOERR);
        return false;
    }
    vphone_pci_int_iov_copy(ch->r, ch->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    uint32_t data_w = ch->w_bytes - 1U, hdr_len = (uint32_t)sizeof(hdr);
    bool ext = hdr.type == T_APPLE_IN_EXT || hdr.type == T_APPLE_OUT_EXT;
    if (ext) {
        uint8_t crypt = 0U;
        hdr_len = hdr.type == T_APPLE_IN_EXT ? ch->r_bytes : ch->r_bytes & 511U;
        if (hdr_len < sizeof(hdr) || hdr_len > EXT_HDR_MAX || (hdr.type == T_APPLE_OUT_EXT && ch->w_bytes != 1U)) {
            ctx_part_done(c, BLK_S_IOERR);
            return false;
        }
        if (hdr_len > EXT_HDR_CRYPT) vphone_pci_int_iov_copy(ch->r, ch->nr, EXT_HDR_CRYPT, &crypt, 1U, false);
        if (crypt) {
            ctx_part_done(c, BLK_S_UNSUPP);
            return false;
        }
        hdr.type = hdr.type == T_APPLE_IN_EXT ? BLK_T_IN : BLK_T_OUT;
    }
    switch (hdr.type) {
    case BLK_T_IN:
        if (!range_ok(size, hdr.sector, data_w)) { status = BLK_S_IOERR; break; }
        c->used_len = data_w + 1U;
        c->data_off = 0U;
        c->parts++;
        read = true;
        submit_op(c, &c->req, VPHONE_BLKIO_READ, b->base_offset + hdr.sector * 512ULL, data_w);
        break;
    case BLK_T_OUT: {
        uint64_t len = ch->r_bytes - hdr_len;
        if (dev->u.blk.read_only || !range_ok(size, hdr.sector, len)) { status = BLK_S_IOERR; break; }
        c->data_off = hdr_len;
        c->parts++;
        submit_op(c, &c->req, VPHONE_BLKIO_WRITE, b->base_offset + hdr.sector * 512ULL, len);
        break;
    }
    case BLK_T_FLUSH:
    case BLK_T_APPLE_BARRIER:
        c->parts++;
        submit_op(c, &c->req, hdr.type == BLK_T_FLUSH ? VPHONE_BLKIO_FLUSH : VPHONE_BLKIO_BARRIER, 0ULL, 0ULL);
        break;
    case BLK_T_DISCARD:
        status = submit_discard(c, hdr_len);
        break;
    case BLK_T_GET_ID: {
        char id[20] = { 0 };
        snprintf(id, sizeof(id), "%s", vphone_pci_int_blk_id(dev->u.blk.cfg.apple_role));
        uint32_t n = data_w < sizeof(id) ? data_w : (uint32_t)sizeof(id);
        c->data_off = 0U;
        c->req.user = c;
        (void)ctx_copy(&c->req, 0ULL, id, n, true);
        c->used_len = n + 1U;
        break;
    }
    default:
        status = BLK_S_UNSUPP;
    }
    ctx_part_done(c, status);
    return read;
}

void *vphone_pci_int_blkio_worker(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_pci_dev_t *dev = arg;
    struct vphone_pci_blkio *b = dev->u.blk.engine;
    struct blk_ctx *batch[BATCH_MAX];
    blkio_thread_setup("vphone-blkio");
    pthread_mutex_lock(&dev->lock);
    while (!dev->u.blk.stop) {
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_worker_quiesce_point(dev->bus);
            pthread_mutex_lock(&dev->lock);
            continue;
        }
        if (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst)) {
            /* The flag first, then another look: the vCPU sets kicked first and then reads it. */
            atomic_store_explicit(&dev->u.blk.sleeping, 1U, memory_order_seq_cst);
            if (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) &&
                !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
                pthread_cond_wait(&dev->u.blk.cond, &dev->lock);
            }
            atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
            continue;
        }
        atomic_store_explicit(&dev->u.blk.kicked, 0U, memory_order_seq_cst);
        for (;;) {
            if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
                pthread_mutex_unlock(&dev->lock);
                vphone_pci_worker_quiesce_point(dev->bus);
                pthread_mutex_lock(&dev->lock);
                if (dev->u.blk.stop) break;
            }
            uint32_t n = 0;
            while (TAILQ_EMPTY(&b->free) && !dev->u.blk.stop) pthread_cond_wait(&b->cond, &dev->lock);
            struct blk_ctx *c;
            while (!dev->u.blk.stop && n < BATCH_MAX && (c = TAILQ_FIRST(&b->free)) &&
                   vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &c->head, &c->chain)) {
                TAILQ_REMOVE(&b->free, c, link);
                b->inflight++;
                c->gen = b->gen;
                batch[n++] = c;
            }
            if (n == 0U) break;
            b->plugged = true; /* One interrupt for whatever completes while submitting */
            pthread_mutex_unlock(&dev->lock);
            bool reads = false;
            for (uint32_t i = 0; i < n; i++) reads |= ctx_start(batch[i]);
            if (reads) vphone_blkio_kick(b->engine);
            pthread_mutex_lock(&dev->lock);
            b->plugged = false;
            complete_locked(b);
            if (!reads) {
                pthread_mutex_unlock(&dev->lock);
                vphone_blkio_kick(b->engine);
                pthread_mutex_lock(&dev->lock);
            }
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return NULL;
}

/* ---- Lifecycle ---- */

struct vphone_pci_blkio *vphone_pci_int_blkio_open(const char *url, bool read_only, const vphone_blkio_options_t *opts,
                                                   uint64_t *out_bytes) {
    char err[512] = { 0 };
    vphone_blkio_t *e = vphone_blkio_open(url, read_only, opts, err, sizeof(err));
    if (!e) {
        BLKIO_LOG("%s\n", err);
        return NULL;
    }
    struct vphone_pci_blkio *b = calloc(1, sizeof(*b));
    if (b) b->ctxs = calloc(REQ_CTXS, sizeof(*b->ctxs));
    if (!b || !b->ctxs) {
        free(b);
        (void)vphone_blkio_close(e);
        return NULL;
    }
    b->engine = e;
    pthread_cond_init(&b->cond, NULL);
    TAILQ_INIT(&b->free);
    TAILQ_INIT(&b->completed);
    for (uint32_t i = 0; i < REQ_CTXS; i++) {
        b->ctxs[i].b = b;
        TAILQ_INSERT_TAIL(&b->free, &b->ctxs[i], link);
    }
    *out_bytes = vphone_blkio_size(e);
    atomic_store(&g_last_error, 0);
    return b;
}

void vphone_pci_int_blkio_bind(vphone_pci_dev_t *dev, struct vphone_pci_blkio *b) {
    b->dev = dev;
    dev->u.blk.engine = b;
}

void vphone_pci_int_blkio_on_reset_locked(vphone_pci_dev_t *dev) {
    struct vphone_pci_blkio *b = dev->u.blk.engine;
    if (!b) return;
    b->gen++;
    while (b->copies > 0U) pthread_cond_wait(&b->cond, &dev->lock);
}

void vphone_pci_int_blkio_wake_locked(vphone_pci_dev_t *dev) {
    if (dev->u.blk.engine) pthread_cond_broadcast(&dev->u.blk.engine->cond);
}

struct blkio_sync_flush {
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    bool            done;
    int             status;
};

static void blkio_sync_flush_done(vphone_blkio_req_t *req, int status) {
    struct blkio_sync_flush *sf = req->user;
    pthread_mutex_lock(&sf->lock);
    sf->status = status;
    sf->done = true;
    pthread_cond_signal(&sf->cond);
    pthread_mutex_unlock(&sf->lock);
}

int vphone_pci_int_blkio_flush(vphone_pci_dev_t *dev) {
    pthread_mutex_lock(&dev->lock);
    struct vphone_pci_blkio *b = dev->u.blk.engine;
    if (!b || dev->u.blk.stop) {
        pthread_mutex_unlock(&dev->lock);
        return -1;
    }
    while (!dev->u.blk.stop && (b->inflight > 0U || b->completing || !TAILQ_EMPTY(&b->completed))) {
        complete_locked(b);
        if (b->inflight > 0U || b->completing) {
            pthread_cond_wait(&b->cond, &dev->lock);
        }
    }
    bool stopped = dev->u.blk.stop;
    vphone_blkio_t *engine = b->engine;
    pthread_mutex_unlock(&dev->lock);
    if (stopped || !engine) return -1;

    struct blkio_sync_flush sf = {
        .lock = PTHREAD_MUTEX_INITIALIZER,
        .cond = PTHREAD_COND_INITIALIZER,
        .done = false,
        .status = 0,
    };
    vphone_blkio_req_t req = {
        .op = VPHONE_BLKIO_FLUSH,
        .done = blkio_sync_flush_done,
        .user = &sf,
    };
    vphone_blkio_submit(engine, &req);
    vphone_blkio_kick(engine);

    pthread_mutex_lock(&sf.lock);
    while (!sf.done) {
        pthread_cond_wait(&sf.cond, &sf.lock);
    }
    int status = sf.status;
    pthread_mutex_unlock(&sf.lock);
    pthread_cond_destroy(&sf.cond);
    pthread_mutex_destroy(&sf.lock);
    return status == 0 ? 0 : -1;
}

/* The worker has been joined. Ends only when every write is on the server, or the engine gave up. */
void vphone_pci_int_blkio_close(struct vphone_pci_blkio *b) {
    vphone_blkio_stats_t st;
    vphone_blkio_get_stats(b->engine, &st);
    int rc = vphone_blkio_close(b->engine);
    BLKIO_LOG("closed: reads=%llu (%.1f%% of bytes cached) writes=%llu flushes=%llu barriers=%llu trims=%llu; "
              "server: reads=%llu writes=%llu flushes=%llu; read-ahead=%llu boot-set=%llu stalls=%llu "
              "reconnects=%llu replayed=%llu\n",
              st.reads, st.read_bytes ? 100.0 * (double)st.read_hit_bytes / (double)st.read_bytes : 0.0, st.writes,
              st.flushes, st.barriers, st.trims, st.backend_reads, st.backend_writes, st.backend_flushes,
              st.read_ahead_chunks, st.boot_prefetch_chunks, st.write_stalls, st.reconnects, st.replayed_writes);
    if (rc) {
        BLKIO_LOG("DATA LOSS: the last writes did not reach the server: %s\n", strerror(rc));
        atomic_store(&g_last_error, rc);
    }
    pthread_cond_destroy(&b->cond);
    free(b->ctxs);
    free(b);
}

/* ---- Trace and latency injection for plain local images ---- */

void vphone_pci_int_blk_measure(vphone_pci_dev_t *dev, const vq_chain_t *ch, uint64_t t_pop, uint8_t status, uint32_t depth) {
    struct virtio_blk_req_hdr hdr;
    if (vphone_pci_int_iov_copy(ch->r, ch->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false) != sizeof(hdr)) return;
    uint8_t op;
    uint64_t off = hdr.sector * 512ULL, len = 0ULL;
    switch (hdr.type) {
    case BLK_T_IN:
    case T_APPLE_IN_EXT: op = VPHONE_BLKIO_READ; len = ch->w_bytes ? ch->w_bytes - 1U : 0U; break;
    case BLK_T_OUT: op = VPHONE_BLKIO_WRITE; len = ch->r_bytes - (uint32_t)sizeof(hdr); break;
    case T_APPLE_OUT_EXT: op = VPHONE_BLKIO_WRITE; len = ch->r_bytes & ~511U; break;
    case BLK_T_FLUSH: op = VPHONE_BLKIO_FLUSH; off = 0ULL; break;
    case BLK_T_APPLE_BARRIER: op = VPHONE_BLKIO_BARRIER; off = 0ULL; break;
    case BLK_T_DISCARD: {
        struct discard_seg s = { 0 };
        vphone_pci_int_iov_copy(ch->r, ch->nr, (uint32_t)sizeof(hdr), &s, (uint32_t)sizeof(s), false);
        op = VPHONE_BLKIO_TRIM;
        off = s.sector * 512ULL;
        len = (uint64_t)s.num_sectors * 512ULL;
        break;
    }
    default: return;
    }
    uint32_t us = op == VPHONE_BLKIO_READ ? dev->u.blk.inject_read_us : dev->u.blk.inject_write_us;
    if (us && op != VPHONE_BLKIO_BARRIER) blkio_precise_sleep(blkio_now_ns() + us * 1000ULL);
    vphone_blktrace_add(dev->u.blk.trace, t_pop, blkio_now_ns(), op,
                        status == BLK_S_OK ? 0U : VPHONE_BLKTRACE_F_ERROR, off, len, depth);
}

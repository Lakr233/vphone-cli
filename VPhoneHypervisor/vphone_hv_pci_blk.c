#include "vphone_hv_snap.h"
#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/queue.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

/* ---- VirtIO-blk Backend ---- */
#define BLK_T_APPLE_IN_EXT         0x100U
#define BLK_T_APPLE_OUT_EXT        0x101U
#define BLK_DISCARD_SEGS           16U /* Told to the guest */

typedef struct { uint64_t sector; uint32_t num_sectors, flags; } __attribute__((packed)) blk_discard_seg_t;

/* The same for a local and a remote disk: the guest must not see the difference. */
const char *vphone_pci_int_blk_id(uint8_t apple_role) {
    return apple_role == 1U ? "root" : apple_role == 2U ? "util" : "VirtIO Block";
}

typedef struct {
    uint64_t gpa;
    uint32_t len;
    uint64_t disk_off;
} blk_io_seg_t;

static uint8_t blk_io_exact(int fd, uint8_t *buf, uint32_t len, uint64_t off, bool do_write) {
    for (uint32_t done = 0; done < len;) {
        ssize_t n = do_write ? pwrite(fd, buf + done, len - done, (off_t)(off + done))
                             : pread(fd, buf + done, len - done, (off_t)(off + done));
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return BLK_S_IOERR;
        if (n == 0) { if (!do_write) memset(buf + done, 0, len - done); break; }
        done += (uint32_t)n;
    }
    return BLK_S_OK;
}

static uint8_t blk_io_exact_iov(int fd, struct iovec *iovs, int niov, uint64_t off, bool do_write) {
    if (niov <= 0) return BLK_S_OK;
    if (niov == 1) {
        return blk_io_exact(fd, (uint8_t *)iovs[0].iov_base, (uint32_t)iovs[0].iov_len, off, do_write);
    }
    int idx = 0;
    uint64_t cur_off = off;
    while (idx < niov) {
        ssize_t n = do_write ? pwritev(fd, iovs + idx, niov - idx, (off_t)cur_off)
                             : preadv(fd, iovs + idx, niov - idx, (off_t)cur_off);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) return BLK_S_IOERR;
        if (n == 0) {
            if (!do_write) {
                for (int k = idx; k < niov; k++) {
                    if (iovs[k].iov_len > 0U) memset(iovs[k].iov_base, 0, iovs[k].iov_len);
                }
            }
            break;
        }
        size_t adv = (size_t)n;
        cur_off += (uint64_t)adv;
        while (idx < niov && adv > 0U) {
            if (adv >= iovs[idx].iov_len) {
                adv -= iovs[idx].iov_len;
                idx++;
            } else {
                iovs[idx].iov_base = (uint8_t *)iovs[idx].iov_base + adv;
                iovs[idx].iov_len -= adv;
                adv = 0U;
            }
        }
    }
    return BLK_S_OK;
}

static uint8_t blk_io_run_iovs(
    int blk_fd,
    uint8_t *base_ptr,
    uint64_t base_rel,
    uint64_t dram_base,
    const blk_io_seg_t *segs,
    uint32_t start,
    uint32_t end,
    bool is_write
) {
    struct iovec iovs[VIRTIO_MAX_IOV];
    uint32_t k = start;
    while (k < end) {
        if (segs[k].len == 0U) { k++; continue; }
        uint64_t run_disk_off = segs[k].disk_off;
        uint64_t expected_off = run_disk_off;
        int niov = 0;
        while (k < end && niov < VIRTIO_MAX_IOV) {
            if (segs[k].len == 0U) { k++; continue; }
            if (segs[k].disk_off != expected_off) break;
            uint64_t seg_off = (segs[k].gpa - dram_base) - base_rel;
            uint8_t *ptr = base_ptr + seg_off;
            if (niov > 0 && (uint8_t *)iovs[niov - 1].iov_base + iovs[niov - 1].iov_len == ptr) {
                iovs[niov - 1].iov_len += segs[k].len;
            } else {
                iovs[niov].iov_base = ptr;
                iovs[niov].iov_len = segs[k].len;
                niov++;
            }
            expected_off += segs[k].len;
            k++;
        }
        uint8_t st = blk_io_exact_iov(blk_fd, iovs, niov, run_disk_off, is_write);
        if (st != BLK_S_OK) return st;
    }
    return BLK_S_OK;
}

static bool blk_hva_to_gpa(const vphone_pci_bus_t *bus, const uint8_t *hva, uint32_t len, uint64_t *out_gpa) {
    if (!bus || !bus->guest_ram || !hva) return false;
    uintptr_t p = (uintptr_t)hva;
    uintptr_t base = (uintptr_t)bus->guest_ram;
    if (p < base) return false;
    uint64_t rel = (uint64_t)(p - base);
    if ((uint64_t)len > bus->dram_size || rel > bus->dram_size - (uint64_t)len) return false;
    if (rel > UINT64_MAX - bus->dram_base) return false;
    *out_gpa = bus->dram_base + rel;
    return true;
}

static uint8_t blk_io_guest_segments(
    vphone_pci_bus_t *bus,
    int blk_fd,
    const blk_io_seg_t *segs,
    uint32_t nseg,
    bool is_write
) {
    if (nseg == 0U) return BLK_S_OK;
    if (!bus) return BLK_S_IOERR;
    uint8_t *ram = bus->ram_shared ? bus->ram_shared : bus->guest_ram;
    if (!ram) return BLK_S_IOERR;
    for (uint32_t i = 0; i < nseg; i++) {
        if (segs[i].len == 0U) continue;
        if (segs[i].gpa < bus->dram_base ||
            (uint64_t)segs[i].len > bus->dram_size ||
            (segs[i].gpa - bus->dram_base) > bus->dram_size - (uint64_t)segs[i].len) {
            return BLK_S_IOERR;
        }
    }
    return blk_io_run_iovs(blk_fd, ram, 0ULL, bus->dram_base, segs, 0U, nseg, is_write);
}

static bool blk_sync(int fd) {
    return fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0;
}

static void blk_exec_chain(
    vphone_pci_bus_t *bus,
    int fd,
    bool read_only,
    uint64_t base_offset,
    uint64_t blk_size,
    uint8_t apple_role,
    const vq_chain_t *chain,
    uint8_t *out_status,
    uint32_t *out_used_len
) {
    if (chain->r_bytes < sizeof(struct virtio_blk_req_hdr) || chain->w_bytes < 1U) {
        *out_status = BLK_S_IOERR;
        *out_used_len = chain->w_bytes >= 1U ? 1U : 0U;
        return;
    }
    struct virtio_blk_req_hdr hdr;
    vphone_pci_int_iov_copy(chain->r, chain->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    uint8_t status = BLK_S_OK; uint32_t data_w = chain->w_bytes - 1U, used_len = 1U;
    if (hdr.type == BLK_T_IN || hdr.type == BLK_T_APPLE_IN_EXT) {
        bool ext_layout_ok = true, ext_encrypted = false;
        if (hdr.type == BLK_T_APPLE_IN_EXT) {
            ext_layout_ok = (chain->r_bytes <= 96U && (data_w & 0x1ffU) == 0U);
            if (ext_layout_ok && chain->r_bytes > 0x11U) {
                uint8_t enc_flag = 0U;
                vphone_pci_int_iov_copy(chain->r, chain->nr, 0x11U, &enc_flag, 1U, false);
                ext_encrypted = (enc_flag != 0U);
            }
        }
        if (ext_encrypted) {
            status = BLK_S_UNSUPP;
        } else if (!ext_layout_ok || hdr.sector > blk_size / 512ULL ||
                   (uint64_t)data_w > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            blk_io_seg_t segs[VIRTIO_MAX_IOV];
            uint32_t nseg = 0U;
            uint64_t base_off = base_offset + hdr.sector * 512ULL;
            for (uint32_t i = 0, woff = 0; i < chain->nw && woff < data_w; i++) {
                uint32_t chunk = chain->w[i].len;
                if (chunk > data_w - woff) chunk = data_w - woff;
                if (chunk == 0U) continue;
                uint64_t gpa = 0ULL;
                if (nseg >= VIRTIO_MAX_IOV || !blk_hva_to_gpa(bus, chain->w[i].base, chunk, &gpa)) {
                    status = BLK_S_IOERR;
                    break;
                }
                segs[nseg++] = (blk_io_seg_t){ .gpa = gpa, .len = chunk, .disk_off = base_off + woff };
                woff += chunk;
            }
            if (status == BLK_S_OK) {
                status = blk_io_guest_segments(bus, fd, segs, nseg, false);
            }
            used_len = data_w + 1U;
        }
    } else if (hdr.type == BLK_T_OUT || hdr.type == BLK_T_APPLE_OUT_EXT) {
        uint32_t hdr_len = (uint32_t)sizeof(hdr);
        bool ext_ok = true, ext_encrypted = false;
        if (hdr.type == BLK_T_APPLE_OUT_EXT) {
            hdr_len = chain->r_bytes & 0x1ffU;
            if (chain->w_bytes != 1U || hdr_len < sizeof(hdr) || hdr_len > 96U) {
                ext_ok = false;
            } else if (hdr_len > 0x11U) {
                uint8_t enc_flag = 0U;
                vphone_pci_int_iov_copy(chain->r, chain->nr, 0x11U, &enc_flag, 1U, false);
                ext_encrypted = (enc_flag != 0U);
            }
        }
        uint64_t data_r = (chain->r_bytes >= hdr_len) ? ((uint64_t)chain->r_bytes - hdr_len) : 0ULL;
        if (ext_encrypted) {
            status = BLK_S_UNSUPP;
        } else if (!ext_ok || read_only || hdr.sector > blk_size / 512ULL || data_r > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            blk_io_seg_t segs[VIRTIO_MAX_IOV];
            uint32_t nseg = 0U;
            uint64_t base_off = base_offset + hdr.sector * 512ULL;
            uint32_t skip = hdr_len, woff = 0;
            for (uint32_t i = 0; i < chain->nr; i++) {
                uint32_t slen = chain->r[i].len;
                if (skip >= slen) { skip -= slen; continue; }
                uint32_t chunk = slen - skip;
                uint64_t gpa = 0ULL;
                if (nseg >= VIRTIO_MAX_IOV || !blk_hva_to_gpa(bus, chain->r[i].base + skip, chunk, &gpa)) {
                    status = BLK_S_IOERR;
                    break;
                }
                segs[nseg++] = (blk_io_seg_t){ .gpa = gpa, .len = chunk, .disk_off = base_off + woff };
                woff += chunk; skip = 0;
            }
            if (status == BLK_S_OK) {
                status = blk_io_guest_segments(bus, fd, segs, nseg, true);
            }
        }
    } else if (hdr.type == BLK_T_FLUSH || hdr.type == BLK_T_APPLE_BARRIER) {
        /* Cached disk mode (matching VZDiskImageCachingMode.cached):
         * writes hit host page cache in queue order; fsync on shutdown.
         * The util disk has the NVRAM. The guest writes little to it, and saves the
         * next bank over the older one only because this one is on the disk. */
        status = (apple_role == 2U && !blk_sync(fd)) ? BLK_S_IOERR : BLK_S_OK;
    } else if (hdr.type == BLK_T_DISCARD) {
        if (read_only) {
            status = BLK_S_IOERR;
        } else {
            blk_discard_seg_t seg;
            uint32_t data_r = (chain->r_bytes > sizeof(hdr)) ? (chain->r_bytes - (uint32_t)sizeof(hdr)) : 0U;
            uint64_t total_sectors = blk_size / 512ULL;
            for (uint32_t off = 0; off + sizeof(seg) <= data_r; off += (uint32_t)sizeof(seg)) {
                vphone_pci_int_iov_copy(
                    chain->r, chain->nr, (uint32_t)sizeof(hdr) + off, &seg, (uint32_t)sizeof(seg), false
                );
                if (seg.sector <= total_sectors && (uint64_t)seg.num_sectors <= total_sectors - seg.sector) {
                    uint64_t off_bytes = base_offset + seg.sector * 512ULL;
                    uint64_t len_bytes = (uint64_t)seg.num_sectors * 512ULL;
                    uint64_t a_start = (off_bytes + 4095ULL) & ~4095ULL;
                    uint64_t a_end = (off_bytes + len_bytes) & ~4095ULL;
                    if (a_end > a_start) {
                        struct fpunchhole ph = {
                            .fp_flags = 0,
                            .reserved = 0,
                            .fp_offset = (off_t)a_start,
                            .fp_length = (off_t)(a_end - a_start),
                        };
                        (void)fcntl(fd, F_PUNCHHOLE, &ph);
                    }
                }
            }
            status = BLK_S_OK;
        }
    } else if (hdr.type == BLK_T_GET_ID) {
        char id[20];
        memset(id, 0, sizeof(id));
        snprintf(id, sizeof(id), "%s", vphone_pci_int_blk_id(apple_role));
        uint32_t clen = data_w < sizeof(id) ? data_w : (uint32_t)sizeof(id);
        vphone_pci_int_iov_copy(chain->w, chain->nw, 0U, id, clen, true); used_len = clen + 1U;
    } else status = BLK_S_UNSUPP;
    *out_status = status;
    *out_used_len = used_len;
}

/* ---- Request queue ----
 *
 * One worker thread belongs to the disk. It pops requests and runs them itself, so a guest that waits
 * for every request never pays for a second thread. Helpers join only while requests take long enough
 * to be worth a handover (BLK_SLOW_US), and only when there is a request another thread could start:
 * reads of cached data stay on one thread. A helper is created the first time it is needed and sleeps
 * when it is not. Every thread looks at the virtqueue again before it sleeps, and one at most polls.
 *
 * Order. Requests are kept in the order of the virtqueue. One may start when no unfinished request in
 * front of it conflicts with it:
 *  - A read waits for the read it continues, so a stream reaches the host in order. The host reads ahead
 *    only for such a stream. Other reads run side by side, overlapping ones too.
 *  - Whatever changes the disk (write, discard) and FLUSH and the Apple barrier run one after another,
 *    in order. So a FLUSH, and a barrier, starts after every write in front of it is done, and nothing
 *    is written behind it before it is done.
 *  - A read conflicts with the writes and discards it overlaps, in both directions: it sees all older
 *    ones and no newer one. It passes the others, and FLUSH and the barrier.
 *  - Anything else, WRITE ZEROES included (which is not offered to the guest), runs alone.
 * This holds across batches, not only within one. Each request is completed as soon as it is done, so
 * completions can be out of order; interrupts of requests that finish together are merged.
 *
 * All of it is under the device lock, except the I/O itself, the interrupt and the atomics, which let
 * the vCPU skip the lock when it rings the doorbell. */

#define BLK_QUEUE_MAX   32U  /* Requests taken from the virtqueue and not yet completed */
#define BLK_HELPERS     3U   /* An iPadOS guest starts as fast with 1 to 3 as with 7 */
#define BLK_POLL_US     20ULL
#define BLK_SLOW_US     40ULL /* A handover to a sleeping thread costs 5 to 10 us */
#define BLK_SLOW_STEP   8U    /* Two slow requests among eight fast ones bring the helpers in ... */
#define BLK_SLOW_MAX    24U   /* ... and 16 fast ones in a row send them away */
#define BLK_IRQ_HOLD_US 50ULL /* Looked at between requests: a finished one waits this long for others, plus the next request, however slow that is */

typedef enum { BLK_READ, BLK_CHANGE, BLK_ORDER, BLK_ALONE } blk_access_t;

typedef struct blk_req {
    TAILQ_ENTRY(blk_req) link;
    uint64_t     first, end; /* Sectors; empty for BLK_ORDER and BLK_ALONE */
    uint64_t     t_pop;
    uint32_t     used_len, depth;
    uint16_t     head;
    uint8_t      status;
    bool         running;
    blk_access_t access;
    vq_chain_t   chain;
} blk_req_t;

typedef struct {
    TAILQ_HEAD(blk_req_list, blk_req) open, free; /* open: in the order of the virtqueue */
    uint32_t         nopen, nrunning;
    uint32_t         nhelpers, idle, calls;       /* calls: helpers told to wake up that have not yet */
    uint32_t         drain_waiters;
    bool             irq_due, raising;
    uint64_t         irq_since;
    uint64_t         poll_ticks, slow_ticks, hold_ticks;
    _Atomic uint32_t looking; /* Threads that will look at the virtqueue before any slow I/O */
    _Atomic uint32_t spare;   /* Helpers that can be called */
    _Alignas(128) _Atomic uint32_t slow; /* Score of late: up with each request over BLK_SLOW_US, down with others */
    _Alignas(128) pthread_cond_t helper_cond, drained;
    pthread_t        helpers[BLK_HELPERS];
    blk_req_t        reqs[BLK_QUEUE_MAX];
} blk_queue_t;

static uint64_t blk_us_to_ticks(uint64_t us) {
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0U) tb = (mach_timebase_info_data_t){ 125U, 3U };
    return (us * 1000ULL * (uint64_t)tb.denom) / (uint64_t)tb.numer;
}

static uint64_t blk_end_sector(uint64_t first, uint64_t n) { return n > UINT64_MAX - first ? UINT64_MAX : first + n; }

static void blk_classify(blk_req_t *r) {
    const vq_chain_t *ch = &r->chain;
    struct virtio_blk_req_hdr hdr;
    r->access = BLK_ALONE;
    r->first = r->end = 0ULL;
    if (ch->r_bytes < sizeof(hdr) || ch->w_bytes < 1U) return;
    vphone_pci_int_iov_copy(ch->r, ch->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    switch (hdr.type) {
    case BLK_T_IN:
    case BLK_T_APPLE_IN_EXT:
        r->access = BLK_READ;
        r->first = hdr.sector;
        r->end = blk_end_sector(hdr.sector, ((uint64_t)ch->w_bytes - 1ULL + 511ULL) / 512ULL);
        break;
    case BLK_T_OUT:
    case BLK_T_APPLE_OUT_EXT: {
        uint64_t len = hdr.type == BLK_T_OUT ? ch->r_bytes - (uint64_t)sizeof(hdr) + 511ULL : ch->r_bytes;
        r->access = BLK_CHANGE;
        r->first = hdr.sector;
        r->end = blk_end_sector(hdr.sector, len / 512ULL);
        break;
    }
    case BLK_T_FLUSH:
    case BLK_T_APPLE_BARRIER:
        r->access = BLK_ORDER;
        break;
    case BLK_T_DISCARD: {
        uint32_t n = (ch->r_bytes - (uint32_t)sizeof(hdr)) / (uint32_t)sizeof(blk_discard_seg_t);
        if (n == 0U || n > BLK_DISCARD_SEGS) break; /* Alone */
        r->access = BLK_CHANGE;
        r->first = UINT64_MAX;
        for (uint32_t i = 0; i < n; i++) {
            blk_discard_seg_t s;
            vphone_pci_int_iov_copy(ch->r, ch->nr, (uint32_t)(sizeof(hdr) + i * sizeof(s)), &s, (uint32_t)sizeof(s), false);
            uint64_t end = blk_end_sector(s.sector, s.num_sectors);
            if (s.sector < r->first) r->first = s.sector;
            if (end > r->end) r->end = end;
        }
        break;
    }
    default:
        break;
    }
}

/* a is in front of b. */
static bool blk_conflict(const blk_req_t *a, const blk_req_t *b) {
    if (a->access == BLK_READ && b->access == BLK_READ) return b->first == a->end;
    if (a->access == BLK_ALONE || b->access == BLK_ALONE) return true;
    if (a->access != BLK_READ && b->access != BLK_READ) return true;
    return a->first < b->end && b->first < a->end;
}

/* The oldest request that may start now. */
static blk_req_t *blk_startable_locked(blk_queue_t *q) {
    blk_req_t *r, *e;
    if (q->nrunning == 0U) return TAILQ_FIRST(&q->open);
    TAILQ_FOREACH(r, &q->open, link) {
        if (r->running) continue;
        for (e = TAILQ_FIRST(&q->open); e != r && !blk_conflict(e, r); e = TAILQ_NEXT(e, link)) {}
        if (e == r) return r;
    }
    return NULL;
}

/* Takes what fits from the virtqueue. What does not is taken when a request completes. */
static void blk_fill_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    if (dev->u.blk.stop || atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) return;
    atomic_store_explicit(&dev->u.blk.kicked, 0U, memory_order_seq_cst);
    bool measure = dev->u.blk.trace || dev->u.blk.inject_read_us || dev->u.blk.inject_write_us;
    uint64_t now = 0ULL;
    blk_req_t *r;
    while ((r = TAILQ_FIRST(&q->free)) && vphone_pci_int_vq_pop(dev->bus, &dev->vqs[0], &r->head, &r->chain)) {
        TAILQ_REMOVE(&q->free, r, link);
        blk_classify(r);
        r->running = false;
        r->depth = ++q->nopen;
        TAILQ_INSERT_TAIL(&q->open, r, link);
        if (measure && !now) now = vphone_blktrace_now();
        r->t_pop = now;
    }
}

static void *blk_helper_main(void *arg);

static bool blk_is_slow(blk_queue_t *q) { return atomic_load_explicit(&q->slow, memory_order_relaxed) > BLK_SLOW_STEP; }

static void blk_call_helper_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    if (atomic_load_explicit(&q->spare, memory_order_relaxed) == 0U) return;
    atomic_fetch_sub_explicit(&q->spare, 1U, memory_order_relaxed);
    q->calls++;
    if (q->idle >= q->calls) {
        pthread_cond_signal(&q->helper_cond);
    } else if (q->nhelpers < BLK_HELPERS &&
               pthread_create(&q->helpers[q->nhelpers], NULL, blk_helper_main, dev) == 0) {
        q->nhelpers++;
    } /* else a helper that is about to start or to go idle takes the call, and the others do the work */
}

static void blk_wake_drain_locked(blk_queue_t *q) {
    if (q->drain_waiters > 0U && q->nopen == 0U) pthread_cond_broadcast(&q->drained);
}

/* Raises the interrupt for all completions so far. Those that arrive meanwhile share the next one. */
static bool blk_raise_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    if (!q->irq_due || q->raising) return false;
    q->raising = true;
    while (q->irq_due) {
        pending_irq_t irq = {0};
        q->irq_due = false;
        if (!dev->u.blk.stop && dev->vqs[0].enable) {
            vphone_pci_int_dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
        }
        if (!irq.fire) continue;
        pthread_mutex_unlock(&dev->lock);
        vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
        pthread_mutex_lock(&dev->lock);
    }
    q->raising = false;
    blk_wake_drain_locked(q);
    return true;
}

static void blk_complete_locked(vphone_pci_dev_t *dev, blk_queue_t *q, blk_req_t *r, uint64_t now) {
    if (!dev->u.blk.stop && dev->vqs[0].enable) {
        bool notify = false;
        if (r->chain.w_bytes >= 1U) {
            vphone_pci_int_iov_copy(r->chain.w, r->chain.nw, r->chain.w_bytes - 1U, &r->status, 1U, true);
        }
        vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], r->head, r->used_len, &notify);
        if (notify && !q->irq_due) {
            q->irq_due = true;
            q->irq_since = now;
        }
    }
    TAILQ_REMOVE(&q->open, r, link);
    TAILQ_INSERT_HEAD(&q->free, r, link);
    q->nopen--;
    q->nrunning--;
    blk_wake_drain_locked(q);
}

/* Runs requests until none is left that this thread could start. Returns whether it ran any. */
static bool blk_serve_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    const bool measure = dev->u.blk.trace || dev->u.blk.inject_read_us || dev->u.blk.inject_write_us;
    bool ran = false;
    uint64_t now = 0ULL;
    for (;;) {
        /* While requests are fast, what was taken is finished first: fewer looks at memory the guest writes. */
        blk_req_t *r = blk_is_slow(q) ? NULL : blk_startable_locked(q);
        /* The guest is told before FLUSH and the barrier, before each request while requests are slow, and before this thread
         * has nothing to do. While they are fast, a read that turns out to be slow still holds up what finished before it. */
        if (q->irq_due && (!r || r->access == BLK_ORDER || now - q->irq_since > q->hold_ticks) && blk_raise_locked(dev, q)) continue;
        if (!r) {
            blk_fill_locked(dev, q);
            if (!(r = blk_startable_locked(q))) return ran;
        }
        r->running = true;
        q->nrunning++;
        ran = true;
        const bool slow = blk_is_slow(q);
        if (slow) {
            atomic_fetch_sub_explicit(&q->looking, 1U, memory_order_seq_cst);
            /* The doorbell counted on this thread until now. */
            if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst)) blk_fill_locked(dev, q);
            if (blk_startable_locked(q)) blk_call_helper_locked(dev, q);
        }
        pthread_mutex_unlock(&dev->lock);

        uint64_t t0 = mach_absolute_time();
        blk_exec_chain(dev->bus, dev->u.blk.fd, dev->u.blk.read_only, dev->u.blk.base_offset, dev->u.blk.size_bytes,
                       dev->u.blk.cfg.apple_role, &r->chain, &r->status, &r->used_len);
        if (measure) vphone_pci_int_blk_measure(dev, &r->chain, r->t_pop, r->status, r->depth);
        now = mach_absolute_time();

        pthread_mutex_lock(&dev->lock);
        if (slow) atomic_fetch_add_explicit(&q->looking, 1U, memory_order_seq_cst);
        const uint32_t was = atomic_load_explicit(&q->slow, memory_order_relaxed);
        uint32_t score = was;
        if (now - t0 > q->slow_ticks) score = score + BLK_SLOW_STEP < BLK_SLOW_MAX ? score + BLK_SLOW_STEP : BLK_SLOW_MAX;
        else if (score > 0U) score--;
        if (score != was) atomic_store_explicit(&q->slow, score, memory_order_relaxed);
        blk_complete_locked(dev, q, r, now);
    }
}

/* Watches for the doorbell for a moment after I/O. A guest that has one request outstanding, such as
 * APFS metadata and dyld, sends the next within a few us, and is served without a wakeup. */
static bool blk_poll_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    if (atomic_load_explicit(&q->looking, memory_order_relaxed) != 1U) return false; /* Somebody else does */
    bool got = false;
    pthread_mutex_unlock(&dev->lock);
    uint64_t deadline = mach_absolute_time() + q->poll_ticks;
    do {
        for (uint32_t s = 0; s < 32U && !got; s++) {
            got = atomic_load_explicit(&dev->u.blk.kicked, memory_order_acquire) != 0U;
            __asm__ volatile("yield" ::: "memory");
        }
    } while (!got && !dev->u.blk.stop && !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire) &&
             mach_absolute_time() < deadline);
    pthread_mutex_lock(&dev->lock);
    return got;
}

/* Until every request is completed and the guest has its interrupt. */
static void blk_drain_locked(vphone_pci_dev_t *dev, blk_queue_t *q) {
    q->drain_waiters++;
    while (q->nopen > 0U || q->raising) pthread_cond_wait(&q->drained, &dev->lock);
    q->drain_waiters--;
}

/* Serves until there is nothing left to do. The vCPU sets kicked and then reads sleeping and looking; here
 * they are set first and kicked is read after them, so a doorbell is always seen by one side. */
static void blk_run_locked(vphone_pci_dev_t *dev, blk_queue_t *q, bool worker) {
    do {
        atomic_fetch_add_explicit(&q->looking, 1U, memory_order_seq_cst);
        if (worker) atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
        while (blk_serve_locked(dev, q) && blk_poll_locked(dev, q)) {}
        if (worker) atomic_store_explicit(&dev->u.blk.sleeping, 1U, memory_order_seq_cst);
        atomic_fetch_sub_explicit(&q->looking, 1U, memory_order_seq_cst);
    } while (atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) && !dev->u.blk.stop &&
             !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire));
}

static void *blk_helper_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    pthread_setname_np("vphone-blk-helper");
    vphone_pci_dev_t *dev = arg;
    blk_queue_t *q = dev->u.blk.batch;
    pthread_mutex_lock(&dev->lock);
    for (;;) {
        q->idle++;
        while (q->calls == 0U && !dev->u.blk.stop) pthread_cond_wait(&q->helper_cond, &dev->lock);
        q->idle--;
        if (q->calls == 0U) break;
        q->calls--;
        blk_run_locked(dev, q, false);
        atomic_fetch_add_explicit(&q->spare, 1U, memory_order_relaxed);
    }
    pthread_mutex_unlock(&dev->lock);
    return NULL;
}

static void *blk_worker_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_pci_dev_t *dev = arg;
    blk_queue_t *q = dev->u.blk.batch;
    if (!q) return NULL;
    pthread_mutex_lock(&dev->lock);
    while (!dev->u.blk.stop) {
        blk_run_locked(dev, q, true);
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            /* Nothing is taken from the virtqueue any more, and the helpers have no state to save. */
            blk_drain_locked(dev, q);
            pthread_mutex_unlock(&dev->lock);
            vphone_pci_worker_quiesce_point(dev->bus);
            pthread_mutex_lock(&dev->lock);
            continue;
        }
        while (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) && !dev->u.blk.stop &&
               !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            pthread_cond_wait(&dev->u.blk.cond, &dev->lock);
        }
    }
    /* What was taken is still carried out, but the guest is no longer told. */
    blk_run_locked(dev, q, true);
    blk_drain_locked(dev, q);
    pthread_cond_broadcast(&q->helper_cond);
    pthread_mutex_unlock(&dev->lock);
    for (uint32_t i = 0; i < q->nhelpers; i++) pthread_join(q->helpers[i], NULL);
    pthread_cond_destroy(&q->helper_cond);
    pthread_cond_destroy(&q->drained);
    return NULL;
}

static blk_queue_t *blk_queue_create(void) {
    blk_queue_t *q = NULL;
    if (posix_memalign((void **)&q, _Alignof(blk_queue_t), sizeof(*q)) != 0) return NULL;
    memset(q, 0, sizeof(*q));
    TAILQ_INIT(&q->open);
    TAILQ_INIT(&q->free);
    for (uint32_t i = 0; i < BLK_QUEUE_MAX; i++) TAILQ_INSERT_TAIL(&q->free, &q->reqs[i], link);
    pthread_cond_init(&q->helper_cond, NULL);
    pthread_cond_init(&q->drained, NULL);
    q->poll_ticks = blk_us_to_ticks(BLK_POLL_US);
    q->slow_ticks = blk_us_to_ticks(BLK_SLOW_US);
    q->hold_ticks = blk_us_to_ticks(BLK_IRQ_HOLD_US);
    atomic_init(&q->spare, BLK_HELPERS);
    atomic_init(&q->slow, BLK_SLOW_MAX); /* A disk just attached is not in the page cache */
    return q;
}

/* The guest gets its buffers back with the reset, so no request may still use them. The virtqueue is
 * disabled already: what completes here is not reported. */
void vphone_pci_int_blk_on_reset_locked(vphone_pci_dev_t *dev) {
    blk_queue_t *q = dev->u.blk.engine ? NULL : dev->u.blk.batch;
    if (!q) return;
    q->irq_due = false;
    q->drain_waiters++;
    while (q->nopen > 0U) pthread_cond_wait(&q->drained, &dev->lock);
    q->drain_waiters--;
}

/* The doorbell, on the vCPU's thread; also called to begin a quiesce. */
void vphone_pci_int_blk_wakeup_worker(vphone_pci_dev_t *dev) {
    atomic_store_explicit(&dev->u.blk.kicked, 1U, memory_order_seq_cst);
    blk_queue_t *q = dev->u.blk.engine ? NULL : dev->u.blk.batch;
    const bool asleep = atomic_load_explicit(&dev->u.blk.sleeping, memory_order_seq_cst) != 0U;
    const bool slow = q && blk_is_slow(q);
    if (!asleep && !slow) return; /* The worker is back in a few us, if it does not look right now */
    if (slow && atomic_load_explicit(&q->looking, memory_order_seq_cst) > 0U &&
        !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) return;
    if (asleep) {
        pthread_mutex_lock(&dev->lock);
        pthread_cond_signal(&dev->u.blk.cond);
        pthread_mutex_unlock(&dev->lock);
    } else if (atomic_load_explicit(&q->spare, memory_order_relaxed) > 0U) {
        /* Every thread is in a request that may take a while. One of them may have taken this one already. */
        pthread_mutex_lock(&dev->lock);
        if (vphone_pci_int_vq_has_avail(dev->bus, &dev->vqs[0])) blk_call_helper_locked(dev, q);
        pthread_mutex_unlock(&dev->lock);
    }
}

int vphone_pci_attach_blk_opts(
    vphone_pci_bus_t *bus,
    uint8_t slot,
    const char *img_path,
    bool read_only,
    uint8_t apple_role,
    const vphone_blkio_options_t *opts
) {
    if (!bus || !img_path || slot == 0U || slot >= MAX_PCI_SLOTS || bus->slots[slot].attached) return -1;
    struct vphone_pci_blkio *engine = NULL;
    uint64_t engine_bytes = 0ULL;
    if (vphone_blkio_is_url(img_path) &&
        !(engine = vphone_pci_int_blkio_open(img_path, read_only, opts, &engine_bytes))) return -1;
    int fd = engine ? -1 : open(img_path, read_only ? O_RDONLY : O_RDWR);
    if (fd < 0 && !engine) return -1;
    uint64_t bytes = 0ULL;
    uint64_t base_offset = 0ULL;
    if (fd >= 0) {
        struct stat st; off_t end = 0;
        bytes = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size
              : ((end = lseek(fd, 0, SEEK_END)) > 0 ? (uint64_t)end : 0ULL);
        if (bytes >= VZ_AUX_STORAGE_DATA_OFFSET) {
            uint64_t magic = 0ULL;
            if (pread(fd, &magic, sizeof(magic), 0) == (ssize_t)sizeof(magic) &&
                magic == VZ_AUX_STORAGE_MAGIC) {
                base_offset = VZ_AUX_STORAGE_DATA_OFFSET;
                bytes -= VZ_AUX_STORAGE_DATA_OFFSET;
            }
        }
    }
    uint64_t feats = VIRTIO_F_VERSION_1 | VIRTIO_RING_F_INDIRECT_DESC | VIRTIO_BLK_F_SEG_MAX |
                     VIRTIO_BLK_F_BLK_SIZE | VIRTIO_BLK_F_FLUSH |
                     (read_only ? VIRTIO_BLK_F_RO : VIRTIO_BLK_F_DISCARD);
    uint64_t bar0_64 = VPHONE_PCIE_MMIO_BASE + (uint64_t)(slot - 1U) * 0x20000ULL;
    uint64_t bar1_64 = bar0_64 + 0x10000ULL;
    uint32_t spi = VPHONE_GICM_SPI_BASE + (uint32_t)(slot - 1U);
    uint16_t dev_id = apple_role ? 0x1a00U : VIRTIO_DEV_BLK;
    uint16_t sub_id = apple_role ? 0x1a00U : VIRTIO_SUB_BLK;
    vphone_pci_int_dev_init_common(
        bus,
        slot,
        DEV_KIND_BLK,
        dev_id,
        sub_id,
        VIRTIO_CLASS_BLK,
        (uint32_t)bar0_64,
        (uint32_t)bar1_64,
        spi,
        1U,
        feats
    );
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (engine) bytes = engine_bytes;
    if (apple_role) {
        dev->vendor_id = 0x106bU;
        dev->subsystem_vendor_id = 0x106bU;
        dev->revision_id = 1U;
    }
    dev->u.blk.fd = fd; dev->u.blk.read_only = read_only;
    dev->u.blk.base_offset = base_offset;
    dev->u.blk.cfg.capacity = bytes / 512ULL; dev->u.blk.size_bytes = dev->u.blk.cfg.capacity * 512ULL;
    dev->u.blk.cfg.seg_max = VIRTIO_MAX_IOV - 2U;
    dev->u.blk.cfg.blk_size = 512U; dev->u.blk.cfg.writeback = 1U;
    if (!read_only) {
        dev->u.blk.cfg.max_discard_sectors = 0x100000U;
        dev->u.blk.cfg.max_discard_seg = BLK_DISCARD_SEGS;
        dev->u.blk.cfg.discard_sector_alignment = 8U; /* 4 KiB APFS block alignment */
    }
    dev->u.blk.cfg.apple_role = apple_role;
    dev->dev_cfg = &dev->u.blk.cfg; dev->dev_cfg_len = sizeof(dev->u.blk.cfg);
    if (engine) {
        vphone_pci_int_blkio_bind(dev, engine);
    } else if (opts) {
        dev->u.blk.inject_read_us = opts->inject_read_us;
        dev->u.blk.inject_write_us = opts->inject_write_us;
        if (opts->trace_path && opts->trace_path[0]) dev->u.blk.trace = vphone_blktrace_open(opts->trace_path, bytes);
    }
    if (!engine) {
        dev->u.blk.batch = blk_queue_create();
        if (!dev->u.blk.batch) {
            close(fd);
            vphone_blktrace_close(dev->u.blk.trace);
            dev->attached = false; pthread_mutex_destroy(&dev->lock);
            return -1;
        }
    }
    pthread_cond_init(&dev->u.blk.cond, NULL);
    if (pthread_create(&dev->u.blk.thread, NULL, engine ? vphone_pci_int_blkio_worker : blk_worker_main, dev) != 0) {
        pthread_cond_destroy(&dev->u.blk.cond);
        free(dev->u.blk.batch);
        dev->u.blk.batch = NULL;
        if (engine) vphone_pci_int_blkio_close(engine);
        else close(fd);
        vphone_blktrace_close(dev->u.blk.trace);
        dev->attached = false; pthread_mutex_destroy(&dev->lock);
        return -1;
    }
    dev->u.blk.thread_running = true;
    return 0;
}

int vphone_pci_attach_blk_ex(
    vphone_pci_bus_t *bus,
    uint8_t slot,
    const char *img_path,
    bool read_only,
    uint8_t apple_role
) {
    return vphone_pci_attach_blk_opts(bus, slot, img_path, read_only, apple_role, NULL);
}

int vphone_pci_attach_blk(vphone_pci_bus_t *bus, const char *img_path, bool read_only) {
    return vphone_pci_attach_blk_ex(bus, VPHONE_PCI_SLOT_BLK, img_path, read_only, 0U);
}

/* ---- VirtIO-rng Backend ---- */
void vphone_pci_int_rng_handle_queue_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *vq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vphone_pci_int_vq_pop(dev->bus, vq, &head, &chain)) {
        for (uint32_t i = 0; i < chain.nw; i++) {
            if (chain.w[i].base && chain.w[i].len > 0U) arc4random_buf(chain.w[i].base, chain.w[i].len);
        }
        vphone_pci_int_vq_push(dev->bus, vq, head, chain.w_bytes, &notify);
    }
    if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

int vphone_pci_attach_rng(vphone_pci_bus_t *bus) {
    if (!bus) return -1;
    vphone_pci_int_dev_init_common(bus, 4U, DEV_KIND_RNG, VIRTIO_DEV_RNG, VIRTIO_SUB_RNG, VIRTIO_CLASS_RNG,
                                   0x50060000U, 0x50070000U, VPHONE_GICM_SPI_BASE + 3U, 1U, VIRTIO_F_VERSION_1);
    return 0;
}


uint64_t vphone_pci_get_blk_size(struct vphone_pci_bus *bus) {
    if (!bus) return 0ULL;
    vphone_pci_dev_t *d = &bus->slots[VPHONE_PCI_SLOT_BLK];
    if (!d->attached || d->kind != DEV_KIND_BLK) return 0ULL;
    pthread_mutex_lock(&d->lock);
    uint64_t sz = d->u.blk.engine ? vphone_pci_int_blkio_size(d->u.blk.engine) : d->u.blk.size_bytes;
    pthread_mutex_unlock(&d->lock);
    return sz;
}

int vphone_pci_flush_blk(struct vphone_pci_bus *bus) {
    if (!bus) return -1;
    vphone_pci_dev_t *d = &bus->slots[VPHONE_PCI_SLOT_BLK];
    if (!d->attached || d->kind != DEV_KIND_BLK) return -1;
    pthread_mutex_lock(&d->lock);
    int rc = -1;
    bool flush_engine = false;
    if (d->u.blk.engine) {
        /* Remote nbd:// disks only flush for warm snapshots when external_disk_snapshot is opted in */
        extern bool vphone_hv_g_external_disk_snapshot;
        flush_engine = vphone_hv_g_external_disk_snapshot;
    } else if (d->u.blk.fd >= 0) {
        rc = blk_sync(d->u.blk.fd) ? 0 : -1;
    }
    pthread_mutex_unlock(&d->lock);
    if (flush_engine) rc = vphone_pci_int_blkio_flush(d);
    d = &bus->slots[VPHONE_PCI_SLOT_UTIL_BLK];
    if (rc == 0 && d->attached && d->kind == DEV_KIND_BLK && !blk_sync(d->u.blk.fd)) rc = -1;
    return rc;
}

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
#include <sys/stat.h>
#include <sys/uio.h>
#include <unistd.h>

/* ---- VirtIO-blk Backend ---- */
#define BLK_T_APPLE_IN_EXT         0x100U
#define BLK_T_APPLE_OUT_EXT        0x101U

/* The same for a local and a remote disk: the guest must not see the difference. */
const char *vphone_pci_int_blk_id(uint8_t apple_role) {
    return apple_role == 1U ? "root" : apple_role == 2U ? "util" : "VirtIO Block";
}

#define BLK_COALESCE_MAX_SPAN (2ULL * 1024ULL * 1024ULL)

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

static uint8_t blk_io_guest_segment(
    vphone_pci_bus_t *bus,
    int blk_fd,
    uint64_t gpa,
    uint32_t len,
    uint64_t disk_off,
    bool is_write
) {
    if (len == 0U) return BLK_S_OK;
    if (!bus || gpa < bus->dram_base || (uint64_t)len > bus->dram_size ||
        (gpa - bus->dram_base) > bus->dram_size - (uint64_t)len) {
        return BLK_S_IOERR;
    }
    uint64_t rel = gpa - bus->dram_base;
    if (bus->ram_shared) {
        return blk_io_exact(blk_fd, bus->ram_shared + rel, len, disk_off, is_write);
    }
    if (bus->ram_fd >= 0) {
        uint64_t aligned_off = rel & ~(VPHONE_PAGE_SZ - 1ULL);
        uint64_t pad = rel - aligned_off;
        uint64_t raw_len = pad + (uint64_t)len;
        if (raw_len <= UINT64_MAX - (VPHONE_PAGE_SZ - 1ULL)) {
            uint64_t map_len = (raw_len + (VPHONE_PAGE_SZ - 1ULL)) & ~(VPHONE_PAGE_SZ - 1ULL);
            uint64_t max_len = bus->dram_size - aligned_off;
            if (map_len > max_len) map_len = max_len;
            if (map_len >= raw_len && map_len <= (uint64_t)SIZE_MAX) {
                void *alias = mmap(NULL, (size_t)map_len, PROT_READ | PROT_WRITE,
                                   MAP_SHARED, bus->ram_fd, (off_t)aligned_off);
                if (alias != MAP_FAILED) {
                    uint8_t st = blk_io_exact(blk_fd, (uint8_t *)alias + pad, len, disk_off, is_write);
                    (void)munmap(alias, (size_t)map_len);
                    return st;
                }
            }
        }
    }
    if (!bus->guest_ram) return BLK_S_IOERR;
    return blk_io_exact(blk_fd, bus->guest_ram + rel, len, disk_off, is_write);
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
    uint8_t *direct_base = bus->ram_shared ? bus->ram_shared : ((bus->ram_fd < 0) ? bus->guest_ram : NULL);
    if (direct_base) {
        for (uint32_t i = 0; i < nseg; i++) {
            if (segs[i].len == 0U) continue;
            if (segs[i].gpa < bus->dram_base ||
                (uint64_t)segs[i].len > bus->dram_size ||
                (segs[i].gpa - bus->dram_base) > bus->dram_size - (uint64_t)segs[i].len) {
                return BLK_S_IOERR;
            }
        }
        return blk_io_run_iovs(blk_fd, direct_base, 0ULL, bus->dram_base, segs, 0U, nseg, is_write);
    }
    if (bus->ram_fd < 0) return BLK_S_IOERR;
    for (uint32_t i = 0; i < nseg;) {
        if (segs[i].len == 0U) { i++; continue; }
        if (segs[i].gpa < bus->dram_base ||
            (uint64_t)segs[i].len > bus->dram_size ||
            (segs[i].gpa - bus->dram_base) > bus->dram_size - (uint64_t)segs[i].len) {
            return BLK_S_IOERR;
        }
        uint64_t min_rel = segs[i].gpa - bus->dram_base;
        uint64_t max_end = min_rel + (uint64_t)segs[i].len;
        uint32_t j = i + 1U;
        if (max_end - (min_rel & ~(VPHONE_PAGE_SZ - 1ULL)) <= BLK_COALESCE_MAX_SPAN) {
            while (j < nseg) {
                if (segs[j].len == 0U) { j++; continue; }
                if (segs[j].gpa < bus->dram_base ||
                    (uint64_t)segs[j].len > bus->dram_size ||
                    (segs[j].gpa - bus->dram_base) > bus->dram_size - (uint64_t)segs[j].len) {
                    break;
                }
                uint64_t rel = segs[j].gpa - bus->dram_base;
                uint64_t end = rel + (uint64_t)segs[j].len;
                uint64_t cand_min = (rel < min_rel) ? rel : min_rel;
                uint64_t cand_max = (end > max_end) ? end : max_end;
                uint64_t cand_aligned = cand_min & ~(VPHONE_PAGE_SZ - 1ULL);
                if (cand_max - cand_aligned > BLK_COALESCE_MAX_SPAN) break;
                min_rel = cand_min;
                max_end = cand_max;
                j++;
            }
        }
        if (j == i + 1U) {
            uint8_t st = blk_io_guest_segment(bus, blk_fd, segs[i].gpa, segs[i].len, segs[i].disk_off, is_write);
            if (st != BLK_S_OK) return st;
            i = j;
            continue;
        }
        uint64_t aligned_off = min_rel & ~(VPHONE_PAGE_SZ - 1ULL);
        uint64_t raw_span = max_end - aligned_off;
        uint64_t map_len = (raw_span + (VPHONE_PAGE_SZ - 1ULL)) & ~(VPHONE_PAGE_SZ - 1ULL);
        uint64_t max_len = bus->dram_size - aligned_off;
        if (map_len > max_len) map_len = max_len;
        void *alias = mmap(NULL, (size_t)map_len, PROT_READ | PROT_WRITE,
                           MAP_SHARED, bus->ram_fd, (off_t)aligned_off);
        if (alias != MAP_FAILED) {
            uint8_t st = blk_io_run_iovs(
                blk_fd, (uint8_t *)alias, aligned_off, bus->dram_base, segs, i, j, is_write);
            (void)munmap(alias, (size_t)map_len);
            if (st != BLK_S_OK) return st;
        } else {
            for (uint32_t k = i; k < j; k++) {
                uint8_t st = blk_io_guest_segment(bus, blk_fd, segs[k].gpa, segs[k].len, segs[k].disk_off, is_write);
                if (st != BLK_S_OK) return st;
            }
        }
        i = j;
    }
    return BLK_S_OK;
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
            struct { uint64_t sector; uint32_t num_sectors; uint32_t flags; } __attribute__((packed)) seg;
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

#define BLK_BATCH_MAX 32U
typedef struct { uint16_t head; vq_chain_t chain; uint8_t status; uint32_t used_len; } blk_req_t;

static uint64_t blk_us_to_ticks(uint64_t us) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0U) {
        if (mach_timebase_info(&tb) != KERN_SUCCESS || tb.denom == 0U) {
            tb.numer = 125U;
            tb.denom = 3U;
        }
    }
    return (us * 1000ULL * (uint64_t)tb.denom) / (uint64_t)tb.numer;
}

static void *blk_worker_main(void *arg) {
    vphone_hv_qos_apply_role(VPHONE_HV_QOS_ROLE_IO_FAST);
    vphone_pci_dev_t *dev = arg;
    blk_req_t *batch = (blk_req_t *)dev->u.blk.batch;
    if (!batch) return NULL;
    const uint64_t poll_budget_ticks = blk_us_to_ticks(20ULL);
    bool hot_poll = false;
    while (1) {
        vphone_pci_worker_quiesce_point(dev->bus);
        /* Time-bounded 20 us adaptive poll right after servicing an I/O batch catches
         * queue-depth-1 APFS metadata & dyld bursts in <100 ns without condvar wakeups,
         * while dropping straight to 0% CPU condvar sleep as soon as I/O goes idle. */
        bool got = atomic_load_explicit(&dev->u.blk.kicked, memory_order_acquire) != 0U;
        if (!got && hot_poll) {
            uint64_t deadline = mach_absolute_time() + poll_budget_ticks;
            while (mach_absolute_time() < deadline) {
                for (uint32_t s = 0; s < 32U; s++) {
                    if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_acquire)) { got = true; break; }
                    __asm__ volatile("yield" ::: "memory");
                }
                if (got || dev->u.blk.stop ||
                    atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) break;
            }
        }
        hot_poll = false;
        pthread_mutex_lock(&dev->lock);
        if (!got) {
            while (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) &&
                   !dev->u.blk.stop &&
                   !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
                atomic_store_explicit(&dev->u.blk.sleeping, 1U, memory_order_seq_cst);
                if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) ||
                    dev->u.blk.stop ||
                    atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
                    atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
                    break;
                }
                pthread_cond_wait(&dev->u.blk.cond, &dev->lock);
                atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
            }
        }
        if (dev->u.blk.stop) { pthread_mutex_unlock(&dev->lock); break; }
        if (atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            pthread_mutex_unlock(&dev->lock);
            continue;
        }
        while (!dev->u.blk.stop && !atomic_load_explicit(&dev->bus->quiesce_req, memory_order_acquire)) {
            atomic_store_explicit(&dev->u.blk.kicked, 0U, memory_order_seq_cst);
            virtq_t *vq = &dev->vqs[0];
            uint32_t n = 0;
            while (n < BLK_BATCH_MAX && vphone_pci_int_vq_pop(dev->bus, vq, &batch[n].head, &batch[n].chain)) n++;
            if (!n) break;
            hot_poll = true;
            int fd = dev->u.blk.fd;
            bool ro = dev->u.blk.read_only;
            uint64_t boff = dev->u.blk.base_offset;
            uint64_t bsz = dev->u.blk.size_bytes;
            uint8_t role = dev->u.blk.cfg.apple_role;
            pthread_mutex_unlock(&dev->lock);

            bool measure = dev->u.blk.trace || dev->u.blk.inject_read_us || dev->u.blk.inject_write_us;
            uint64_t t_pop = measure ? vphone_blktrace_now() : 0ULL;
            for (uint32_t i = 0; i < n; i++) {
                blk_exec_chain(
                    dev->bus, fd, ro, boff, bsz, role, &batch[i].chain, &batch[i].status, &batch[i].used_len
                );
                if (measure) vphone_pci_int_blk_measure(dev, &batch[i].chain, t_pop, batch[i].status, i + 1U);
            }

            pending_irq_t irq = {0};
            pthread_mutex_lock(&dev->lock);
            if (!dev->u.blk.stop && dev->vqs[0].enable) {
                bool notify = false;
                for (uint32_t i = 0; i < n; i++) {
                    if (batch[i].chain.w_bytes >= 1U)
                        vphone_pci_int_iov_copy(
                            batch[i].chain.w, batch[i].chain.nw,
                            batch[i].chain.w_bytes - 1U, &batch[i].status, 1U, true
                        );
                    vphone_pci_int_vq_push(dev->bus, &dev->vqs[0], batch[i].head, batch[i].used_len, &notify);
                }
                if (notify) vphone_pci_int_dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            }
            pthread_mutex_unlock(&dev->lock);
            if (irq.fire) vphone_pci_int_dispatch_irqs(dev->bus, &irq, 1U);
            pthread_mutex_lock(&dev->lock);
        }
        pthread_mutex_unlock(&dev->lock);
    }
    return NULL;
}

void vphone_pci_int_blk_wakeup_worker(vphone_pci_dev_t *dev) {
    atomic_store_explicit(&dev->u.blk.kicked, 1U, memory_order_seq_cst);
    if (atomic_load_explicit(&dev->u.blk.sleeping, memory_order_seq_cst)) {
        pthread_mutex_lock(&dev->lock);
        pthread_cond_signal(&dev->u.blk.cond);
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
        dev->u.blk.cfg.max_discard_seg = 16U;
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
        dev->u.blk.batch = malloc(BLK_BATCH_MAX * sizeof(blk_req_t));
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


int vphone_pci_flush_blk(struct vphone_pci_bus *bus) {
    if (!bus) return -1;
    vphone_pci_dev_t *d = &bus->slots[VPHONE_PCI_SLOT_BLK];
    if (!d->attached || d->kind != DEV_KIND_BLK) return -1;
    pthread_mutex_lock(&d->lock);
    int rc = -1;
    if (d->u.blk.engine) {
        /* Remote nbd:// disks are not supported for local warm snapshots */
        rc = -1;
    } else if (d->u.blk.fd >= 0) {
        rc = blk_sync(d->u.blk.fd) ? 0 : -1;
    }
    pthread_mutex_unlock(&d->lock);
    d = &bus->slots[VPHONE_PCI_SLOT_UTIL_BLK];
    if (rc == 0 && d->attached && d->kind == DEV_KIND_BLK && !blk_sync(d->u.blk.fd)) rc = -1;
    return rc;
}

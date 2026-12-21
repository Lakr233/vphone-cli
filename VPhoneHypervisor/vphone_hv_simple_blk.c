#define _DARWIN_C_SOURCE
#include "vphone_hv_mmio_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

vphone_simple_blk_t vphone_hv_g_sblk_root = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };
vphone_simple_blk_t vphone_hv_g_sblk_util = { .fd = -1, .lock = PTHREAD_MUTEX_INITIALIZER };

/* ---------- Synchronous SimpleVirtioBlock (0x30000000 root / 0x30010000 util) ---------- */

typedef struct __attribute__((packed)) {
    uint64_t addr;
    uint32_t len;
    uint16_t count;
    uint16_t flags;
} simple_blk_desc_t;

typedef struct __attribute__((packed)) {
    uint32_t type;
    uint32_t reserved;
    uint64_t sector;
} simple_blk_req_hdr_t;

void vphone_simple_blk_destroy(vphone_simple_blk_t *b) {
    pthread_mutex_lock(&b->lock);
    if (b->fd >= 0) { close(b->fd); b->fd = -1; }
    b->read_only = false;
    b->virtual_zero = false;
    b->base_offset = 0ULL;
    b->size_bytes = 0ULL;
    b->enable = 0U;
    b->status = 0U;
    b->qsel = 0U;
    memset(b->cfg, 0, sizeof(b->cfg));
    pthread_mutex_unlock(&b->lock);
}

void vphone_simple_blk_init(vphone_simple_blk_t *b, const char *path, bool fallback_virtual_32m) {
    vphone_simple_blk_destroy(b);
    pthread_mutex_lock(&b->lock);
    uint64_t sz = 0ULL;
    const uint32_t blk_sz = 512U;
    if (path && path[0]) {
        int fd = open(path, O_RDWR);
        bool ro = false;
        if (fd < 0 && fallback_virtual_32m) {
            fd = open(path, O_RDWR | O_CREAT, 0666);
            if (fd >= 0) {
                (void)fchmod(fd, 0777);
                if (ftruncate(fd, (off_t)(32ULL * 1024ULL * 1024ULL)) != 0) {
                    close(fd);
                    fd = -1;
                }
            }
        }
        if (fd < 0) { fd = open(path, O_RDONLY); ro = true; }
        if (fd >= 0) {
            struct stat st;
            if (fstat(fd, &st) == 0 && st.st_size > 0) {
                uint64_t base_off = 0ULL;
                if ((uint64_t)st.st_size >= VZ_AUX_STORAGE_DATA_OFFSET) {
                    uint64_t magic = 0ULL;
                    if (pread(fd, &magic, sizeof(magic), 0) == (ssize_t)sizeof(magic) &&
                        magic == VZ_AUX_STORAGE_MAGIC) {
                        base_off = VZ_AUX_STORAGE_DATA_OFFSET;
                    }
                }
                b->fd = fd;
                b->read_only = ro;
                b->base_offset = base_off;
                sz = (uint64_t)st.st_size - base_off;
            } else {
                close(fd);
            }
        }
    }
    if (b->fd < 0 && fallback_virtual_32m) {
        b->virtual_zero = true;
        sz = 32ULL * 1024ULL * 1024ULL;
    }
    b->size_bytes = sz;
    uint64_t sectors = sz / 512ULL;
    memcpy(b->cfg + 0x00, &sectors, 8);
    memcpy(b->cfg + 0x14, &blk_sz, 4);
    pthread_mutex_unlock(&b->lock);
}

uint64_t vphone_simple_blk_read(vphone_simple_blk_t *b, uint64_t off, uint32_t sz) {
    uint64_t ret = 0ULL;
    pthread_mutex_lock(&b->lock);
    if (off == 0x000ULL) ret = 1ULL;
    else if (off == 0x004ULL) ret = 2ULL;
    else if (off == 0x008ULL) ret = 0x420ULL;
    else if (off == 0x010ULL) ret = 1ULL;
    else if (off == 0x014ULL) ret = 1ULL;
    else if (off == 0x400ULL) ret = b->enable;
    else if (off == 0x404ULL) ret = b->status;
    else if (off == 0x410ULL) ret = b->qsel;
    else if (off >= 0x420ULL && sz <= 8U && off - 0x420ULL + sz <= sizeof(b->cfg)) {
        memcpy(&ret, b->cfg + (off - 0x420ULL), sz);
    }
    pthread_mutex_unlock(&b->lock);
    return ret;
}

static void simple_blk_submit_locked(vphone_simple_blk_t *b, uint64_t desc_gpa) {
    simple_blk_desc_t chain[8];
    uint32_t n = 0U;
    simple_blk_desc_t *first_desc = NULL;
    uint64_t cur_gpa = desc_gpa;

    for (uint32_t i = 0; i < 8U; i++) {
        simple_blk_desc_t *d = (simple_blk_desc_t *)vphone_hv_gpa_to_host(cur_gpa, sizeof(*d));
        if (!d) return;
        if (i == 0U) first_desc = d;
        memcpy(&chain[n], d, sizeof(*d));
        bool has_next = (chain[n].flags & 0x0001U) != 0U;
        n++;
        if (!has_next) break;
        cur_gpa += sizeof(*d);
    }
    if (!first_desc || n < 2U || chain[0].len < sizeof(simple_blk_req_hdr_t)) return;

    const simple_blk_req_hdr_t *hdr = (const simple_blk_req_hdr_t *)vphone_hv_gpa_to_host(chain[0].addr, sizeof(*hdr));
    uint8_t *status_ptr = vphone_hv_boot_ensure_ram_writable(chain[n - 1U].addr, 1U)
        ? (uint8_t *)vphone_hv_gpa_to_host(chain[n - 1U].addr, 1)
        : NULL;
    uint8_t status = 1U; /* VIRTIO_BLK_S_IOERR */

    if (hdr) {
        simple_blk_req_hdr_t req;
        memcpy(&req, hdr, sizeof(req));
        if (req.type == 0U) { /* READ */
            if (req.sector > b->size_bytes / 512ULL) {
                status = 1U;
            } else {
                uint64_t off = req.sector * 512ULL;
                status = 0U;
                for (uint32_t i = 1U; i + 1U < n; i++) {
                    uint32_t dlen = chain[i].len;
                    if (dlen == 0U) continue;
                    if (!vphone_hv_boot_ensure_ram_writable(chain[i].addr, dlen)) {
                        status = 1U;
                        break;
                    }
                    uint8_t *dst = vphone_hv_gpa_to_host(chain[i].addr, dlen);
                    if (!dst || off > b->size_bytes || dlen > b->size_bytes - off) {
                        status = 1U;
                        break;
                    }
                    if (b->fd >= 0) {
                        size_t done = 0;
                        while (done < dlen) {
                            ssize_t r = pread(b->fd, dst + done, dlen - done, (off_t)(b->base_offset + off + done));
                            if (r < 0) { if (errno == EINTR) continue; status = 1U; break; }
                            if (r == 0) { memset(dst + done, 0, dlen - done); done = dlen; break; }
                            done += (size_t)r;
                        }
                        if (status != 0U) break;
                    } else if (b->virtual_zero) {
                        memset(dst, 0, dlen);
                    } else {
                        status = 1U;
                        break;
                    }
                    off += dlen;
                }
            }
        } else if (req.type == 1U) { /* WRITE */
            if (req.sector > b->size_bytes / 512ULL) {
                status = 1U;
            } else {
                uint64_t off = req.sector * 512ULL;
                status = b->read_only ? 1U : 0U;
                for (uint32_t i = 1U; status == 0U && i + 1U < n; i++) {
                    uint32_t dlen = chain[i].len;
                    if (dlen == 0U) continue;
                    const uint8_t *src = vphone_hv_gpa_to_host(chain[i].addr, dlen);
                    if (!src || off > b->size_bytes || dlen > b->size_bytes - off) {
                        status = 1U;
                        break;
                    }
                    if (b->fd >= 0) {
                        size_t done = 0;
                        while (done < dlen) {
                            ssize_t w = pwrite(b->fd, src + done, dlen - done, (off_t)(b->base_offset + off + done));
                            if (w < 0) { if (errno == EINTR) continue; status = 1U; break; }
                            done += (size_t)w;
                        }
                    } else if (!b->virtual_zero) {
                        status = 1U;
                    }
                    off += dlen;
                }
            }
        } else if (req.type == 4U) { /* FLUSH */
            if (b->fd >= 0 && !b->read_only) (void)fsync(b->fd);
            status = 0U;
        } else {
            status = 2U; /* VIRTIO_BLK_S_UNSUPP */
        }
    }

    if (status_ptr) *status_ptr = status;
    atomic_thread_fence(memory_order_release);
    if (vphone_hv_boot_ensure_ram_writable(desc_gpa, sizeof(*first_desc))) {
        first_desc->flags = 0x8000U;
    }
}

void vphone_simple_blk_write(vphone_simple_blk_t *b, uint64_t off, uint64_t val) {
    pthread_mutex_lock(&b->lock);
    if (off == 0x400ULL) b->enable = (uint32_t)val;
    else if (off == 0x404ULL) b->status = (uint32_t)val;
    else if (off == 0x410ULL) b->qsel = (uint32_t)val;
    else if (off == 0x408ULL) simple_blk_submit_locked(b, val);
    pthread_mutex_unlock(&b->lock);
}


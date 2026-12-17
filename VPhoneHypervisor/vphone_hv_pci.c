#include "vphone_hv.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

enum {
    MAX_PCI_SLOTS = 32, VIRTIO_PCI_VENDOR = 0x1af4, VIRTIO_PCI_REV = 0x01,
    VIRTIO_DEV_NET = 0x1041, VIRTIO_DEV_BLK = 0x1042, VIRTIO_DEV_VSOCK = 0x1053,
    VIRTIO_SUB_NET = 1, VIRTIO_SUB_BLK = 2, VIRTIO_SUB_VSOCK = 0x13,
    VIRTIO_CLASS_NET = 0x020000, VIRTIO_CLASS_BLK = 0x018000, VIRTIO_CLASS_VSOCK = 0x028000,
    PCI_CMD_MEMORY = 2, PCI_CMD_BUS_MASTER = 4, PCI_CMD_INTX_DISABLE = 1U << 10,
    PCI_CMD_WRITABLE_MASK = PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER | PCI_CMD_INTX_DISABLE,
    PCI_STATUS_INT_STATUS = 8, PCI_STATUS_CAP_LIST = 16, PCI_CAP_VNDR = 9, PCI_CAP_MSIX = 0x11,
    PCI_MSIX_ENABLE = 1U << 15, PCI_MSIX_FUNC_MASK = 1U << 14, NUM_MSIX_VECTORS = 8,
    BAR0_SIZE = 0x10000, BAR1_SIZE = 0x8000, BAR0_STRIDE = 0x4000,
    BAR0_COMMON = 0, BAR0_NOTIFY = 0x4000, BAR0_ISR = 0x8000, BAR0_DEVICE = 0xc000, BAR1_PBA = 0x4000,
    VIRTIO_MSI_NO_VEC = 0xffff, VIRTIO_MAX_Q = 4, VIRTIO_Q_MAX_SZ = 128, VIRTIO_MAX_IOV = 128,
    VRING_F_NEXT = 1, VRING_F_WRITE = 2, VRING_F_INDIRECT = 4, VRING_AVAIL_NO_INT = 1,
    BLK_T_IN = 0, BLK_T_OUT = 1, BLK_T_FLUSH = 4, BLK_T_GET_ID = 8,
    BLK_S_OK = 0, BLK_S_IOERR = 1, BLK_S_UNSUPP = 2,
    VSOCK_STREAM = 1, VSOCK_OP_REQ = 1, VSOCK_OP_RESP = 2, VSOCK_OP_RST = 3,
    VSOCK_OP_SHUT = 4, VSOCK_OP_RW = 5, VSOCK_OP_CRED_UPD = 6, VSOCK_OP_CRED_REQ = 7,
    VSOCK_MAX_CONNS = 32, VSOCK_BUF_ALLOC = 65536, NET_S_LINK_UP = 1,
};

#define VIRTIO_F_VERSION_1    (1ULL << 32)
#define VIRTIO_BLK_F_SEG_MAX  (1ULL << 2)
#define VIRTIO_BLK_F_RO       (1ULL << 5)
#define VIRTIO_BLK_F_BLK_SIZE (1ULL << 6)
#define VIRTIO_BLK_F_FLUSH    (1ULL << 9)
#define VIRTIO_NET_F_MAC      (1ULL << 5)
#define VIRTIO_NET_F_STATUS   (1ULL << 16)

struct vring_desc { uint64_t addr; uint32_t len; uint16_t flags, next; } __attribute__((packed));
struct vring_avail { uint16_t flags, idx, ring[]; } __attribute__((packed));
struct vring_used_elem { uint32_t id, len; } __attribute__((packed));
struct vring_used { uint16_t flags, idx; struct vring_used_elem ring[]; } __attribute__((packed));
struct virtio_blk_req_hdr { uint32_t type, reserved; uint64_t sector; } __attribute__((packed));
struct virtio_blk_config {
    uint64_t capacity; uint32_t size_max, seg_max; uint16_t cylinders; uint8_t heads, sectors;
    uint32_t blk_size; uint8_t physical_block_exp, alignment_offset; uint16_t min_io_size;
    uint32_t opt_io_size; uint8_t writeback, unused0[3];
    uint32_t max_discard_sectors, max_discard_seg, discard_sector_alignment;
    uint32_t max_write_zeroes_sectors, max_write_zeroes_seg; uint8_t write_zeroes_may_unmap, unused1[3];
} __attribute__((packed));
struct virtio_vsock_hdr {
    uint64_t src_cid, dst_cid; uint32_t src_port, dst_port, len;
    uint16_t type, op; uint32_t flags, buf_alloc, fwd_cnt;
} __attribute__((packed));
struct virtio_vsock_config { uint64_t guest_cid; } __attribute__((packed));
struct virtio_net_config { uint8_t mac[6]; uint16_t status, max_virtqueue_pairs, mtu; } __attribute__((packed));

enum { VQ_DESC = 0, VQ_DRIVER = 1, VQ_DEVICE = 2 };
typedef enum { DEV_KIND_NONE = 0, DEV_KIND_BLK, DEV_KIND_VSOCK, DEV_KIND_NET } dev_kind_t;
typedef struct { uint16_t size, msix_vector, enable, last_avail_idx; uint64_t ring_addr[3]; } virtq_t;
typedef struct {
    bool active, is_loopback, connecting; int fd; uint64_t local_cid, peer_cid;
    uint32_t local_port, peer_port, rx_cnt, last_cred_rx, peer_buf_alloc, peer_fwd_cnt, shutdown_flags;
} vsock_conn_t;
typedef struct { bool fire, is_msi; uint64_t addr; uint32_t data, spi; } pending_irq_t;
typedef struct { uint8_t *base; uint32_t len; } iov_seg_t;
typedef struct { iov_seg_t r[VIRTIO_MAX_IOV], w[VIRTIO_MAX_IOV]; uint32_t nr, r_bytes, nw, w_bytes; } vq_chain_t;

typedef struct {
    vphone_pci_bus_t *bus;
    bool attached;
    dev_kind_t kind;
    uint32_t fallback_spi, class_code, bar[2], bar_size[2], device_feature_sel, driver_feature_sel;
    uint16_t device_id, subsystem_id, pci_cmd, msix_ctrl, msix_config_vec, queue_sel, num_queues;
    uint8_t cache_line_size, irq_line, device_status, config_generation, isr_status;
    uint64_t msix_pba, device_features, driver_features;
    const void *dev_cfg; uint32_t dev_cfg_len;
    uint32_t msix_table[NUM_MSIX_VECTORS][4]; /* [0]=addr_lo, [1]=addr_hi, [2]=data, [3]=ctrl */
    virtq_t vqs[VIRTIO_MAX_Q];
    pthread_mutex_t lock;
    union {
        struct { int fd; bool read_only; struct virtio_blk_config cfg; } blk;
        struct {
            struct virtio_vsock_config cfg; char *unix_sock_path; vsock_conn_t conns[VSOCK_MAX_CONNS];
            int wakeup_pipe[2], listen_fd; uint32_t next_host_port; pthread_t thread; bool thread_running, stop;
        } vsock;
        struct { struct virtio_net_config cfg; uint64_t tx_packets; } net;
    } u;
} vphone_pci_dev_t;

struct vphone_pci_bus {
    uint8_t *guest_ram; uint64_t dram_base, dram_size;
    vphone_msi_fn msi_cb; void *msi_ctx;
    _Atomic uint64_t r_cnt, w_cnt, msi_cnt, fb_cnt;
    vphone_pci_dev_t slots[MAX_PCI_SLOTS];
};

static inline uint64_t mask_for_sz(uint32_t sz) {
    return (sz >= 8U) ? ~0ULL : ((1ULL << (sz * 8U)) - 1ULL);
}

static inline void *gpa_to_host(vphone_pci_bus_t *bus, uint64_t gpa, uint64_t len) {
    if (!bus || !bus->guest_ram || len > bus->dram_size || gpa < bus->dram_base) return NULL;
    uint64_t off = gpa - bus->dram_base;
    return (off <= bus->dram_size - len) ? (bus->guest_ram + off) : NULL;
}

static void dispatch_irqs(vphone_pci_bus_t *bus, const pending_irq_t *irqs, uint32_t n) {
    for (uint32_t i = 0; i < n; i++) {
        if (!irqs[i].fire) continue;
        atomic_fetch_add_explicit(irqs[i].is_msi ? &bus->msi_cnt : &bus->fb_cnt, 1ULL, memory_order_relaxed);
        if (bus->msi_cb) bus->msi_cb(irqs[i].addr, irqs[i].data, irqs[i].spi, bus->msi_ctx);
    }
}

static pending_irq_t msix_irq_for_vec(const vphone_pci_dev_t *dev, uint32_t v) {
    const uint32_t *e = dev->msix_table[v];
    return (pending_irq_t){ true, true, ((uint64_t)e[1] << 32) | e[0], e[2], dev->fallback_spi };
}

static void dev_prepare_irq_locked(vphone_pci_dev_t *dev, uint16_t vec, uint8_t isr_bit, pending_irq_t *out) {
    if (dev->msix_ctrl & PCI_MSIX_ENABLE) {
        if (vec >= NUM_MSIX_VECTORS) return;
        if ((dev->msix_ctrl & PCI_MSIX_FUNC_MASK) || (dev->msix_table[vec][3] & 1U)) {
            dev->msix_pba |= (1ULL << vec);
            return;
        }
        dev->msix_pba &= ~(1ULL << vec);
        *out = msix_irq_for_vec(dev, vec);
        return;
    }
    dev->isr_status |= isr_bit;
    if (!(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) *out = (pending_irq_t){true, false, 0ULL, 0U, dev->fallback_spi};
}

static void dev_flush_pending_msix_locked(vphone_pci_dev_t *dev, pending_irq_t *out, uint32_t *cnt) {
    *cnt = 0;
    if (!(dev->msix_ctrl & PCI_MSIX_ENABLE) || (dev->msix_ctrl & PCI_MSIX_FUNC_MASK)) return;
    for (uint32_t v = 0; v < NUM_MSIX_VECTORS; v++) {
        if ((dev->msix_pba & (1ULL << v)) && !(dev->msix_table[v][3] & 1U)) {
            dev->msix_pba &= ~(1ULL << v);
            out[(*cnt)++] = msix_irq_for_vec(dev, v);
        }
    }
}

static void dev_virtio_reset_locked(vphone_pci_dev_t *dev) {
    dev->driver_features = 0; dev->device_feature_sel = dev->driver_feature_sel = 0;
    dev->msix_config_vec = VIRTIO_MSI_NO_VEC;
    dev->device_status = dev->isr_status = 0; dev->queue_sel = 0; dev->msix_pba = 0;
    for (uint32_t i = 0; i < VIRTIO_MAX_Q; i++) {
        dev->vqs[i] = (virtq_t){ .size = VIRTIO_Q_MAX_SZ, .msix_vector = VIRTIO_MSI_NO_VEC };
    }
}

static void dev_init_common(vphone_pci_bus_t *bus, uint8_t slot, dev_kind_t kind, uint16_t dev_id,
                            uint16_t sub_id, uint32_t cls, uint32_t bar0, uint32_t bar1,
                            uint32_t spi, uint16_t nq, uint64_t features) {
    vphone_pci_dev_t *dev = &bus->slots[slot];
    memset(dev, 0, sizeof(*dev));
    pthread_mutex_init(&dev->lock, NULL);
    dev->bus = bus; dev->attached = true; dev->kind = kind; dev->fallback_spi = spi;
    dev->device_id = dev_id; dev->subsystem_id = sub_id; dev->class_code = cls;
    dev->bar[0] = bar0; dev->bar[1] = bar1; dev->bar_size[0] = BAR0_SIZE; dev->bar_size[1] = BAR1_SIZE;
    dev->msix_ctrl = NUM_MSIX_VECTORS - 1U; dev->num_queues = nq; dev->device_features = features;
    for (uint32_t i = 0; i < NUM_MSIX_VECTORS; i++) dev->msix_table[i][3] = 1U;
    dev_virtio_reset_locked(dev);
}

static bool vq_has_avail(vphone_pci_bus_t *bus, const virtq_t *vq) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return avail->idx != vq->last_avail_idx;
}

static bool vq_pop(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t *out_head, vq_chain_t *out) {
    if (!vq->enable || !vq->size) return false;
    const struct vring_desc *desc_tbl = gpa_to_host(bus, vq->ring_addr[VQ_DESC], 16ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!desc_tbl || !avail) return false;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    if (avail->idx == vq->last_avail_idx) return false;
    uint16_t head = avail->ring[vq->last_avail_idx++ % vq->size];
    if (head >= vq->size) return false;
    memset(out, 0, sizeof(*out));
    uint16_t idx = head, limit = vq->size;
    const struct vring_desc *tbl = desc_tbl;
    for (uint32_t steps = 0; steps < VIRTIO_MAX_IOV; steps++) {
        if (idx >= limit) return false;
        struct vring_desc d = tbl[idx];
        if ((d.flags & VRING_F_INDIRECT) && tbl == desc_tbl) {
            uint32_t cnt = d.len / sizeof(struct vring_desc);
            const struct vring_desc *ind = gpa_to_host(bus, d.addr, d.len);
            if (!ind || !cnt) return false;
            tbl = ind; limit = (uint16_t)(cnt > 0xffffU ? 0xffffU : cnt); idx = 0; continue;
        }
        uint8_t *hptr = gpa_to_host(bus, d.addr, d.len);
        if (!hptr && d.len) return false;
        if (d.flags & VRING_F_WRITE) {
            if (out->nw >= VIRTIO_MAX_IOV) return false;
            out->w[out->nw++] = (iov_seg_t){hptr, d.len}; out->w_bytes += d.len;
        } else {
            if (out->nr >= VIRTIO_MAX_IOV) return false;
            out->r[out->nr++] = (iov_seg_t){hptr, d.len}; out->r_bytes += d.len;
        }
        if (!(d.flags & VRING_F_NEXT)) { *out_head = head; return true; }
        idx = d.next;
    }
    return false;
}

static void vq_push(vphone_pci_bus_t *bus, virtq_t *vq, uint16_t head, uint32_t wlen, bool *want_irq) {
    struct vring_used *used = gpa_to_host(bus, vq->ring_addr[VQ_DEVICE], 6ULL + 8ULL * vq->size);
    const struct vring_avail *avail = gpa_to_host(bus, vq->ring_addr[VQ_DRIVER], 6ULL + 2ULL * vq->size);
    if (!used) return;
    uint16_t uidx = used->idx;
    used->ring[uidx % vq->size] = (struct vring_used_elem){head, wlen};
    __atomic_thread_fence(__ATOMIC_RELEASE);
    used->idx = (uint16_t)(uidx + 1U);
    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    if (want_irq && (!avail || !(avail->flags & VRING_AVAIL_NO_INT))) *want_irq = true;
}

static uint32_t iov_copy(const iov_seg_t *segs, uint32_t nseg, uint32_t off,
                         void *buf, uint32_t len, bool to_iov) {
    uint8_t *p = buf; uint32_t copied = 0, pos = 0;
    for (uint32_t i = 0; i < nseg && copied < len; i++) {
        uint32_t slen = segs[i].len;
        if (pos + slen <= off) { pos += slen; continue; }
        uint32_t s_off = (off > pos) ? (off - pos) : 0, chunk = slen - s_off;
        if (chunk > len - copied) chunk = len - copied;
        if (chunk > 0) {
            memcpy(to_iov ? (segs[i].base + s_off) : (p + copied),
                   to_iov ? (p + copied) : (segs[i].base + s_off), chunk);
            copied += chunk;
        }
        pos += slen;
    }
    return copied;
}

/* ---- VirtIO-blk Backend ---- */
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

static void blk_handle_queue_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *vq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, vq, &head, &chain)) {
        if (chain.r_bytes < sizeof(struct virtio_blk_req_hdr) || chain.w_bytes < 1U) {
            uint8_t st = BLK_S_IOERR;
            if (chain.w_bytes >= 1U) iov_copy(chain.w, chain.nw, chain.w_bytes - 1U, &st, 1U, true);
            vq_push(dev->bus, vq, head, chain.w_bytes >= 1U ? 1U : 0U, &notify); continue;
        }
        struct virtio_blk_req_hdr hdr;
        iov_copy(chain.r, chain.nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
        uint8_t status = BLK_S_OK; uint32_t data_w = chain.w_bytes - 1U, used_len = 1U;
        if (hdr.type == BLK_T_IN) {
            for (uint32_t i = 0, woff = 0; i < chain.nw && woff < data_w && status == BLK_S_OK; i++) {
                uint32_t chunk = chain.w[i].len;
                if (chunk > data_w - woff) chunk = data_w - woff;
                status = blk_io_exact(dev->u.blk.fd, chain.w[i].base, chunk, hdr.sector * 512ULL + woff, false);
                woff += chunk;
            }
            used_len = data_w + 1U;
        } else if (hdr.type == BLK_T_OUT) {
            if (dev->u.blk.read_only) status = BLK_S_IOERR;
            else {
                uint8_t scratch[4096]; uint32_t roff = (uint32_t)sizeof(hdr), data_r = chain.r_bytes - roff;
                for (uint32_t wt = 0; wt < data_r && status == BLK_S_OK;) {
                    uint32_t chunk = (data_r - wt < sizeof(scratch)) ? (data_r - wt) : (uint32_t)sizeof(scratch);
                    iov_copy(chain.r, chain.nr, roff + wt, scratch, chunk, false);
                    status = blk_io_exact(dev->u.blk.fd, scratch, chunk, hdr.sector * 512ULL + wt, true);
                    wt += chunk;
                }
            }
        } else if (hdr.type == BLK_T_FLUSH) {
            if (!dev->u.blk.read_only && fsync(dev->u.blk.fd) < 0) status = BLK_S_IOERR;
        } else if (hdr.type == BLK_T_GET_ID) {
            char id[20] = "vphone-blk0"; uint32_t clen = data_w < sizeof(id) ? data_w : (uint32_t)sizeof(id);
            iov_copy(chain.w, chain.nw, 0U, id, clen, true); used_len = clen + 1U;
        } else status = BLK_S_UNSUPP;
        iov_copy(chain.w, chain.nw, chain.w_bytes - 1U, &status, 1U, true);
        vq_push(dev->bus, vq, head, used_len, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

/* ---- VirtIO-vsock Backend ---- */
static void vsock_close_conn_locked(vsock_conn_t *c) {
    if (c->active && c->fd >= 0) { close(c->fd); c->fd = -1; }
    c->active = false;
}

static void vsock_send_reply_locked(vphone_pci_dev_t *dev, uint64_t sc, uint64_t dc, uint32_t sp,
                                    uint32_t dp, uint16_t op, uint32_t flags, uint32_t fwd,
                                    const void *payload, uint32_t len, pending_irq_t *irqs, uint32_t *nirq) {
    virtq_t *rxq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain;
    if (!vq_pop(dev->bus, rxq, &head, &chain)) return;
    struct virtio_vsock_hdr rhdr = { sc, dc, sp, dp, len, VSOCK_STREAM, op, flags, VSOCK_BUF_ALLOC, fwd };
    uint32_t total = (uint32_t)sizeof(rhdr) + len;
    if (chain.w_bytes < total) { vq_push(dev->bus, rxq, head, 0U, NULL); return; }
    iov_copy(chain.w, chain.nw, 0U, &rhdr, (uint32_t)sizeof(rhdr), true);
    if (len > 0 && payload) iov_copy(chain.w, chain.nw, (uint32_t)sizeof(rhdr), (void *)(uintptr_t)payload, len, true);
    bool notify = false;
    vq_push(dev->bus, rxq, head, total, &notify);
    if (notify && *nirq < VSOCK_MAX_CONNS) {
        pending_irq_t irq = {0}; dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

static void vsock_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.vsock.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.vsock.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static void *vsock_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg; uint8_t buf[4096];
    while (1) {
        struct pollfd pfds[VSOCK_MAX_CONNS + 2]; int conn_idx[VSOCK_MAX_CONNS + 2]; nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.vsock.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.wakeup_pipe[0], .events = POLLIN }; conn_idx[nfds++] = -1;
        if ((dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
            if (dev->u.vsock.listen_fd >= 0) {
                pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.listen_fd, .events = POLLIN }; conn_idx[nfds++] = -2;
            }
            for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
                vsock_conn_t *c = &dev->u.vsock.conns[i];
                if (c->active && !c->is_loopback && !c->connecting && c->fd >= 0) {
                    pfds[nfds] = (struct pollfd){ .fd = c->fd, .events = POLLIN }; conn_idx[nfds++] = i;
                }
            }
        }
        pthread_mutex_unlock(&dev->lock);
        if (poll(pfds, nfds, 100) <= 0) continue;
        if (pfds[0].revents & POLLIN) { uint8_t d[32]; while (read(dev->u.vsock.wakeup_pipe[0], d, sizeof(d)) > 0) {} }
        pending_irq_t irqs[VSOCK_MAX_CONNS]; uint32_t nirq = 0;
        pthread_mutex_lock(&dev->lock);
        for (nfds_t p = 1; p < nfds; p++) {
            if (!(pfds[p].revents & (POLLIN | POLLHUP | POLLERR))) continue;
            if (conn_idx[p] == -2) {
                int cfd = accept(dev->u.vsock.listen_fd, NULL, NULL);
                if (cfd >= 0) {
                    int fl = fcntl(cfd, F_GETFL, 0); if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                    vsock_conn_t *nc = NULL;
                    for (int i = 0; i < VSOCK_MAX_CONNS; i++) if (!dev->u.vsock.conns[i].active) { nc = &dev->u.vsock.conns[i]; break; }
                    if (nc && vq_has_avail(dev->bus, &dev->vqs[0])) {
                        uint32_t hport = 40000U + (dev->u.vsock.next_host_port++ & 0x3fffU);
                        *nc = (vsock_conn_t){ .active = true, .connecting = true, .fd = cfd,
                                              .local_cid = dev->u.vsock.cfg.guest_cid, .peer_cid = 2ULL,
                                              .local_port = 1339U, .peer_port = hport };
                        vsock_send_reply_locked(dev, 2ULL, nc->local_cid, hport, nc->local_port,
                                                VSOCK_OP_REQ, 0U, 0U, NULL, 0U, irqs, &nirq);
                    } else close(cfd);
                }
                continue;
            }
            vsock_conn_t *c = &dev->u.vsock.conns[conn_idx[p]];
            if (!c->active || c->connecting || c->fd < 0 || !vq_has_avail(dev->bus, &dev->vqs[0])) continue;
            ssize_t n = read(c->fd, buf, sizeof(buf));
            if (n > 0) {
                vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                        VSOCK_OP_RW, 0U, c->rx_cnt, buf, (uint32_t)n, irqs, &nirq);
            } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
                vsock_send_reply_locked(dev, c->peer_cid, c->local_cid, c->peer_port, c->local_port,
                                        (n == 0) ? VSOCK_OP_SHUT : VSOCK_OP_RST, (n == 0) ? 3U : 0U,
                                        c->rx_cnt, NULL, 0U, irqs, &nirq);
                vsock_close_conn_locked(c);
            }
        }
        pthread_mutex_unlock(&dev->lock);
        dispatch_irqs(dev->bus, irqs, nirq);
    }
    return NULL;
}

static void vsock_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irqs, uint32_t *nirq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify_tx = false;
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        if (chain.r_bytes < sizeof(struct virtio_vsock_hdr)) { vq_push(dev->bus, txq, head, 0U, &notify_tx); continue; }
        struct virtio_vsock_hdr hdr;
        iov_copy(chain.r, chain.nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
        uint32_t pavail = chain.r_bytes - (uint32_t)sizeof(hdr), plen = hdr.len < pavail ? hdr.len : pavail;
        vsock_conn_t *c = NULL;
        for (int i = 0; i < VSOCK_MAX_CONNS; i++) {
            vsock_conn_t *it = &dev->u.vsock.conns[i];
            if (it->active && it->local_port == hdr.src_port && it->peer_port == hdr.dst_port) { c = it; break; }
        }
        if (hdr.op == VSOCK_OP_REQ) {
            if (c) vsock_close_conn_locked(c);
            for (int i = 0; i < VSOCK_MAX_CONNS && !c; i++) if (!dev->u.vsock.conns[i].active) c = &dev->u.vsock.conns[i];
            bool ok = false;
            if (c) {
                *c = (vsock_conn_t){ .active = true, .fd = -1, .local_cid = hdr.src_cid, .peer_cid = hdr.dst_cid,
                                     .local_port = hdr.src_port, .peer_port = hdr.dst_port,
                                     .peer_buf_alloc = hdr.buf_alloc, .peer_fwd_cnt = hdr.fwd_cnt };
                if (dev->u.vsock.unix_sock_path && hdr.dst_cid != hdr.src_cid) {
                    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
                    struct sockaddr_un sa = { .sun_family = AF_UNIX };
                    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", dev->u.vsock.unix_sock_path);
                    if (fd >= 0 && connect(fd, (struct sockaddr *)&sa, sizeof(sa)) == 0) {
                        int fl = fcntl(fd, F_GETFL, 0);
                        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
                        c->fd = fd; ok = true;
                    } else if (fd >= 0) close(fd);
                } else { c->is_loopback = true; ok = true; }
                if (!ok) vsock_close_conn_locked(c);
            }
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    ok ? VSOCK_OP_RESP : VSOCK_OP_RST, 0U, 0U, NULL, 0U, irqs, nirq);
            if (ok && !c->is_loopback) vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RESP && c) {
            c->connecting = false; c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RW && c && plen > 0) {
            uint8_t sbuf[4096], *tmp = (plen <= sizeof(sbuf)) ? sbuf : malloc(plen);
            if (tmp) {
                iov_copy(chain.r, chain.nr, (uint32_t)sizeof(hdr), tmp, plen, false); c->rx_cnt += plen;
                if (c->is_loopback) {
                    vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                            VSOCK_OP_RW, 0U, c->rx_cnt, tmp, plen, irqs, nirq);
                } else if (c->fd >= 0) {
                    for (uint32_t off = 0; off < plen;) {
                        ssize_t w = write(c->fd, tmp + off, plen - off);
                        if (w < 0 && errno == EINTR) continue;
                        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                            struct pollfd wp = { .fd = c->fd, .events = POLLOUT };
                            if (poll(&wp, 1, 50) > 0) continue;
                            break;
                        }
                        if (w < 0) break;
                        off += (uint32_t)w;
                    }
                    if (c->rx_cnt - c->last_cred_rx >= 16384U) {
                        c->last_cred_rx = c->rx_cnt;
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_CRED_UPD, 0U, c->rx_cnt, NULL, 0U, irqs, nirq);
                    }
                }
                if (tmp != sbuf) free(tmp);
            }
        } else if (hdr.op == VSOCK_OP_CRED_UPD && c) {
            c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
        } else if (hdr.op == VSOCK_OP_CRED_REQ && c) {
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    VSOCK_OP_CRED_UPD, 0U, c->rx_cnt, NULL, 0U, irqs, nirq);
        } else if (hdr.op == VSOCK_OP_SHUT && c) {
            c->shutdown_flags |= hdr.flags;
            if (c->fd >= 0 && (hdr.flags & 2U)) shutdown(c->fd, SHUT_WR);
            if ((c->shutdown_flags & 3U) == 3U) {
                vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                        VSOCK_OP_RST, 0U, c->rx_cnt, NULL, 0U, irqs, nirq);
                vsock_close_conn_locked(c);
            }
        } else if (hdr.op == VSOCK_OP_RST && c) vsock_close_conn_locked(c);
        vq_push(dev->bus, txq, head, 0U, &notify_tx);
    }
    if (notify_tx && *nirq < VSOCK_MAX_CONNS) {
        pending_irq_t irq = {0}; dev_prepare_irq_locked(dev, txq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

/* ---- VirtIO-net Backend ---- */
static void net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, txq, &head, &chain)) { dev->u.net.tx_packets++; vq_push(dev->bus, txq, head, 0U, &notify); }
    if (notify) dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

/* ---- VirtIO BAR0 / BAR1 MMIO & ECAM ---- */
static uint64_t read_u32_window(uint32_t (*rd)(const vphone_pci_dev_t *, uint32_t),
                                const vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    for (uint32_t i = 0; i < sz; i++) {
        uint32_t a = off + i;
        res |= ((uint64_t)(uint8_t)(rd(dev, a & ~3U) >> ((a & 3U) * 8U)) << (i * 8U));
    }
    return res;
}

static uint32_t common_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint16_t qsel = dev->queue_sel;
    const virtq_t *vq = (qsel < dev->num_queues) ? &dev->vqs[qsel] : NULL;
    if (aligned >= 0x20U && aligned <= 0x34U) {
        return vq ? (uint32_t)(vq->ring_addr[(aligned - 0x20U) / 8U] >> (((aligned - 0x20U) & 4U) * 8U)) : 0U;
    }
    switch (aligned) {
    case 0x00U: return dev->device_feature_sel;
    case 0x04U: return (dev->device_feature_sel < 2U) ? (uint32_t)(dev->device_features >> (dev->device_feature_sel * 32U)) : 0U;
    case 0x08U: return dev->driver_feature_sel;
    case 0x0cU: return (dev->driver_feature_sel < 2U) ? (uint32_t)(dev->driver_features >> (dev->driver_feature_sel * 32U)) : 0U;
    case 0x10U: return ((uint32_t)dev->num_queues << 16U) | dev->msix_config_vec;
    case 0x14U: return ((uint32_t)qsel << 16U) | ((uint32_t)dev->config_generation << 8U) | dev->device_status;
    case 0x18U: return ((uint32_t)(vq ? vq->msix_vector : VIRTIO_MSI_NO_VEC) << 16U) | (vq ? vq->size : 0U);
    case 0x1cU: return ((uint32_t)(vq ? qsel : 0U) << 16U) | (vq ? vq->enable : 0U);
    default:    return 0U;
    }
}

static void common_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    if ((sz == 8U || sz == 4U) && off >= 0x20U && off <= 0x34U) {
        if (dev->queue_sel >= dev->num_queues) return;
        uint64_t *p = &dev->vqs[dev->queue_sel].ring_addr[(off - 0x20U) / 8U];
        if (sz == 8U && ((off - 0x20U) & 7U) == 0U) *p = val;
        else if (sz == 4U) {
            uint32_t sh = ((off - 0x20U) & 4U) * 8U;
            *p = (*p & ~(0xffffffffULL << sh)) | ((uint64_t)(uint32_t)val << sh);
        }
        return;
    }
    if (sz == 4U && off == 0x00U) { dev->device_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x08U) { dev->driver_feature_sel = (uint32_t)val; return; }
    if (sz == 4U && off == 0x0cU) {
        if (dev->driver_feature_sel < 2U) {
            uint32_t sh = dev->driver_feature_sel * 32U, allowed = (uint32_t)(dev->device_features >> sh);
            dev->driver_features = (dev->driver_features & ~(0xffffffffULL << sh)) | ((uint64_t)((uint32_t)val & allowed) << sh);
        }
        return;
    }
    for (uint32_t cur = 0; cur < sz;) {
        uint32_t a = off + cur, rem = sz - cur; uint16_t v16 = (uint16_t)(val >> (cur * 8U));
        virtq_t *vq = (dev->queue_sel < dev->num_queues) ? &dev->vqs[dev->queue_sel] : NULL;
        if (a == 0x10U && rem >= 2U) { dev->msix_config_vec = (v16 < NUM_MSIX_VECTORS) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x14U) { uint8_t v8 = (uint8_t)(val >> (cur * 8U)); if (!v8) dev_virtio_reset_locked(dev); else dev->device_status = v8; cur++; }
        else if (a == 0x16U && rem >= 2U) { dev->queue_sel = v16; cur += 2U; }
        else if (a == 0x18U && rem >= 2U) { if (vq && v16 > 0U && v16 <= VIRTIO_Q_MAX_SZ) vq->size = v16; cur += 2U; }
        else if (a == 0x1aU && rem >= 2U) { if (vq) vq->msix_vector = (v16 < NUM_MSIX_VECTORS) ? v16 : VIRTIO_MSI_NO_VEC; cur += 2U; }
        else if (a == 0x1cU && rem >= 2U) { if (vq) { if (v16 && !vq->enable) vq->last_avail_idx = 0; vq->enable = v16 ? 1U : 0U; } cur += 2U; }
        else cur++;
    }
}

static uint64_t bar0_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) res = read_u32_window(common_cfg_read32_locked, dev, off, sz);
    else if (off == BAR0_ISR) { res = dev->isr_status; dev->isr_status = 0U; }
    else if (off >= BAR0_DEVICE && off < BAR0_SIZE && dev->dev_cfg) {
        for (uint32_t i = 0, coff = off - BAR0_DEVICE; i < sz && coff + i < dev->dev_cfg_len; i++) {
            res |= ((uint64_t)((const uint8_t *)dev->dev_cfg)[coff + i] << (i * 8U));
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar0_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    pending_irq_t irqs[VSOCK_MAX_CONNS]; uint32_t nirq = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) {
        common_cfg_write_locked(dev, off, sz, val);
    } else if (off >= BAR0_NOTIFY && off < BAR0_ISR) {
        uint16_t qid = (uint16_t)((off - BAR0_NOTIFY) / 4U);
        if (qid < dev->num_queues) {
            pending_irq_t irq = {0};
            if (dev->kind == DEV_KIND_BLK && qid == 0U) blk_handle_queue_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_VSOCK && qid == 0U) vsock_wakeup_worker(dev);
            else if (dev->kind == DEV_KIND_VSOCK && qid == 1U) vsock_handle_tx_locked(dev, irqs, &nirq);
            else if (dev->kind == DEV_KIND_NET && qid == 1U) net_handle_tx_locked(dev, &irq);
            if (irq.fire) irqs[nirq++] = irq;
        }
    }
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(dev->bus, irqs, nirq);
}

static uint32_t msix_table_read32_locked(const vphone_pci_dev_t *dev, uint32_t aligned) {
    uint32_t vec = aligned >> 4U, fld = (aligned >> 2U) & 3U;
    return (vec < NUM_MSIX_VECTORS) ? dev->msix_table[vec][fld] : 0U;
}

static uint64_t bar1_read(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz) {
    uint64_t res = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < NUM_MSIX_VECTORS * 16U) res = read_u32_window(msix_table_read32_locked, dev, off, sz);
    else if (off >= BAR1_PBA && off < BAR1_PBA + 8U) {
        for (uint32_t i = 0, r = off - BAR1_PBA; i < sz && r + i < 8U; i++) {
            res |= ((uint64_t)(uint8_t)(dev->msix_pba >> ((r + i) * 8U)) << (i * 8U));
        }
    }
    pthread_mutex_unlock(&dev->lock);
    return res;
}

static void bar1_write(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val) {
    pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
    pthread_mutex_lock(&dev->lock);
    if (off < NUM_MSIX_VECTORS * 16U) {
        for (uint32_t i = 0; i < sz; i++) {
            uint32_t a = off + i, vec = a >> 4U, w = (a >> 2U) & 3U, sh = (a & 3U) * 8U;
            if (vec >= NUM_MSIX_VECTORS) continue;
            uint8_t b = (uint8_t)(val >> (i * 8U));
            if (w < 3U) dev->msix_table[vec][w] = (dev->msix_table[vec][w] & ~(0xffU << sh)) | ((uint32_t)b << sh);
            else if (sh == 0U) dev->msix_table[vec][3] = b & 1U;
        }
        dev_flush_pending_msix_locked(dev, irqs, &nirq);
    }
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(dev->bus, irqs, nirq);
}

static const uint32_t k_virtio_caps[17] = {
    (1U << 24) | (16U << 16) | (0x60U << 8) | PCI_CAP_VNDR, 0U, BAR0_COMMON, BAR0_STRIDE,
    (2U << 24) | (20U << 16) | (0x74U << 8) | PCI_CAP_VNDR, 0U, BAR0_NOTIFY, BAR0_STRIDE, 4U,
    (3U << 24) | (16U << 16) | (0x84U << 8) | PCI_CAP_VNDR, 0U, BAR0_ISR,    BAR0_STRIDE,
    (4U << 24) | (16U << 16) | (0x00U << 8) | PCI_CAP_VNDR, 0U, BAR0_DEVICE, BAR0_STRIDE,
};

static uint32_t pci_cfg_read32_locked(const vphone_pci_dev_t *dev, uint32_t a) {
    if (a >= 0x50U && a <= 0x90U) return k_virtio_caps[(a - 0x50U) / 4U];
    switch (a) {
    case 0x00U: return ((uint32_t)dev->device_id << 16U) | VIRTIO_PCI_VENDOR;
    case 0x04U: return (((uint32_t)(PCI_STATUS_CAP_LIST |
                        ((dev->isr_status && !(dev->pci_cmd & PCI_CMD_INTX_DISABLE)) ? PCI_STATUS_INT_STATUS : 0U))) << 16U) | dev->pci_cmd;
    case 0x08U: return (dev->class_code << 8U) | VIRTIO_PCI_REV;
    case 0x0cU: return dev->cache_line_size;
    case 0x10U: case 0x14U: return dev->bar[(a - 0x10U) >> 2U];
    case 0x2cU: return ((uint32_t)dev->subsystem_id << 16U) | VIRTIO_PCI_VENDOR;
    case 0x34U: return 0x40U;
    case 0x3cU: return (1U << 8U) | dev->irq_line;
    case 0x40U: return ((uint32_t)dev->msix_ctrl << 16U) | (0x50U << 8U) | PCI_CAP_MSIX;
    case 0x44U: return 0x00000001U;
    case 0x48U: return 0x00004001U;
    default:    return 0U;
    }
}

static void pci_cfg_write32_locked(vphone_pci_dev_t *dev, uint32_t aligned, uint32_t val,
                                   uint8_t be, pending_irq_t *irqs, uint32_t *nirq) {
    uint32_t mask = 0;
    for (uint32_t b = 0; b < 4U; b++) if (be & (1U << b)) mask |= (0xffU << (b * 8U));
    if (aligned == 0x04U) dev->pci_cmd = (uint16_t)(((dev->pci_cmd & ~mask) | (val & mask)) & PCI_CMD_WRITABLE_MASK);
    else if (aligned == 0x0cU && (be & 1U)) dev->cache_line_size = (uint8_t)val;
    else if (aligned == 0x10U || aligned == 0x14U) {
        uint32_t bidx = (aligned == 0x10U) ? 0U : 1U;
        dev->bar[bidx] = ((dev->bar[bidx] & ~mask) | (val & mask)) & ~(dev->bar_size[bidx] - 1U);
    } else if (aligned == 0x3cU && (be & 1U)) dev->irq_line = (uint8_t)val;
    else if (aligned == 0x40U && (mask >> 16U)) {
        uint16_t m_hi = (uint16_t)(mask >> 16U), v_hi = (uint16_t)(val >> 16U);
        dev->msix_ctrl = (((dev->msix_ctrl & ~m_hi) | (v_hi & m_hi)) &
                          (PCI_MSIX_ENABLE | PCI_MSIX_FUNC_MASK)) | (NUM_MSIX_VECTORS - 1U);
        dev_flush_pending_msix_locked(dev, irqs, nirq);
    }
}

static vphone_pci_dev_t *ecam_slot(vphone_pci_bus_t *bus, uint64_t off, uint32_t *out_reg) {
    uint32_t b = (uint32_t)((off >> 20U) & 0xffU), d = (uint32_t)((off >> 15U) & 0x1fU), f = (uint32_t)((off >> 12U) & 0x7U);
    if (b || f || d >= MAX_PCI_SLOTS || !bus->slots[d].attached) return NULL;
    *out_reg = (uint32_t)(off & 0xfffU);
    return &bus->slots[d];
}

static vphone_pci_dev_t *find_bar_dev(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t *ob, uint32_t *oo) {
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached || !(dev->pci_cmd & PCI_CMD_MEMORY)) continue;
        for (uint32_t b = 0; b < 2U; b++) {
            uint64_t base = dev->bar[b], sz = dev->bar_size[b];
            if (base >= VPHONE_PCIE_MMIO_BASE && base + sz <= VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE &&
                ipa >= base && ipa < base + sz) {
                *ob = b; *oo = (uint32_t)(ipa - base);
                return dev;
            }
        }
    }
    return NULL;
}

/* ---- Public API ---- */
vphone_pci_bus_t *vphone_pci_create(uint8_t *ram, uint64_t dram_base, uint64_t dram_size,
                                    vphone_msi_fn msi_cb, void *msi_ctx) {
    vphone_pci_bus_t *bus = calloc(1, sizeof(*bus));
    if (!bus) return NULL;
    bus->guest_ram = ram; bus->dram_base = dram_base; bus->dram_size = dram_size;
    bus->msi_cb = msi_cb; bus->msi_ctx = msi_ctx;
    return bus;
}

void vphone_pci_destroy(vphone_pci_bus_t *bus) {
    if (!bus) return;
    for (uint32_t s = 0; s < MAX_PCI_SLOTS; s++) {
        vphone_pci_dev_t *dev = &bus->slots[s];
        if (!dev->attached) continue;
        if (dev->kind == DEV_KIND_VSOCK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.vsock.stop = true; vsock_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.vsock.thread_running) pthread_join(dev->u.vsock.thread, NULL);
            for (int i = 0; i < VSOCK_MAX_CONNS; i++) vsock_close_conn_locked(&dev->u.vsock.conns[i]);
            if (dev->u.vsock.listen_fd >= 0) close(dev->u.vsock.listen_fd);
            if (dev->u.vsock.unix_sock_path) unlink(dev->u.vsock.unix_sock_path);
            if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
            if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
            free(dev->u.vsock.unix_sock_path);
        } else if (dev->kind == DEV_KIND_BLK && dev->u.blk.fd >= 0) close(dev->u.blk.fd);
        pthread_mutex_destroy(&dev->lock);
    }
    free(bus);
}

int vphone_pci_attach_blk(vphone_pci_bus_t *bus, const char *img_path, bool read_only) {
    if (!bus || !img_path) return -1;
    int fd = open(img_path, read_only ? O_RDONLY : O_RDWR);
    if (fd < 0) return -1;
    struct stat st; off_t end = 0;
    uint64_t bytes = (fstat(fd, &st) == 0 && st.st_size > 0) ? (uint64_t)st.st_size
                   : ((end = lseek(fd, 0, SEEK_END)) > 0 ? (uint64_t)end : 0ULL);
    uint64_t feats = VIRTIO_F_VERSION_1 | VIRTIO_BLK_F_SEG_MAX |
                     VIRTIO_BLK_F_BLK_SIZE | VIRTIO_BLK_F_FLUSH | (read_only ? VIRTIO_BLK_F_RO : 0ULL);
    dev_init_common(bus, 1U, DEV_KIND_BLK, VIRTIO_DEV_BLK, VIRTIO_SUB_BLK, VIRTIO_CLASS_BLK,
                    0x50000000U, 0x50010000U, VPHONE_GICM_SPI_BASE + 0U, 1U, feats);
    vphone_pci_dev_t *dev = &bus->slots[1];
    dev->u.blk.fd = fd; dev->u.blk.read_only = read_only;
    dev->u.blk.cfg.capacity = bytes / 512ULL; dev->u.blk.cfg.seg_max = VIRTIO_Q_MAX_SZ - 2U;
    dev->u.blk.cfg.blk_size = 512U; dev->u.blk.cfg.writeback = 1U;
    dev->dev_cfg = &dev->u.blk.cfg; dev->dev_cfg_len = sizeof(dev->u.blk.cfg);
    return 0;
}

int vphone_pci_attach_vsock(vphone_pci_bus_t *bus, uint64_t guest_cid, const char *unix_sock) {
    if (!bus || guest_cid < 3ULL) return -1;
    dev_init_common(bus, 2U, DEV_KIND_VSOCK, VIRTIO_DEV_VSOCK, VIRTIO_SUB_VSOCK, VIRTIO_CLASS_VSOCK,
                    0x50020000U, 0x50030000U, VPHONE_GICM_SPI_BASE + 1U, 3U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[2];
    dev->u.vsock.cfg.guest_cid = guest_cid;
    dev->dev_cfg = &dev->u.vsock.cfg; dev->dev_cfg_len = sizeof(dev->u.vsock.cfg);
    dev->u.vsock.wakeup_pipe[0] = dev->u.vsock.wakeup_pipe[1] = dev->u.vsock.listen_fd = -1;
    if ((unix_sock && !(dev->u.vsock.unix_sock_path = strdup(unix_sock))) ||
        pipe(dev->u.vsock.wakeup_pipe) < 0) goto fail;
    if (unix_sock) {
        int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
        struct sockaddr_un sa = { .sun_family = AF_UNIX };
        snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", unix_sock);
        unlink(unix_sock);
        if (lfd >= 0 && bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) == 0 && listen(lfd, 8) == 0) {
            int fl = fcntl(lfd, F_GETFL, 0); if (fl >= 0) fcntl(lfd, F_SETFL, fl | O_NONBLOCK);
            dev->u.vsock.listen_fd = lfd;
        } else if (lfd >= 0) close(lfd);
    }
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev->u.vsock.wakeup_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(dev->u.vsock.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
    }
    if (pthread_create(&dev->u.vsock.thread, NULL, vsock_worker_main, dev) != 0) goto fail;
    dev->u.vsock.thread_running = true;
    return 0;
fail:
    if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
    if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
    free(dev->u.vsock.unix_sock_path); dev->u.vsock.unix_sock_path = NULL;
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]) {
    if (!bus) return -1;
    dev_init_common(bus, 3U, DEV_KIND_NET, VIRTIO_DEV_NET, VIRTIO_SUB_NET, VIRTIO_CLASS_NET,
                    0x50040000U, 0x50050000U, VPHONE_GICM_SPI_BASE + 2U, 2U,
                    VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS);
    vphone_pci_dev_t *dev = &bus->slots[3];
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(dev->u.net.cfg.mac, mac ? mac : def_mac, 6);
    dev->u.net.cfg.status = NET_S_LINK_UP;
    dev->u.net.cfg.max_virtqueue_pairs = 1U; dev->u.net.cfg.mtu = 1500U;
    dev->dev_cfg = &dev->u.net.cfg; dev->dev_cfg_len = sizeof(dev->u.net.cfg);
    return 0;
}

bool vphone_pci_handles_ipa(const vphone_pci_bus_t *bus, uint64_t ipa) {
    return bus && ((ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) ||
                   (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE));
}

uint64_t vphone_pci_mmio_read(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return mask_for_sz(sz);
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return mask_for_sz(sz);
        pthread_mutex_lock(&dev->lock);
        uint64_t res = read_u32_window(pci_cfg_read32_locked, dev, reg, sz) & mask_for_sz(sz);
        pthread_mutex_unlock(&dev->lock);
        return res;
    }
    if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->r_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        return dev ? ((b == 0U) ? bar0_read(dev, off, sz) : bar1_read(dev, off, sz)) : mask_for_sz(sz);
    }
    return mask_for_sz(sz);
}

void vphone_pci_mmio_write(vphone_pci_bus_t *bus, uint64_t ipa, uint32_t sz, uint64_t val) {
    if (!bus || (sz != 1U && sz != 2U && sz != 4U && sz != 8U)) return;
    if (ipa >= VPHONE_PCIE_ECAM_BASE && ipa < VPHONE_PCIE_ECAM_BASE + VPHONE_PCIE_ECAM_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t reg = 0; vphone_pci_dev_t *dev = ecam_slot(bus, ipa - VPHONE_PCIE_ECAM_BASE, &reg);
        if (!dev) return;
        pending_irq_t irqs[NUM_MSIX_VECTORS]; uint32_t nirq = 0;
        pthread_mutex_lock(&dev->lock);
        for (uint32_t cur = 0; cur < sz;) {
            uint32_t aligned = (reg + cur) & ~3U, dw = 0; uint8_t be = 0;
            for (; cur < sz && ((reg + cur) & ~3U) == aligned; cur++) {
                uint32_t boff = (reg + cur) & 3U;
                dw |= ((uint32_t)(uint8_t)(val >> (cur * 8U)) << (boff * 8U));
                be |= (uint8_t)(1U << boff);
            }
            pci_cfg_write32_locked(dev, aligned, dw, be, irqs, &nirq);
        }
        pthread_mutex_unlock(&dev->lock);
        dispatch_irqs(bus, irqs, nirq);
    } else if (ipa >= VPHONE_PCIE_MMIO_BASE && ipa < VPHONE_PCIE_MMIO_BASE + VPHONE_PCIE_MMIO_SIZE) {
        atomic_fetch_add_explicit(&bus->w_cnt, 1ULL, memory_order_relaxed);
        uint32_t b = 0, off = 0; vphone_pci_dev_t *dev = find_bar_dev(bus, ipa, &b, &off);
        if (dev) { if (b == 0U) bar0_write(dev, off, sz, val); else bar1_write(dev, off, sz, val); }
    }
}

void vphone_pci_get_stats(const vphone_pci_bus_t *bus, uint64_t *r_cnt, uint64_t *w_cnt,
                          uint64_t *msi_cnt, uint64_t *fb_cnt) {
    if (r_cnt)   *r_cnt   = bus ? atomic_load_explicit(&bus->r_cnt, memory_order_relaxed) : 0ULL;
    if (w_cnt)   *w_cnt   = bus ? atomic_load_explicit(&bus->w_cnt, memory_order_relaxed) : 0ULL;
    if (msi_cnt) *msi_cnt = bus ? atomic_load_explicit(&bus->msi_cnt, memory_order_relaxed) : 0ULL;
    if (fb_cnt)  *fb_cnt  = bus ? atomic_load_explicit(&bus->fb_cnt, memory_order_relaxed) : 0ULL;
}

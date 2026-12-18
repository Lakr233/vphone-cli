#define _DARWIN_C_SOURCE
#include "vphone_hv_periph.h"

#include <AudioToolbox/AudioToolbox.h>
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
    VIRTIO_DEV_NET = 0x1041, VIRTIO_DEV_BLK = 0x1042, VIRTIO_DEV_RNG = 0x1044,
    VIRTIO_DEV_INPUT = 0x1052, VIRTIO_DEV_VSOCK = 0x1053, VIRTIO_DEV_SND = 0x1059,
    VIRTIO_SUB_NET = 1, VIRTIO_SUB_BLK = 2, VIRTIO_SUB_RNG = 4,
    VIRTIO_SUB_INPUT = 18, VIRTIO_SUB_VSOCK = 0x13, VIRTIO_SUB_SND = 25,
    VIRTIO_CLASS_NET = 0x020000, VIRTIO_CLASS_BLK = 0x018000, VIRTIO_CLASS_VSOCK = 0x028000,
    VIRTIO_CLASS_RNG = 0x00ff00, VIRTIO_CLASS_INPUT_TOUCH = 0x098000,
    VIRTIO_CLASS_INPUT_KBD = 0x090000, VIRTIO_CLASS_SND = 0x040100,
    PCI_CMD_MEMORY = 2, PCI_CMD_BUS_MASTER = 4, PCI_CMD_INTX_DISABLE = 1U << 10,
    PCI_CMD_WRITABLE_MASK = PCI_CMD_MEMORY | PCI_CMD_BUS_MASTER | PCI_CMD_INTX_DISABLE,
    PCI_STATUS_INT_STATUS = 8, PCI_STATUS_CAP_LIST = 16, PCI_CAP_VNDR = 9, PCI_CAP_MSIX = 0x11,
    PCI_MSIX_ENABLE = 1U << 15, PCI_MSIX_FUNC_MASK = 1U << 14, NUM_MSIX_VECTORS = 8,
    BAR0_SIZE = 0x10000, BAR1_SIZE = 0x8000, BAR0_STRIDE = 0x4000,
    BAR0_COMMON = 0, BAR0_NOTIFY = 0x4000, BAR0_ISR = 0x8000, BAR0_DEVICE = 0xc000, BAR1_PBA = 0x4000,
    VIRTIO_MSI_NO_VEC = 0xffff, VIRTIO_MAX_Q = 4, VIRTIO_Q_MAX_SZ = 512, VIRTIO_MAX_IOV = 128,
    VRING_F_NEXT = 1, VRING_F_WRITE = 2, VRING_F_INDIRECT = 4, VRING_AVAIL_NO_INT = 1,
    BLK_T_IN = 0, BLK_T_OUT = 1, BLK_T_FLUSH = 4, BLK_T_GET_ID = 8,
    BLK_S_OK = 0, BLK_S_IOERR = 1, BLK_S_UNSUPP = 2,
    VSOCK_STREAM = 1, VSOCK_OP_REQ = 1, VSOCK_OP_RESP = 2, VSOCK_OP_RST = 3,
    VSOCK_OP_SHUT = 4, VSOCK_OP_RW = 5, VSOCK_OP_CRED_UPD = 6, VSOCK_OP_CRED_REQ = 7,
    VSOCK_MAX_CONNS = 32, VSOCK_MAX_LISTENERS = 4, VSOCK_BUF_ALLOC = 65536, NET_S_LINK_UP = 1,
    /* VirtIO-input config & evdev codes */
    INPUT_CFG_UNSET = 0x00, INPUT_CFG_ID_NAME = 0x01, INPUT_CFG_ID_SERIAL = 0x02,
    INPUT_CFG_ID_DEVIDS = 0x03, INPUT_CFG_PROP_BITS = 0x10, INPUT_CFG_EV_BITS = 0x11,
    INPUT_CFG_ABS_INFO = 0x12, INPUT_PENDING_MAX = 64,
    EV_SYN = 0x00, EV_KEY = 0x01, EV_ABS = 0x03,
    SYN_REPORT = 0x00, ABS_X = 0x00, ABS_Y = 0x01, BTN_TOUCH = 0x14a,
    INPUT_PROP_DIRECT = 0x01,
    /* VirtIO-snd control & format codes */
    SND_R_JACK_INFO = 0x0001, SND_R_JACK_REMAP = 0x0002,
    SND_R_PCM_INFO = 0x0100, SND_R_PCM_SET_PARAMS = 0x0101,
    SND_R_PCM_PREPARE = 0x0102, SND_R_PCM_RELEASE = 0x0103,
    SND_R_PCM_START = 0x0104, SND_R_PCM_STOP = 0x0105,
    SND_R_CHMAP_INFO = 0x0200,
    SND_S_OK = 0x8000, SND_S_BAD_MSG = 0x8001, SND_S_NOT_SUPP = 0x8002, SND_S_IO_ERR = 0x8003,
    SND_D_OUTPUT = 0, SND_D_INPUT = 1,
    SND_PCM_FMT_S16 = 5, SND_PCM_FMT_S32 = 17, SND_PCM_FMT_FLOAT = 19,
    SND_PCM_RATE_44100 = 6, SND_PCM_RATE_48000 = 7,
    SND_CHMAP_FL = 3, SND_CHMAP_FR = 4,
    SND_AQ_BUFS = 16, SND_AQ_BUF_SZ = 65536,
};

#define VIRTIO_F_VERSION_1     (1ULL << 32)
#define VIRTIO_BLK_F_SEG_MAX   (1ULL << 2)
#define VIRTIO_BLK_F_RO        (1ULL << 5)
#define VIRTIO_BLK_F_BLK_SIZE  (1ULL << 6)
#define VIRTIO_BLK_F_FLUSH     (1ULL << 9)
#define VIRTIO_NET_F_MAC       (1ULL << 5)
#define VIRTIO_NET_F_MRG_RXBUF (1ULL << 15)
#define VIRTIO_NET_F_STATUS    (1ULL << 16)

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
struct virtio_net_hdr_v1 {
    uint8_t flags, gso_type;
    uint16_t hdr_len, gso_size, csum_start, csum_offset, num_buffers;
} __attribute__((packed));
struct virtio_input_absinfo { uint32_t min, max, fuzz, flat, res; } __attribute__((packed));
struct virtio_input_devids { uint16_t bustype, vendor, product, version; } __attribute__((packed));
struct virtio_input_config {
    uint8_t select, subsel, size, reserved[5];
    union {
        char string[128];
        uint8_t bitmap[128];
        struct virtio_input_absinfo abs;
        struct virtio_input_devids ids;
    } u;
} __attribute__((packed));
struct virtio_input_event { uint16_t type, code; uint32_t value; } __attribute__((packed));
struct virtio_snd_config { uint32_t jacks, streams, chmaps; } __attribute__((packed));
struct virtio_snd_hdr { uint32_t code; } __attribute__((packed));
struct virtio_snd_query_info {
    struct virtio_snd_hdr hdr; uint32_t start_id, count, size;
} __attribute__((packed));
struct virtio_snd_jack_info {
    uint32_t hda_fn_nid, features, hda_reg_defconf, hda_reg_caps;
    uint8_t connected, padding[7];
} __attribute__((packed));
struct virtio_snd_pcm_info {
    uint32_t hda_fn_nid, features;
    uint64_t formats, rates;
    uint8_t direction, channels_min, channels_max, padding[5];
} __attribute__((packed));
struct virtio_snd_chmap_info {
    uint32_t hda_fn_nid; uint8_t direction, channels, positions[18];
} __attribute__((packed));
struct virtio_snd_pcm_hdr { struct virtio_snd_hdr hdr; uint32_t stream_id; } __attribute__((packed));
struct virtio_snd_pcm_set_params {
    struct virtio_snd_pcm_hdr hdr;
    uint32_t buffer_bytes, period_bytes, features;
    uint8_t channels, format, rate, padding;
} __attribute__((packed));
struct virtio_snd_pcm_xfer { uint32_t stream_id; } __attribute__((packed));
struct virtio_snd_pcm_status { uint32_t status, latency_bytes; } __attribute__((packed));

enum { VQ_DESC = 0, VQ_DRIVER = 1, VQ_DEVICE = 2 };
typedef enum {
    DEV_KIND_NONE = 0, DEV_KIND_BLK, DEV_KIND_VSOCK, DEV_KIND_NET,
    DEV_KIND_RNG, DEV_KIND_INPUT, DEV_KIND_SND
} dev_kind_t;
typedef struct { uint16_t size, msix_vector, enable, last_avail_idx; uint64_t ring_addr[3]; } virtq_t;
typedef struct {
    bool active, is_loopback, connecting; int fd; uint64_t local_cid, peer_cid;
    uint32_t local_port, peer_port, rx_cnt, last_cred_rx, peer_buf_alloc, peer_fwd_cnt, shutdown_flags;
} vsock_conn_t;
typedef struct {
    bool active; uint32_t guest_port; int listen_fd; char *unix_sock_path;
} vsock_listener_t;
typedef struct snd_aq_ctx {
    AudioQueueRef aq;
    AudioQueueBufferRef bufs[SND_AQ_BUFS];
    _Atomic uint32_t free_mask;
    struct snd_aq_ctx *next;
} snd_aq_ctx_t;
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
        struct {
            int fd; bool read_only; uint64_t size_bytes; struct virtio_blk_config cfg;
            pthread_cond_t cond; pthread_t thread; bool thread_running, stop;
            _Atomic uint32_t kicked, sleeping;
        } blk;
        struct {
            struct virtio_vsock_config cfg;
            vsock_listener_t listeners[VSOCK_MAX_LISTENERS];
            vsock_conn_t conns[VSOCK_MAX_CONNS];
            int wakeup_pipe[2]; uint32_t next_host_port; pthread_t thread; bool thread_running, stop;
        } vsock;
        struct {
            struct virtio_net_config cfg; uint64_t tx_packets, rx_packets;
            int dgram_fd, wakeup_pipe[2]; pthread_t thread; bool thread_running, stop;
        } net;
        struct {
            bool is_touch;
            struct virtio_input_config cfg;
            struct virtio_input_event pending[INPUT_PENDING_MAX];
            uint32_t pending_head, pending_tail;
        } input;
        struct {
            struct virtio_snd_config cfg;
            uint32_t buffer_bytes, period_bytes;
            uint8_t channels, format, rate;
            snd_aq_ctx_t *aq_ctx;
        } snd;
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

static void dev_virtio_reset_locked(vphone_pci_dev_t *dev, snd_aq_ctx_t **dispose_aq) {
    dev->driver_features = 0; dev->device_feature_sel = dev->driver_feature_sel = 0;
    dev->msix_config_vec = VIRTIO_MSI_NO_VEC;
    dev->device_status = dev->isr_status = 0; dev->queue_sel = 0; dev->msix_pba = 0;
    for (uint32_t i = 0; i < VIRTIO_MAX_Q; i++) {
        dev->vqs[i] = (virtq_t){ .size = VIRTIO_Q_MAX_SZ, .msix_vector = VIRTIO_MSI_NO_VEC };
    }
    if (dev->kind == DEV_KIND_INPUT) {
        dev->u.input.pending_head = dev->u.input.pending_tail = 0U;
    } else if (dev->kind == DEV_KIND_SND && dev->u.snd.aq_ctx) {
        if (dispose_aq) {
            dev->u.snd.aq_ctx->next = *dispose_aq;
            *dispose_aq = dev->u.snd.aq_ctx;
        }
        dev->u.snd.aq_ctx = NULL;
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
    dev_virtio_reset_locked(dev, NULL);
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
    uint64_t r_total = 0, w_total = 0;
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
            if (out->nw >= VIRTIO_MAX_IOV || w_total + d.len > UINT32_MAX) return false;
            out->w[out->nw++] = (iov_seg_t){hptr, d.len}; w_total += d.len;
        } else {
            if (out->nr >= VIRTIO_MAX_IOV || r_total + d.len > UINT32_MAX) return false;
            out->r[out->nr++] = (iov_seg_t){hptr, d.len}; r_total += d.len;
        }
        if (!(d.flags & VRING_F_NEXT)) {
            out->r_bytes = (uint32_t)r_total;
            out->w_bytes = (uint32_t)w_total;
            *out_head = head;
            return true;
        }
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
    uint8_t *p = buf; uint32_t copied = 0; uint64_t pos = 0;
    for (uint32_t i = 0; i < nseg && copied < len; i++) {
        uint32_t slen = segs[i].len;
        if (pos + slen <= (uint64_t)off) { pos += slen; continue; }
        uint32_t s_off = ((uint64_t)off > pos) ? (uint32_t)((uint64_t)off - pos) : 0U, chunk = slen - s_off;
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

static void blk_exec_chain(int fd, bool read_only, uint64_t blk_size, const vq_chain_t *chain, uint8_t *out_status, uint32_t *out_used_len) {
    if (chain->r_bytes < sizeof(struct virtio_blk_req_hdr) || chain->w_bytes < 1U) {
        *out_status = BLK_S_IOERR;
        *out_used_len = chain->w_bytes >= 1U ? 1U : 0U;
        return;
    }
    struct virtio_blk_req_hdr hdr;
    iov_copy(chain->r, chain->nr, 0U, &hdr, (uint32_t)sizeof(hdr), false);
    uint8_t status = BLK_S_OK; uint32_t data_w = chain->w_bytes - 1U, used_len = 1U;
    if (hdr.type == BLK_T_IN) {
        if (hdr.sector > blk_size / 512ULL || (uint64_t)data_w > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            uint64_t base_off = hdr.sector * 512ULL;
            for (uint32_t i = 0, woff = 0; i < chain->nw && woff < data_w && status == BLK_S_OK; i++) {
                uint32_t chunk = chain->w[i].len;
                if (chunk > data_w - woff) chunk = data_w - woff;
                status = blk_io_exact(fd, chain->w[i].base, chunk, base_off + woff, false);
                woff += chunk;
            }
            used_len = data_w + 1U;
        }
    } else if (hdr.type == BLK_T_OUT) {
        uint64_t data_r = (uint64_t)chain->r_bytes - sizeof(hdr);
        if (read_only || hdr.sector > blk_size / 512ULL || data_r > blk_size - hdr.sector * 512ULL) {
            status = BLK_S_IOERR;
        } else {
            uint64_t base_off = hdr.sector * 512ULL;
            uint32_t skip = (uint32_t)sizeof(hdr), woff = 0;
            for (uint32_t i = 0; i < chain->nr && status == BLK_S_OK; i++) {
                uint32_t slen = chain->r[i].len;
                if (skip >= slen) { skip -= slen; continue; }
                uint32_t chunk = slen - skip;
                status = blk_io_exact(fd, chain->r[i].base + skip, chunk, base_off + woff, true);
                woff += chunk; skip = 0;
            }
        }
    } else if (hdr.type == BLK_T_FLUSH) {
        /* Cached disk mode (matching VZDiskImageCachingMode.cached): writes hit host page cache; fsync on shutdown. */
        status = BLK_S_OK;
    } else if (hdr.type == BLK_T_GET_ID) {
        char id[20] = "vphone-blk0"; uint32_t clen = data_w < sizeof(id) ? data_w : (uint32_t)sizeof(id);
        iov_copy(chain->w, chain->nw, 0U, id, clen, true); used_len = clen + 1U;
    } else status = BLK_S_UNSUPP;
    *out_status = status;
    *out_used_len = used_len;
}

#define BLK_BATCH_MAX 32U
typedef struct { uint16_t head; vq_chain_t chain; uint8_t status; uint32_t used_len; } blk_req_t;

static void *blk_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    blk_req_t batch[BLK_BATCH_MAX];
    while (1) {
        /* Brief adaptive spin before condvar sleep so queue-depth-1 APFS metadata bursts wake in <1 us. */
        bool got = false;
        for (uint32_t spin = 0; spin < 256U; spin++) {
            if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_acquire)) { got = true; break; }
            __asm__ volatile("yield" ::: "memory");
        }
        pthread_mutex_lock(&dev->lock);
        if (!got) {
            while (!atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) && !dev->u.blk.stop) {
                atomic_store_explicit(&dev->u.blk.sleeping, 1U, memory_order_seq_cst);
                if (atomic_load_explicit(&dev->u.blk.kicked, memory_order_seq_cst) || dev->u.blk.stop) {
                    atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
                    break;
                }
                pthread_cond_wait(&dev->u.blk.cond, &dev->lock);
                atomic_store_explicit(&dev->u.blk.sleeping, 0U, memory_order_seq_cst);
            }
        }
        if (dev->u.blk.stop) { pthread_mutex_unlock(&dev->lock); break; }
        while (!dev->u.blk.stop) {
            atomic_store_explicit(&dev->u.blk.kicked, 0U, memory_order_seq_cst);
            virtq_t *vq = &dev->vqs[0];
            uint32_t n = 0;
            while (n < BLK_BATCH_MAX && vq_pop(dev->bus, vq, &batch[n].head, &batch[n].chain)) n++;
            if (!n) break;
            int fd = dev->u.blk.fd; bool ro = dev->u.blk.read_only; uint64_t bsz = dev->u.blk.size_bytes;
            pthread_mutex_unlock(&dev->lock);

            for (uint32_t i = 0; i < n; i++)
                blk_exec_chain(fd, ro, bsz, &batch[i].chain, &batch[i].status, &batch[i].used_len);

            pending_irq_t irq = {0};
            pthread_mutex_lock(&dev->lock);
            if (!dev->u.blk.stop && dev->vqs[0].enable) {
                bool notify = false;
                for (uint32_t i = 0; i < n; i++) {
                    if (batch[i].chain.w_bytes >= 1U)
                        iov_copy(batch[i].chain.w, batch[i].chain.nw, batch[i].chain.w_bytes - 1U, &batch[i].status, 1U, true);
                    vq_push(dev->bus, &dev->vqs[0], batch[i].head, batch[i].used_len, &notify);
                }
                if (notify) dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            }
            pthread_mutex_unlock(&dev->lock);
            if (irq.fire) dispatch_irqs(dev->bus, &irq, 1U);
            pthread_mutex_lock(&dev->lock);
        }
        pthread_mutex_unlock(&dev->lock);
    }
    return NULL;
}

static void blk_wakeup_worker(vphone_pci_dev_t *dev) {
    atomic_store_explicit(&dev->u.blk.kicked, 1U, memory_order_seq_cst);
    if (atomic_load_explicit(&dev->u.blk.sleeping, memory_order_seq_cst)) {
        pthread_mutex_lock(&dev->lock);
        pthread_cond_signal(&dev->u.blk.cond);
        pthread_mutex_unlock(&dev->lock);
    }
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
        struct pollfd pfds[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        int conn_idx[VSOCK_MAX_CONNS + VSOCK_MAX_LISTENERS + 2];
        nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.vsock.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.wakeup_pipe[0], .events = POLLIN }; conn_idx[nfds++] = -1;
        if ((dev->device_status & 0x04U) && dev->vqs[0].enable && dev->vqs[1].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].listen_fd >= 0) {
                    pfds[nfds] = (struct pollfd){ .fd = dev->u.vsock.listeners[li].listen_fd, .events = POLLIN };
                    conn_idx[nfds++] = -2 - li;
                }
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
            if (conn_idx[p] <= -2) {
                int li = -(conn_idx[p] + 2);
                if (li < 0 || li >= VSOCK_MAX_LISTENERS) continue;
                vsock_listener_t *ls = &dev->u.vsock.listeners[li];
                if (!ls->active || ls->listen_fd < 0) continue;
                int cfd = accept(ls->listen_fd, NULL, NULL);
                if (cfd >= 0) {
                    uint32_t gport = ls->guest_port;
                    int fl = fcntl(cfd, F_GETFL, 0); if (fl >= 0) fcntl(cfd, F_SETFL, fl | O_NONBLOCK);
                    for (int wait_ms = 0; wait_ms < 50 && !dev->u.vsock.stop && !vq_has_avail(dev->bus, &dev->vqs[0]); wait_ms += 2) {
                        pthread_mutex_unlock(&dev->lock);
                        usleep(2000);
                        pthread_mutex_lock(&dev->lock);
                    }
                    vsock_conn_t *nc = NULL;
                    if (!dev->u.vsock.stop && dev->vqs[0].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
                        for (int i = 0; i < VSOCK_MAX_CONNS; i++) if (!dev->u.vsock.conns[i].active) { nc = &dev->u.vsock.conns[i]; break; }
                    }
                    if (nc) {
                        uint32_t hport = 40000U + (dev->u.vsock.next_host_port++ & 0x3fffU);
                        *nc = (vsock_conn_t){ .active = true, .connecting = true, .fd = cfd,
                                              .local_cid = dev->u.vsock.cfg.guest_cid, .peer_cid = 2ULL,
                                              .local_port = gport, .peer_port = hport };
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
            if (c && hdr.dst_cid == hdr.src_cid) {
                *c = (vsock_conn_t){ .active = true, .fd = -1, .is_loopback = true,
                                     .local_cid = hdr.src_cid, .peer_cid = hdr.dst_cid,
                                     .local_port = hdr.src_port, .peer_port = hdr.dst_port,
                                     .peer_buf_alloc = hdr.buf_alloc, .peer_fwd_cnt = hdr.fwd_cnt };
                ok = true;
            }
            vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                    ok ? VSOCK_OP_RESP : VSOCK_OP_RST, 0U, 0U, NULL, 0U, irqs, nirq);
        } else if (hdr.op == VSOCK_OP_RESP && c) {
            c->connecting = false; c->peer_buf_alloc = hdr.buf_alloc; c->peer_fwd_cnt = hdr.fwd_cnt;
            vsock_wakeup_worker(dev);
        } else if (hdr.op == VSOCK_OP_RW && c && plen > 0) {
            if (plen > (1U << 20)) plen = (1U << 20);
            uint8_t sbuf[4096], *tmp = (plen <= sizeof(sbuf)) ? sbuf : malloc(plen);
            if (tmp) {
                iov_copy(chain.r, chain.nr, (uint32_t)sizeof(hdr), tmp, plen, false);
                c->rx_cnt += plen;
                uint32_t cur_rx = c->rx_cnt;
                bool send_cred = false;
                if (!c->is_loopback && cur_rx - c->last_cred_rx >= 16384U) {
                    c->last_cred_rx = cur_rx;
                    send_cred = true;
                }
                if (c->is_loopback) {
                    vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                            VSOCK_OP_RW, 0U, cur_rx, tmp, plen, irqs, nirq);
                } else if (c->fd >= 0) {
                    int wfd = dup(c->fd);
                    if (wfd >= 0) {
                        pthread_mutex_unlock(&dev->lock);
                        for (uint32_t off = 0; off < plen;) {
                            ssize_t w = write(wfd, tmp + off, plen - off);
                            if (w < 0 && errno == EINTR) continue;
                            if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                                struct pollfd wp = { .fd = wfd, .events = POLLOUT };
                                if (poll(&wp, 1, 50) > 0) continue;
                                break;
                            }
                            if (w < 0) break;
                            off += (uint32_t)w;
                        }
                        close(wfd);
                        pthread_mutex_lock(&dev->lock);
                    }
                    if (send_cred && !dev->u.vsock.stop && dev->vqs[0].enable) {
                        vsock_send_reply_locked(dev, hdr.dst_cid, hdr.src_cid, hdr.dst_port, hdr.src_port,
                                                VSOCK_OP_CRED_UPD, 0U, cur_rx, NULL, 0U, irqs, nirq);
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
        if (txq->enable) vq_push(dev->bus, txq, head, 0U, &notify_tx);
    }
    if (notify_tx && *nirq < VSOCK_MAX_CONNS) {
        pending_irq_t irq = {0}; dev_prepare_irq_locked(dev, txq->msix_vector, 1U, &irq);
        if (irq.fire) irqs[(*nirq)++] = irq;
    }
}

/* ---- VirtIO-net Backend ---- */
static void net_wakeup_worker(vphone_pci_dev_t *dev) {
    if (dev->u.net.wakeup_pipe[1] >= 0) {
        uint8_t b = 1; ssize_t ignored = write(dev->u.net.wakeup_pipe[1], &b, 1); (void)ignored;
    }
}

static void *net_worker_main(void *arg) {
    vphone_pci_dev_t *dev = arg;
    uint8_t *rxbuf = malloc(65536U);
    if (!rxbuf) return NULL;
    while (1) {
        struct pollfd pfds[2];
        nfds_t nfds = 0;
        pthread_mutex_lock(&dev->lock);
        if (dev->u.net.stop) { pthread_mutex_unlock(&dev->lock); break; }
        pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.wakeup_pipe[0], .events = POLLIN };
        if (dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
            dev->vqs[0].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
            pfds[nfds++] = (struct pollfd){ .fd = dev->u.net.dgram_fd, .events = POLLIN };
        }
        pthread_mutex_unlock(&dev->lock);
        if (poll(pfds, nfds, 100) <= 0) continue;
        if (pfds[0].revents & POLLIN) {
            uint8_t drain[32];
            while (read(dev->u.net.wakeup_pipe[0], drain, sizeof(drain)) > 0) {}
        }
        if (nfds > 1 && (pfds[1].revents & POLLIN)) {
            pending_irq_t irq = {0};
            bool notify = false;
            pthread_mutex_lock(&dev->lock);
            while (!dev->u.net.stop && dev->u.net.dgram_fd >= 0 && (dev->device_status & 0x04U) &&
                   dev->vqs[0].enable && vq_has_avail(dev->bus, &dev->vqs[0])) {
                ssize_t n = recv(dev->u.net.dgram_fd, rxbuf, 65536U, MSG_DONTWAIT);
                if (n <= 0) break;
                uint32_t flen = (uint32_t)n;
                bool mrg = (dev->driver_features & VIRTIO_NET_F_MRG_RXBUF) != 0ULL;
                uint16_t head = 0; vq_chain_t chain;
                if (!vq_pop(dev->bus, &dev->vqs[0], &head, &chain)) break;
                struct virtio_net_hdr_v1 hdr;
                memset(&hdr, 0, sizeof(hdr));
                uint32_t hlen = (uint32_t)sizeof(hdr);
                if (chain.w_bytes >= hlen + flen) {
                    if (mrg) hdr.num_buffers = 1U;
                    iov_copy(chain.w, chain.nw, 0U, &hdr, hlen, true);
                    iov_copy(chain.w, chain.nw, hlen, rxbuf, flen, true);
                    vq_push(dev->bus, &dev->vqs[0], head, hlen + flen, &notify);
                    dev->u.net.rx_packets++;
                } else if (mrg && chain.w_bytes >= hlen) {
                    uint16_t heads[32]; vq_chain_t chains[32];
                    uint32_t nbuf = 0, cap = 0;
                    heads[nbuf] = head; chains[nbuf] = chain; cap += chain.w_bytes; nbuf++;
                    while (cap < hlen + flen && nbuf < 32U &&
                           vq_pop(dev->bus, &dev->vqs[0], &heads[nbuf], &chains[nbuf])) {
                        cap += chains[nbuf].w_bytes;
                        nbuf++;
                    }
                    if (cap >= hlen + flen) {
                        hdr.num_buffers = (uint16_t)nbuf;
                        iov_copy(chains[0].w, chains[0].nw, 0U, &hdr, hlen, true);
                        uint32_t foff = 0;
                        for (uint32_t b = 0; b < nbuf; b++) {
                            uint32_t boff = (b == 0U) ? hlen : 0U;
                            uint32_t space = chains[b].w_bytes - boff;
                            uint32_t chunk = (flen - foff < space) ? (flen - foff) : space;
                            if (chunk > 0U) {
                                iov_copy(chains[b].w, chains[b].nw, boff, rxbuf + foff, chunk, true);
                                foff += chunk;
                            }
                            vq_push(dev->bus, &dev->vqs[0], heads[b], boff + chunk, &notify);
                        }
                        dev->u.net.rx_packets++;
                    } else {
                        for (uint32_t b = 0; b < nbuf; b++) vq_push(dev->bus, &dev->vqs[0], heads[b], 0U, &notify);
                    }
                } else {
                    vq_push(dev->bus, &dev->vqs[0], head, 0U, &notify);
                }
            }
            if (notify) dev_prepare_irq_locked(dev, dev->vqs[0].msix_vector, 1U, &irq);
            pthread_mutex_unlock(&dev->lock);
            dispatch_irqs(dev->bus, &irq, 1U);
        }
    }
    free(rxbuf);
    return NULL;
}

static void net_handle_tx_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    uint8_t sbuf[4096];
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        dev->u.net.tx_packets++;
        if (dev->u.net.dgram_fd >= 0 && chain.r_bytes > sizeof(struct virtio_net_hdr_v1)) {
            uint32_t flen = chain.r_bytes - (uint32_t)sizeof(struct virtio_net_hdr_v1);
            if (flen <= 65536U) {
                uint8_t *frame = (flen <= sizeof(sbuf)) ? sbuf : malloc(flen);
                if (frame) {
                    iov_copy(chain.r, chain.nr, (uint32_t)sizeof(struct virtio_net_hdr_v1), frame, flen, false);
                    ssize_t ignored = send(dev->u.net.dgram_fd, frame, flen, MSG_DONTWAIT);
                    (void)ignored;
                    if (frame != sbuf) free(frame);
                }
            }
        }
        vq_push(dev->bus, txq, head, 0U, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

/* ---- VirtIO-rng Backend ---- */
static void rng_handle_queue_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *vq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, vq, &head, &chain)) {
        for (uint32_t i = 0; i < chain.nw; i++) {
            if (chain.w[i].base && chain.w[i].len > 0U) arc4random_buf(chain.w[i].base, chain.w[i].len);
        }
        vq_push(dev->bus, vq, head, chain.w_bytes, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, vq->msix_vector, 1U, irq);
}

/* ---- VirtIO-input Backend (Touch & Keyboard) ---- */
static void input_refresh_cfg_locked(vphone_pci_dev_t *dev) {
    struct virtio_input_config *c = &dev->u.input.cfg;
    bool touch = dev->u.input.is_touch;
    c->size = 0U;
    memset(&c->u, 0, sizeof(c->u));
    switch (c->select) {
    case INPUT_CFG_ID_NAME: {
        const char *name = touch ? "vphone VirtIO Touch" : "vphone VirtIO Keyboard";
        size_t len = strlen(name);
        memcpy(c->u.string, name, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_SERIAL: {
        const char *ser = touch ? "vphone-touch-0" : "vphone-kbd-0";
        size_t len = strlen(ser);
        memcpy(c->u.string, ser, len);
        c->size = (uint8_t)len;
        break;
    }
    case INPUT_CFG_ID_DEVIDS:
        c->u.ids = (struct virtio_input_devids){ .bustype = 0x06U, .vendor = VIRTIO_PCI_VENDOR,
                                                 .product = touch ? 0x0002U : 0x0001U, .version = 0x0001U };
        c->size = (uint8_t)sizeof(c->u.ids);
        break;
    case INPUT_CFG_PROP_BITS:
        if (touch) {
            c->u.bitmap[0] = (uint8_t)(1U << INPUT_PROP_DIRECT);
            c->size = 1U;
        }
        break;
    case INPUT_CFG_EV_BITS:
        if (c->subsel == EV_SYN) {
            c->u.bitmap[0] = (uint8_t)(1U << SYN_REPORT);
            c->size = 1U;
        } else if (c->subsel == EV_KEY) {
            if (touch) {
                c->u.bitmap[BTN_TOUCH / 8U] = (uint8_t)(1U << (BTN_TOUCH % 8U));
                c->size = (uint8_t)((BTN_TOUCH / 8U) + 1U);
            } else {
                c->u.bitmap[0] = 0xfeU;
                memset(c->u.bitmap + 1, 0xff, 30);
                c->u.bitmap[31] = 0x01U;
                c->size = 32U;
            }
        } else if (c->subsel == EV_ABS && touch) {
            c->u.bitmap[0] = (uint8_t)((1U << ABS_X) | (1U << ABS_Y));
            c->size = 1U;
        }
        break;
    case INPUT_CFG_ABS_INFO:
        if (touch && (c->subsel == ABS_X || c->subsel == ABS_Y)) {
            c->u.abs = (struct virtio_input_absinfo){ .min = 0U, .max = 32767U };
            c->size = (uint8_t)sizeof(c->u.abs);
        }
        break;
    default:
        break;
    }
}

static void input_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t coff, uint32_t sz, uint64_t val) {
    bool changed = false;
    for (uint32_t i = 0; i < sz; i++) {
        uint8_t b = (uint8_t)(val >> (i * 8U));
        if (coff + i == 0U) { dev->u.input.cfg.select = b; changed = true; }
        else if (coff + i == 1U) { dev->u.input.cfg.subsel = b; changed = true; }
    }
    if (changed) input_refresh_cfg_locked(dev);
}

static void input_drain_events_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    if (!(dev->device_status & 0x04U) || !dev->vqs[0].enable) return;
    virtq_t *evq = &dev->vqs[0];
    bool notify = false;
    while (dev->u.input.pending_head != dev->u.input.pending_tail) {
        uint16_t head = 0; vq_chain_t chain;
        if (!vq_pop(dev->bus, evq, &head, &chain)) break;
        struct virtio_input_event ev = dev->u.input.pending[dev->u.input.pending_head % INPUT_PENDING_MAX];
        dev->u.input.pending_head++;
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(ev)) {
            iov_copy(chain.w, chain.nw, 0U, &ev, (uint32_t)sizeof(ev), true);
            wlen = (uint32_t)sizeof(ev);
        }
        vq_push(dev->bus, evq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, evq->msix_vector, 1U, irq);
}

static void input_handle_statusq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *stq = &dev->vqs[1]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, stq, &head, &chain)) vq_push(dev->bus, stq, head, 0U, &notify);
    if (notify) dev_prepare_irq_locked(dev, stq->msix_vector, 1U, irq);
}

static void input_push_events(vphone_pci_bus_t *bus, uint8_t slot,
                              const struct virtio_input_event *evs, uint32_t n) {
    if (!bus || slot >= MAX_PCI_SLOTS || !evs || n == 0U) return;
    vphone_pci_dev_t *dev = &bus->slots[slot];
    if (!dev->attached || dev->kind != DEV_KIND_INPUT) return;
    pending_irq_t irq = {0};
    pthread_mutex_lock(&dev->lock);
    for (uint32_t i = 0; i < n; i++) {
        if ((dev->u.input.pending_tail - dev->u.input.pending_head) >= INPUT_PENDING_MAX) {
            dev->u.input.pending_head++;
        }
        dev->u.input.pending[dev->u.input.pending_tail % INPUT_PENDING_MAX] = evs[i];
        dev->u.input.pending_tail++;
    }
    input_drain_events_locked(dev, &irq);
    pthread_mutex_unlock(&dev->lock);
    dispatch_irqs(bus, &irq, 1U);
}

/* ---- VirtIO-snd Backend (AudioToolbox AudioQueue) ---- */
static const double k_snd_rates[14] = {
    5512.0, 8000.0, 11025.0, 16000.0, 22050.0, 32000.0, 44100.0,
    48000.0, 64000.0, 88200.0, 96000.0, 176400.0, 192000.0, 384000.0,
};

static void snd_aq_callback(void *user_data, AudioQueueRef aq, AudioQueueBufferRef buf) {
    (void)aq;
    snd_aq_ctx_t *ctx = user_data;
    uintptr_t idx = (uintptr_t)buf->mUserData;
    if (ctx && idx < SND_AQ_BUFS) {
        atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
    }
}

static void snd_aq_dispose_list(snd_aq_ctx_t *list) {
    while (list) {
        snd_aq_ctx_t *next = list->next;
        if (list->aq) {
            AudioQueueStop(list->aq, true);
            AudioQueueDispose(list->aq, true);
        }
        free(list);
        list = next;
    }
}

static snd_aq_ctx_t *snd_aq_open(uint8_t format, uint8_t rate_idx, uint8_t channels) {
    double srate = (rate_idx < 14U) ? k_snd_rates[rate_idx] : 48000.0;
    uint32_t ch = (channels >= 1U && channels <= 2U) ? channels : 2U;
    uint32_t bits = 16U;
    bool is_float = false;
    if (format == SND_PCM_FMT_FLOAT) { bits = 32U; is_float = true; }
    else if (format == SND_PCM_FMT_S32) { bits = 32U; }

    AudioStreamBasicDescription desc;
    memset(&desc, 0, sizeof(desc));
    desc.mSampleRate       = srate;
    desc.mFormatID         = kAudioFormatLinearPCM;
    desc.mFormatFlags      = is_float
        ? (kLinearPCMFormatFlagIsFloat | kLinearPCMFormatFlagIsPacked)
        : (kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked);
    desc.mBitsPerChannel   = bits;
    desc.mChannelsPerFrame = ch;
    desc.mFramesPerPacket  = 1U;
    desc.mBytesPerFrame    = (bits / 8U) * ch;
    desc.mBytesPerPacket   = desc.mBytesPerFrame;

    snd_aq_ctx_t *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    if (AudioQueueNewOutput(&desc, snd_aq_callback, ctx, NULL, NULL, 0U, &ctx->aq) != noErr || !ctx->aq) {
        free(ctx);
        return NULL;
    }
    for (uint32_t i = 0; i < SND_AQ_BUFS; i++) {
        if (AudioQueueAllocateBuffer(ctx->aq, SND_AQ_BUF_SZ, &ctx->bufs[i]) != noErr) {
            AudioQueueDispose(ctx->aq, true);
            free(ctx);
            return NULL;
        }
        ctx->bufs[i]->mUserData = (void *)(uintptr_t)i;
    }
    atomic_store_explicit(&ctx->free_mask, (1U << SND_AQ_BUFS) - 1U, memory_order_relaxed);
    if (AudioQueueStart(ctx->aq, NULL) != noErr) {
        AudioQueueDispose(ctx->aq, true);
        free(ctx);
        return NULL;
    }
    return ctx;
}

static void snd_aq_enqueue_chain(snd_aq_ctx_t *ctx, const vq_chain_t *chain, uint32_t start_off, uint32_t pcm_len) {
    if (!ctx || !ctx->aq || pcm_len == 0U) return;
    uint32_t off = 0U;
    while (off < pcm_len) {
        uint32_t mask = atomic_load_explicit(&ctx->free_mask, memory_order_acquire);
        uint32_t idx = 0U;
        bool got = false;
        while (mask != 0U) {
            idx = (uint32_t)__builtin_ctz(mask);
            uint32_t desired = mask & ~(1U << idx);
            if (atomic_compare_exchange_weak_explicit(&ctx->free_mask, &mask, desired,
                                                      memory_order_acq_rel, memory_order_acquire)) {
                got = true;
                break;
            }
        }
        if (!got) break; /* Drop overflow audio gracefully without blocking vCPU */
        uint32_t chunk = (pcm_len - off < SND_AQ_BUF_SZ) ? (pcm_len - off) : SND_AQ_BUF_SZ;
        AudioQueueBufferRef buf = ctx->bufs[idx];
        iov_copy(chain->r, chain->nr, start_off + off, buf->mAudioData, chunk, false);
        buf->mAudioDataByteSize = chunk;
        if (AudioQueueEnqueueBuffer(ctx->aq, buf, 0U, NULL) != noErr) {
            atomic_fetch_or_explicit(&ctx->free_mask, (uint32_t)(1U << idx), memory_order_release);
            break;
        }
        off += chunk;
    }
}

static void snd_handle_controlq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq, snd_aq_ctx_t **dispose_aq) {
    virtq_t *cq = &dev->vqs[0]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, cq, &head, &chain)) {
        uint32_t wlen = 0U;
        struct virtio_snd_hdr resp = { .code = SND_S_BAD_MSG };
        if (chain.r_bytes >= sizeof(struct virtio_snd_hdr) && chain.w_bytes >= sizeof(resp)) {
            struct virtio_snd_hdr req;
            iov_copy(chain.r, chain.nr, 0U, &req, (uint32_t)sizeof(req), false);
            wlen = (uint32_t)sizeof(resp);
            switch (req.code) {
            case SND_R_JACK_INFO:
            case SND_R_PCM_INFO:
            case SND_R_CHMAP_INFO: {
                if (chain.r_bytes < sizeof(struct virtio_snd_query_info)) break;
                struct virtio_snd_query_info q;
                iov_copy(chain.r, chain.nr, 0U, &q, (uint32_t)sizeof(q), false);
                uint32_t elem_sz = (req.code == SND_R_PCM_INFO) ? (uint32_t)sizeof(struct virtio_snd_pcm_info)
                                 : (req.code == SND_R_JACK_INFO) ? (uint32_t)sizeof(struct virtio_snd_jack_info)
                                 : (uint32_t)sizeof(struct virtio_snd_chmap_info);
                if (q.start_id != 0U || q.count != 1U || q.size < elem_sz ||
                    chain.w_bytes < sizeof(resp) + q.size) break;
                resp.code = SND_S_OK;
                iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
                if (req.code == SND_R_JACK_INFO) {
                    struct virtio_snd_jack_info ji;
                    memset(&ji, 0, sizeof(ji));
                    ji.connected = 1U;
                    iov_copy(chain.w, chain.nw, (uint32_t)sizeof(resp), &ji, (uint32_t)sizeof(ji), true);
                } else if (req.code == SND_R_PCM_INFO) {
                    struct virtio_snd_pcm_info pi;
                    memset(&pi, 0, sizeof(pi));
                    pi.formats      = (1ULL << SND_PCM_FMT_S16);
                    pi.rates        = (1ULL << SND_PCM_RATE_48000);
                    pi.direction    = SND_D_OUTPUT;
                    pi.channels_min = 2U;
                    pi.channels_max = 2U;
                    iov_copy(chain.w, chain.nw, (uint32_t)sizeof(resp), &pi, (uint32_t)sizeof(pi), true);
                } else {
                    struct virtio_snd_chmap_info ci;
                    memset(&ci, 0, sizeof(ci));
                    ci.direction    = SND_D_OUTPUT;
                    ci.channels     = 2U;
                    ci.positions[0] = SND_CHMAP_FL;
                    ci.positions[1] = SND_CHMAP_FR;
                    iov_copy(chain.w, chain.nw, (uint32_t)sizeof(resp), &ci, (uint32_t)sizeof(ci), true);
                }
                wlen = (uint32_t)sizeof(resp) + q.size;
                goto push_done;
            }
            case SND_R_PCM_SET_PARAMS: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_set_params)) break;
                struct virtio_snd_pcm_set_params p;
                iov_copy(chain.r, chain.nr, 0U, &p, (uint32_t)sizeof(p), false);
                if (p.hdr.stream_id != 0U) break;
                dev->u.snd.buffer_bytes = p.buffer_bytes;
                dev->u.snd.period_bytes = p.period_bytes;
                dev->u.snd.channels     = p.channels ? p.channels : 2U;
                dev->u.snd.format       = p.format;
                dev->u.snd.rate         = p.rate;
                resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_PREPARE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) resp.code = SND_S_OK;
                break;
            }
            case SND_R_PCM_START: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    if (!dev->u.snd.aq_ctx) {
                        dev->u.snd.aq_ctx = snd_aq_open(dev->u.snd.format, dev->u.snd.rate, dev->u.snd.channels);
                    }
                    resp.code = SND_S_OK;
                }
                break;
            }
            case SND_R_PCM_STOP:
            case SND_R_PCM_RELEASE: {
                if (chain.r_bytes < sizeof(struct virtio_snd_pcm_hdr)) break;
                struct virtio_snd_pcm_hdr ph;
                iov_copy(chain.r, chain.nr, 0U, &ph, (uint32_t)sizeof(ph), false);
                if (ph.stream_id == 0U) {
                    if (dev->u.snd.aq_ctx) {
                        dev->u.snd.aq_ctx->next = *dispose_aq;
                        *dispose_aq = dev->u.snd.aq_ctx;
                        dev->u.snd.aq_ctx = NULL;
                    }
                    resp.code = SND_S_OK;
                }
                break;
            }
            default:
                resp.code = SND_S_NOT_SUPP;
                break;
            }
            iov_copy(chain.w, chain.nw, 0U, &resp, (uint32_t)sizeof(resp), true);
        }
push_done:
        vq_push(dev->bus, cq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, cq->msix_vector, 1U, irq);
}

static void snd_handle_txq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *txq = &dev->vqs[2]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, txq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_BAD_MSG, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.r_bytes >= sizeof(struct virtio_snd_pcm_xfer) && chain.w_bytes >= sizeof(st)) {
            struct virtio_snd_pcm_xfer xfer;
            iov_copy(chain.r, chain.nr, 0U, &xfer, (uint32_t)sizeof(xfer), false);
            if (xfer.stream_id == 0U) {
                uint32_t pcm_len = chain.r_bytes - (uint32_t)sizeof(xfer);
                if (pcm_len > 0U && dev->u.snd.aq_ctx) {
                    snd_aq_enqueue_chain(dev->u.snd.aq_ctx, &chain, (uint32_t)sizeof(xfer), pcm_len);
                }
                st.status = SND_S_OK;
            }
            iov_copy(chain.w, chain.nw, 0U, &st, (uint32_t)sizeof(st), true);
            wlen = (uint32_t)sizeof(st);
        }
        vq_push(dev->bus, txq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, txq->msix_vector, 1U, irq);
}

static void snd_handle_rxq_locked(vphone_pci_dev_t *dev, pending_irq_t *irq) {
    virtq_t *rxq = &dev->vqs[3]; uint16_t head = 0; vq_chain_t chain; bool notify = false;
    while (vq_pop(dev->bus, rxq, &head, &chain)) {
        struct virtio_snd_pcm_status st = { .status = SND_S_NOT_SUPP, .latency_bytes = 0U };
        uint32_t wlen = 0U;
        if (chain.w_bytes >= sizeof(st)) {
            iov_copy(chain.w, chain.nw, chain.w_bytes - (uint32_t)sizeof(st), &st, (uint32_t)sizeof(st), true);
            wlen = (uint32_t)sizeof(st);
        }
        vq_push(dev->bus, rxq, head, wlen, &notify);
    }
    if (notify) dev_prepare_irq_locked(dev, rxq->msix_vector, 1U, irq);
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

static void common_cfg_write_locked(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val,
                                    snd_aq_ctx_t **dispose_aq) {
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
        else if (a == 0x14U) {
            uint8_t v8 = (uint8_t)(val >> (cur * 8U));
            if (!v8) dev_virtio_reset_locked(dev, dispose_aq);
            else {
                dev->device_status = v8;
                if (v8 & 0x04U) {
                    if (dev->kind == DEV_KIND_VSOCK) vsock_wakeup_worker(dev);
                    else if (dev->kind == DEV_KIND_NET) net_wakeup_worker(dev);
                }
            }
            cur++;
        }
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
    if (dev->kind == DEV_KIND_BLK && off >= BAR0_NOTIFY && off < BAR0_NOTIFY + 4U) {
        blk_wakeup_worker(dev);
        return;
    }
    pending_irq_t irqs[VSOCK_MAX_CONNS]; uint32_t nirq = 0;
    snd_aq_ctx_t *dispose_aq = NULL;
    pthread_mutex_lock(&dev->lock);
    if (off < BAR0_NOTIFY) {
        common_cfg_write_locked(dev, off, sz, val, &dispose_aq);
    } else if (off >= BAR0_NOTIFY && off < BAR0_ISR) {
        uint16_t qid = (uint16_t)((off - BAR0_NOTIFY) / 4U);
        if (qid < dev->num_queues) {
            pending_irq_t irq = {0};
            if (dev->kind == DEV_KIND_VSOCK && qid == 0U) vsock_wakeup_worker(dev);
            else if (dev->kind == DEV_KIND_VSOCK && qid == 1U) vsock_handle_tx_locked(dev, irqs, &nirq);
            else if (dev->kind == DEV_KIND_NET && qid == 0U) net_wakeup_worker(dev);
            else if (dev->kind == DEV_KIND_NET && qid == 1U) net_handle_tx_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_RNG && qid == 0U) rng_handle_queue_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_INPUT && qid == 0U) input_drain_events_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_INPUT && qid == 1U) input_handle_statusq_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_SND && qid == 0U) snd_handle_controlq_locked(dev, &irq, &dispose_aq);
            else if (dev->kind == DEV_KIND_SND && qid == 2U) snd_handle_txq_locked(dev, &irq);
            else if (dev->kind == DEV_KIND_SND && qid == 3U) snd_handle_rxq_locked(dev, &irq);
            if (irq.fire && nirq < VSOCK_MAX_CONNS) irqs[nirq++] = irq;
        }
    } else if (off >= BAR0_DEVICE && off < BAR0_SIZE) {
        if (dev->kind == DEV_KIND_INPUT) input_cfg_write_locked(dev, off - BAR0_DEVICE, sz, val);
    }
    pthread_mutex_unlock(&dev->lock);
    if (dispose_aq) snd_aq_dispose_list(dispose_aq);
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
            for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
                if (dev->u.vsock.listeners[li].listen_fd >= 0) close(dev->u.vsock.listeners[li].listen_fd);
                if (dev->u.vsock.listeners[li].unix_sock_path) {
                    unlink(dev->u.vsock.listeners[li].unix_sock_path);
                    free(dev->u.vsock.listeners[li].unix_sock_path);
                }
            }
            if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
            if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_NET) {
            pthread_mutex_lock(&dev->lock);
            dev->u.net.stop = true; net_wakeup_worker(dev);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.net.thread_running) pthread_join(dev->u.net.thread, NULL);
            if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
            if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
            if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
        } else if (dev->kind == DEV_KIND_SND) {
            snd_aq_ctx_t *aq = dev->u.snd.aq_ctx;
            dev->u.snd.aq_ctx = NULL;
            if (aq) snd_aq_dispose_list(aq);
        } else if (dev->kind == DEV_KIND_BLK) {
            pthread_mutex_lock(&dev->lock);
            dev->u.blk.stop = true;
            pthread_cond_signal(&dev->u.blk.cond);
            pthread_mutex_unlock(&dev->lock);
            if (dev->u.blk.thread_running) pthread_join(dev->u.blk.thread, NULL);
            pthread_cond_destroy(&dev->u.blk.cond);
            if (dev->u.blk.fd >= 0) {
                if (!dev->u.blk.read_only) fsync(dev->u.blk.fd);
                close(dev->u.blk.fd);
            }
        }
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
    dev->u.blk.cfg.capacity = bytes / 512ULL; dev->u.blk.size_bytes = dev->u.blk.cfg.capacity * 512ULL;
    dev->u.blk.cfg.seg_max = VIRTIO_MAX_IOV - 2U;
    dev->u.blk.cfg.blk_size = 512U; dev->u.blk.cfg.writeback = 1U;
    dev->dev_cfg = &dev->u.blk.cfg; dev->dev_cfg_len = sizeof(dev->u.blk.cfg);
    pthread_cond_init(&dev->u.blk.cond, NULL);
    if (pthread_create(&dev->u.blk.thread, NULL, blk_worker_main, dev) != 0) {
        pthread_cond_destroy(&dev->u.blk.cond);
        close(fd);
        dev->attached = false; pthread_mutex_destroy(&dev->lock);
        return -1;
    }
    dev->u.blk.thread_running = true;
    return 0;
}

static int vsock_bind_unix(const char *unix_sock) {
    int lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return -1;
    struct sockaddr_un sa = { .sun_family = AF_UNIX };
    snprintf(sa.sun_path, sizeof(sa.sun_path), "%s", unix_sock);
    unlink(unix_sock);
    if (bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) == 0 && listen(lfd, 8) == 0) {
        int fl = fcntl(lfd, F_GETFL, 0);
        if (fl >= 0) fcntl(lfd, F_SETFL, fl | O_NONBLOCK);
        return lfd;
    }
    close(lfd);
    return -1;
}

int vphone_pci_attach_vsock(vphone_pci_bus_t *bus, uint64_t guest_cid, const char *unix_sock) {
    if (!bus || guest_cid < 3ULL) return -1;
    dev_init_common(bus, 2U, DEV_KIND_VSOCK, VIRTIO_DEV_VSOCK, VIRTIO_SUB_VSOCK, VIRTIO_CLASS_VSOCK,
                    0x50020000U, 0x50030000U, VPHONE_GICM_SPI_BASE + 1U, 3U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[2];
    dev->u.vsock.cfg.guest_cid = guest_cid;
    dev->dev_cfg = &dev->u.vsock.cfg; dev->dev_cfg_len = sizeof(dev->u.vsock.cfg);
    dev->u.vsock.wakeup_pipe[0] = dev->u.vsock.wakeup_pipe[1] = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) dev->u.vsock.listeners[li].listen_fd = -1;
    if (unix_sock) {
        char *dup_path = strdup(unix_sock);
        if (!dup_path) goto fail;
        int lfd = vsock_bind_unix(unix_sock);
        if (lfd < 0) {
            fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s: %s\n", unix_sock, strerror(errno));
            free(dup_path);
            goto fail;
        }
        dev->u.vsock.listeners[0].active = true;
        dev->u.vsock.listeners[0].guest_port = 1339U;
        dev->u.vsock.listeners[0].unix_sock_path = dup_path;
        dev->u.vsock.listeners[0].listen_fd = lfd;
    }
    if (pipe(dev->u.vsock.wakeup_pipe) < 0) goto fail;
    for (int i = 0; i < 2; i++) {
        int fl = fcntl(dev->u.vsock.wakeup_pipe[i], F_GETFL, 0);
        if (fl >= 0) fcntl(dev->u.vsock.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
    }
    if (pthread_create(&dev->u.vsock.thread, NULL, vsock_worker_main, dev) != 0) goto fail;
    dev->u.vsock.thread_running = true;
    return 0;
fail:
    if (dev->u.vsock.listeners[0].listen_fd >= 0) close(dev->u.vsock.listeners[0].listen_fd);
    if (dev->u.vsock.listeners[0].unix_sock_path) {
        unlink(dev->u.vsock.listeners[0].unix_sock_path);
        free(dev->u.vsock.listeners[0].unix_sock_path);
        dev->u.vsock.listeners[0].unix_sock_path = NULL;
    }
    if (dev->u.vsock.wakeup_pipe[0] >= 0) close(dev->u.vsock.wakeup_pipe[0]);
    if (dev->u.vsock.wakeup_pipe[1] >= 0) close(dev->u.vsock.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock) {
    if (!bus || guest_port == 0U || !unix_sock) return -1;
    vphone_pci_dev_t *dev = &bus->slots[2];
    if (!dev->attached || dev->kind != DEV_KIND_VSOCK) return -1;
    char *dup_path = strdup(unix_sock);
    if (!dup_path) return -1;
    int lfd = vsock_bind_unix(unix_sock);
    if (lfd < 0) {
        fprintf(stderr, "[PCI] vsock failed to bind Unix socket %s (port %u): %s\n", unix_sock, guest_port, strerror(errno));
        free(dup_path);
        return -1;
    }

    pthread_mutex_lock(&dev->lock);
    int slot = -1;
    for (int li = 0; li < VSOCK_MAX_LISTENERS; li++) {
        if (dev->u.vsock.listeners[li].active && dev->u.vsock.listeners[li].guest_port == guest_port) {
            slot = li;
            break;
        }
        if (!dev->u.vsock.listeners[li].active && slot < 0) slot = li;
    }
    if (slot < 0) {
        pthread_mutex_unlock(&dev->lock);
        close(lfd); unlink(dup_path); free(dup_path);
        return -1;
    }
    vsock_listener_t *ls = &dev->u.vsock.listeners[slot];
    if (ls->listen_fd >= 0) close(ls->listen_fd);
    if (ls->unix_sock_path) {
        if (strcmp(ls->unix_sock_path, dup_path) != 0) unlink(ls->unix_sock_path);
        free(ls->unix_sock_path);
    }
    ls->active = true;
    ls->guest_port = guest_port;
    ls->listen_fd = lfd;
    ls->unix_sock_path = dup_path;
    vsock_wakeup_worker(dev);
    pthread_mutex_unlock(&dev->lock);
    return 0;
}

int vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd) {
    if (!bus) return -1;
    dev_init_common(bus, 3U, DEV_KIND_NET, VIRTIO_DEV_NET, VIRTIO_SUB_NET, VIRTIO_CLASS_NET,
                    0x50040000U, 0x50050000U, VPHONE_GICM_SPI_BASE + 2U, 2U,
                    VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MRG_RXBUF);
    vphone_pci_dev_t *dev = &bus->slots[3];
    static const uint8_t def_mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memcpy(dev->u.net.cfg.mac, mac ? mac : def_mac, 6);
    dev->u.net.cfg.status = NET_S_LINK_UP;
    dev->u.net.cfg.max_virtqueue_pairs = 1U; dev->u.net.cfg.mtu = 1500U;
    dev->dev_cfg = &dev->u.net.cfg; dev->dev_cfg_len = sizeof(dev->u.net.cfg);
    dev->u.net.dgram_fd = -1;
    dev->u.net.wakeup_pipe[0] = dev->u.net.wakeup_pipe[1] = -1;
    if (dgram_fd >= 0) {
        int dfd = dup(dgram_fd);
        if (dfd < 0) goto fail;
        dev->u.net.dgram_fd = dfd;
        if (pipe(dev->u.net.wakeup_pipe) < 0) goto fail;
        for (int i = 0; i < 2; i++) {
            int fl = fcntl(dev->u.net.wakeup_pipe[i], F_GETFL, 0);
            if (fl >= 0) fcntl(dev->u.net.wakeup_pipe[i], F_SETFL, fl | O_NONBLOCK);
        }
        if (pthread_create(&dev->u.net.thread, NULL, net_worker_main, dev) != 0) goto fail;
        dev->u.net.thread_running = true;
    }
    return 0;
fail:
    if (dev->u.net.dgram_fd >= 0) close(dev->u.net.dgram_fd);
    if (dev->u.net.wakeup_pipe[0] >= 0) close(dev->u.net.wakeup_pipe[0]);
    if (dev->u.net.wakeup_pipe[1] >= 0) close(dev->u.net.wakeup_pipe[1]);
    dev->attached = false; pthread_mutex_destroy(&dev->lock);
    return -1;
}

int vphone_pci_attach_net(vphone_pci_bus_t *bus, const uint8_t mac[6]) {
    return vphone_pci_attach_net_fd(bus, mac, -1);
}

int vphone_pci_attach_rng(vphone_pci_bus_t *bus) {
    if (!bus) return -1;
    dev_init_common(bus, 4U, DEV_KIND_RNG, VIRTIO_DEV_RNG, VIRTIO_SUB_RNG, VIRTIO_CLASS_RNG,
                    0x50060000U, 0x50070000U, VPHONE_GICM_SPI_BASE + 3U, 1U, VIRTIO_F_VERSION_1);
    return 0;
}

static int pci_attach_input_common(vphone_pci_bus_t *bus, uint8_t slot, bool is_touch,
                                   uint32_t cls, uint32_t bar0, uint32_t bar1, uint32_t spi) {
    if (!bus) return -1;
    dev_init_common(bus, slot, DEV_KIND_INPUT, VIRTIO_DEV_INPUT, VIRTIO_SUB_INPUT, cls,
                    bar0, bar1, spi, 2U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[slot];
    dev->u.input.is_touch = is_touch;
    dev->dev_cfg = &dev->u.input.cfg;
    dev->dev_cfg_len = sizeof(dev->u.input.cfg);
    input_refresh_cfg_locked(dev);
    return 0;
}

int vphone_pci_attach_input_touch(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 5U, true, VIRTIO_CLASS_INPUT_TOUCH,
                                   0x50080000U, 0x50090000U, VPHONE_GICM_SPI_BASE + 4U);
}

int vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus) {
    return pci_attach_input_common(bus, 6U, false, VIRTIO_CLASS_INPUT_KBD,
                                   0x500a0000U, 0x500b0000U, VPHONE_GICM_SPI_BASE + 5U);
}

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down) {
    struct virtio_input_event evs[4] = {
        { .type = EV_ABS, .code = ABS_X,      .value = abs_x },
        { .type = EV_ABS, .code = ABS_Y,      .value = abs_y },
        { .type = EV_KEY, .code = BTN_TOUCH,  .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 5U, evs, 4U);
}

void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down) {
    struct virtio_input_event evs[2] = {
        { .type = EV_KEY, .code = keycode,    .value = down ? 1U : 0U },
        { .type = EV_SYN, .code = SYN_REPORT, .value = 0U },
    };
    input_push_events(bus, 6U, evs, 2U);
}

int vphone_pci_attach_snd(vphone_pci_bus_t *bus) {
    if (!bus) return -1;
    dev_init_common(bus, 7U, DEV_KIND_SND, VIRTIO_DEV_SND, VIRTIO_SUB_SND, VIRTIO_CLASS_SND,
                    0x500c0000U, 0x500d0000U, VPHONE_GICM_SPI_BASE + 6U, 4U, VIRTIO_F_VERSION_1);
    vphone_pci_dev_t *dev = &bus->slots[7];
    dev->u.snd.cfg.jacks   = 1U;
    dev->u.snd.cfg.streams = 1U;
    dev->u.snd.cfg.chmaps  = 1U;
    dev->u.snd.channels    = 2U;
    dev->u.snd.format      = SND_PCM_FMT_S16;
    dev->u.snd.rate        = SND_PCM_RATE_48000;
    dev->dev_cfg           = &dev->u.snd.cfg;
    dev->dev_cfg_len       = sizeof(dev->u.snd.cfg);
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

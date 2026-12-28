#define _DARWIN_C_SOURCE
#include "vphone_hv_pci_internal.h"
#include "vphone_hv_snap.h"

#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* ---------- Snapshot Save / Load (PCIe + VirtIO) ---------- */
typedef struct {
    uint32_t slot;
    uint32_t attached;
    uint32_t kind;
    uint32_t bar[3];
    uint32_t device_feature_sel;
    uint32_t driver_feature_sel;
    uint16_t pci_cmd;
    uint16_t msix_ctrl;
    uint16_t msix_config_vec;
    uint16_t queue_sel;
    uint16_t num_queues;
    uint8_t  cache_line_size;
    uint8_t  irq_line;
    uint8_t  device_status;
    uint8_t  config_generation;
    uint8_t  isr_status;
    uint8_t  custom_state; /* DEV_KIND_CUSTOM snap_save value; 0 in snapshots made before it existed */
    uint8_t  _pad[2];
    uint64_t msix_pba;
    uint64_t driver_features;
    uint32_t msix_table[NUM_MSIX_VECTORS][4];
    virtq_t  vqs[VIRTIO_MAX_Q];
    uint32_t vsock_next_host_port;
    uint32_t balloon_num_pages;
    uint32_t balloon_actual;
    uint32_t balloon_auto;
    uint64_t balloon_inflated_4k;
    uint64_t balloon_reclaimed_16k;
    uint64_t balloon_target_dram;
    uint32_t balloon_subpage_bytes;
    uint32_t _pad_sub;
    struct {
        uint8_t  channels, format, rate, prepared, running, _pad[3];
        uint32_t period_bytes;
    } snd_streams[2];
} pci_slot_snap_t;

typedef struct {
    uint64_t magic;
    uint32_t version;
    uint32_t num_slots;
    pci_slot_snap_t slots[MAX_PCI_SLOTS];
} pci_bus_snap_t;

int vphone_pci_save_state(const vphone_pci_bus_t *bus, const char *path) {
    if (!bus || !path) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) return -1;
    snap->magic = VPHONE_SNAP_MAGIC;
    snap->version = VPHONE_SNAP_VERSION;
    snap->num_slots = MAX_PCI_SLOTS;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        const vphone_pci_dev_t *d = &bus->slots[i];
        pci_slot_snap_t *s = &snap->slots[i];
        s->slot = i;
        s->attached = d->attached ? 1U : 0U;
        if (!d->attached) continue;
        pthread_mutex_lock((pthread_mutex_t *)&d->lock);
        s->kind = (uint32_t)d->kind;
        s->bar[0] = d->bar[0];
        s->bar[1] = d->bar[1];
        s->bar[2] = d->bar[2];
        s->device_feature_sel = d->device_feature_sel;
        s->driver_feature_sel = d->driver_feature_sel;
        s->pci_cmd = d->pci_cmd;
        s->msix_ctrl = d->msix_ctrl;
        s->msix_config_vec = d->msix_config_vec;
        s->queue_sel = d->queue_sel;
        s->num_queues = d->num_queues;
        s->cache_line_size = d->cache_line_size;
        s->irq_line = d->irq_line;
        s->device_status = d->device_status;
        s->config_generation = d->config_generation;
        s->isr_status = d->isr_status;
        s->msix_pba = d->msix_pba;
        s->driver_features = d->driver_features;
        memcpy(s->msix_table, d->msix_table, sizeof(s->msix_table));
        memcpy(s->vqs, d->vqs, sizeof(s->vqs));
        if (d->kind == DEV_KIND_VSOCK) {
            s->vsock_next_host_port = d->u.vsock.next_host_port;
        } else if (d->kind == DEV_KIND_BALLOON) {
            s->balloon_num_pages = d->u.balloon.cfg.num_pages;
            s->balloon_actual = d->u.balloon.cfg.actual;
            s->balloon_auto = d->u.balloon.auto_mode ? 1U : 0U;
            s->balloon_inflated_4k = d->u.balloon.inflated_4k_pages;
            s->balloon_reclaimed_16k = d->u.balloon.reclaimed_16k_pages;
            s->balloon_target_dram = d->u.balloon.target_dram_bytes;
        } else if (d->kind == DEV_KIND_SND) {
            for (int k = 0; k < 2; k++) {
                s->snd_streams[k].channels     = d->u.snd.streams[k].channels;
                s->snd_streams[k].format       = d->u.snd.streams[k].format;
                s->snd_streams[k].rate         = d->u.snd.streams[k].rate;
                s->snd_streams[k].running      = d->u.snd.streams[k].running ? 1U : 0U;
                s->snd_streams[k].period_bytes = d->u.snd.streams[k].period_bytes;
            }
        } else if (d->kind == DEV_KIND_CUSTOM && d->u.custom.ops.snap_save) {
            s->custom_state = d->u.custom.ops.snap_save((vphone_pci_dev_t *)d, d->u.custom.ctx);
        }
        pthread_mutex_unlock((pthread_mutex_t *)&d->lock);
    }
    size_t sub_len = 0;
    const uint8_t *sub_ptr = NULL;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        const vphone_pci_dev_t *d = &bus->slots[i];
        if (d->attached && d->kind == DEV_KIND_BALLOON && d->u.balloon.subpage_mask && d->u.balloon.num_16k_pages) {
            sub_len = (size_t)d->u.balloon.num_16k_pages;
            sub_ptr = d->u.balloon.subpage_mask;
            snap->slots[i].balloon_subpage_bytes = (uint32_t)sub_len;
            break;
        }
    }
    size_t total = sizeof(*snap) + sub_len;
    uint8_t *buf = malloc(total);
    if (!buf) { free(snap); return -1; }
    memcpy(buf, snap, sizeof(*snap));
    if (sub_len > 0 && sub_ptr) memcpy(buf + sizeof(*snap), sub_ptr, sub_len);
    int rc = vphone_snap_write_file_0600(path, buf, total);
    free(buf);
    free(snap);
    return rc;
}

int vphone_pci_validate_state_file(const char *path) {
    if (!path || !path[0]) return -1;
    struct stat st;
    if (lstat(path, &st) != 0 || !S_ISREG(st.st_mode) ||
        (size_t)st.st_size < sizeof(pci_bus_snap_t)) {
        return -1;
    }
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) { fclose(f); return -1; }
    bool ok = (fread(snap, 1, sizeof(*snap), f) == sizeof(*snap)) &&
              snap->magic == VPHONE_SNAP_MAGIC &&
              vphone_snap_version_ok(snap->version) &&
              snap->num_slots <= MAX_PCI_SLOTS;
    if (ok) {
        uint64_t expected = (uint64_t)sizeof(*snap);
        for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
            expected += snap->slots[i].balloon_subpage_bytes;
        }
        if ((uint64_t)st.st_size != expected) ok = false;
    }
    fclose(f);
    free(snap);
    return ok ? 0 : -1;
}

int vphone_pci_load_state(vphone_pci_bus_t *bus, const char *path) {
    if (!bus || !path) return -1;
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    pci_bus_snap_t *snap = calloc(1, sizeof(*snap));
    if (!snap) { fclose(f); return -1; }
    bool ok = (fread(snap, 1, sizeof(*snap), f) == sizeof(*snap));
    uint8_t *sub_buf = NULL;
    size_t sub_len = 0;
    if (ok) {
        for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
            if (snap->slots[i].balloon_subpage_bytes > 0) {
                sub_len = snap->slots[i].balloon_subpage_bytes;
                sub_buf = malloc(sub_len);
                if (!sub_buf || fread(sub_buf, 1, sub_len, f) != sub_len) ok = false;
                break;
            }
        }
    }
    fclose(f);
    if (!ok || snap->magic != VPHONE_SNAP_MAGIC || !vphone_snap_version_ok(snap->version)) {
        free(sub_buf); free(snap);
        return -1;
    }
    for (uint32_t i = 0; i < MAX_PCI_SLOTS && i < snap->num_slots; i++) {
        const pci_slot_snap_t *s = &snap->slots[i];
        vphone_pci_dev_t *d = &bus->slots[i];
        if (!s->attached || !d->attached) continue;
        if (s->kind != (uint32_t)d->kind) { free(sub_buf); free(snap); return -1; }
        uint32_t max_vq = (uint32_t)(sizeof(s->vqs) / sizeof(s->vqs[0]));
        for (uint32_t q = 0; q < s->num_queues && q < max_vq; q++) {
            if (s->vqs[q].enable && s->vqs[q].size == 0) { free(sub_buf); free(snap); return -1; }
        }
        pthread_mutex_lock(&d->lock);
        d->bar[0] = s->bar[0];
        d->bar[1] = s->bar[1];
        if (d->bar_size[2]) d->bar[2] = s->bar[2];
        d->device_feature_sel = s->device_feature_sel;
        d->driver_feature_sel = s->driver_feature_sel;
        d->pci_cmd = s->pci_cmd;
        d->msix_ctrl = s->msix_ctrl;
        d->msix_config_vec = s->msix_config_vec;
        d->queue_sel = s->queue_sel;
        d->cache_line_size = s->cache_line_size;
        d->irq_line = s->irq_line;
        d->device_status = s->device_status;
        d->config_generation = s->config_generation;
        d->isr_status = s->isr_status;
        d->msix_pba = s->msix_pba;
        d->driver_features = s->driver_features;
        memcpy(d->msix_table, s->msix_table, sizeof(d->msix_table));
        memcpy(d->vqs, s->vqs, sizeof(d->vqs));
        if (d->kind == DEV_KIND_VSOCK) {
            /* This is the zero-based counter used to generate ports, not a port
             * number. Rewinding it can collide with the guest's saved sockets. */
            d->u.vsock.next_host_port = s->vsock_next_host_port;
        } else if (d->kind == DEV_KIND_BALLOON) {
            d->u.balloon.cfg.num_pages = s->balloon_num_pages;
            d->u.balloon.cfg.actual = s->balloon_actual;
            d->u.balloon.auto_mode = (s->balloon_auto != 0U);
            d->u.balloon.inflated_4k_pages = s->balloon_inflated_4k;
            d->u.balloon.reclaimed_16k_pages = s->balloon_reclaimed_16k;
            d->u.balloon.target_dram_bytes = s->balloon_target_dram;
            if (sub_buf && d->u.balloon.subpage_mask && sub_len == (size_t)d->u.balloon.num_16k_pages) {
                memcpy(d->u.balloon.subpage_mask, sub_buf, sub_len);
            }
        } else if (d->kind == DEV_KIND_SND) {
            for (int k = 0; k < 2; k++) {
                d->u.snd.streams[k].channels     = s->snd_streams[k].channels;
                d->u.snd.streams[k].format       = s->snd_streams[k].format;
                d->u.snd.streams[k].rate         = s->snd_streams[k].rate;
                d->u.snd.streams[k].running      = (s->snd_streams[k].running != 0U);
                d->u.snd.streams[k].period_bytes = s->snd_streams[k].period_bytes;
            }
            vphone_pci_int_snd_restore_queues(d);
        } else if (d->kind == DEV_KIND_CUSTOM) {
            d->u.custom.snap_state = s->custom_state;
        }
        pthread_mutex_unlock(&d->lock);
    }
    free(sub_buf);
    free(snap);
    return 0;
}

void vphone_pci_notify_restored(vphone_pci_bus_t *bus) {
    if (!bus) return;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        vphone_pci_dev_t *d = &bus->slots[i];
        if (!d->attached || d->kind != DEV_KIND_CUSTOM || !d->u.custom.ops.on_restored) continue;
        d->u.custom.ops.on_restored(d, d->device_status, d->u.custom.snap_state, d->u.custom.ctx);
    }
}

int vphone_pci_quiesce_workers(vphone_pci_bus_t *bus) {
    if (!bus) return 0;
    atomic_store_explicit(&bus->quiesce_req, true, memory_order_release);
    int expected = 0;
    for (uint32_t i = 0; i < MAX_PCI_SLOTS; i++) {
        vphone_pci_dev_t *d = &bus->slots[i];
        if (!d->attached) continue;
        if (d->kind == DEV_KIND_BLK && d->u.blk.thread_running) {
            expected++;
            vphone_pci_int_blk_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_VSOCK && d->u.vsock.thread_running) {
            expected++;
            vphone_pci_int_vsock_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_NET && d->u.net.thread_running) {
            expected++;
            vphone_pci_int_net_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_SND && d->u.snd.cap_thread_running) {
            expected++;
            pthread_mutex_lock(&d->lock);
            pthread_cond_broadcast(&d->u.snd.cap_cv);
            pthread_mutex_unlock(&d->lock);
        } else if (d->kind == DEV_KIND_FS && d->u.fs.state) {
            expected++;
            vphone_pci_int_fs_wakeup_worker(d);
        } else if (d->kind == DEV_KIND_CUSTOM && d->u.custom.ops.wake_worker) {
            expected++;
            d->u.custom.ops.wake_worker(d, d->u.custom.ctx);
        }
    }
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 1000000000ULL;
    while (atomic_load_explicit(&bus->workers_paused, memory_order_acquire) < expected &&
           clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline) {
        usleep(1000);
    }
    if (atomic_load_explicit(&bus->workers_paused, memory_order_acquire) < expected) {
        vphone_pci_resume_workers(bus);
        return -1;
    }
    vphone_pci_dev_t *blk = &bus->slots[VPHONE_PCI_SLOT_BLK];
    if (blk->attached && blk->kind == DEV_KIND_BLK) {
        if (vphone_pci_flush_blk(bus) != 0) {
            vphone_pci_resume_workers(bus);
            return -1;
        }
    }
    return 0;
}

void vphone_pci_resume_workers(vphone_pci_bus_t *bus) {
    if (!bus) return;
    pthread_mutex_lock(&bus->quiesce_lock);
    atomic_store_explicit(&bus->quiesce_req, false, memory_order_release);
    pthread_cond_broadcast(&bus->quiesce_cv);
    pthread_mutex_unlock(&bus->quiesce_lock);
}

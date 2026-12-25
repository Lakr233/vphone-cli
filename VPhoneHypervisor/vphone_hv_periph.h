#pragma once

#include "vphone_hv.h"

/* PL061 GPIO Interrupt SPI from DeviceTree */
#define VPHONE_SPI_PL061        37U

/* ---------- VirtIO PCI Peripheral Extensions (vphone_hv_pci.c) ---------- */
/* `shared` is a second mapping of all of DRAM, which the bus then owns and its disks read and write
 * through. Call it before attaching a VirtIO-blk device: false, with `shared` unmapped, once one is
 * attached. */
bool vphone_pci_set_ram_shared(vphone_pci_bus_t *bus, uint8_t *shared);
int  vphone_pci_attach_net_fd(vphone_pci_bus_t *bus, const uint8_t mac[6], int dgram_fd);
int  vphone_pci_attach_rng(vphone_pci_bus_t *bus);
int  vphone_pci_attach_input_touch(vphone_pci_bus_t *bus);
int  vphone_pci_attach_input_kbd(vphone_pci_bus_t *bus);
int  vphone_pci_attach_snd(vphone_pci_bus_t *bus);
int  vphone_pci_attach_snd_ex(vphone_pci_bus_t *bus, bool headless);
int  vphone_pci_attach_balloon(vphone_pci_bus_t *bus, uint64_t min_dram_bytes);
int  vphone_pci_attach_fs(vphone_pci_bus_t *bus, const char *tag, const char *root_path);
int  vphone_pci_vsock_add_port(vphone_pci_bus_t *bus, uint32_t guest_port, const char *unix_sock);
bool vphone_hv_boot_map_dram(void);

int  vphone_pci_net_set_link(vphone_pci_bus_t *bus, bool up);
bool vphone_pci_net_get_link(vphone_pci_bus_t *bus);
int  vphone_pci_net_set_fd(vphone_pci_bus_t *bus, int dgram_fd);

void vphone_pci_balloon_query(vphone_pci_bus_t *bus, uint64_t *out_current_mb,
                              uint64_t *out_target_mb, uint64_t *out_min_mb,
                              uint64_t *out_inflated_pages, uint64_t *out_reclaimed_16k,
                              bool *out_auto);
int  vphone_pci_balloon_configure(vphone_pci_bus_t *bus, int64_t target_mb,
                                  int64_t min_mb, int auto_mode);

void vphone_pci_input_touch(vphone_pci_bus_t *bus, uint16_t abs_x, uint16_t abs_y, bool down);
void vphone_pci_input_key(vphone_pci_bus_t *bus, uint16_t keycode, bool down);

/* ---------- Generic Apple (0x106b) / Custom VirtIO-PCI Device Transport API ---------- */
#define VPHONE_PCI_VENDOR_APPLE     0x106bU
#define VPHONE_PCI_DEV_AVP_USB      0x1a01U
#define VPHONE_PCI_DEV_AVP_VT       0x1a03U
#define VPHONE_PCI_DEV_AVP_POWER    0x1a07U
#define VPHONE_PCI_DEV_AVP_SCALER   0x1a0bU

#define VPHONE_PCI_SLOT_BLK         1U
#define VPHONE_PCI_SLOT_VSOCK       2U
#define VPHONE_PCI_SLOT_NET         3U
#define VPHONE_PCI_SLOT_RNG         4U
#define VPHONE_PCI_SLOT_TOUCH       5U
#define VPHONE_PCI_SLOT_KBD         6U
#define VPHONE_PCI_SLOT_SND         7U
#define VPHONE_PCI_SLOT_BALLOON     8U
#define VPHONE_PCI_SLOT_VT          9U
#define VPHONE_PCI_SLOT_SCALER      10U
#define VPHONE_PCI_SLOT_USB         11U
#define VPHONE_PCI_SLOT_UTIL_BLK    12U
#define VPHONE_PCI_SLOT_FS          13U
#define VPHONE_PCI_SLOT_POWER       14U

/* nvram.bin as Virtualization.framework makes it: a header, then the util disk. */
#define VZ_AUX_STORAGE_MAGIC       0x271dad97feb3d5a5ULL
#define VZ_AUX_STORAGE_DATA_OFFSET 0x4000ULL

/* ---------- Apple Virtual Platform Power Source (vphone_hv_pci_power.c) ---------- */
typedef struct vphone_pci_power vphone_pci_power_t;

vphone_pci_power_t *vphone_pci_power_attach(vphone_pci_bus_t *bus);
vphone_pci_power_t *vphone_pci_power_attach_ex(vphone_pci_bus_t *bus, bool ac_only);
void                vphone_pci_power_destroy(vphone_pci_power_t *p);
void                vphone_pci_power_set(vphone_pci_power_t *p,
                                         double charge,
                                         bool external_power,
                                         bool is_charging);
void                vphone_pci_power_flush_pending(vphone_pci_power_t *p);
bool                vphone_pci_power_is_ac_only(const vphone_pci_power_t *p);
uint64_t            vphone_pci_power_updates_sent(const vphone_pci_power_t *p);

#define VPHONE_PCI_MAX_IOV          128U

typedef struct vphone_pci_dev vphone_pci_dev_t;

typedef struct {
    uint8_t *base;
    uint32_t len;
} vphone_vq_iov_t;

typedef struct {
    vphone_vq_iov_t r[VPHONE_PCI_MAX_IOV];
    vphone_vq_iov_t w[VPHONE_PCI_MAX_IOV];
    uint32_t nr;
    uint32_t r_bytes;
    uint32_t nw;
    uint32_t w_bytes;
} vphone_vq_chain_t;

typedef struct {
    /* Invoked WITHOUT dev->lock held when guest writes BAR0 notify for `qid`. */
    void     (*on_queue_notify)(vphone_pci_dev_t *dev, uint16_t qid, void *ctx);
    /* Invoked WITHOUT dev->lock held when guest resets the VirtIO device (status = 0). */
    void     (*on_reset)(vphone_pci_dev_t *dev, void *ctx);
    /* Optional: invoked WITHOUT dev->lock held when guest writes non-zero device_status. */
    void     (*on_status_change)(vphone_pci_dev_t *dev, uint8_t status, void *ctx);
    /* Optional: custom BAR0 device-config read (off relative to BAR0_DEVICE = 0xc000). */
    uint64_t (*cfg_read)(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, void *ctx);
    /* Optional: custom BAR0 device-config write (off relative to BAR0_DEVICE = 0xc000). */
    void     (*cfg_write)(vphone_pci_dev_t *dev, uint32_t off, uint32_t sz, uint64_t val, void *ctx);
    /* Optional: invoked during vphone_pci_destroy() before slot mutex teardown. */
    void     (*on_destroy)(vphone_pci_dev_t *dev, void *ctx);
    /* Optional: one byte of device state for the snapshot, read WITH dev->lock held and the device quiesced. */
    uint8_t  (*snap_save)(vphone_pci_dev_t *dev, void *ctx);
    /* Optional: the slot was loaded from a snapshot. Invoked WITHOUT dev->lock held, with the interrupt
     * controller restored and before any vCPU runs. `snap_state` is the snap_save byte (0 if absent). */
    void     (*on_restored)(vphone_pci_dev_t *dev, uint8_t status, uint8_t snap_state, void *ctx);
    /* Optional: the device has a worker thread of its own. This wakes it, and the worker then waits in
     * vphone_pci_dev_quiesce_point() for as long as the devices are quiesced. */
    void     (*wake_worker)(vphone_pci_dev_t *dev, void *ctx);
} vphone_pci_custom_virtio_ops_t;

typedef struct {
    uint8_t     slot;                /* PCI slot 1..31 (0 = auto-allocate next free slot >= 9) */
    uint16_t    vendor_id;           /* e.g. 0x106b (Apple) or 0x1af4 (VirtIO) */
    uint16_t    device_id;           /* e.g. 0x1a03, 0x1a0b, 0x1a01 */
    uint16_t    subsystem_vendor_id; /* 0 = same as vendor_id */
    uint16_t    subsystem_id;        /* 0 = same as device_id */
    uint32_t    class_code;          /* 24-bit PCI class/subclass/prog-if (e.g. 0x120000, 0x0c03fe) */
    uint8_t     revision_id;         /* 0 = default (0x01) */
    uint16_t    num_queues;          /* 1..4 */
    uint64_t    device_features;     /* VirtIO feature bits (VIRTIO_F_VERSION_1 added if 0) */
    const void *dev_cfg;             /* Optional static device-config bytes (used when cfg_read == NULL) */
    uint32_t    dev_cfg_len;
} vphone_pci_custom_virtio_desc_t;

vphone_pci_dev_t *vphone_pci_attach_custom(vphone_pci_bus_t *bus,
                                           const vphone_pci_custom_virtio_desc_t *desc,
                                           const vphone_pci_custom_virtio_ops_t *ops,
                                           void *ctx);

/* Thread-safe VirtQueue & DMA helpers for custom VirtIO-PCI devices */
bool     vphone_vq_has_avail(vphone_pci_dev_t *dev, uint16_t qid);
bool     vphone_vq_pop(vphone_pci_dev_t *dev, uint16_t qid, uint16_t *out_head, vphone_vq_chain_t *out_chain);
uint32_t vphone_vq_read_chain(const vphone_vq_chain_t *chain, uint32_t off, void *dst, uint32_t len);
uint32_t vphone_vq_write_chain(const vphone_vq_chain_t *chain, uint32_t off, const void *src, uint32_t len);
void     vphone_vq_complete(vphone_pci_dev_t *dev, uint16_t qid, uint16_t head, uint32_t used_len);
void     vphone_pci_dev_notify_config(vphone_pci_dev_t *dev);
uint64_t vphone_pci_dev_driver_features(vphone_pci_dev_t *dev);
uint8_t  vphone_pci_dev_status(vphone_pci_dev_t *dev);
bool     vphone_pci_dev_is_quiesced(const vphone_pci_dev_t *dev);
void     vphone_pci_dev_quiesce_point(vphone_pci_dev_t *dev);
void    *vphone_pci_gpa_to_hva(vphone_pci_dev_t *dev, uint64_t gpa, uint64_t len);

/* Access active PGIOSurfaceHostDevice (id) held by vphone_pg_bridge_t (vphone_hv_gpu.m) */
void    *vphone_pg_get_iosurface_host_device(const vphone_pg_bridge_t *pg);

/* ---------- Platform MMIO Peripherals: PL011 UART, PL061 GPIO & pvpanic (vphone_hv_periph.c) ---------- */
typedef struct vphone_pl011 vphone_pl011_t;

vphone_pl011_t *vphone_pl011_create(uint32_t spi_intid, vphone_spi_fn spi_cb, void *spi_ctx,
                                    bool enable_stdin_rx);
void            vphone_pl011_destroy(vphone_pl011_t *u);
uint64_t        vphone_pl011_read(vphone_pl011_t *u, uint64_t off);
void            vphone_pl011_write(vphone_pl011_t *u, uint64_t off, uint64_t val, bool *out_tx_byte);
void            vphone_pl011_push_rx(vphone_pl011_t *u, const uint8_t *data, size_t len);
typedef struct vphone_pl061 vphone_pl061_t;

vphone_pl061_t *vphone_pl061_create(vphone_spi_fn spi_cb, void *spi_ctx);
void            vphone_pl061_destroy(vphone_pl061_t *g);
uint64_t        vphone_pl061_read(vphone_pl061_t *g, uint64_t off);
void            vphone_pl061_write(vphone_pl061_t *g, uint64_t off, uint64_t val);
void            vphone_pl061_set_pin(vphone_pl061_t *g, uint8_t pin, bool high);

uint64_t        vphone_pvpanic_read(uint64_t off);
void            vphone_pvpanic_write(uint64_t off, uint64_t val);

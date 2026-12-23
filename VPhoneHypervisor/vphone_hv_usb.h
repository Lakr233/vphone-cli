#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * User-space emulation of Apple AvpVirtioUsbControllerDevice (PCI 0x1a01106b,
 * class 0x0c03fe) and its companion SimpleVirtioDevice MMIO interface
 * (0x30100000, used by OpenAVB.bin / iBSS / iBEC), bridged over local Unix
 * domain sockets with zero kernel VHCI / IOUSBHostControllerInterface usage.
 *
 * Recovered hardware protocol (VirtualMachine.xpc + OpenAVB.bin):
 *   - PCIe VirtIO 1.0: Vendor 0x106b, Device 0x1a01, Subsys 0x1a01, Class 0x0c03fe.
 *     * 2 active VirtQueues (4 max advertised for compatibility):
 *       VQ 0 (Host -> Guest): 6-byte header { uint32_t length; uint8_t ep; uint8_t type; }
 *         - type 1 (TRANSFER):
 *             ep == 0: 8-byte USB SETUP + optional OUT payload (length = 8 + out_len)
 *             ep OUT : OUT payload (length = out_len)
 *             ep IN  : 0 payload bytes; length = requested IN byte count
 *         - type 2 (RESET): length = 0, ep = 0
 *         - type 3 (PAUSE_ENDPOINT): length = 0, ep = target endpoint
 *       VQ 1 (Guest -> Host): 2-byte header { uint8_t type; uint8_t ep; } + optional data
 *         - type 1 (RESPONSE): data follows for IN transfers, empty for OUT
 *         - type 2 (STALL): endpoint stalled
 *         - type 3 (ABORT): transfer aborted
 *         - type 4 (RESET_COMPLETE): acknowledges type 2 reset
 *         - type 5 (PAUSE_COMPLETE): acknowledges type 3 pause
 *     * Device config space (4 bytes): uint32_t disabled (write 1 to disable).
 *   - SimpleVirtioDevice MMIO (0x30100000, 0x1000 bytes):
 *     * +0x000 (R, 4B): version (1)
 *     * +0x004 (R, 4B): device_id (0x1a01)
 *     * +0x008 (R, 8B): config_offset (0x420)
 *     * +0x010 (R, 4B): queue_idle (1 if selected queue has no in-flight desc)
 *     * +0x014 (R, 4B): num_queues (2)
 *     * +0x400 (RW, 4B): enable (1 = enabled, 0 = disabled)
 *     * +0x404 (RW, 4B): ready/status (0 = reset/stop, 1..3 = active)
 *     * +0x408 (W, 8B): submit SimpleVirtioDesc GPA to selected queue
 *     * +0x410 (RW, 4B): queue_sel (0 or 1)
 *     * +0x420 (RW, 4B): device config (uint32_t disabled)
 */

#define VPHONE_USB_PCI_VENDOR_ID      0x106bU
#define VPHONE_USB_PCI_DEVICE_ID      0x1a01U
#define VPHONE_USB_PCI_SUBSYSTEM_ID   0x1a01U
#define VPHONE_USB_PCI_CLASS_CODE     0x0c03feU
#define VPHONE_USB_NUM_QUEUES         2U
#define VPHONE_USB_SIMPLE_MMIO_BASE   0x30100000ULL
#define VPHONE_USB_SIMPLE_MMIO_SIZE   0x1000ULL

/* VirtIO-USB wire constants */
enum {
    VPHONE_USB_EVT_TRANSFER       = 1,
    VPHONE_USB_EVT_RESET          = 2,
    VPHONE_USB_EVT_PAUSE_ENDPOINT = 3,

    VPHONE_USB_CMD_RESPONSE       = 1,
    VPHONE_USB_CMD_STALL          = 2,
    VPHONE_USB_CMD_ABORT          = 3,
    VPHONE_USB_CMD_RESET_COMPLETE = 4,
    VPHONE_USB_CMD_PAUSE_COMPLETE = 5,
};

/* Framed Unix-socket RPC protocol ('VPUS' v1) shared with MobileRecoveryCore */
#define VPHONE_USB_RPC_MAGIC          0x53555056U /* 'VPUS' */
#define VPHONE_USB_RPC_VERSION        1U
#define VPHONE_USB_RPC_MAX_BODY       (4U * 1024U * 1024U)

enum {
    VPHONE_USB_OP_GET_INFO          = 1,
    VPHONE_USB_OP_CONTROL_TRANSFER  = 2,
    VPHONE_USB_OP_BULK_TRANSFER     = 3,
    VPHONE_USB_OP_RESET             = 4,
    VPHONE_USB_OP_SET_CONFIGURATION = 5,
    VPHONE_USB_OP_SET_INTERFACE     = 6,
};

enum {
    VPHONE_USB_STATUS_OK            =  0,
    VPHONE_USB_STATUS_NO_DEVICE     = -1,
    VPHONE_USB_STATUS_PIPE_STALL    = -2,
    VPHONE_USB_STATUS_TIMEOUT       = -3,
    VPHONE_USB_STATUS_INVALID       = -4,
    VPHONE_USB_STATUS_IO_ERROR      = -5,
    VPHONE_USB_STATUS_UNSUPPORTED   = -6,
};

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint32_t version;
    uint32_t op;
    uint32_t seq;
    int32_t  status;
    uint32_t payload_len;
} vphone_usb_rpc_hdr_t;

typedef struct __attribute__((packed)) {
    uint16_t vid;
    uint16_t pid;
    uint16_t bcd_device;
    uint8_t  connected;
    uint8_t  reserved;
    uint64_t ecid;
    uint32_t generation;
    uint32_t reserved2;
    char     serial_string[256];
    char     product_string[128];
} vphone_usb_rpc_info_t;

typedef struct __attribute__((packed)) {
    uint8_t  bm_request_type;
    uint8_t  b_request;
    uint16_t w_value;
    uint16_t w_index;
    uint16_t w_length;
    uint32_t timeout_ms;
} vphone_usb_rpc_ctrl_req_t;

typedef struct __attribute__((packed)) {
    uint8_t  endpoint;
    uint8_t  reserved[3];
    uint32_t length;
    uint32_t timeout_ms;
} vphone_usb_rpc_bulk_req_t;

typedef struct __attribute__((packed)) {
    uint32_t transferred;
} vphone_usb_rpc_xfer_rep_t;

typedef struct __attribute__((packed)) {
    uint32_t configuration;
    uint32_t timeout_ms;
} vphone_usb_rpc_set_cfg_req_t;

typedef struct __attribute__((packed)) {
    uint32_t interface_num;
    uint32_t alt_setting;
    uint32_t timeout_ms;
} vphone_usb_rpc_set_intf_req_t;

/* Scatter-gather descriptor segment for VirtIO-PCI transport callbacks */
typedef struct {
    uint8_t *base;
    uint32_t len;
} vphone_usb_iov_t;

#define VPHONE_USB_MAX_IOV 64U

typedef struct {
    /*
     * Pop the next available descriptor chain from VirtQueue `qidx`.
     * Returns true if a chain was popped (filling `out_head`, readable segments
     * `r[0..*nr-1]`, writable segments `w[0..*nw-1]`), or false if queue is empty.
     */
    bool (*pop_vq)(void *ctx, uint16_t qidx, uint16_t *out_head,
                   vphone_usb_iov_t *r, uint32_t *nr,
                   vphone_usb_iov_t *w, uint32_t *nw);

    /*
     * Return a consumed descriptor chain `head` to the used ring with `used_len`
     * bytes written by the device, and raise MSI-X / INTx if needed.
     */
    void (*push_vq)(void *ctx, uint16_t qidx, uint16_t head, uint32_t used_len);

    /* Optional: raise a config-change interrupt when device config changes. */
    void (*irq_config)(void *ctx);
} vphone_usb_vq_ops_t;

typedef struct {
    uint64_t ctrl_transfers;
    uint64_t bulk_transfers;
    uint64_t resets;
    uint64_t vq0_events;
    uint64_t vq1_responses;
    uint64_t usbmux_requests;
    bool     connected;
    uint16_t vid;
    uint16_t pid;
    uint32_t generation;
} vphone_usb_stats_t;

typedef struct vphone_usb vphone_usb_t;

/*
 * Create a user-space AvpVirtioUsbControllerDevice instance.
 *
 * - `usb_sock_path`: Optional AF_UNIX path for DFU/Recovery RPC (`VPHONE_USB_SOCKET`).
 * - `usbmuxd_sock_path`: Optional AF_UNIX path for user-space `usbmuxd` (`USBMUXD_SOCKET_ADDRESS`).
 * - `ecid`: Fallback guest ECID used before serial-string ECID is enumerated.
 * - `vq_ops` / `vq_ctx`: Optional VirtIO-PCI queue bridge callbacks (may be NULL if
 *   only SimpleVirtioDevice MMIO is used).
 */
vphone_usb_t *vphone_usb_create(const char *usb_sock_path,
                                const char *usbmuxd_sock_path,
                                uint64_t ecid,
                                const vphone_usb_vq_ops_t *vq_ops,
                                void *vq_ctx);

/* Destroy the USB controller, stopping all server threads and unlinking sockets. */
void vphone_usb_destroy(vphone_usb_t *usb);

/* Attach guest RAM window for SimpleVirtioDevice MMIO descriptor DMA (0x30100000). */
void vphone_usb_set_guest_ram(vphone_usb_t *usb, uint8_t *ram,
                              uint64_t dram_base, uint64_t dram_size);

/* Register an additional guest physical memory region (e.g. OpenAVB SRAM at 0x70000000). */
int  vphone_usb_add_mem_region(vphone_usb_t *usb, uint8_t *host_ptr,
                               uint64_t ipa_base, uint64_t size);

/* Reset device state (e.g. on VirtIO-PCI device status=0 reset). */
void vphone_usb_reset(vphone_usb_t *usb);

/* SimpleVirtioDevice MMIO accessors (offset relative to 0x30100000). */
uint64_t vphone_usb_mmio_read(vphone_usb_t *usb, uint64_t off, uint32_t size);
void     vphone_usb_mmio_write(vphone_usb_t *usb, uint64_t off, uint32_t size, uint64_t val);

/* VirtIO-PCI device-specific configuration space (4 bytes: uint32_t disabled). */
uint32_t vphone_usb_pci_cfg_read(vphone_usb_t *usb, uint32_t off, uint32_t size);
void     vphone_usb_pci_cfg_write(vphone_usb_t *usb, uint32_t off, uint32_t size, uint32_t val);

/* VirtIO-PCI device status change handler (e.g. DRIVER_OK bit 0x04). */
void vphone_usb_pci_status_change(vphone_usb_t *usb, uint8_t status);

/*
 * Attach to a guest restored from a snapshot, whose driver already set `status`
 * and will not repeat DRIVER_OK. Call it once the interrupt controller has its
 * state back and before any vCPU runs. The guest still has the configuration and
 * the transfers of the host that saved it, so the next enumeration starts with a
 * bus reset. `disabled` is the device config word at save time.
 */
void vphone_usb_restore_attach(vphone_usb_t *usb, uint8_t status, bool disabled);

/* VirtIO-PCI queue notify handler (qidx 0 = Host->Guest event, qidx 1 = Guest->Host cmd). */
void vphone_usb_vq_notify(vphone_usb_t *usb, uint16_t qidx);

/*
 * Offers the running guest's USB device over USB/IP, to one client of the same user on this Mac.
 *
 * start listens on 127.0.0.1 and a free port until a client takes the device or 30 seconds have
 * passed. While a client has it, the user-space usbmuxd reports the device as detached. The
 * device comes back when that client leaves. A guest that restarts or stops ends it all; nothing
 * starts again by itself. start returns true if the server listens or a client is attached.
 * stop returns at once; the status shows when the client is gone.
 */
typedef struct {
    bool     ready;     /* the guest's USB device is up, so start can work */
    bool     listening;
    bool     attached;
    uint16_t port; /* 0 unless listening */
} vphone_usb_export_status_t;

bool vphone_usb_export_start(vphone_usb_t *usb, char *err_buf, size_t err_cap);
void vphone_usb_export_stop(vphone_usb_t *usb);
void vphone_usb_export_status(vphone_usb_t *usb, vphone_usb_export_status_t *out);

/* The user paused or resumed the guest: a client that has the device waits for it. */
void vphone_usb_set_guest_paused(vphone_usb_t *usb, bool paused);

/* Query live statistics and connection state. */
void vphone_usb_get_stats(const vphone_usb_t *usb, vphone_usb_stats_t *out);

#ifdef __cplusplus
}
#endif

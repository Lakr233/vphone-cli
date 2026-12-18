#ifndef VPHONE_USB_SOCKET_H
#define VPHONE_USB_SOCKET_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "libirecovery.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Wire protocol matching VPhoneHypervisor/vphone_hv_usb.h ('VPUS' v1) */
#define VPHONE_USB_SOCK_MAGIC    0x53555056U /* 'VPUS' */
#define VPHONE_USB_SOCK_VERSION  1U
#define VPHONE_USB_SOCK_MAX_BODY (4U * 1024U * 1024U)

enum {
    VPHONE_USB_SOCK_OP_GET_INFO          = 1,
    VPHONE_USB_SOCK_OP_CONTROL_TRANSFER  = 2,
    VPHONE_USB_SOCK_OP_BULK_TRANSFER     = 3,
    VPHONE_USB_SOCK_OP_RESET             = 4,
    VPHONE_USB_SOCK_OP_SET_CONFIGURATION = 5,
    VPHONE_USB_SOCK_OP_SET_INTERFACE     = 6,
};

enum {
    VPHONE_USB_SOCK_STATUS_OK            =  0,
    VPHONE_USB_SOCK_STATUS_NO_DEVICE     = -1,
    VPHONE_USB_SOCK_STATUS_PIPE_STALL    = -2,
    VPHONE_USB_SOCK_STATUS_TIMEOUT       = -3,
    VPHONE_USB_SOCK_STATUS_INVALID       = -4,
    VPHONE_USB_SOCK_STATUS_IO_ERROR      = -5,
    VPHONE_USB_SOCK_STATUS_UNSUPPORTED   = -6,
};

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
} vphone_usb_sock_info_t;

void        vphone_usb_socket_set_path(const char *path);
bool        vphone_usb_socket_copy_path(char *out_buf, size_t out_cap);
bool        vphone_usb_socket_copy_override_path(char *out_buf, size_t out_cap);
const char *vphone_usb_socket_get_path(void);
int         vphone_usb_socket_connect(const char *path);
void        vphone_usb_socket_close(int fd);

irecv_error_t vphone_usb_socket_get_info(int fd, uint32_t *seq, vphone_usb_sock_info_t *out_info);

/* Returns >= 0 bytes transferred on success, or negative irecv_error_t on failure. */
int vphone_usb_socket_control_transfer(int fd, uint32_t *seq,
                                       uint8_t bm_request_type, uint8_t b_request,
                                       uint16_t w_value, uint16_t w_index,
                                       unsigned char *data, uint16_t w_length,
                                       unsigned int timeout_ms);

irecv_error_t vphone_usb_socket_bulk_transfer(int fd, uint32_t *seq,
                                              unsigned char endpoint,
                                              unsigned char *data, int length,
                                              int *transferred, unsigned int timeout_ms);

irecv_error_t vphone_usb_socket_reset(int fd, uint32_t *seq, unsigned int timeout_ms);
irecv_error_t vphone_usb_socket_set_configuration(int fd, uint32_t *seq,
                                                  int configuration, unsigned int timeout_ms);
irecv_error_t vphone_usb_socket_set_interface(int fd, uint32_t *seq,
                                              int usb_interface, int usb_alt_interface,
                                              unsigned int timeout_ms);

#ifdef __cplusplus
}
#endif

#endif /* VPHONE_USB_SOCKET_H */

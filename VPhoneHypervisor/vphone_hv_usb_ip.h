#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * One client connection of a USB/IP 1.1.1 server that exports a single device.
 *
 * This is only the protocol: bytes from the client go in, bytes for the client
 * come out, and the device is a small set of callbacks. There are no threads,
 * locks or sockets here. The owner serialises every call, `done` included.
 */

#define VPHONE_USB_IP_BUS_ID "1-1"

typedef struct vphone_usb_ip vphone_usb_ip_t;

typedef struct {
    uint8_t  device_descriptor[18];
    uint8_t  config_descriptor[2048]; /* the first configuration, with everything below it */
    uint32_t config_len;
} vphone_usb_ip_device_t;

typedef enum {
    VPHONE_USB_IP_MOVED   = 0, /* finished; `length` bytes moved */
    VPHONE_USB_IP_STALLED = 1,
    VPHONE_USB_IP_ABORTED = 2, /* cancelled, timed out, or the device is gone */
} vphone_usb_ip_result_t;

typedef enum {
    VPHONE_USB_IP_CLAIMED = 0,
    VPHONE_USB_IP_IN_USE  = 1, /* something else uses it; the client is told so */
    VPHONE_USB_IP_NOT_YET = 2, /* nothing is sent; vphone_usb_ip_poll() asks again */
} vphone_usb_ip_claim_t;

/* Ends the transfer `token` stands for. */
typedef void (*vphone_usb_ip_done_t)(void *token, vphone_usb_ip_result_t result, uint32_t length);

/*
 * `control`, `transfer` and `reset` return false for "not now": nothing was started, `done` is
 * not called, and the request waits for vphone_usb_ip_poll(). After true, `done` comes exactly
 * once and `data` stays valid until then. They may call `done` themselves before they return, so
 * the owner can answer or refuse a request without the device. An endpoint has at most one
 * transfer at a time. During a reset only endpoint 0 is in use, and requests that wait for
 * another endpoint fail when it ends.
 */
typedef struct {
    /* Bytes for the client, in order. */
    void (*send)(void *ctx, const void *bytes, size_t length);
    /* Fills in the descriptors; false if there is no device. */
    bool (*describe)(void *ctx, vphone_usb_ip_device_t *out);
    /* The client asks for the device. After NOT_YET only `claim` is called again, not `describe`,
     * and a client that sends anything before it has its answer is dropped. If the connection
     * closes first, the owner undoes what it began. */
    vphone_usb_ip_claim_t (*claim)(void *ctx);
    /* `data` has the length the setup packet names. Every request of the client comes here,
     * SET_ADDRESS included: pass it on, fill `data` and end it with MOVED and the length, or
     * end it with STALLED. */
    bool (*control)(void *ctx, const uint8_t setup[8], uint8_t *data,
                    vphone_usb_ip_done_t done, void *token);
    /* Bulk or interrupt. Bit 7 of `endpoint` set: from the device. The number is the client's:
     * end a transfer for an endpoint the device does not have with STALLED. */
    bool (*transfer)(void *ctx, uint8_t endpoint, uint8_t *data, uint32_t length,
                     vphone_usb_ip_done_t done, void *token);
    /* A bus reset. */
    bool (*reset)(void *ctx, vphone_usb_ip_done_t done, void *token);
    /* The client gave up the transfer on `endpoint` and already has its answer, although the
     * device may still take a write. ABORTED means that no byte has moved. A transfer that has
     * moved some has to finish: data that still arrives goes to the client's next read. Optional. */
    void (*cancel)(void *ctx, uint8_t endpoint);
    /* The device accepted SET_CONFIGURATION with `value`. Optional. */
    void (*configured)(void *ctx, uint8_t value);
} vphone_usb_ip_ops_t;

vphone_usb_ip_t *vphone_usb_ip_create(const vphone_usb_ip_ops_t *ops, void *ctx);

/* Takes what the client sent, in pieces of any size. False: close the connection once
 * everything given to `send` is out. */
bool vphone_usb_ip_receive(vphone_usb_ip_t *s, const void *bytes, size_t length);

/* True from the moment the client has the device. */
bool vphone_usb_ip_imported(const vphone_usb_ip_t *s);

/* Asks again for a claim that was NOT_YET, and offers the device what it refused with false.
 * The result is that of vphone_usb_ip_receive(). */
bool vphone_usb_ip_poll(vphone_usb_ip_t *s);

/* While paused, the device gets nothing new. */
void vphone_usb_ip_pause(vphone_usb_ip_t *s, bool paused);

/* The client or the device is gone: nothing is sent and nothing is started from here on.
 * Transfers the device has are not ended by this. */
void vphone_usb_ip_close(vphone_usb_ip_t *s);

/* False while the device still owes a `done`. The owner can check it after close. */
bool vphone_usb_ip_idle(const vphone_usb_ip_t *s);

/* Only after close, and once idle. */
void vphone_usb_ip_destroy(vphone_usb_ip_t *s);

#ifdef __cplusplus
}
#endif

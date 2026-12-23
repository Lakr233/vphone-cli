#include "vphone_hv_usb_ip.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------- Protocol ---------- */

/* All integers are big endian; setup packets and descriptors keep their USB byte order. */
enum {
    USB_IP_VERSION         = 0x0111,
    USB_IP_OP_REQ_DEVLIST  = 0x8005,
    USB_IP_OP_REP_DEVLIST  = 0x0005,
    USB_IP_OP_REQ_IMPORT   = 0x8003,
    USB_IP_OP_REP_IMPORT   = 0x0003,
    USB_IP_ST_OK           = 0,
    USB_IP_ST_DEV_BUSY     = 2,
    USB_IP_ST_NODEV        = 4,
    USB_IP_CMD_SUBMIT      = 1,
    USB_IP_CMD_UNLINK      = 2,
    USB_IP_RET_SUBMIT      = 3,
    USB_IP_RET_UNLINK      = 4,
    USB_IP_SPEED_HIGH      = 3,
    USB_IP_SPEED_SUPER     = 5,

    USB_IP_OP_HEADER_LEN   = 8,
    USB_IP_BUS_ID_LEN      = 32,
    USB_IP_PATH_LEN        = 256,
    USB_IP_DEVICE_LEN      = 312,
    USB_IP_URB_HEADER_LEN  = 48,

    USB_IP_MAX_TRANSFER    = 1024 * 1024,
    USB_IP_MAX_QUEUED      = 256,              /* requests the client may have open at once */
    USB_IP_MAX_OPEN_BYTES  = 64 * 1024 * 1024, /* and what they may hold together */
    USB_IP_ENDPOINTS       = 32,  /* 0 and OUT 1-15, then IN 1-15 from 17 */
};

/* Linux error numbers, which the protocol uses whatever the server runs on. */
enum {
    USB_IP_EINVAL     = -22,
    USB_IP_EPIPE      = -32,
    USB_IP_ECONNRESET = -104,
    USB_IP_EPROTO     = -71,
};

/* SET_FEATURE(PORT_RESET) on the hub: the client wants the device's bus reset. */
static const uint8_t k_port_reset_setup[8] = { 0x23, 0x03, 0x04, 0x00, 0x01, 0x00, 0x00, 0x00 };

static uint16_t rd16(const uint8_t *p) {
    return (uint16_t)((p[0] << 8) | p[1]);
}

static uint32_t rd32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void wr16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24);
    p[1] = (uint8_t)(v >> 16);
    p[2] = (uint8_t)(v >> 8);
    p[3] = (uint8_t)v;
}

/* ---------- State ---------- */

typedef struct usb_ip_urb {
    vphone_usb_ip_t   *server;
    uint32_t           seqnum;
    uint32_t           length;
    uint8_t            slot;
    bool               is_in;
    bool               unlinked; /* the client no longer waits for it */
    uint8_t            setup[8];
    uint8_t           *data;
    struct usb_ip_urb *next;
} usb_ip_urb_t;

typedef struct {
    usb_ip_urb_t *head;
    usb_ip_urb_t *tail;
    usb_ip_urb_t *active;    /* the one the device has */
    bool          starting;  /* start_next() is running further up the stack */
    /* What the device sent for a read the client had given up. */
    uint8_t      *carry;
    uint32_t      carry_len;
    uint32_t      carry_off;
} usb_ip_endpoint_t;

typedef enum {
    USB_IP_READ_OP,
    USB_IP_READ_BUS_ID,
    USB_IP_WAIT_CLAIM,
    USB_IP_READ_URB,
    USB_IP_READ_DATA,
} usb_ip_phase_t;

struct vphone_usb_ip {
    vphone_usb_ip_ops_t ops;
    void               *ctx;
    usb_ip_phase_t      phase;
    bool                imported;
    bool                paused;
    bool                closed;
    bool                resetting;
    uint8_t             device[USB_IP_DEVICE_LEN]; /* the answer to the import */
    uint8_t             header[USB_IP_URB_HEADER_LEN];
    size_t              header_len;
    usb_ip_urb_t       *incoming; /* an OUT request whose data is still arriving */
    uint32_t            incoming_len;
    uint32_t            open;     /* requests queued or with the device */
    uint32_t            open_bytes;
    uint32_t            active;   /* requests with the device */
    usb_ip_endpoint_t   endpoints[USB_IP_ENDPOINTS];
};

static uint8_t slot_address(uint8_t slot) {
    return slot >= 16 ? (uint8_t)(0x80U | (slot - 16)) : slot;
}

static void free_urb(usb_ip_urb_t *urb) {
    if (!urb) return;
    free(urb->data);
    free(urb);
}

static void drop_carry(usb_ip_endpoint_t *ep) {
    free(ep->carry);
    ep->carry = NULL;
    ep->carry_len = ep->carry_off = 0;
}

static void drop_all_carry(vphone_usb_ip_t *s) {
    for (int i = 0; i < USB_IP_ENDPOINTS; i++) drop_carry(&s->endpoints[i]);
}

/* ---------- Replies ---------- */

static void reply_submit(vphone_usb_ip_t *s, const usb_ip_urb_t *urb, int32_t status, uint32_t actual) {
    uint8_t h[USB_IP_URB_HEADER_LEN] = { 0 };
    wr32(h, USB_IP_RET_SUBMIT);
    wr32(h + 4, urb->seqnum);
    wr32(h + 20, (uint32_t)status);
    wr32(h + 24, actual);
    s->ops.send(s->ctx, h, sizeof(h));
    if (urb->is_in && actual > 0) s->ops.send(s->ctx, urb->data, actual);
}

static void reply_unlink(vphone_usb_ip_t *s, uint32_t seqnum, int32_t status) {
    uint8_t h[USB_IP_URB_HEADER_LEN] = { 0 };
    wr32(h, USB_IP_RET_UNLINK);
    wr32(h + 4, seqnum);
    wr32(h + 20, (uint32_t)status);
    s->ops.send(s->ctx, h, sizeof(h));
}

static void reply_op(vphone_usb_ip_t *s, uint16_t code, uint32_t status) {
    uint8_t h[USB_IP_OP_HEADER_LEN];
    wr16(h, USB_IP_VERSION);
    wr16(h + 2, code);
    wr32(h + 4, status);
    s->ops.send(s->ctx, h, sizeof(h));
}

/* ---------- Transfers ---------- */

static void start_next(vphone_usb_ip_t *s, usb_ip_endpoint_t *ep);

static void finish_urb(vphone_usb_ip_t *s, usb_ip_urb_t *urb) {
    s->open--;
    s->open_bytes -= urb->length;
    free_urb(urb);
}

static bool is_port_reset(const usb_ip_urb_t *urb) {
    return urb->slot == 0 && memcmp(urb->setup, k_port_reset_setup, sizeof(k_port_reset_setup)) == 0;
}

/* The device is back in its first state: what waited for its endpoints cannot succeed. */
static void end_reset(vphone_usb_ip_t *s) {
    s->resetting = false;
    drop_all_carry(s); /* a read the client gave up may have ended during the reset */
    for (int i = 1; i < USB_IP_ENDPOINTS; i++) {
        usb_ip_endpoint_t *ep = &s->endpoints[i];
        while (ep->head) {
            usb_ip_urb_t *urb = ep->head;
            ep->head = urb->next;
            reply_submit(s, urb, USB_IP_EPROTO, 0);
            finish_urb(s, urb);
        }
        ep->tail = NULL;
    }
}

/* The requests that change what the device sends next. */
static void control_moved(vphone_usb_ip_t *s, const uint8_t setup[8]) {
    if (setup[0] == 0x00 && setup[1] == 0x09) { /* SET_CONFIGURATION */
        drop_all_carry(s);
        if (s->ops.configured) s->ops.configured(s->ctx, setup[2]);
    } else if (setup[0] == 0x02 && setup[1] == 0x01 && setup[2] == 0x00 && (setup[4] & 0x8f) > 0x80) {
        drop_carry(&s->endpoints[16 + (setup[4] & 0x0f)]); /* CLEAR_FEATURE(ENDPOINT_HALT) */
    }
}

static void transfer_done(void *token, vphone_usb_ip_result_t result, uint32_t length) {
    usb_ip_urb_t *urb = token;
    vphone_usb_ip_t *s = urb->server;
    usb_ip_endpoint_t *ep = &s->endpoints[urb->slot];
    bool moved = result == VPHONE_USB_IP_MOVED;
    if (!moved) length = 0;
    if (length > urb->length) length = urb->length;
    ep->active = NULL;
    s->active--;

    if (is_port_reset(urb)) end_reset(s);
    else if (moved && !s->closed && urb->slot == 0) control_moved(s, urb->setup);
    if (!urb->unlinked) {
        int32_t status = moved ? 0 : result == VPHONE_USB_IP_STALLED ? USB_IP_EPIPE : USB_IP_EPROTO;
        reply_submit(s, urb, status, length);
    } else if (urb->is_in && urb->slot != 0 && moved && !s->closed) {
        /* The device has sent this once and will not repeat it. A length of 0 counts too. */
        ep->carry = urb->data;
        ep->carry_len = length;
        ep->carry_off = 0;
        urb->data = NULL;
    }
    finish_urb(s, urb);
    if (!ep->starting) start_next(s, ep);
}

/* False if the device cannot take it now. */
static bool start_urb(vphone_usb_ip_t *s, usb_ip_urb_t *urb) {
    if (urb->slot != 0) {
        return s->ops.transfer(s->ctx, slot_address(urb->slot), urb->data, urb->length, transfer_done, urb);
    }
    if (is_port_reset(urb)) {
        s->resetting = true;
        bool started = s->ops.reset(s->ctx, transfer_done, urb); /* `urb` may be gone now */
        if (!started) s->resetting = false;
        return started;
    }
    return s->ops.control(s->ctx, urb->setup, urb->data, transfer_done, urb);
}

static void start_next(vphone_usb_ip_t *s, usb_ip_endpoint_t *ep) {
    ep->starting = true;
    while (ep->head && !ep->active && !s->paused && !s->closed && (!s->resetting || ep == &s->endpoints[0])) {
        usb_ip_urb_t *urb = ep->head;
        if (ep->carry) {
            uint32_t rest = ep->carry_len - ep->carry_off;
            uint32_t n = rest < urb->length ? rest : urb->length;
            memcpy(urb->data, ep->carry + ep->carry_off, n);
            ep->carry_off += n;
            if (ep->carry_off == ep->carry_len) drop_carry(ep);
            ep->head = urb->next;
            if (!ep->head) ep->tail = NULL;
            reply_submit(s, urb, 0, n);
            finish_urb(s, urb);
            continue;
        }
        usb_ip_urb_t *next = urb->next;
        ep->active = urb;
        s->active++;
        ep->head = next;
        if (!next) ep->tail = NULL;
        if (!start_urb(s, urb)) {
            ep->active = NULL;
            s->active--;
            urb->next = ep->head;
            ep->head = urb;
            if (!ep->tail) ep->tail = urb;
            break;
        }
    }
    ep->starting = false;
}

static void queue_urb(vphone_usb_ip_t *s, usb_ip_urb_t *urb) {
    usb_ip_endpoint_t *ep = &s->endpoints[urb->slot];
    if (urb->slot == 0) {
        uint32_t length = (uint32_t)urb->setup[6] | ((uint32_t)urb->setup[7] << 8);
        bool in = (urb->setup[0] & 0x80U) != 0;
        if (length > urb->length || (length > 0 && in != urb->is_in)) {
            reply_submit(s, urb, USB_IP_EINVAL, 0);
            finish_urb(s, urb);
            return;
        }
    }
    if (ep->tail) ep->tail->next = urb;
    else ep->head = urb;
    ep->tail = urb;
    if (!ep->starting) start_next(s, ep);
}

/* ---------- Requests from the client ---------- */

static bool handle_submit(vphone_usb_ip_t *s) {
    const uint8_t *h = s->header;
    uint32_t direction = rd32(h + 12);
    uint32_t number = rd32(h + 16);
    uint32_t length = rd32(h + 24);
    uint32_t packets = rd32(h + 32);
    /* Isochronous transfers are not supported, and the stream cannot be followed past a bad header. */
    if (number > 15 || direction > 1 || length > USB_IP_MAX_TRANSFER ||
        (packets != 0 && packets != UINT32_MAX) || s->open >= USB_IP_MAX_QUEUED ||
        s->open_bytes + length > USB_IP_MAX_OPEN_BYTES) {
        fprintf(stderr, "[USB/IP] closing the connection: bad request (ep=%u dir=%u len=%u packets=%u open=%u)\n",
                number, direction, length, packets, s->open);
        return false;
    }
    usb_ip_urb_t *urb = calloc(1, sizeof(*urb));
    if (!urb) return false;
    urb->data = calloc(1, length > 0 ? length : 1);
    if (!urb->data) {
        free(urb);
        return false;
    }
    urb->server = s;
    urb->seqnum = rd32(h + 4);
    urb->length = length;
    urb->is_in = direction == 1;
    urb->slot = (uint8_t)(number + (urb->is_in && number != 0 ? 16 : 0));
    memcpy(urb->setup, h + 40, sizeof(urb->setup));
    s->open++;
    s->open_bytes += length;
    if (!urb->is_in && length > 0) {
        s->incoming = urb;
        s->incoming_len = 0;
        s->phase = USB_IP_READ_DATA;
    } else {
        queue_urb(s, urb);
    }
    return true;
}

static void handle_unlink(vphone_usb_ip_t *s) {
    uint32_t seqnum = rd32(s->header + 4);
    uint32_t target = rd32(s->header + 20);
    for (int i = 0; i < USB_IP_ENDPOINTS; i++) {
        usb_ip_endpoint_t *ep = &s->endpoints[i];
        if (ep->active && ep->active->seqnum == target && !ep->active->unlinked) {
            ep->active->unlinked = true;
            reply_unlink(s, seqnum, USB_IP_ECONNRESET);
            if (s->ops.cancel) s->ops.cancel(s->ctx, slot_address((uint8_t)i));
            return;
        }
        for (usb_ip_urb_t *urb = ep->head, *prev = NULL; urb; prev = urb, urb = urb->next) {
            if (urb->seqnum != target) continue;
            if (prev) prev->next = urb->next;
            else ep->head = urb->next;
            if (ep->tail == urb) ep->tail = prev;
            finish_urb(s, urb);
            reply_unlink(s, seqnum, USB_IP_ECONNRESET);
            return;
        }
    }
    reply_unlink(s, seqnum, 0); /* already answered */
}

/* ---------- Device list and import ---------- */

static void encode_device(const vphone_usb_ip_device_t *d, uint8_t out[USB_IP_DEVICE_LEN]) {
    const uint8_t *dd = d->device_descriptor;
    memset(out, 0, USB_IP_DEVICE_LEN);
    (void)snprintf((char *)out, USB_IP_PATH_LEN, "/vphone/usb/%s", VPHONE_USB_IP_BUS_ID);
    (void)snprintf((char *)out + USB_IP_PATH_LEN, USB_IP_BUS_ID_LEN, "%s", VPHONE_USB_IP_BUS_ID);
    uint8_t *p = out + USB_IP_PATH_LEN + USB_IP_BUS_ID_LEN;
    wr32(p, 1);     /* bus number */
    wr32(p + 4, 1); /* device number */
    wr32(p + 8, dd[3] >= 0x03 ? USB_IP_SPEED_SUPER : USB_IP_SPEED_HIGH);
    wr16(p + 12, (uint16_t)(dd[8] | (dd[9] << 8)));
    wr16(p + 14, (uint16_t)(dd[10] | (dd[11] << 8)));
    wr16(p + 16, (uint16_t)(dd[12] | (dd[13] << 8)));
    p[18] = dd[4];
    p[19] = dd[5];
    p[20] = dd[6];
    p[21] = 0; /* not configured: the client picks the configuration */
    p[22] = dd[17];
    p[23] = d->config_len >= 9 ? d->config_descriptor[4] : 0;
}

/* Class, subclass, protocol and padding for each interface that encode_device() counted. */
static size_t encode_interfaces(const vphone_usb_ip_device_t *d, uint8_t *out) {
    uint32_t count = d->config_len >= 9 ? d->config_descriptor[4] : 0;
    memset(out, 0, (size_t)count * 4);
    uint32_t n = 0;
    for (uint32_t off = 0; off + 2 <= d->config_len && n < count;) {
        const uint8_t *desc = d->config_descriptor + off;
        if (desc[0] < 2 || off + desc[0] > d->config_len) break;
        if (desc[1] == 0x04 && desc[0] >= 9 && desc[3] == 0) {
            memcpy(out + n * 4, desc + 5, 3);
            n++;
        }
        off += desc[0];
    }
    return (size_t)count * 4;
}

static bool describe(vphone_usb_ip_t *s, vphone_usb_ip_device_t *device) {
    memset(device, 0, sizeof(*device));
    if (!s->ops.describe(s->ctx, device)) return false;
    if (device->config_len > sizeof(device->config_descriptor)) device->config_len = sizeof(device->config_descriptor);
    return true;
}

static void send_device_list(vphone_usb_ip_t *s) {
    vphone_usb_ip_device_t device;
    bool present = describe(s, &device);
    uint8_t count[4];
    wr32(count, present ? 1 : 0);
    reply_op(s, USB_IP_OP_REP_DEVLIST, USB_IP_ST_OK);
    s->ops.send(s->ctx, count, sizeof(count));
    if (!present) return;
    uint8_t body[USB_IP_DEVICE_LEN + 255 * 4];
    encode_device(&device, body);
    size_t length = USB_IP_DEVICE_LEN + encode_interfaces(&device, body + USB_IP_DEVICE_LEN);
    s->ops.send(s->ctx, body, length);
}

/* False: the client did not get the device. */
static bool claim_device(vphone_usb_ip_t *s) {
    vphone_usb_ip_claim_t claim = s->ops.claim(s->ctx);
    s->phase = claim == VPHONE_USB_IP_NOT_YET ? USB_IP_WAIT_CLAIM : USB_IP_READ_URB;
    if (claim == VPHONE_USB_IP_NOT_YET) return true;
    s->imported = claim == VPHONE_USB_IP_CLAIMED;
    reply_op(s, USB_IP_OP_REP_IMPORT, s->imported ? USB_IP_ST_OK : USB_IP_ST_DEV_BUSY);
    if (s->imported) s->ops.send(s->ctx, s->device, sizeof(s->device));
    return s->imported;
}

static bool import_device(vphone_usb_ip_t *s) {
    vphone_usb_ip_device_t device;
    if (strncmp((const char *)s->header, VPHONE_USB_IP_BUS_ID, USB_IP_BUS_ID_LEN) != 0 || !describe(s, &device)) {
        reply_op(s, USB_IP_OP_REP_IMPORT, USB_IP_ST_NODEV);
        return false;
    }
    encode_device(&device, s->device);
    return claim_device(s);
}

/* ---------- Public ---------- */

vphone_usb_ip_t *vphone_usb_ip_create(const vphone_usb_ip_ops_t *ops, void *ctx) {
    vphone_usb_ip_t *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->ops = *ops;
    s->ctx = ctx;
    return s;
}

/* A complete header is in: acts on it and says what comes next. */
static bool handle_header(vphone_usb_ip_t *s) {
    switch (s->phase) {
    case USB_IP_READ_OP: {
        uint16_t code = rd16(s->header + 2);
        if (code == USB_IP_OP_REQ_IMPORT) {
            s->phase = USB_IP_READ_BUS_ID;
            return true;
        }
        if (code == USB_IP_OP_REQ_DEVLIST) send_device_list(s);
        return false;
    }
    case USB_IP_READ_BUS_ID:
        return import_device(s);
    default: {
        uint32_t command = rd32(s->header);
        if (command == USB_IP_CMD_SUBMIT) return handle_submit(s);
        if (command == USB_IP_CMD_UNLINK) {
            handle_unlink(s);
            return true;
        }
        fprintf(stderr, "[USB/IP] closing the connection: unknown command %u\n", command);
        return false;
    }
    }
}

bool vphone_usb_ip_receive(vphone_usb_ip_t *s, const void *bytes, size_t length) {
    const uint8_t *p = bytes;
    while (length > 0) {
        if (s->closed || s->phase == USB_IP_WAIT_CLAIM) return false;
        if (s->phase == USB_IP_READ_DATA) {
            usb_ip_urb_t *urb = s->incoming;
            size_t want = urb->length - s->incoming_len;
            size_t n = length < want ? length : want;
            memcpy(urb->data + s->incoming_len, p, n);
            s->incoming_len += (uint32_t)n;
            p += n;
            length -= n;
            if (s->incoming_len == urb->length) {
                s->incoming = NULL;
                s->phase = USB_IP_READ_URB;
                queue_urb(s, urb);
            }
            continue;
        }
        size_t size = s->phase == USB_IP_READ_OP ? USB_IP_OP_HEADER_LEN
            : s->phase == USB_IP_READ_BUS_ID ? USB_IP_BUS_ID_LEN : USB_IP_URB_HEADER_LEN;
        size_t want = size - s->header_len;
        size_t n = length < want ? length : want;
        memcpy(s->header + s->header_len, p, n);
        s->header_len += n;
        p += n;
        length -= n;
        if (s->header_len < size) break;
        s->header_len = 0;
        if (!handle_header(s)) return false;
    }
    return !s->closed;
}

bool vphone_usb_ip_imported(const vphone_usb_ip_t *s) {
    return s->imported;
}

bool vphone_usb_ip_poll(vphone_usb_ip_t *s) {
    if (s->closed) return false;
    if (s->phase == USB_IP_WAIT_CLAIM) return claim_device(s);
    for (int i = 0; i < USB_IP_ENDPOINTS; i++) {
        if (!s->endpoints[i].starting) start_next(s, &s->endpoints[i]);
    }
    return true;
}

void vphone_usb_ip_pause(vphone_usb_ip_t *s, bool paused) {
    s->paused = paused;
    if (!paused && s->phase != USB_IP_WAIT_CLAIM) (void)vphone_usb_ip_poll(s);
}

void vphone_usb_ip_close(vphone_usb_ip_t *s) {
    s->closed = true;
    if (s->incoming) finish_urb(s, s->incoming);
    s->incoming = NULL;
    for (int i = 0; i < USB_IP_ENDPOINTS; i++) {
        usb_ip_endpoint_t *ep = &s->endpoints[i];
        while (ep->head) {
            usb_ip_urb_t *urb = ep->head;
            ep->head = urb->next;
            finish_urb(s, urb);
        }
        ep->tail = NULL;
        if (ep->active) ep->active->unlinked = true;
        drop_carry(ep);
    }
}

bool vphone_usb_ip_idle(const vphone_usb_ip_t *s) {
    return s->active == 0;
}

void vphone_usb_ip_destroy(vphone_usb_ip_t *s) {
    if (!s) return;
    vphone_usb_ip_close(s);
    free(s);
}

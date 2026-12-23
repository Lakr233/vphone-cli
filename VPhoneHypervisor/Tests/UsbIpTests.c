#include "../vphone_hv_usb_ip.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* The USB/IP protocol core against a device and a client that live in memory. */

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

typedef struct {
    bool                 used;
    uint8_t              endpoint;
    uint8_t              setup[8];
    uint8_t             *data;
    uint32_t             length;
    vphone_usb_ip_done_t done;
    void                *token;
} pending_t;

typedef struct {
    bool      absent, busy, not_yet, refuse, answer_at_once, stall_at_once, abort_on_cancel;
    int       claims, resets, cancels, configured;
    pending_t pending[32];
    uint8_t   out[1 << 20];
    size_t    out_len, out_off;
} world_t;

static world_t g_world;

static pending_t *pending_for(world_t *w, uint8_t endpoint) {
    return &w->pending[(endpoint & 0x0f) | (endpoint & 0x80 ? 16 : 0)];
}

static bool hold(world_t *w, uint8_t endpoint, const uint8_t *setup, uint8_t *data, uint32_t length,
                 vphone_usb_ip_done_t done, void *token) {
    if (w->refuse) return false;
    pending_t *p = pending_for(w, endpoint);
    CHECK(!p->used); /* never two transfers on one endpoint */
    if (w->stall_at_once) {
        done(token, VPHONE_USB_IP_STALLED, 0);
        return true;
    }
    if (w->answer_at_once) {
        if (data && (endpoint & 0x80)) memset(data, 'x', length);
        done(token, VPHONE_USB_IP_MOVED, length);
        return true;
    }
    *p = (pending_t){ .used = true, .endpoint = endpoint, .data = data, .length = length, .done = done, .token = token };
    if (setup) memcpy(p->setup, setup, 8);
    return true;
}

static void finish(uint8_t endpoint, vphone_usb_ip_result_t result, const char *text) {
    pending_t p = *pending_for(&g_world, endpoint);
    CHECK(p.used);
    pending_for(&g_world, endpoint)->used = false;
    uint32_t n = text ? (uint32_t)strlen(text) : p.length;
    if (text) {
        CHECK(n <= p.length);
        memcpy(p.data, text, n);
    }
    p.done(p.token, result, n);
}

static void op_send(void *ctx, const void *bytes, size_t length) {
    world_t *w = ctx;
    CHECK(w->out_len + length <= sizeof(w->out));
    memcpy(w->out + w->out_len, bytes, length);
    w->out_len += length;
}

static bool op_describe(void *ctx, vphone_usb_ip_device_t *out) {
    static const uint8_t k_device[18] = { 18, 1, 0, 2, 0, 0, 0, 64, 0xac, 5, 0xa8, 0x12, 1, 0x27, 1, 2, 3, 1 };
    static const uint8_t k_config[] = {
        9, 2, 41, 0, 2, 1, 5, 0xc0, 0xfa,
        9, 4, 0, 0, 2, 0xff, 0xfe, 2, 10, 7, 5, 1, 2, 0, 2, 0, 7, 5, 0x81, 2, 0, 2, 0,
        9, 4, 1, 0, 0, 2, 13, 0, 9,
    };
    if (((world_t *)ctx)->absent) return false;
    memcpy(out->device_descriptor, k_device, sizeof(k_device));
    memcpy(out->config_descriptor, k_config, sizeof(k_config));
    out->config_len = sizeof(k_config);
    return true;
}

static vphone_usb_ip_claim_t op_claim(void *ctx) {
    world_t *w = ctx;
    w->claims++;
    return w->not_yet ? VPHONE_USB_IP_NOT_YET : w->busy ? VPHONE_USB_IP_IN_USE : VPHONE_USB_IP_CLAIMED;
}

static bool op_control(void *ctx, const uint8_t setup[8], uint8_t *data, vphone_usb_ip_done_t done, void *token) {
    return hold(ctx, 0, setup, data, (uint32_t)setup[6] | ((uint32_t)setup[7] << 8), done, token);
}

static bool op_transfer(void *ctx, uint8_t endpoint, uint8_t *data, uint32_t length,
                        vphone_usb_ip_done_t done, void *token) {
    CHECK((endpoint & 0x0f) != 0);
    return hold(ctx, endpoint, NULL, data, length, done, token);
}

static bool op_reset(void *ctx, vphone_usb_ip_done_t done, void *token) {
    ((world_t *)ctx)->resets++;
    return hold(ctx, 0, NULL, NULL, 0, done, token);
}

static void op_cancel(void *ctx, uint8_t endpoint) {
    world_t *w = ctx;
    w->cancels++;
    if (w->abort_on_cancel) finish(endpoint, VPHONE_USB_IP_ABORTED, NULL);
}

static void op_configured(void *ctx, uint8_t value) {
    ((world_t *)ctx)->configured = value;
}

static const vphone_usb_ip_ops_t k_ops = {
    .send = op_send, .describe = op_describe, .claim = op_claim, .control = op_control,
    .transfer = op_transfer, .reset = op_reset, .cancel = op_cancel, .configured = op_configured,
};

/* ---------- The client ---------- */

static void put32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v >> 24); p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v;
}

static uint32_t get32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static const uint8_t *take(size_t length) {
    CHECK(g_world.out_len - g_world.out_off >= length);
    const uint8_t *p = g_world.out + g_world.out_off;
    g_world.out_off += length;
    return p;
}

static bool nothing_sent(void) {
    return g_world.out_off == g_world.out_len;
}

static vphone_usb_ip_t *fresh(void) {
    memset(&g_world, 0, sizeof(g_world));
    g_world.configured = -1;
    vphone_usb_ip_t *s = vphone_usb_ip_create(&k_ops, &g_world);
    CHECK(s);
    return s;
}

static bool ask_for(vphone_usb_ip_t *s, const char *bus_id) {
    uint8_t request[40] = { 0x01, 0x11, 0x80, 0x03 };
    strncpy((char *)request + 8, bus_id, 31);
    return vphone_usb_ip_receive(s, request, sizeof(request));
}

static uint32_t import_answer(const vphone_usb_ip_t *s, bool open) {
    const uint8_t *h = take(8);
    CHECK(h[2] == 0 && h[3] == 3);
    uint32_t status = get32(h + 4);
    CHECK(open == (status == 0) && open == vphone_usb_ip_imported(s));
    if (status == 0) {
        const uint8_t *d = take(312);
        CHECK(strcmp((const char *)d + 256, "1-1") == 0 && get32(d + 296) == 3);
        CHECK(d[300] == 0x05 && d[301] == 0xac && d[302] == 0x12 && d[303] == 0xa8 && d[311] == 2);
    }
    CHECK(nothing_sent());
    return status;
}

static uint32_t import(vphone_usb_ip_t *s, const char *bus_id) {
    return import_answer(s, ask_for(s, bus_id));
}

static vphone_usb_ip_t *imported(void) {
    vphone_usb_ip_t *s = fresh();
    CHECK(import(s, "1-1") == 0);
    return s;
}

static bool submit(vphone_usb_ip_t *s, uint32_t seq, uint32_t endpoint, bool in, const uint8_t *setup,
                   const char *data, uint32_t length) {
    uint8_t h[48] = { 0 };
    put32(h, 1);
    put32(h + 4, seq);
    put32(h + 12, in ? 1 : 0);
    put32(h + 16, endpoint);
    put32(h + 24, length);
    if (setup) memcpy(h + 40, setup, 8);
    bool ok = vphone_usb_ip_receive(s, h, sizeof(h));
    return ok && data ? vphone_usb_ip_receive(s, data, length) : ok;
}

static void unlink_request(vphone_usb_ip_t *s, uint32_t seq, uint32_t target) {
    uint8_t h[48] = { 0 };
    put32(h, 2);
    put32(h + 4, seq);
    put32(h + 20, target);
    CHECK(vphone_usb_ip_receive(s, h, sizeof(h)));
}

static void expect_unlinked(uint32_t seq, int32_t status) {
    const uint8_t *h = take(48);
    CHECK(get32(h) == 4 && get32(h + 4) == seq && (int32_t)get32(h + 20) == status);
}

static void expect_reply(uint32_t seq, int32_t status, uint32_t actual, const char *data) {
    const uint8_t *h = take(48);
    CHECK(get32(h) == 3 && get32(h + 4) == seq);
    CHECK((int32_t)get32(h + 20) == status && get32(h + 24) == actual);
    if (data) CHECK(memcmp(take(actual), data, actual) == 0);
}

static void end(vphone_usb_ip_t *s) {
    CHECK(nothing_sent());
    vphone_usb_ip_close(s);
    CHECK(vphone_usb_ip_idle(s));
    vphone_usb_ip_destroy(s);
}

/* ---------- Tests ---------- */

static void test_device_list(void) {
    static const uint8_t k_request[8] = { 0x01, 0x11, 0x80, 0x05 };
    vphone_usb_ip_t *s = fresh();
    CHECK(vphone_usb_ip_receive(s, k_request, 5)); /* in two pieces */
    CHECK(!vphone_usb_ip_receive(s, k_request + 5, 3));
    CHECK(get32(take(8) + 4) == 0 && get32(take(4)) == 1);
    CHECK(strcmp((const char *)take(312), "/vphone/usb/1-1") == 0);
    const uint8_t *interfaces = take(8);
    CHECK(memcmp(interfaces, "\xff\xfe\x02\x00\x02\x0d\x00\x00", 8) == 0);
    end(s);

    s = fresh();
    g_world.absent = true;
    CHECK(!vphone_usb_ip_receive(s, k_request, 8));
    CHECK(get32(take(8) + 4) == 0 && get32(take(4)) == 0);
    end(s);
}

static void test_import(void) {
    vphone_usb_ip_t *s = fresh();
    CHECK(import(s, "1-2") == 4 && g_world.claims == 0);
    end(s);
    s = fresh();
    g_world.absent = true;
    CHECK(import(s, "1-1") == 4);
    end(s);
    s = fresh();
    g_world.busy = true;
    CHECK(import(s, "1-1") == 2);
    end(s);
    s = imported();
    CHECK(g_world.claims == 1);
    end(s);
}

static void test_claim_that_takes_time(void) {
    vphone_usb_ip_t *s = fresh();
    g_world.not_yet = true;
    CHECK(ask_for(s, "1-1") && vphone_usb_ip_poll(s));
    vphone_usb_ip_pause(s, false);
    CHECK(g_world.claims == 2 && nothing_sent() && !vphone_usb_ip_imported(s));
    g_world.not_yet = false;
    g_world.absent = true; /* the device is not described a second time */
    CHECK(import_answer(s, vphone_usb_ip_poll(s)) == 0 && g_world.claims == 3);
    CHECK(vphone_usb_ip_poll(s) && g_world.claims == 3 && nothing_sent());
    CHECK(submit(s, 1, 1, true, NULL, NULL, 8));
    finish(0x81, VPHONE_USB_IP_MOVED, "ok");
    expect_reply(1, 0, 2, "ok");
    end(s);

    s = fresh();
    g_world.not_yet = true;
    CHECK(ask_for(s, "1-1"));
    g_world.not_yet = false;
    g_world.busy = true;
    CHECK(import_answer(s, vphone_usb_ip_poll(s)) == 2);
    end(s);

    s = fresh(); /* a client that does not wait for its answer */
    g_world.not_yet = true;
    CHECK(ask_for(s, "1-1") && !vphone_usb_ip_receive(s, "x", 1));
    end(s);

    s = fresh();
    g_world.not_yet = true;
    CHECK(ask_for(s, "1-1"));
    vphone_usb_ip_close(s);
    CHECK(!vphone_usb_ip_poll(s) && g_world.claims == 1);
    end(s);
}

static void test_control(void) {
    static const uint8_t k_get[8] = { 0x80, 6, 0, 1, 0, 0, 18, 0 };
    static const uint8_t k_set_config[8] = { 0, 9, 1, 0, 0, 0, 0, 0 };
    static const uint8_t k_port_reset[8] = { 0x23, 3, 4, 0, 1, 0, 0, 0 };
    vphone_usb_ip_t *s = imported();
    CHECK(submit(s, 1, 0, true, k_get, NULL, 18));
    CHECK(submit(s, 2, 0, true, k_get, NULL, 18)); /* waits for the first */
    CHECK(memcmp(g_world.pending[0].setup, k_get, 8) == 0 && nothing_sent());
    finish(0, VPHONE_USB_IP_MOVED, "eighteen");
    expect_reply(1, 0, 8, "eighteen");
    finish(0, VPHONE_USB_IP_STALLED, NULL);
    expect_reply(2, -32, 0, NULL);

    CHECK(submit(s, 3, 0, false, k_set_config, NULL, 0));
    CHECK(g_world.configured == -1);
    finish(0, VPHONE_USB_IP_MOVED, NULL);
    CHECK(g_world.configured == 1);
    expect_reply(3, 0, 0, NULL);

    CHECK(submit(s, 4, 0, false, k_port_reset, NULL, 0));
    CHECK(g_world.resets == 1);
    finish(0, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(4, 0, 0, NULL);

    /* A setup packet that asks for more than the request has room for never reaches the device. */
    CHECK(submit(s, 5, 0, true, k_get, NULL, 8));
    expect_reply(5, -22, 0, NULL);
    end(s);
}

static const uint8_t k_reset[8] = { 0x23, 3, 4, 0, 1, 0, 0, 0 };

static void test_answers_inside_the_callback(void) {
    static const uint8_t k_get[8] = { 0x80, 6, 0, 1, 0, 0, 4, 0 };
    vphone_usb_ip_t *s = imported();
    g_world.answer_at_once = true;
    CHECK(submit(s, 1, 0, true, k_get, NULL, 4));
    expect_reply(1, 0, 4, "\0\0\0\0");
    CHECK(submit(s, 2, 0, false, k_reset, NULL, 0) && g_world.resets == 1);
    expect_reply(2, 0, 0, NULL);
    CHECK(submit(s, 3, 1, true, NULL, NULL, 2)); /* the reset is over: endpoints work again */
    expect_reply(3, 0, 2, "xx");
    g_world.stall_at_once = true;
    CHECK(submit(s, 4, 9, true, NULL, NULL, 2));
    expect_reply(4, -32, 0, NULL);
    CHECK(submit(s, 5, 9, false, NULL, "ab", 2));
    expect_reply(5, -32, 0, NULL);
    CHECK(submit(s, 6, 0, true, k_get, NULL, 4));
    expect_reply(6, -32, 0, NULL);
    end(s);
}

static void test_reset_with_requests_open(void) {
    vphone_usb_ip_t *s = imported();
    CHECK(submit(s, 1, 1, true, NULL, NULL, 16));
    CHECK(submit(s, 2, 1, true, NULL, NULL, 16));
    CHECK(submit(s, 3, 2, true, NULL, NULL, 16));
    unlink_request(s, 4, 1);
    expect_unlinked(4, -104);
    CHECK(submit(s, 5, 0, false, k_reset, NULL, 0));
    finish(0x81, VPHONE_USB_IP_MOVED, "stale"); /* ends during the reset */
    finish(0x82, VPHONE_USB_IP_ABORTED, NULL);
    expect_reply(3, -71, 0, NULL);
    CHECK(submit(s, 6, 3, false, NULL, "late", 4));
    CHECK(!pending_for(&g_world, 0x81)->used && !pending_for(&g_world, 0x03)->used); /* nothing starts */
    finish(0, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(6, -71, 0, NULL);
    expect_reply(2, -71, 0, NULL);
    expect_reply(5, 0, 0, NULL);
    CHECK(submit(s, 7, 1, true, NULL, NULL, 16));
    finish(0x81, VPHONE_USB_IP_MOVED, "fresh");
    expect_reply(7, 0, 5, "fresh");

    g_world.refuse = true; /* a reset the device cannot do now does not block the rest for good */
    CHECK(submit(s, 8, 0, false, k_reset, NULL, 0));
    g_world.refuse = false;
    CHECK(submit(s, 9, 1, true, NULL, NULL, 16));
    CHECK(vphone_usb_ip_poll(s));
    finish(0x81, VPHONE_USB_IP_ABORTED, NULL);
    expect_reply(9, -71, 0, NULL);
    finish(0, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(8, 0, 0, NULL);
    end(s);
}

static void test_transfers(void) {
    vphone_usb_ip_t *s = imported();
    CHECK(submit(s, 1, 1, true, NULL, NULL, 64));
    CHECK(submit(s, 2, 1, false, NULL, "abc", 3)); /* the other direction does not wait */
    CHECK(memcmp(pending_for(&g_world, 0x01)->data, "abc", 3) == 0);
    finish(0x01, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(2, 0, 3, NULL);
    CHECK(submit(s, 3, 1, false, NULL, "", 0)); /* zero length packet */
    finish(0x01, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(3, 0, 0, NULL);
    finish(0x81, VPHONE_USB_IP_MOVED, "short");
    expect_reply(1, 0, 5, "short");
    CHECK(submit(s, 4, 3, true, NULL, NULL, 8));
    finish(0x83, VPHONE_USB_IP_ABORTED, NULL);
    expect_reply(4, -71, 0, NULL);
    end(s);
}

static void test_order_on_one_endpoint(void) {
    static const char *k_words[8] = { "a", "bb", "ccc", "d", "ee", "fff", "g", "hh" };
    vphone_usb_ip_t *s = imported();
    for (uint32_t i = 0; i < 8; i++) CHECK(submit(s, 1 + i, 2, true, NULL, NULL, 32 + i));
    for (uint32_t i = 0; i < 8; i++) {
        CHECK(pending_for(&g_world, 0x82)->length == 32 + i);
        finish(0x82, VPHONE_USB_IP_MOVED, k_words[i]);
        expect_reply(1 + i, 0, (uint32_t)strlen(k_words[i]), k_words[i]);
    }
    end(s);
}

static void test_not_now_and_pause(void) {
    vphone_usb_ip_t *s = imported();
    g_world.refuse = true;
    CHECK(submit(s, 1, 1, true, NULL, NULL, 8));
    CHECK(submit(s, 2, 1, true, NULL, NULL, 8));
    g_world.refuse = false;
    vphone_usb_ip_pause(s, true);
    vphone_usb_ip_poll(s);
    CHECK(!pending_for(&g_world, 0x81)->used);
    vphone_usb_ip_pause(s, false);
    finish(0x81, VPHONE_USB_IP_MOVED, "one");
    finish(0x81, VPHONE_USB_IP_MOVED, "two");
    expect_reply(1, 0, 3, "one");
    expect_reply(2, 0, 3, "two");

    /* A device that answers inside the callback, with a queue behind it. */
    g_world.refuse = true;
    for (uint32_t i = 0; i < 200; i++) CHECK(submit(s, 10 + i, 1, false, NULL, "x", 1));
    g_world.refuse = false;
    g_world.answer_at_once = true;
    vphone_usb_ip_poll(s);
    for (uint32_t i = 0; i < 200; i++) expect_reply(10 + i, 0, 1, NULL);
    end(s);
}

static void test_unlink(void) {
    vphone_usb_ip_t *s = imported();
    CHECK(submit(s, 1, 1, true, NULL, NULL, 64));
    CHECK(submit(s, 2, 1, true, NULL, NULL, 64));
    CHECK(submit(s, 3, 1, true, NULL, NULL, 4));
    unlink_request(s, 4, 2); /* still queued: never reaches the device */
    expect_unlinked(4, -104);
    CHECK(g_world.cancels == 0);
    unlink_request(s, 5, 1); /* on the device, which finishes it all the same */
    expect_unlinked(5, -104);
    CHECK(g_world.cancels == 1 && nothing_sent());
    unlink_request(s, 6, 1);
    expect_unlinked(6, 0);
    finish(0x81, VPHONE_USB_IP_MOVED, "kept data"); /* goes to the next reads, not to request 1 */
    expect_reply(3, 0, 4, "kept");
    CHECK(submit(s, 7, 1, true, NULL, NULL, 64));
    expect_reply(7, 0, 5, " data");
    CHECK(!pending_for(&g_world, 0x81)->used);

    CHECK(submit(s, 20, 1, true, NULL, NULL, 64)); /* a zero length packet is kept too */
    unlink_request(s, 21, 20);
    expect_unlinked(21, -104);
    finish(0x81, VPHONE_USB_IP_MOVED, "");
    CHECK(submit(s, 22, 1, true, NULL, NULL, 64));
    expect_reply(22, 0, 0, NULL);

    static const uint8_t k_clear_halt[8] = { 2, 1, 0, 0, 0x81, 0, 0, 0 };
    CHECK(submit(s, 23, 1, true, NULL, NULL, 64)); /* what the endpoint had is gone with its halt */
    unlink_request(s, 24, 23);
    expect_unlinked(24, -104);
    finish(0x81, VPHONE_USB_IP_MOVED, "old");
    CHECK(submit(s, 25, 0, false, k_clear_halt, NULL, 0));
    finish(0, VPHONE_USB_IP_MOVED, NULL);
    expect_reply(25, 0, 0, NULL);
    CHECK(submit(s, 26, 1, true, NULL, NULL, 64));
    finish(0x81, VPHONE_USB_IP_MOVED, "new");
    expect_reply(26, 0, 3, "new");

    g_world.abort_on_cancel = true;
    CHECK(submit(s, 8, 1, true, NULL, NULL, 64));
    CHECK(submit(s, 9, 1, true, NULL, NULL, 64));
    unlink_request(s, 10, 8);
    expect_unlinked(10, -104);
    finish(0x81, VPHONE_USB_IP_MOVED, "next");
    expect_reply(9, 0, 4, "next");
    end(s);
}

static void test_bad_requests(void) {
    vphone_usb_ip_t *s = imported();
    CHECK(!submit(s, 1, 16, true, NULL, NULL, 8));
    end(s);
    s = imported();
    CHECK(!submit(s, 1, 1, true, NULL, NULL, 0x7fffffff));
    end(s);
    s = imported();
    uint8_t unknown[48] = { 0, 0, 0, 9 };
    CHECK(!vphone_usb_ip_receive(s, unknown, sizeof(unknown)));
    end(s);
    s = imported();
    g_world.refuse = true;
    uint32_t open = 0;
    while (submit(s, 1 + open, 1, true, NULL, NULL, 8)) CHECK(++open <= 256);
    CHECK(open == 256);
    end(s);
    s = imported();
    g_world.refuse = true;
    for (open = 0; submit(s, 1 + open, 1, true, NULL, NULL, 1024 * 1024); open++) CHECK(open < 64);
    CHECK(open == 64); /* 64 MiB together */
    end(s);
    s = imported();
    CHECK(!submit(s, 1, 1, true, NULL, NULL, 1024 * 1024 + 1));
    end(s);
}

static void test_close_with_a_transfer_on_the_device(void) {
    vphone_usb_ip_t *s = imported();
    CHECK(submit(s, 1, 1, true, NULL, NULL, 8));
    CHECK(submit(s, 2, 1, true, NULL, NULL, 8));
    CHECK(submit(s, 3, 1, false, NULL, NULL, 8)); /* its data never comes */
    vphone_usb_ip_close(s);
    CHECK(!vphone_usb_ip_idle(s));
    CHECK(!vphone_usb_ip_receive(s, "x", 1));
    finish(0x81, VPHONE_USB_IP_MOVED, "late");
    CHECK(vphone_usb_ip_idle(s) && nothing_sent() && !pending_for(&g_world, 0x81)->used);
    vphone_usb_ip_destroy(s);
}

int main(void) {
    test_device_list();
    test_import();
    test_claim_that_takes_time();
    test_control();
    test_answers_inside_the_callback();
    test_reset_with_requests_open();
    test_transfers();
    test_order_on_one_endpoint();
    test_not_now_and_pause();
    test_unlink();
    test_bad_requests();
    test_close_with_a_transfer_on_the_device();
    printf("USB/IP protocol tests passed\n");
    return 0;
}

/* Include the source so the private DER parser is exercised and instrumented,
 * without exporting test hooks or linking an uninstrumented static library. */
#include "../vphone_hv_fw.c"

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

typedef struct { uint8_t bytes[4096]; size_t len; } bytes_t;

static void append(bytes_t *b, const void *data, size_t len) {
    CHECK(len <= sizeof(b->bytes) - b->len);
    if (len) memcpy(b->bytes + b->len, data, len);
    b->len += len;
}

static void byte(bytes_t *b, uint8_t value) { append(b, &value, 1); }
static void join(bytes_t *b, bytes_t other) { append(b, other.bytes, other.len); }

static bytes_t wrap(uint8_t tag, bytes_t value) {
    bytes_t b = {0};
    byte(&b, tag);
    if (value.len < 128) byte(&b, (uint8_t)value.len);
    else if (value.len < 256) { byte(&b, 0x81); byte(&b, (uint8_t)value.len); }
    else { byte(&b, 0x82); byte(&b, (uint8_t)(value.len >> 8)); byte(&b, (uint8_t)value.len); }
    join(&b, value);
    return b;
}

static bytes_t text(uint8_t tag, const char *value) {
    bytes_t b = {0};
    append(&b, value, strlen(value));
    return wrap(tag, b);
}

static bytes_t property(const char *name, bytes_t value) {
    bytes_t b = text(0x16, name);
    join(&b, value);
    b = wrap(0x30, b);
    bytes_t result = {0};
    uint32_t number = 0;
    for (size_t i = 0; i < 4; i++) number = (number << 8) | (uint8_t)name[i];
    byte(&result, 0xff);
    for (int shift = 28; shift >= 0; shift -= 7)
        byte(&result, (uint8_t)(((number >> shift) & 0x7f) | (shift ? 0x80 : 0)));
    /* Reuse the length encoding, enclosing the complete SEQUENCE. */
    bytes_t envelope = wrap(0x04, b);
    append(&result, envelope.bytes + 1, envelope.len - 1);
    return result;
}

enum variant { VALID, DUP_LOVE, DUP_MANP, DUP_MANB, DUP_MANIFEST,
               WRONG_SCOPE, MISSING_LOVE, WRONG_TYPE, BAD_SIBLING };

static bytes_t im4p(bytes_t payload) {
    bytes_t b = text(0x16, "IM4P");
    join(&b, text(0x16, "krnl"));
    join(&b, text(0x16, "synthetic"));
    join(&b, wrap(0x04, payload));
    return wrap(0x30, b);
}

static bytes_t image(enum variant variant, bytes_t love, bytes_t payload) {
    bytes_t prop = property("love", love), manp = {0};
    if (variant != MISSING_LOVE && variant != WRONG_SCOPE) join(&manp, prop);
    if (variant == DUP_LOVE) join(&manp, prop);
    if (variant == BAD_SIBLING) byte(&manp, 0xff);
    manp = property("MANP", wrap(0x31, manp));
    bytes_t manb = manp;
    if (variant == DUP_MANP) join(&manb, manp);
    if (variant == WRONG_SCOPE) join(&manb, prop);
    manb = property("MANB", wrap(0x31, manb));
    bytes_t body = manb;
    if (variant == DUP_MANB) join(&body, manb);
    bytes_t im4m = text(0x16, "IM4M");
    const uint8_t version[] = {0x02, 0x01, 0x00};
    append(&im4m, version, sizeof(version));
    join(&im4m, wrap(0x31, body));
    im4m = wrap(0xa0, wrap(0x30, im4m));
    bytes_t img4 = text(0x16, "IMG4");
    join(&img4, im4p(payload));
    join(&img4, im4m);
    if (variant == DUP_MANIFEST) join(&img4, im4m);
    return wrap(0x30, img4);
}

static void test_der(void) {
    const struct { uint8_t bytes[12]; size_t len; } invalid[] = {
        {{0x04}, 1}, {{0x04, 0x80}, 2}, {{0x04, 0x81}, 2},
        {{0x04, 0x81, 0x01, 0x00}, 4}, {{0x04, 0x82, 0x00, 0x80}, 4},
        {{0x04, 0x89}, 2}, {{0x04, 0x88, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff}, 10},
        {{0xff, 0x80, 0x1f, 0x00}, 4}, {{0xff, 0x1e, 0x00}, 3},
        {{0xff, 0x81}, 2}, {{0xff, 0x90, 0x80, 0x80, 0x80, 0x00, 0x00}, 7},
        {{0x04, 0x02, 0x01}, 3},
    };
    der_tlv_t tlv;
    for (size_t i = 0; i < sizeof(invalid) / sizeof(*invalid); i++)
        CHECK(!parse_tlv(invalid[i].bytes, invalid[i].len, 0, &tlv));
    CHECK(!parse_tlv(NULL, 0, 0, &tlv));
    CHECK(!parse_tlv(NULL, 1, SIZE_MAX, &tlv));
    const size_t lengths[] = {0, 127, 128, 255, 256};
    for (size_t i = 0; i < sizeof(lengths) / sizeof(*lengths); i++) {
        bytes_t payload = {.len = lengths[i]}, b = wrap(0x04, payload);
        CHECK(parse_tlv(b.bytes, b.len, 0, &tlv));
        CHECK(tlv.val_len == lengths[i] && tlv.end_off == b.len);
        CHECK(!parse_tlv(b.bytes, b.len - 1, 0, &tlv));
    }
    const uint8_t max_tag[] = {0xff, 0x8f, 0xff, 0xff, 0xff, 0x7f, 0x00};
    CHECK(parse_tlv(max_tag, sizeof(max_tag), 0, &tlv) && tlv.number == UINT32_MAX);
    puts("PASS DER lengths, tags and parent bounds");
}

static void write_image(const char *path, bytes_t b) {
    FILE *f = fopen(path, "wb");
    CHECK(f && fwrite(b.bytes, 1, b.len, f) == b.len && fclose(f) == 0);
}

static bytes_t snapshot(vphone_dt_node_t *node) {
    bytes_t b = {0};
    CHECK(vphone_dt_serialize(node, NULL) <= sizeof(b.bytes));
    b.len = vphone_dt_serialize(node, b.bytes);
    return b;
}

static void check_unchanged(vphone_dt_node_t *node, bytes_t before) {
    bytes_t after = snapshot(node);
    CHECK(after.len == before.len && !memcmp(after.bytes, before.bytes, before.len));
}

static void test_forwarding(const char *path, bytes_t valid, bytes_t payload) {
    vphone_dt_node_t *chosen = calloc(1, sizeof(*chosen));
    CHECK(chosen);
    vphone_dt_set_prop(chosen, "name", "chosen", sizeof("chosen"));
    chosen->children = calloc(1, sizeof(*chosen->children));
    CHECK(chosen->children);
    chosen->nchildren = 1;
    vphone_dt_set_prop(&chosen->children[0], "name", "memory-map", sizeof("memory-map"));
    vphone_dt_set_prop(&chosen->children[0], "sentinel", "keep", sizeof("keep"));
    bytes_t sibling = snapshot(&chosen->children[0]);
    bytes_t original = snapshot(chosen);
    write_image(path, valid);
    CHECK(vphone_fw_forward_manifest_love(path, chosen));
    vphone_dt_node_t *manifest = vphone_dt_find(chosen, "manifest-properties");
    uint32_t len = 0;
    const uint8_t *love = vphone_dt_prop(manifest, "love", &len);
    CHECK(love && len == sizeof("test-version") && !memcmp(love, "test-version", len));
    CHECK(chosen->nchildren == 2);
    check_unchanged(vphone_dt_find(chosen, "memory-map"), sibling);
    bytes_t once = snapshot(chosen);
    CHECK(vphone_fw_forward_manifest_love(path, chosen));
    check_unchanged(chosen, once);
    vphone_dt_set_prop(manifest, "love", "old", sizeof("old"));
    CHECK(vphone_fw_forward_manifest_love(path, chosen));
    check_unchanged(chosen, once);

    for (enum variant v = DUP_LOVE; v <= BAD_SIBLING; v++) {
        bytes_t value = text(v == WRONG_TYPE ? 0x16 : 0x04, "test-version");
        write_image(path, image(v, value, payload));
        CHECK(!vphone_fw_forward_manifest_love(path, chosen));
        check_unchanged(chosen, once);
    }
    write_image(path, im4p(payload));
    CHECK(!vphone_fw_forward_manifest_love(path, chosen));
    check_unchanged(chosen, once);
    write_image(path, payload);
    CHECK(!vphone_fw_forward_manifest_love(path, chosen));
    check_unchanged(chosen, once);
    vphone_dt_remove_child(chosen, "manifest-properties");
    CHECK(!vphone_fw_forward_manifest_love(path, chosen));
    check_unchanged(chosen, original);
    vphone_dt_free(chosen);
    puts("PASS LOVE creation, replacement, idempotence and unchanged invalid inputs");
}

static void test_manifest(bytes_t valid) {
    der_tlv_t love;
    CHECK(manifest_love(valid.bytes, valid.len, &love));
    CHECK(love.val_len == strlen("test-version"));
    CHECK(!memcmp(valid.bytes + love.val_off, "test-version", love.val_len));
    for (size_t n = 0; n < valid.len; n++) {
        uint8_t *cut = malloc(n ? n : 1);
        CHECK(cut);
        memcpy(cut, valid.bytes, n);
        CHECK(!manifest_love(cut, n, &love));
        free(cut);
    }
    byte(&valid, 0);
    CHECK(!manifest_love(valid.bytes, valid.len, &love));
    bytes_t empty = {0};
    const char *bad_values[] = {"", "has space", "\x7f"};
    for (size_t i = 0; i < sizeof(bad_values) / sizeof(*bad_values); i++) {
        bytes_t b = image(VALID, text(0x04, bad_values[i]), empty);
        CHECK(!manifest_love(b.bytes, b.len, &love));
    }
    puts("PASS manifest truncation, trailing bytes and invalid strings");
}

static void test_payload(const char *path) {
    const size_t lengths[] = {1, 127, 128, 255, 256};
    for (size_t i = 0; i < sizeof(lengths) / sizeof(*lengths); i++) {
        bytes_t payload = {.len = lengths[i]};
        memset(payload.bytes, 0x5a, payload.len);
        bytes_t containers[] = {payload, im4p(payload), image(VALID, text(0x04, "test-version"), payload)};
        for (size_t j = 0; j < sizeof(containers) / sizeof(*containers); j++) {
            write_image(path, containers[j]);
            size_t len = 0;
            uint8_t *loaded = vphone_fw_load_raw_or_im4p(path, &len);
            CHECK(loaded && len == payload.len && !memcmp(loaded, payload.bytes, len));
            free(loaded);
        }
    }
    puts("PASS raw, IM4P and IMG4 payload extraction across DER length boundaries");
}

int main(void) {
    char path[] = "/tmp/vphone-manifest-love-XXXXXX";
    int fd = mkstemp(path);
    CHECK(fd >= 0 && close(fd) == 0);
    bytes_t payload = {.bytes = {0x01, 0x02, 0x03}, .len = 3};
    bytes_t valid = image(VALID, text(0x04, "test-version"), payload);
    test_der();
    test_manifest(valid);
    test_forwarding(path, valid, payload);
    test_payload(path);
    CHECK(unlink(path) == 0);
    return 0;
}

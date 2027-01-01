/* Include the source directly so DeviceTree parsing, template resolution and
 * serialization are exercised under ASan+UBSan without linking libvphone_hv.a. */
#include "../vphone_hv_fw.c"

#define CHECK(condition) do { \
    if (!(condition)) { fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #condition); abort(); } \
} while (0)

typedef struct { uint8_t bytes[8192]; size_t len; } dt_buf_t;

static void dt_put(dt_buf_t *b, const void *data, size_t n) {
    CHECK(n <= sizeof(b->bytes) - b->len);
    if (n) memcpy(b->bytes + b->len, data, n);
    b->len += n;
}

static void dt_put_u32(dt_buf_t *b, uint32_t v) { dt_put(b, &v, 4); }

static void dt_put_prop(dt_buf_t *b, const char *name, const void *val, uint32_t len, bool is_tpl) {
    char field[32] = {0};
    snprintf(field, sizeof(field), "%s", name);
    dt_put(b, field, 32);
    uint32_t raw_len = len | (is_tpl ? 0x80000000U : 0U);
    dt_put_u32(b, raw_len);
    if (len) dt_put(b, val, len);
    uint32_t pad = VPHONE_ALIGN4(len) - len;
    uint8_t zeros[4] = {0};
    if (pad) dt_put(b, zeros, pad);
}

static void dt_put_str_prop(dt_buf_t *b, const char *name, const char *val, bool is_tpl) {
    dt_put_prop(b, name, val, (uint32_t)strlen(val) + 1U, is_tpl);
}

static dt_buf_t build_fixture_dt(void) {
    dt_buf_t b = {0};

    /* Root node: device-tree (8 props, 3 children: chosen, arm-io, product) */
    dt_put_u32(&b, 8U);
    dt_put_u32(&b, 3U);
    dt_put_str_prop(&b, "name", "device-tree", false);
    dt_put_str_prop(&b, "serial-number", "vphone-1337", false);
    dt_put_str_prop(&b, "model-number", "syscfg/Mod#/0x20,zeroes/0x20", true);
    dt_put_str_prop(&b, "region-info", "syscfg/Regn/0x20,zeroes/0x20", true);
    dt_put_str_prop(&b, "regulatory-model-number", "syscfg/RMd#/0x20", true);
    dt_put_str_prop(&b, "country-of-origin", "syscfg/Coor", true);
    dt_put_str_prop(&b, "config-number", "syscfg/CFG#/0x40,zeroes/0x40", true);
    dt_put_str_prop(&b, "mlb-serial-number", "syscfg/MLB#/0x20,zeroes/0x20", true);

    /* Child 1: chosen (5 props, 0 children) */
    dt_put_u32(&b, 5U);
    dt_put_u32(&b, 0U);
    dt_put_str_prop(&b, "name", "chosen", false);
    dt_put_str_prop(&b, "software-bundle-version", "syscfg/SBVr/0x10,zeroes/0x10", true);
    dt_put_str_prop(&b, "software-behavior", "syscfg/SwBh/0x10,zeroes/0x10", true);
    dt_put_str_prop(&b, "mac-address-wifi0", "macaddr/wifiaddr,syscfg/WMac/6", true);
    dt_put_str_prop(&b, "serial-template", "syscfg/SrNm/0x20,zeroes/0x20", true);

    /* Child 2: arm-io (1 prop, 1 child: bluetooth) */
    dt_put_u32(&b, 1U);
    dt_put_u32(&b, 1U);
    dt_put_str_prop(&b, "name", "arm-io", false);

    /* arm-io/bluetooth (2 props, 0 children) */
    dt_put_u32(&b, 2U);
    dt_put_u32(&b, 0U);
    dt_put_str_prop(&b, "name", "bluetooth", false);
    dt_put_str_prop(&b, "local-mac-address", "syscfg/BMac/6,zeroes/6", true);

    /* Child 3: product (7 props, 0 children) */
    dt_put_u32(&b, 7U);
    dt_put_u32(&b, 0U);
    dt_put_str_prop(&b, "name", "product", false);
    dt_put_str_prop(&b, "str-good", "syscfg/Nope,string/0x10/hello", true);
    dt_put_str_prop(&b, "str-bad", "string/3/hello", true);
    dt_put_str_prop(&b, "hex-good", "syscfg/ARXN,hex/0200ffff/8", true);
    dt_put_str_prop(&b, "hex-odd", "hex/02a", true);
    dt_put_str_prop(&b, "hex-bad", "hex/02gg", true);
    dt_put_str_prop(&b, "mismatch-only", "syscfg-mismatch/Mod#/0x20", true);

    return b;
}

static void assert_no_templates(const vphone_dt_node_t *node) {
    for (uint32_t i = 0; i < node->nprops; i++) {
        CHECK(!node->props[i].is_tpl);
        CHECK(node->props[i].name[0] != '_');
    }
    for (uint32_t c = 0; c < node->nchildren; c++)
        assert_no_templates(&node->children[c]);
}

static void check_zero_padded_str(const vphone_dt_node_t *node, const char *prop,
                                  const char *expected, uint32_t total_len) {
    uint32_t len = 0;
    const uint8_t *v = vphone_dt_prop(node, prop, &len);
    CHECK(v != NULL);
    CHECK(len == total_len);
    size_t elen = strlen(expected);
    CHECK(elen <= total_len);
    CHECK(memcmp(v, expected, elen) == 0);
    for (uint32_t i = (uint32_t)elen; i < total_len; i++) CHECK(v[i] == 0);
}

static void check_all_zeros(const vphone_dt_node_t *node, const char *prop, uint32_t total_len) {
    uint32_t len = 0;
    const uint8_t *v = vphone_dt_prop(node, prop, &len);
    CHECK(v != NULL);
    CHECK(len == total_len);
    for (uint32_t i = 0; i < total_len; i++) CHECK(v[i] == 0);
}

static void test_with_platform_cfg(const dt_buf_t *raw) {
    uint8_t sv[0x600] = {0};
    snprintf((char *)(sv + 0x500), 32, "F2LVPHONE001");
    snprintf((char *)(sv + 0x520), 32, "LL/A");
    snprintf((char *)(sv + 0x540), 32, "VPHONE01");

    vphone_dt_node_t *root = vphone_dt_parse(raw->bytes, raw->len);
    CHECK(root != NULL);

    /* Unresolved parse -> serialize -> parse round-trip preserves is_tpl. */
    size_t pre_sz = vphone_dt_serialize(root, NULL);
    uint8_t *pre_buf = malloc(pre_sz);
    CHECK(pre_buf != NULL);
    CHECK(vphone_dt_serialize(root, pre_buf) == pre_sz);
    vphone_dt_node_t *pre_copy = vphone_dt_parse(pre_buf, pre_sz);
    CHECK(pre_copy != NULL);
    bool saw_tpl = false;
    for (uint32_t i = 0; i < pre_copy->nprops; i++) {
        if (!strcmp(pre_copy->props[i].name, "model-number")) saw_tpl = pre_copy->props[i].is_tpl;
    }
    CHECK(saw_tpl);
    vphone_dt_free(pre_copy);
    free(pre_buf);

    vphone_dt_resolve_templates(root, sv, sizeof(sv));
    assert_no_templates(root);

    /* Non-template serial-number stays untouched. */
    uint32_t len = 0;
    const uint8_t *sn = vphone_dt_prop(root, "serial-number", &len);
    CHECK(sn && len == sizeof("vphone-1337") && memcmp(sn, "vphone-1337", len) == 0);

    /* Synthetic syscfg Mod# and Regn resolve to 32-byte zero-padded strings. */
    check_zero_padded_str(root, "model-number", "VPHONE01", 0x20U);
    check_zero_padded_str(root, "region-info", "LL/A", 0x20U);

    /* Unresolved templates with no fallback are removed (not renamed to '_'). */
    CHECK(vphone_dt_prop(root, "regulatory-model-number", &len) == NULL);
    CHECK(vphone_dt_prop(root, "_egulatory-model-number", &len) == NULL);
    CHECK(vphone_dt_prop(root, "country-of-origin", &len) == NULL);
    CHECK(vphone_dt_prop(root, "_ountry-of-origin", &len) == NULL);

    /* Fallback zeroes/<len>. */
    check_all_zeros(root, "config-number", 0x40U);
    check_all_zeros(root, "mlb-serial-number", 0x20U);

    vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen");
    CHECK(chosen != NULL);
    check_all_zeros(chosen, "software-bundle-version", 0x10U);
    check_all_zeros(chosen, "software-behavior", 0x10U);
    CHECK(vphone_dt_prop(chosen, "mac-address-wifi0", &len) == NULL);
    check_zero_padded_str(chosen, "serial-template", "F2LVPHONE001", 0x20U);

    vphone_dt_node_t *bt = vphone_dt_find(root, "bluetooth");
    CHECK(bt != NULL);
    check_all_zeros(bt, "local-mac-address", 6U);

    vphone_dt_node_t *product = vphone_dt_find(root, "product");
    CHECK(product != NULL);
    check_zero_padded_str(product, "str-good", "hello", 0x10U);
    CHECK(vphone_dt_prop(product, "str-bad", &len) == NULL);
    const uint8_t *hexv = vphone_dt_prop(product, "hex-good", &len);
    const uint8_t hex_expect[8] = {0x02, 0x00, 0xff, 0xff, 0, 0, 0, 0};
    CHECK(hexv && len == 8U && memcmp(hexv, hex_expect, 8U) == 0);
    CHECK(vphone_dt_prop(product, "hex-odd", &len) == NULL);
    CHECK(vphone_dt_prop(product, "hex-bad", &len) == NULL);
    CHECK(vphone_dt_prop(product, "mismatch-only", &len) == NULL);

    /* Serialize -> parse round-trip keeps resolved bytes and zero template flags. */
    size_t out_sz = vphone_dt_serialize(root, NULL);
    uint8_t *out_buf = malloc(out_sz);
    CHECK(out_buf != NULL);
    CHECK(vphone_dt_serialize(root, out_buf) == out_sz);
    vphone_dt_node_t *rt = vphone_dt_parse(out_buf, out_sz);
    CHECK(rt != NULL);
    assert_no_templates(rt);
    check_zero_padded_str(rt, "model-number", "VPHONE01", 0x20U);
    check_zero_padded_str(rt, "region-info", "LL/A", 0x20U);
    CHECK(vphone_dt_prop(rt, "regulatory-model-number", &len) == NULL);

    vphone_dt_free(rt);
    free(out_buf);
    vphone_dt_free(root);
    puts("PASS template resolution with platform_cfg");
}

static void test_without_platform_cfg_and_with_macs(const dt_buf_t *raw) {
    /* NULL sv_buf (via vphone_dt_sanitize_templates): syscfg keys miss -> zeroes fallback or removal. */
    vphone_dt_node_t *root = vphone_dt_parse(raw->bytes, raw->len);
    CHECK(root != NULL);
    vphone_dt_sanitize_templates(root);
    assert_no_templates(root);
    check_all_zeros(root, "model-number", 0x20U);
    check_all_zeros(root, "region-info", 0x20U);
    uint32_t len = 0;
    CHECK(vphone_dt_prop(root, "regulatory-model-number", &len) == NULL);
    vphone_dt_free(root);

    /* Populated WMac/BMac slots and empty Mod# slot in sv_buf. */
    uint8_t sv[0x600] = {0};
    const uint8_t wmac[6] = {0x02, 0x11, 0x22, 0x33, 0x44, 0x55};
    const uint8_t bmac[6] = {0x02, 0xaa, 0xbb, 0xcc, 0xdd, 0xee};
    memcpy(sv + 0x50, wmac, 6);
    memcpy(sv + 0x58, bmac, 6);

    root = vphone_dt_parse(raw->bytes, raw->len);
    CHECK(root != NULL);
    vphone_dt_resolve_templates(root, sv, sizeof(sv));
    assert_no_templates(root);

    check_all_zeros(root, "model-number", 0x20U);
    vphone_dt_node_t *chosen = vphone_dt_find(root, "chosen");
    CHECK(chosen != NULL);
    const uint8_t *got_wmac = vphone_dt_prop(chosen, "mac-address-wifi0", &len);
    CHECK(got_wmac && len == 6U && memcmp(got_wmac, wmac, 6U) == 0);

    vphone_dt_node_t *bt = vphone_dt_find(root, "bluetooth");
    CHECK(bt != NULL);
    const uint8_t *got_bmac = vphone_dt_prop(bt, "local-mac-address", &len);
    CHECK(got_bmac && len == 6U && memcmp(got_bmac, bmac, 6U) == 0);

    vphone_dt_free(root);
    puts("PASS template resolution without platform_cfg and with MAC slots");
}

int main(void) {
    dt_buf_t raw = build_fixture_dt();
    test_with_platform_cfg(&raw);
    test_without_platform_cfg_and_with_macs(&raw);
    return 0;
}

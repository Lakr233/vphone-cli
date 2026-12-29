/* SPDX-License-Identifier: MIT */
#include "libkrw_plugin.h"

#include <errno.h>
#include <pthread.h>
#include <string.h>

static pthread_mutex_t g_plugin_lock = PTHREAD_MUTEX_INITIALIZER;
static openkrw_client_t *g_plugin_client = NULL;

static int ensure_client(openkrw_client_t **out) {
    pthread_mutex_lock(&g_plugin_lock);
    if (!g_plugin_client) {
        int err = openkrw_open(&g_plugin_client);
        if (err != 0) {
            pthread_mutex_unlock(&g_plugin_lock);
            return err;
        }
    }
    *out = g_plugin_client;
    pthread_mutex_unlock(&g_plugin_lock);
    return 0;
}

__attribute__((destructor))
static void plugin_teardown(void) {
    pthread_mutex_lock(&g_plugin_lock);
    if (g_plugin_client) {
        openkrw_close(g_plugin_client);
        g_plugin_client = NULL;
    }
    pthread_mutex_unlock(&g_plugin_lock);
}

static int plugin_kbase(uint64_t *addr) {
    if (!addr) {
        return EINVAL;
    }
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;

    openkrw_info_t info;
    err = openkrw_get_info(c, &info);
    if (err != 0) return err;
    *addr = info.kernel_base;
    return 0;
}

static int plugin_kread(uint64_t from, void *to, size_t len) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return openkrw_kread(c, from, to, len, 0U);
}

static int plugin_kwrite(void *from, uint64_t to, size_t len) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return openkrw_kwrite(c, to, from, len, 0U);
}

static int plugin_kmalloc(uint64_t *addr, size_t size) {
    if (!addr || size == 0) {
        return EINVAL;
    }
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;

    openkrw_alloc_info_t info;
    err = openkrw_kalloc(c, size, OPENKRW_ALLOC_ZERO, &info);
    if (err != 0) return err;
    *addr = info.kva;
    return 0;
}

static int plugin_kdealloc(uint64_t addr, size_t size) {
    (void)size;
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return openkrw_kfree(c, addr, 0);
}

static int plugin_kcall(uint64_t func, size_t argc, const uint64_t *argv, uint64_t *ret) {
    if (argc > OPENKRW_MAX_KCALL_ARGS || (argc > 0 && !argv)) {
        return EINVAL;
    }
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;

    openkrw_kcall_args_t ka;
    memset(&ka, 0, sizeof(ka));
    ka.fn_va = func;
    ka.pac_mode = OPENKRW_KCALL_BLR;
    for (size_t i = 0; i < argc; i++) {
        ka.args[i] = argv[i];
    }
    uint64_t x0 = 0;
    uint64_t x1 = 0;
    err = openkrw_kcall(c, &ka, &x0, &x1);
    if (err == 0 && ret) {
        *ret = x0;
    }
    return err;
}

static int plugin_physread(uint64_t from, void *to, size_t len, uint8_t granule) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    uint32_t width = (granule == 1 || granule == 2 || granule == 4 || granule == 8) ? granule : 0U;
    return openkrw_phys_read(c, from, to, len, width, width ? OPENKRW_FLAG_ALLOW_MMIO : 0U);
}

static int plugin_physwrite(void *from, uint64_t to, size_t len, uint8_t granule) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    uint32_t width = (granule == 1 || granule == 2 || granule == 4 || granule == 8) ? granule : 0U;
    return openkrw_phys_write(c, to, from, len, width, width ? OPENKRW_FLAG_ALLOW_MMIO : 0U);
}

__attribute__((visibility("default")))
int krw_initializer(krw_handlers_t *handlers) {
    if (!handlers) {
        return EINVAL;
    }
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) {
        return err;
    }
    handlers->version = 1ULL;
    handlers->kbase = plugin_kbase;
    handlers->kread = plugin_kread;
    handlers->kwrite = plugin_kwrite;
    handlers->kmalloc = plugin_kmalloc;
    handlers->kdealloc = plugin_kdealloc;
    return 0;
}

__attribute__((visibility("default")))
int kcall_initializer(kcall_handlers_t *handlers) {
    if (!handlers) {
        return EINVAL;
    }
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) {
        return err;
    }
    handlers->version = 1ULL;
    handlers->kcall = plugin_kcall;
    handlers->physread = plugin_physread;
    handlers->physwrite = plugin_physwrite;
    return 0;
}

__attribute__((visibility("default")))
openkrw_client_t *openkrw_plugin_client(void) {
    openkrw_client_t *c = NULL;
    if (ensure_client(&c) != 0) {
        return NULL;
    }
    return c;
}

__attribute__((visibility("default")))
int openkrw_plugin_kvtophys(uint64_t kva, uint64_t *out_pa) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    int fault = 0;
    err = openkrw_kvtophys(c, kva, 0, out_pa, NULL, &fault);
    if (err != 0) return err;
    return fault ? EFAULT : 0;
}

__attribute__((visibility("default")))
int openkrw_plugin_pac_op(openkrw_pac_op_t op, uint64_t ptr, uint64_t context,
                          uint64_t *out_result, int *out_verified) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return openkrw_pac_op(c, op, ptr, context, out_result, out_verified);
}

__attribute__((visibility("default")))
int openkrw_plugin_read_sysreg(openkrw_sysreg_id_t reg_id, uint64_t *out_val) {
    openkrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return openkrw_read_sysreg(c, reg_id, out_val);
}

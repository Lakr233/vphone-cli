/* SPDX-License-Identifier: MIT */
#include "libkrw_plugin.h"

#include <errno.h>
#include <pthread.h>
#include <string.h>

static pthread_mutex_t g_plugin_lock = PTHREAD_MUTEX_INITIALIZER;
static vmapplekrw_client_t *g_plugin_client = NULL;

static int ensure_client(vmapplekrw_client_t **out) {
    pthread_mutex_lock(&g_plugin_lock);
    if (!g_plugin_client) {
        int err = vmapplekrw_open(&g_plugin_client);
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
        vmapplekrw_close(g_plugin_client);
        g_plugin_client = NULL;
    }
    pthread_mutex_unlock(&g_plugin_lock);
}

static int plugin_kbase(uint64_t *addr) {
    if (!addr) {
        return EINVAL;
    }
    vmapplekrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;

    vmapplekrw_info_t info;
    err = vmapplekrw_get_info(c, VMAPPLEKRW_PAC_NONE, 0, &info);
    if (err != 0) return err;
    *addr = info.kernel_base;
    return 0;
}

static int plugin_kread(uint64_t from, void *to, size_t len) {
    vmapplekrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return vmapplekrw_kread(c, from, to, len);
}

static int plugin_kwrite(void *from, uint64_t to, size_t len) {
    vmapplekrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) return err;
    return vmapplekrw_kwrite(c, to, from, len);
}

__attribute__((visibility("default")))
int krw_initializer(krw_handlers_t *handlers) {
    if (!handlers) {
        return EINVAL;
    }
    vmapplekrw_client_t *c = NULL;
    int err = ensure_client(&c);
    if (err != 0) {
        return err;
    }
    handlers->version = 1ULL;
    handlers->kbase = plugin_kbase;
    handlers->kread = plugin_kread;
    handlers->kwrite = plugin_kwrite;
    handlers->kmalloc = NULL;
    handlers->kdealloc = NULL;
    return 0;
}

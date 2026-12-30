/* SPDX-License-Identifier: MIT */
#include "libkrw_plugin.h"
#include <vmapplephyrw/vmapplephyrw.h>

#include <errno.h>

static int plugin_kcall(uint64_t func, size_t argc, const uint64_t *argv, uint64_t *ret) {
    (void)func;
    (void)argc;
    (void)argv;
    (void)ret;
    return ENOTSUP;
}

static int plugin_physread(uint64_t from, void *to, size_t len, uint8_t granule) {
    if (granule == 0U) {
        return EINVAL;
    }
    return vmapplephyrw_physread(from, to, len, granule);
}

static int plugin_physwrite(void *from, uint64_t to, size_t len, uint8_t granule) {
    if (granule == 0U) {
        return EINVAL;
    }
    return vmapplephyrw_physwrite(to, from, len, granule);
}

/* libkrw discovers physical read/write through kcall_initializer(). */
__attribute__((visibility("default")))
int kcall_initializer(krw_handlers_t *handlers) {
    if (!handlers) {
        return EINVAL;
    }
    int err = vmapplephyrw_probe();
    if (err != 0) {
        return err;
    }
    handlers->kcall = plugin_kcall;
    handlers->physread = plugin_physread;
    handlers->physwrite = plugin_physwrite;
    return 0;
}

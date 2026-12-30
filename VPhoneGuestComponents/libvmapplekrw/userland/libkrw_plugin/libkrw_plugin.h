/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_LIBKRW_PLUGIN_H
#define VMAPPLEKRW_LIBKRW_PLUGIN_H

#include <stddef.h>
#include <stdint.h>
#include <vmapplekrw/vmapplekrw.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Standard libkrw plugin interface (compatible with Siguza's libkrw).
 */
typedef int (*krw_kbase_func_t)(uint64_t *addr);
typedef int (*krw_kread_func_t)(uint64_t from, void *to, size_t len);
typedef int (*krw_kwrite_func_t)(void *from, uint64_t to, size_t len);
typedef int (*krw_kmalloc_func_t)(uint64_t *addr, size_t size);
typedef int (*krw_kdealloc_func_t)(uint64_t addr, size_t size);

typedef struct krw_handlers {
    uint64_t            version;
    krw_kbase_func_t    kbase;
    krw_kread_func_t    kread;
    krw_kwrite_func_t   kwrite;
    krw_kmalloc_func_t  kmalloc;
    krw_kdealloc_func_t kdealloc;
} krw_handlers_t;

int krw_initializer(krw_handlers_t *handlers);

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEKRW_LIBKRW_PLUGIN_H */

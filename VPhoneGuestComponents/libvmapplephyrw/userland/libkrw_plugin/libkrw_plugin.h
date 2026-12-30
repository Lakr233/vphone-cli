/* SPDX-License-Identifier: MIT */
/*
 * Minimal libkrw plugin ABI header (matching Siguza/libkrw).
 */
#ifndef LIBKRW_PLUGIN_H
#define LIBKRW_PLUGIN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int (*krw_kbase_func_t)(uint64_t *addr);
typedef int (*krw_kread_func_t)(uint64_t from, void *to, size_t len);
typedef int (*krw_kwrite_func_t)(void *from, uint64_t to, size_t len);
typedef int (*krw_kmalloc_func_t)(uint64_t *addr, size_t size);
typedef int (*krw_kdealloc_func_t)(uint64_t addr, size_t size);
typedef int (*krw_kcall_func_t)(uint64_t func, size_t argc, const uint64_t *argv, uint64_t *ret);
typedef int (*krw_physread_func_t)(uint64_t from, void *to, size_t len, uint8_t granule);
typedef int (*krw_physwrite_func_t)(void *from, uint64_t to, size_t len, uint8_t granule);

typedef struct krw_handlers {
    uint64_t             version;
    krw_kbase_func_t     kbase;
    krw_kread_func_t     kread;
    krw_kwrite_func_t    kwrite;
    krw_kmalloc_func_t   kmalloc;
    krw_kdealloc_func_t  kdealloc;
    /* From here on only kcall_initializer() may write: older copies of libkrw end here. */
    krw_kcall_func_t     kcall;
    krw_physread_func_t  physread;
    krw_physwrite_func_t physwrite;
} krw_handlers_t;

int kcall_initializer(krw_handlers_t *handlers);

#ifdef __cplusplus
}
#endif

#endif /* LIBKRW_PLUGIN_H */

/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_LIBKRW_PLUGIN_H
#define OPENKRW_LIBKRW_PLUGIN_H

#include <stddef.h>
#include <stdint.h>
#include <openkrw/openkrw.h>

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

typedef int (*krw_kcall_func_t)(uint64_t func, size_t argc, const uint64_t *argv, uint64_t *ret);
typedef int (*krw_physread_func_t)(uint64_t from, void *to, size_t len, uint8_t granule);
typedef int (*krw_physwrite_func_t)(void *from, uint64_t to, size_t len, uint8_t granule);

typedef struct kcall_handlers {
    uint64_t             version;
    krw_kcall_func_t     kcall;
    krw_physread_func_t  physread;
    krw_physwrite_func_t physwrite;
} kcall_handlers_t;

int krw_initializer(krw_handlers_t *handlers);
int kcall_initializer(kcall_handlers_t *handlers);

/* Extended OpenKRW helpers exposed by libkrw-openkrw.dylib. */
openkrw_client_t *openkrw_plugin_client(void);
int openkrw_plugin_kvtophys(uint64_t kva, uint64_t *out_pa);
int openkrw_plugin_pac_op(openkrw_pac_op_t op, uint64_t ptr, uint64_t context,
                          uint64_t *out_result, int *out_verified);
int openkrw_plugin_read_sysreg(openkrw_sysreg_id_t reg_id, uint64_t *out_val);

#ifdef __cplusplus
}
#endif

#endif /* OPENKRW_LIBKRW_PLUGIN_H */

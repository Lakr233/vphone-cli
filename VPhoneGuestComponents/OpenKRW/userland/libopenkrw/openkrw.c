/* SPDX-License-Identifier: MIT */
#include <openkrw/openkrw.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include <IOKit/IOKitLib.h>
#include <IOKit/IOReturn.h>
#include <mach/mach.h>

struct openkrw_client {
    io_connect_t conn;
    void        *arena;
    size_t       arena_size;
    int          arena_mapped;
};

static int ioret_to_errno(kern_return_t kr) {
    if (kr == KERN_SUCCESS) {
        return 0;
    }
    switch (kr) {
        case kIOReturnNotPrivileged:
        case kIOReturnNotPermitted:
            return EPERM;
        case kIOReturnBadArgument:
        case kIOReturnNotAligned:
            return EINVAL;
        case kIOReturnNoMemory:
            return ENOMEM;
        case kIOReturnNoSpace:
        case kIOReturnNoResources:
            return ENOSPC;
        case kIOReturnNotFound:
        case kIOReturnNoDevice:
            return ENOENT;
        case kIOReturnUnsupported:
            return ENOTSUP;
        case kIOReturnNotReadable:
        case kIOReturnNotWritable:
        case kIOReturnVMError:
            return EFAULT;
        default:
            return EIO;
    }
}

int openkrw_open(openkrw_client_t **out_client) {
    if (!out_client) {
        return EINVAL;
    }
    *out_client = NULL;

    CFMutableDictionaryRef match = IOServiceMatching(OPENKRW_SERVICE_NAME);
    if (!match) {
        return ENOMEM;
    }

    io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (svc == IO_OBJECT_NULL) {
        return ENODEV;
    }

    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(svc, mach_task_self(), 0, &conn);
    IOObjectRelease(svc);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }

    openkrw_client_t *c = (openkrw_client_t *)calloc(1, sizeof(*c));
    if (!c) {
        IOServiceClose(conn);
        return ENOMEM;
    }
    c->conn = conn;

    /* Map zero-copy Arena automatically; gracefully fall back if unavailable. */
    mach_vm_address_t addr = 0;
    mach_vm_size_t sz = 0;
    kr = IOConnectMapMemory64(conn, kOpenKRWMemoryArena, mach_task_self(), &addr, &sz, kIOMapAnywhere);
    if (kr == KERN_SUCCESS && addr != 0 && sz > 0) {
        c->arena = (void *)(uintptr_t)addr;
        c->arena_size = (size_t)sz;
        c->arena_mapped = 1;
    }

    *out_client = c;
    return 0;
}

void openkrw_close(openkrw_client_t *client) {
    if (!client) {
        return;
    }
    if (client->arena_mapped && client->arena) {
        IOConnectUnmapMemory64(client->conn, kOpenKRWMemoryArena, mach_task_self(),
                               (mach_vm_address_t)(uintptr_t)client->arena);
        client->arena = NULL;
        client->arena_size = 0;
        client->arena_mapped = 0;
    }
    if (client->conn != IO_OBJECT_NULL) {
        IOServiceClose(client->conn);
        client->conn = IO_OBJECT_NULL;
    }
    free(client);
}

void *openkrw_arena(openkrw_client_t *client, size_t *out_size) {
    if (!client || !client->arena_mapped) {
        if (out_size) *out_size = 0;
        return NULL;
    }
    if (out_size) {
        *out_size = client->arena_size;
    }
    return client->arena;
}

int openkrw_get_info(openkrw_client_t *client, openkrw_info_t *out_info) {
    if (!client || !out_info) {
        return EINVAL;
    }
    size_t out_sz = sizeof(*out_info);
    kern_return_t kr = IOConnectCallMethod(
        client->conn,
        kOpenKRWSelectorGetInfo,
        NULL, 0,
        NULL, 0,
        NULL, NULL,
        out_info, &out_sz);
    return ioret_to_errno(kr);
}

int openkrw_kread(openkrw_client_t *client, uint64_t kva, void *buf, size_t len, uint32_t flags) {
    if (!client || (!buf && len > 0)) {
        return EINVAL;
    }
    if (len == 0) {
        return 0;
    }

    uint8_t *dst = (uint8_t *)buf;
    size_t done = 0;

    if (client->arena_mapped && client->arena && client->arena_size > 0) {
        while (done < len) {
            size_t chunk = len - done;
            if (chunk > client->arena_size) {
                chunk = client->arena_size;
            }
            uint64_t in[4] = {
                kva + done,
                (uint64_t)chunk,
                0ULL,
                (uint64_t)(flags | OPENKRW_FLAG_USE_ARENA)
            };
            uint64_t out[1] = { 0 };
            uint32_t out_cnt = 1;
            kern_return_t kr = IOConnectCallMethod(
                client->conn, kOpenKRWSelectorKRead,
                in, 4, NULL, 0, out, &out_cnt, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                return ioret_to_errno(kr);
            }
            if (out[0] != chunk) {
                return EFAULT;
            }
            memcpy(dst + done, client->arena, chunk);
            done += chunk;
        }
        return 0;
    }

    /* Fallback without Arena: inline struct for <= 4096, user-VA copyout otherwise. */
    if (len <= OPENKRW_MAX_INLINE_IO) {
        uint64_t in[4] = { kva, (uint64_t)len, 0ULL, (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA) };
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        size_t out_sz = len;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorKRead,
            in, 4, NULL, 0, out, &out_cnt, dst, &out_sz);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        return (out[0] == len) ? 0 : EFAULT;
    }

    uint64_t in[4] = {
        kva,
        (uint64_t)len,
        (uint64_t)(uintptr_t)dst,
        (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA)
    };
    uint64_t out[1] = { 0 };
    uint32_t out_cnt = 1;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorKRead,
        in, 4, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    return (out[0] == len) ? 0 : EFAULT;
}

int openkrw_kwrite(openkrw_client_t *client, uint64_t kva, const void *buf, size_t len, uint32_t flags) {
    if (!client || (!buf && len > 0)) {
        return EINVAL;
    }
    if (len == 0) {
        return 0;
    }

    const uint8_t *src = (const uint8_t *)buf;
    size_t done = 0;

    if (client->arena_mapped && client->arena && client->arena_size > 0) {
        while (done < len) {
            size_t chunk = len - done;
            if (chunk > client->arena_size) {
                chunk = client->arena_size;
            }
            memcpy(client->arena, src + done, chunk);
            uint64_t in[4] = {
                kva + done,
                (uint64_t)chunk,
                0ULL,
                (uint64_t)(flags | OPENKRW_FLAG_USE_ARENA)
            };
            uint64_t out[1] = { 0 };
            uint32_t out_cnt = 1;
            kern_return_t kr = IOConnectCallMethod(
                client->conn, kOpenKRWSelectorKWrite,
                in, 4, NULL, 0, out, &out_cnt, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                return ioret_to_errno(kr);
            }
            if (out[0] != chunk) {
                return EFAULT;
            }
            done += chunk;
        }
        return 0;
    }

    if (len <= OPENKRW_MAX_INLINE_IO) {
        uint64_t in[4] = { kva, (uint64_t)len, 0ULL, (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA) };
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorKWrite,
            in, 4, src, len, out, &out_cnt, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        return (out[0] == len) ? 0 : EFAULT;
    }

    uint64_t in[4] = {
        kva,
        (uint64_t)len,
        (uint64_t)(uintptr_t)src,
        (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA)
    };
    uint64_t out[1] = { 0 };
    uint32_t out_cnt = 1;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorKWrite,
        in, 4, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    return (out[0] == len) ? 0 : EFAULT;
}

int openkrw_kread32(openkrw_client_t *client, uint64_t kva, uint32_t *out_val) {
    return openkrw_kread(client, kva, out_val, sizeof(*out_val), 0U);
}

int openkrw_kread64(openkrw_client_t *client, uint64_t kva, uint64_t *out_val) {
    return openkrw_kread(client, kva, out_val, sizeof(*out_val), 0U);
}

int openkrw_kwrite32(openkrw_client_t *client, uint64_t kva, uint32_t val) {
    return openkrw_kwrite(client, kva, &val, sizeof(val), 0U);
}

int openkrw_kwrite64(openkrw_client_t *client, uint64_t kva, uint64_t val) {
    return openkrw_kwrite(client, kva, &val, sizeof(val), 0U);
}

int openkrw_phys_read(openkrw_client_t *client, uint64_t pa, void *buf, size_t len, uint32_t width, uint32_t flags) {
    if (!client || (!buf && len > 0)) {
        return EINVAL;
    }
    if (len == 0) {
        return 0;
    }

    uint8_t *dst = (uint8_t *)buf;
    size_t done = 0;

    if (client->arena_mapped && client->arena && client->arena_size > 0) {
        while (done < len) {
            size_t chunk = len - done;
            if (chunk > client->arena_size) {
                chunk = client->arena_size;
            }
            if (width != 0U && chunk > width) {
                chunk = (chunk / width) * width;
            }
            uint64_t in[5] = {
                pa + done,
                (uint64_t)chunk,
                0ULL,
                (uint64_t)width,
                (uint64_t)(flags | OPENKRW_FLAG_USE_ARENA)
            };
            uint64_t out[1] = { 0 };
            uint32_t out_cnt = 1;
            kern_return_t kr = IOConnectCallMethod(
                client->conn, kOpenKRWSelectorPhysRead,
                in, 5, NULL, 0, out, &out_cnt, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                return ioret_to_errno(kr);
            }
            if (out[0] != chunk) {
                return EFAULT;
            }
            memcpy(dst + done, client->arena, chunk);
            done += chunk;
        }
        return 0;
    }

    if (len <= OPENKRW_MAX_INLINE_IO) {
        uint64_t in[5] = { pa, (uint64_t)len, 0ULL, (uint64_t)width, (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA) };
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        size_t out_sz = len;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorPhysRead,
            in, 5, NULL, 0, out, &out_cnt, dst, &out_sz);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        return (out[0] == len) ? 0 : EFAULT;
    }

    uint64_t in[5] = {
        pa, (uint64_t)len, (uint64_t)(uintptr_t)dst, (uint64_t)width,
        (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA)
    };
    uint64_t out[1] = { 0 };
    uint32_t out_cnt = 1;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorPhysRead,
        in, 5, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    return (out[0] == len) ? 0 : EFAULT;
}

int openkrw_phys_write(openkrw_client_t *client, uint64_t pa, const void *buf, size_t len, uint32_t width, uint32_t flags) {
    if (!client || (!buf && len > 0)) {
        return EINVAL;
    }
    if (len == 0) {
        return 0;
    }

    const uint8_t *src = (const uint8_t *)buf;
    size_t done = 0;

    if (client->arena_mapped && client->arena && client->arena_size > 0) {
        while (done < len) {
            size_t chunk = len - done;
            if (chunk > client->arena_size) {
                chunk = client->arena_size;
            }
            if (width != 0U && chunk > width) {
                chunk = (chunk / width) * width;
            }
            memcpy(client->arena, src + done, chunk);
            uint64_t in[5] = {
                pa + done,
                (uint64_t)chunk,
                0ULL,
                (uint64_t)width,
                (uint64_t)(flags | OPENKRW_FLAG_USE_ARENA)
            };
            uint64_t out[1] = { 0 };
            uint32_t out_cnt = 1;
            kern_return_t kr = IOConnectCallMethod(
                client->conn, kOpenKRWSelectorPhysWrite,
                in, 5, NULL, 0, out, &out_cnt, NULL, NULL);
            if (kr != KERN_SUCCESS) {
                return ioret_to_errno(kr);
            }
            if (out[0] != chunk) {
                return EFAULT;
            }
            done += chunk;
        }
        return 0;
    }

    if (len <= OPENKRW_MAX_INLINE_IO) {
        uint64_t in[5] = { pa, (uint64_t)len, 0ULL, (uint64_t)width, (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA) };
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorPhysWrite,
            in, 5, src, len, out, &out_cnt, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        return (out[0] == len) ? 0 : EFAULT;
    }

    uint64_t in[5] = {
        pa, (uint64_t)len, (uint64_t)(uintptr_t)src, (uint64_t)width,
        (uint64_t)(flags & ~OPENKRW_FLAG_USE_ARENA)
    };
    uint64_t out[1] = { 0 };
    uint32_t out_cnt = 1;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorPhysWrite,
        in, 5, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    return (out[0] == len) ? 0 : EFAULT;
}

int openkrw_kvtophys(openkrw_client_t *client, uint64_t kva, int write_check,
                     uint64_t *out_pa, uint64_t *out_par_el1, int *out_fault) {
    if (!client) {
        return EINVAL;
    }
    uint64_t in[2] = { kva, write_check ? 1ULL : 0ULL };
    uint64_t out[3] = { 0, 0, 1 };
    uint32_t out_cnt = 3;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorKVToPhys,
        in, 2, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    if (out_pa) *out_pa = out[0];
    if (out_par_el1) *out_par_el1 = out[1];
    if (out_fault) *out_fault = (out[2] != 0ULL) ? 1 : 0;
    return 0;
}

int openkrw_walk_pt(openkrw_client_t *client, uint64_t va, openkrw_ptwalk_t *out_walk) {
    if (!client || !out_walk) {
        return EINVAL;
    }
    uint64_t in[1] = { va };
    size_t out_sz = sizeof(*out_walk);
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorWalkPT,
        in, 1, NULL, 0, NULL, NULL, out_walk, &out_sz);
    return ioret_to_errno(kr);
}

int openkrw_scan(openkrw_client_t *client, const openkrw_scan_req_t *req,
                 openkrw_scan_hit_t *out_hits, uint32_t max_hits,
                 uint32_t *out_hit_count, uint64_t *out_bytes_scanned, uint64_t *out_pages_skipped) {
    if (!client || !req) {
        return EINVAL;
    }
    if (!client->arena_mapped || !client->arena) {
        return ENOTSUP;
    }
    openkrw_scan_req_t local_req = *req;
    if (local_req.max_hits == 0U || (max_hits > 0U && local_req.max_hits > max_hits)) {
        local_req.max_hits = max_hits;
    }

    uint64_t out[3] = { 0, 0, 0 };
    uint32_t out_cnt = 3;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorScan,
        NULL, 0, &local_req, sizeof(local_req),
        out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }

    uint32_t count = (uint32_t)out[0];
    if (out_hits && count > 0U) {
        uint32_t to_copy = (max_hits > 0U && count > max_hits) ? max_hits : count;
        size_t bytes = (size_t)to_copy * sizeof(openkrw_scan_hit_t);
        if (local_req.arena_offset <= client->arena_size &&
            bytes <= client->arena_size - local_req.arena_offset) {
            memcpy(out_hits, (const uint8_t *)client->arena + local_req.arena_offset, bytes);
        }
    }
    if (out_hit_count) *out_hit_count = count;
    if (out_bytes_scanned) *out_bytes_scanned = out[1];
    if (out_pages_skipped) *out_pages_skipped = out[2];
    return 0;
}

int openkrw_walk_chain(openkrw_client_t *client, const openkrw_walk_req_t *req,
                       openkrw_walk_node_t *out_nodes, uint32_t max_nodes,
                       uint32_t *out_node_count, uint32_t *out_stop_reason, uint64_t *out_final_va) {
    if (!client || !req) {
        return EINVAL;
    }
    if (!client->arena_mapped || !client->arena) {
        return ENOTSUP;
    }

    openkrw_walk_req_t local_req = *req;
    if (local_req.mode == OPENKRW_WALK_LIST &&
        (local_req.max_nodes == 0U || (max_nodes > 0U && local_req.max_nodes > max_nodes))) {
        local_req.max_nodes = max_nodes;
    }

    uint64_t out[3] = { 0, 0, 0 };
    uint32_t out_cnt = 3;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorWalkChain,
        NULL, 0, &local_req, sizeof(local_req),
        out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }

    uint32_t count = (uint32_t)out[0];
    if (out_nodes && count > 0U) {
        uint32_t to_copy = (max_nodes > 0U && count > max_nodes) ? max_nodes : count;
        size_t bytes = (size_t)to_copy * sizeof(openkrw_walk_node_t);
        if (local_req.arena_offset <= client->arena_size &&
            bytes <= client->arena_size - local_req.arena_offset) {
            memcpy(out_nodes, (const uint8_t *)client->arena + local_req.arena_offset, bytes);
        }
    }
    if (out_node_count) *out_node_count = count;
    if (out_stop_reason) *out_stop_reason = (uint32_t)out[1];
    if (out_final_va) *out_final_va = out[2];
    return 0;
}

int openkrw_pac_op(openkrw_client_t *client, openkrw_pac_op_t op, uint64_t ptr, uint64_t context,
                   uint64_t *out_result, int *out_verified) {
    if (!client) {
        return EINVAL;
    }
    uint64_t in[3] = { (uint64_t)op, ptr, context };
    uint64_t out[2] = { 0, 0 };
    uint32_t out_cnt = 2;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorPACOp,
        in, 3, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    if (out_result) *out_result = out[0];
    if (out_verified) *out_verified = (out[1] != 0ULL) ? 1 : 0;
    return 0;
}

int openkrw_read_sysreg(openkrw_client_t *client, openkrw_sysreg_id_t reg_id, uint64_t *out_val) {
    if (!client || !out_val) {
        return EINVAL;
    }
    uint64_t in[1] = { (uint64_t)reg_id };
    uint64_t out[1] = { 0 };
    uint32_t out_cnt = 1;
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorReadSysReg,
        in, 1, NULL, 0, out, &out_cnt, NULL, NULL);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    *out_val = out[0];
    return 0;
}

int openkrw_kalloc(openkrw_client_t *client, size_t size, uint32_t flags, openkrw_alloc_info_t *out_info) {
    if (!client || !out_info || size == 0) {
        return EINVAL;
    }
    uint64_t in[2] = { (uint64_t)size, (uint64_t)flags };
    size_t out_sz = sizeof(*out_info);
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorKAlloc,
        in, 2, NULL, 0, NULL, NULL, out_info, &out_sz);
    return ioret_to_errno(kr);
}

int openkrw_kfree(openkrw_client_t *client, uint64_t kva_or_handle, int by_handle) {
    if (!client) {
        return EINVAL;
    }
    uint64_t in[2] = { kva_or_handle, by_handle ? 1ULL : 0ULL };
    kern_return_t kr = IOConnectCallMethod(
        client->conn, kOpenKRWSelectorKFree,
        in, 2, NULL, 0, NULL, NULL, NULL, NULL);
    return ioret_to_errno(kr);
}

int openkrw_batch(openkrw_client_t *client, openkrw_batch_op_t *ops, uint32_t count,
                  uint32_t batch_flags, uint32_t *out_completed) {
    if (!client || !ops || count == 0U || count > OPENKRW_MAX_BATCH_OPS) {
        return EINVAL;
    }
    size_t bytes = (size_t)count * sizeof(openkrw_batch_op_t);

    if (client->arena_mapped && client->arena && bytes <= client->arena_size) {
        memcpy(client->arena, ops, bytes);
        uint64_t in[3] = { 0ULL, (uint64_t)count, (uint64_t)batch_flags };
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorBatch,
            in, 3, NULL, 0, out, &out_cnt, NULL, NULL);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        memcpy(ops, client->arena, bytes);
        if (out_completed) *out_completed = (uint32_t)out[0];
        return 0;
    }

    if (bytes <= OPENKRW_MAX_INLINE_IO) {
        uint64_t out[1] = { 0 };
        uint32_t out_cnt = 1;
        size_t out_sz = bytes;
        kern_return_t kr = IOConnectCallMethod(
            client->conn, kOpenKRWSelectorBatch,
            NULL, 0, ops, bytes, out, &out_cnt, ops, &out_sz);
        if (kr != KERN_SUCCESS) {
            return ioret_to_errno(kr);
        }
        if (out_completed) *out_completed = (uint32_t)out[0];
        return 0;
    }

    return ENOSPC;
}

int openkrw_kcall(openkrw_client_t *client, const openkrw_kcall_args_t *args,
                  uint64_t *out_x0, uint64_t *out_x1) {
    if (!client || !args) {
        return EINVAL;
    }
    openkrw_batch_op_t op;
    memset(&op, 0, sizeof(op));
    op.op = OPENKRW_OP_KCALL;
    op.flags = args->flags;
    op.aux = args->pac_mode;
    op.addr = args->fn_va;
    op.size = args->pac_context;
    memcpy(op.args, args->args, sizeof(op.args));

    uint32_t completed = 0;
    int err = openkrw_batch(client, &op, 1U, OPENKRW_BATCH_STOP_ON_ERROR, &completed);
    if (err != 0) {
        return err;
    }
    if (op.status != KERN_SUCCESS) {
        return ioret_to_errno(op.status);
    }
    if (out_x0) *out_x0 = op.out0;
    if (out_x1) *out_x1 = op.out1;
    return 0;
}

static const char *const kSysRegNames[OPENKRW_SYSREG_COUNT] = {
    "MIDR_EL1",
    "MPIDR_EL1",
    "ID_AA64PFR0_EL1",
    "ID_AA64MMFR0_EL1",
    "ID_AA64MMFR1_EL1",
    "ID_AA64MMFR2_EL1",
    "ID_AA64ISAR0_EL1",
    "ID_AA64ISAR1_EL1",
    "ID_AA64ISAR2_EL1",
    "SCTLR_EL1",
    "TCR_EL1",
    "TTBR1_EL1",
    "MAIR_EL1",
    "VBAR_EL1",
    "CURRENTEL",
    "TPIDR_EL1"
};

const char *openkrw_sysreg_name(openkrw_sysreg_id_t reg_id) {
    if (reg_id >= OPENKRW_SYSREG_COUNT) {
        return NULL;
    }
    return kSysRegNames[reg_id];
}

int openkrw_sysreg_from_name(const char *name, openkrw_sysreg_id_t *out_id) {
    if (!name || !out_id) {
        return -1;
    }
    for (uint32_t i = 0; i < OPENKRW_SYSREG_COUNT; i++) {
        if (strcasecmp(name, kSysRegNames[i]) == 0) {
            *out_id = (openkrw_sysreg_id_t)i;
            return 0;
        }
    }
    return -1;
}

static const char *const kPacOpNames[] = {
    "strip-ia",
    "strip-da",
    "sign-ia",
    "sign-ib",
    "sign-da",
    "sign-db",
    "verify-ia",
    "verify-ib",
    "verify-da",
    "verify-db"
};

const char *openkrw_pac_op_name(openkrw_pac_op_t op) {
    if ((uint32_t)op > OPENKRW_PAC_VERIFY_DB) {
        return NULL;
    }
    return kPacOpNames[op];
}

int openkrw_pac_op_from_name(const char *name, openkrw_pac_op_t *out_op) {
    if (!name || !out_op) {
        return -1;
    }
    for (uint32_t i = 0; i <= OPENKRW_PAC_VERIFY_DB; i++) {
        if (strcasecmp(name, kPacOpNames[i]) == 0) {
            *out_op = (openkrw_pac_op_t)i;
            return 0;
        }
    }
    return -1;
}

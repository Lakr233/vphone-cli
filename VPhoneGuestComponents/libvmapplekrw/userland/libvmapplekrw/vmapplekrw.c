/* SPDX-License-Identifier: MIT */
#include <vmapplekrw/vmapplekrw.h>

#include <errno.h>
#include <stdlib.h>
#include <string.h>

#include <IOKit/IOKitLib.h>
#include <mach/mach.h>

struct vmapplekrw_client {
    io_connect_t conn;
};

static int ioret_to_errno(kern_return_t kr) {
    switch (kr) {
        case KERN_SUCCESS:           return 0;
        case kIOReturnNotPrivileged:
        case kIOReturnNotPermitted:  return EPERM;
        case kIOReturnBadArgument:   return EINVAL;
        case kIOReturnNoMemory:      return ENOMEM;
        case kIOReturnUnsupported:   return ENOTSUP;
        default:                     return EIO;
    }
}

int vmapplekrw_open(vmapplekrw_client_t **out_client) {
    if (!out_client) {
        return EINVAL;
    }
    *out_client = NULL;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(VMAPPLEKRW_SERVICE_NAME));
    if (service == IO_OBJECT_NULL) {
        return ENODEV;
    }
    io_connect_t conn = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &conn);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) {
        return ioret_to_errno(kr);
    }
    vmapplekrw_client_t *client = calloc(1, sizeof(*client));
    if (!client) {
        IOServiceClose(conn);
        return ENOMEM;
    }
    client->conn = conn;
    *out_client = client;
    return 0;
}

void vmapplekrw_close(vmapplekrw_client_t *client) {
    if (client) {
        IOServiceClose(client->conn);
        free(client);
    }
}

int vmapplekrw_get_info(vmapplekrw_client_t *client, vmapplekrw_pac_key_t key, uint64_t context,
                        vmapplekrw_info_t *out_info) {
    if (!client || !out_info) {
        return EINVAL;
    }
    uint64_t in[2] = { (uint64_t)key, context };
    size_t size = sizeof(*out_info);
    int err = ioret_to_errno(IOConnectCallMethod(client->conn, kVMAppleKRWSelectorGetInfo,
                                                 in, 2, NULL, 0, NULL, NULL, out_info, &size));
    return err ? err : (out_info->abi_version == VMAPPLEKRW_ABI_VERSION ? 0 : ENOTSUP);
}

int kr64(vmapplekrw_client_t *client, uint64_t va, uint64_t *out_value) {
    if (!client || !out_value) {
        return EINVAL;
    }
    uint32_t count = 1;
    return ioret_to_errno(IOConnectCallScalarMethod(client->conn, kVMAppleKRWSelectorKR64, &va, 1, out_value, &count));
}

int kw64(vmapplekrw_client_t *client, uint64_t va, uint64_t value) {
    if (!client) {
        return EINVAL;
    }
    uint64_t in[2] = { va, value };
    return ioret_to_errno(IOConnectCallScalarMethod(client->conn, kVMAppleKRWSelectorKW64, in, 2, NULL, NULL));
}

int vmapplekrw_kread(vmapplekrw_client_t *client, uint64_t va, void *buf, size_t len) {
    uint8_t *out = buf;
    while (len > 0) {
        size_t skip = va & 7U, part = 8U - skip < len ? 8U - skip : len;
        uint64_t word = 0;
        int err = kr64(client, va - skip, &word);
        if (err != 0) {
            return err;
        }
        memcpy(out, (const uint8_t *)&word + skip, part);
        out += part;
        va += part;
        len -= part;
    }
    return 0;
}

int vmapplekrw_kwrite(vmapplekrw_client_t *client, uint64_t va, const void *buf, size_t len) {
    const uint8_t *in = buf;
    while (len > 0) {
        size_t skip = va & 7U, part = 8U - skip < len ? 8U - skip : len;
        uint64_t word = 0;
        int err = part == 8U ? 0 : kr64(client, va - skip, &word);
        if (err == 0) {
            memcpy((uint8_t *)&word + skip, in, part);
            err = kw64(client, va - skip, word);
        }
        if (err != 0) {
            return err;
        }
        in += part;
        va += part;
        len -= part;
    }
    return 0;
}

typedef struct walk_reader {
    vmapplekrw_client_t *client;
    const vmapplekrw_info_t *info;
} walk_reader_t;

static int read_table(void *ctx, uint64_t pa, uint64_t *out_value) {
    const walk_reader_t *reader = ctx;
    uint64_t va = vmapplekrw_phystokv(reader->info->linear, reader->info->linear_count, pa);
    return va ? kr64(reader->client, va, out_value) : ENOENT;
}

int vmapplekrw_walk(vmapplekrw_client_t *client, const vmapplekrw_info_t *info, uint64_t va,
                    vmapplekrw_ptwalk_t *out_walk) {
    if (!client || !info || !out_walk || ((va >> 55) & 1U) == 0) {
        return EINVAL; /* the kernel's half only */
    }
    walk_reader_t reader = { client, info };
    (void)vmapplekrw_ptwalk_core(va, info->tcr_el1, 0, info->ttbr1_el1, info->mair_el1, read_table, &reader, out_walk);
    return 0;
}

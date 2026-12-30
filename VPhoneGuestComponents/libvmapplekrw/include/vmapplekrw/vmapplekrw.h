/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_H
#define VMAPPLEKRW_H

#include <stddef.h>
#include <stdint.h>
#include <vmapplekrw/vmapplekrw_abi.h>
#include <vmapplekrw/vmapplekrw_core.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Each function returns 0 or an errno. */
typedef struct vmapplekrw_client vmapplekrw_client_t;

int  vmapplekrw_open(vmapplekrw_client_t **out_client);
void vmapplekrw_close(vmapplekrw_client_t *client);

/* Where the kernel is. With a key, the bases come signed with it and `context`. */
int vmapplekrw_get_info(vmapplekrw_client_t *client, vmapplekrw_pac_key_t key, uint64_t context,
                        vmapplekrw_info_t *out_info);

/* One load or store in the kernel. An address that the kernel may not use panics. */
int kr64(vmapplekrw_client_t *client, uint64_t va, uint64_t *out_value);
int kw64(vmapplekrw_client_t *client, uint64_t va, uint64_t value);

/* Any length and alignment, with the two above. A part of a word is read, changed and written. */
int vmapplekrw_kread(vmapplekrw_client_t *client, uint64_t va, void *buf, size_t len);
int vmapplekrw_kwrite(vmapplekrw_client_t *client, uint64_t va, const void *buf, size_t len);

/* Walks the page tables through the kernel's linear mappings. `info` may be signed. */
int vmapplekrw_walk(vmapplekrw_client_t *client, const vmapplekrw_info_t *info, uint64_t va,
                    vmapplekrw_ptwalk_t *out_walk);

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEKRW_H */

/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_H
#define OPENKRW_H

#include <stddef.h>
#include <stdint.h>
#include <openkrw/openkrw_abi.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct openkrw_client openkrw_client_t;

/* Connection lifecycle. */
int  openkrw_open(openkrw_client_t **out_client);
void openkrw_close(openkrw_client_t *client);

/* Shared zero-copy Arena access (returns NULL if not mapped). */
void *openkrw_arena(openkrw_client_t *client, size_t *out_size);

/* Selector 0: GetInfo. */
int openkrw_get_info(openkrw_client_t *client, openkrw_info_t *out_info);

/* Selector 1 & 2: Safe virtual kernel R/W. */
int openkrw_kread(openkrw_client_t *client, uint64_t kva, void *buf, size_t len, uint32_t flags);
int openkrw_kwrite(openkrw_client_t *client, uint64_t kva, const void *buf, size_t len, uint32_t flags);
int openkrw_kread32(openkrw_client_t *client, uint64_t kva, uint32_t *out_val);
int openkrw_kread64(openkrw_client_t *client, uint64_t kva, uint64_t *out_val);
int openkrw_kwrite32(openkrw_client_t *client, uint64_t kva, uint32_t val);
int openkrw_kwrite64(openkrw_client_t *client, uint64_t kva, uint64_t val);

/* Selector 3 & 4: Physical memory / MMIO R/W (width: 0=bulk, 1/2/4/8=exact). */
int openkrw_phys_read(openkrw_client_t *client, uint64_t pa, void *buf, size_t len, uint32_t width, uint32_t flags);
int openkrw_phys_write(openkrw_client_t *client, uint64_t pa, const void *buf, size_t len, uint32_t width, uint32_t flags);

/* Selector 5: AT S1E1R / S1E1W translation. */
int openkrw_kvtophys(openkrw_client_t *client, uint64_t kva, int write_check,
                     uint64_t *out_pa, uint64_t *out_par_el1, int *out_fault);

/* Selector 6: Full L0..L3 page table walk. */
int openkrw_walk_pt(openkrw_client_t *client, uint64_t va, openkrw_ptwalk_t *out_walk);

/* Selector 7: In-kernel AT-guarded pattern scan. */
int openkrw_scan(openkrw_client_t *client, const openkrw_scan_req_t *req,
                 openkrw_scan_hit_t *out_hits, uint32_t max_hits,
                 uint32_t *out_hit_count, uint64_t *out_bytes_scanned, uint64_t *out_pages_skipped);

/* Selector 8: Bounded pointer chain / linked-list walker. */
int openkrw_walk_chain(openkrw_client_t *client, const openkrw_walk_req_t *req,
                       openkrw_walk_node_t *out_nodes, uint32_t max_nodes,
                       uint32_t *out_node_count, uint32_t *out_stop_reason, uint64_t *out_final_va);

/* Selector 9: FPAC-safe PAC oracle. */
int openkrw_pac_op(openkrw_client_t *client, openkrw_pac_op_t op, uint64_t ptr, uint64_t context,
                   uint64_t *out_result, int *out_verified);

/* Selector 10: Whitelisted EL1 system register reader. */
int openkrw_read_sysreg(openkrw_client_t *client, openkrw_sysreg_id_t reg_id, uint64_t *out_val);

/* Selector 11 & 12: Session-scoped or persistent kernel buffer allocation. */
int openkrw_kalloc(openkrw_client_t *client, size_t size, uint32_t flags, openkrw_alloc_info_t *out_info);
int openkrw_kfree(openkrw_client_t *client, uint64_t kva_or_handle, int by_handle);

/* Selector 13: Batched execution & 8-argument KCall. */
int openkrw_batch(openkrw_client_t *client, openkrw_batch_op_t *ops, uint32_t count,
                  uint32_t batch_flags, uint32_t *out_completed);
int openkrw_kcall(openkrw_client_t *client, const openkrw_kcall_args_t *args,
                  uint64_t *out_x0, uint64_t *out_x1);

/* Utility helpers (available on all platforms). */
const char *openkrw_sysreg_name(openkrw_sysreg_id_t reg_id);
int         openkrw_sysreg_from_name(const char *name, openkrw_sysreg_id_t *out_id);
const char *openkrw_pac_op_name(openkrw_pac_op_t op);
int         openkrw_pac_op_from_name(const char *name, openkrw_pac_op_t *out_op);

#ifdef __cplusplus
}
#endif

#endif /* OPENKRW_H */

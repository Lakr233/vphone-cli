/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_ABI_H
#define OPENKRW_ABI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#define OPENKRW_STATIC_ASSERT(cond, msg) static_assert((cond), msg)
#else
#define OPENKRW_STATIC_ASSERT(cond, msg) _Static_assert((cond), msg)
#endif

#define OPENKRW_ABI_VERSION          1U
#define OPENKRW_SERVICE_NAME         "OpenKRWService"
#define OPENKRW_USERCLIENT_CLASS     "OpenKRWUserClient"
#define OPENKRW_ENTITLEMENT_ALLOW    "dev.owngoal.openkrw.allow"
#define OPENKRW_ENTITLEMENT_READONLY "dev.owngoal.openkrw.read-only"

#define kOpenKRWMemoryArena          0U
#define OPENKRW_DEFAULT_ARENA_SIZE   0x40000U /* 256 KiB */
#define OPENKRW_MAX_SCAN_PATTERN     32U
#define OPENKRW_MAX_WALK_FIELDS      8U
#define OPENKRW_MAX_CHAIN_DEPTH      8U
#define OPENKRW_MAX_BATCH_OPS        512U
#define OPENKRW_MAX_KCALL_ARGS       8U
#define OPENKRW_MAX_INLINE_IO        4096U

/* External method selectors (0..13). */
typedef enum openkrw_selector {
    kOpenKRWSelectorGetInfo    = 0,
    kOpenKRWSelectorKRead      = 1,
    kOpenKRWSelectorKWrite     = 2,
    kOpenKRWSelectorPhysRead   = 3,
    kOpenKRWSelectorPhysWrite  = 4,
    kOpenKRWSelectorKVToPhys   = 5,
    kOpenKRWSelectorWalkPT     = 6,
    kOpenKRWSelectorScan       = 7,
    kOpenKRWSelectorWalkChain  = 8,
    kOpenKRWSelectorPACOp      = 9,
    kOpenKRWSelectorReadSysReg = 10,
    kOpenKRWSelectorKAlloc     = 11,
    kOpenKRWSelectorKFree      = 12,
    kOpenKRWSelectorBatch      = 13,
    kOpenKRWSelectorCount      = 14
} openkrw_selector_t;

/* Capability flags returned in openkrw_info_t.capabilities. */
#define OPENKRW_CAP_READ   (1ULL << 0)
#define OPENKRW_CAP_WRITE  (1ULL << 1)
#define OPENKRW_CAP_PHYS   (1ULL << 2)
#define OPENKRW_CAP_KCALL  (1ULL << 3)
#define OPENKRW_CAP_PAC    (1ULL << 4)
#define OPENKRW_CAP_SYSREG (1ULL << 5)
#define OPENKRW_CAP_ARENA  (1ULL << 6)
#define OPENKRW_CAP_KALLOC (1ULL << 7)
#define OPENKRW_CAP_ANCHOR (1ULL << 8)

/* Flags for KRead / KWrite / PhysRead / PhysWrite / Scan. */
#define OPENKRW_FLAG_ALLOW_MMIO    (1U << 0)
#define OPENKRW_FLAG_USE_ARENA     (1U << 1)
#define OPENKRW_FLAG_ICACHE_FLUSH  (1U << 2)
#define OPENKRW_FLAG_FORCE_PHYS_RW (1U << 3)

/* Flags for KAlloc. */
#define OPENKRW_ALLOC_CONTIGUOUS (1U << 0)
#define OPENKRW_ALLOC_PERSISTENT (1U << 1)
#define OPENKRW_ALLOC_ZERO       (1U << 2)

/* Scan modes. */
typedef enum openkrw_scan_mode {
    OPENKRW_SCAN_BYTES   = 0,
    OPENKRW_SCAN_U32     = 1,
    OPENKRW_SCAN_U64     = 2,
    OPENKRW_SCAN_PAC_PTR = 3
} openkrw_scan_mode_t;

/* WalkChain modes and flags. */
typedef enum openkrw_walk_mode {
    OPENKRW_WALK_LIST  = 0,
    OPENKRW_WALK_CHAIN = 1
} openkrw_walk_mode_t;

#define OPENKRW_WALK_STRIP_NEXT_PAC (1U << 0)
#define OPENKRW_WALK_STOP_ON_ZERO   (1U << 1)
#define OPENKRW_WALK_ALLOW_MMIO     (1U << 2)

#define OPENKRW_FIELD_STRIP_PAC     (1U << 0)
#define OPENKRW_FIELD_DEREF_PTR     (1U << 1)

/* Walk stop reasons. */
typedef enum openkrw_walk_stop_reason {
    OPENKRW_WALK_STOP_COMPLETE  = 0,
    OPENKRW_WALK_STOP_ZERO      = 1,
    OPENKRW_WALK_STOP_CYCLE     = 2,
    OPENKRW_WALK_STOP_FAULT     = 3,
    OPENKRW_WALK_STOP_MAX_NODES = 4,
    OPENKRW_WALK_STOP_ARENA_FULL = 5
} openkrw_walk_stop_reason_t;

/* FPAC-safe PAC operations. */
typedef enum openkrw_pac_op {
    OPENKRW_PAC_STRIP_IA  = 0,
    OPENKRW_PAC_STRIP_DA  = 1,
    OPENKRW_PAC_SIGN_IA   = 2,
    OPENKRW_PAC_SIGN_IB   = 3,
    OPENKRW_PAC_SIGN_DA   = 4,
    OPENKRW_PAC_SIGN_DB   = 5,
    OPENKRW_PAC_VERIFY_IA = 6,
    OPENKRW_PAC_VERIFY_IB = 7,
    OPENKRW_PAC_VERIFY_DA = 8,
    OPENKRW_PAC_VERIFY_DB = 9
} openkrw_pac_op_t;

/* Whitelisted EL1 system registers. */
typedef enum openkrw_sysreg_id {
    OPENKRW_SYSREG_MIDR_EL1        = 0,
    OPENKRW_SYSREG_MPIDR_EL1       = 1,
    OPENKRW_SYSREG_ID_AA64PFR0_EL1 = 2,
    OPENKRW_SYSREG_ID_AA64MMFR0_EL1 = 3,
    OPENKRW_SYSREG_ID_AA64MMFR1_EL1 = 4,
    OPENKRW_SYSREG_ID_AA64MMFR2_EL1 = 5,
    OPENKRW_SYSREG_ID_AA64ISAR0_EL1 = 6,
    OPENKRW_SYSREG_ID_AA64ISAR1_EL1 = 7,
    OPENKRW_SYSREG_ID_AA64ISAR2_EL1 = 8,
    OPENKRW_SYSREG_SCTLR_EL1       = 9,
    OPENKRW_SYSREG_TCR_EL1         = 10,
    OPENKRW_SYSREG_TTBR1_EL1       = 11,
    OPENKRW_SYSREG_MAIR_EL1        = 12,
    OPENKRW_SYSREG_VBAR_EL1        = 13,
    OPENKRW_SYSREG_CURRENTEL       = 14,
    OPENKRW_SYSREG_TPIDR_EL1       = 15,
    OPENKRW_SYSREG_COUNT           = 16
} openkrw_sysreg_id_t;

/* KCall PAC branch modes. */
typedef enum openkrw_kcall_pac_mode {
    OPENKRW_KCALL_BLR   = 0,
    OPENKRW_KCALL_BLRAA = 1,
    OPENKRW_KCALL_BLRAB = 2
} openkrw_kcall_pac_mode_t;

/* Batch opcodes. */
typedef enum openkrw_batch_opcode {
    OPENKRW_OP_NOP        = 0,
    OPENKRW_OP_KREAD      = 1,
    OPENKRW_OP_KWRITE     = 2,
    OPENKRW_OP_PHYS_READ  = 3,
    OPENKRW_OP_PHYS_WRITE = 4,
    OPENKRW_OP_KVTOPHYS   = 5,
    OPENKRW_OP_PAC        = 6,
    OPENKRW_OP_SYSREG     = 7,
    OPENKRW_OP_KALLOC     = 8,
    OPENKRW_OP_KFREE      = 9,
    OPENKRW_OP_KCALL      = 10
} openkrw_batch_opcode_t;

#define OPENKRW_BATCH_STOP_ON_ERROR (1U << 0)

/* Selector 0: GetInfo output (96 bytes). */
typedef struct openkrw_info {
    uint32_t abi_version;
    uint32_t page_size;
    uint64_t capabilities;
    uint64_t kernel_base;
    uint64_t kernel_slide;
    uint64_t kc_base;
    uint64_t arena_size;
    uint64_t tcr_el1;
    uint64_t ttbr1_el1;
    uint64_t kext_base;
    uint8_t  kernel_uuid[16];
    uint32_t flags;
    uint32_t reserved;
} openkrw_info_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_info_t) == 96, "openkrw_info_t must be 96 bytes");

/* Selector 6: WalkPT output (112 bytes). */
typedef struct openkrw_ptwalk {
    uint64_t va;
    uint64_t pa;
    uint64_t ttbr;
    uint64_t tte[4];
    uint64_t tte_pa[4];
    uint32_t leaf_level;
    uint32_t page_shift;
    uint32_t granule_size;
    uint32_t status;
    uint8_t  ap;
    uint8_t  sh;
    uint8_t  attr_index;
    uint8_t  mair_attr;
    uint8_t  pxn;
    uint8_t  uxn;
    uint8_t  valid;
    uint8_t  is_block;
} openkrw_ptwalk_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_ptwalk_t) == 112, "openkrw_ptwalk_t must be 112 bytes");

/* Selector 7: Scan request (112 bytes). */
typedef struct openkrw_scan_req {
    uint64_t start_va;
    uint64_t length;
    uint32_t mode;
    uint32_t pattern_len;
    uint32_t alignment;
    uint32_t max_hits;
    uint32_t arena_offset;
    uint32_t flags;
    uint8_t  pattern[OPENKRW_MAX_SCAN_PATTERN];
    uint8_t  mask[OPENKRW_MAX_SCAN_PATTERN];
    uint64_t reserved;
} openkrw_scan_req_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_scan_req_t) == 112, "openkrw_scan_req_t must be 112 bytes");

/* Selector 7: Scan hit record written into Arena (24 bytes). */
typedef struct openkrw_scan_hit {
    uint64_t va;
    uint64_t pa;
    uint64_t value;
} openkrw_scan_hit_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_scan_hit_t) == 24, "openkrw_scan_hit_t must be 24 bytes");

/* Selector 8: Field slice descriptor for WalkChain (16 bytes). */
typedef struct openkrw_walk_field {
    uint32_t offset;
    uint32_t size;
    uint32_t flags;
    uint32_t reserved;
} openkrw_walk_field_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_walk_field_t) == 16, "openkrw_walk_field_t must be 16 bytes");

/* Selector 8: WalkChain request (200 bytes). */
typedef struct openkrw_walk_req {
    uint64_t             start_va;
    uint32_t             mode;
    uint32_t             max_nodes;
    uint32_t             next_offset;
    uint32_t             flags;
    uint32_t             arena_offset;
    uint32_t             field_count;
    uint32_t             chain_depth;
    uint32_t             reserved;
    int32_t              chain_offsets[OPENKRW_MAX_CHAIN_DEPTH];
    openkrw_walk_field_t fields[OPENKRW_MAX_WALK_FIELDS];
} openkrw_walk_req_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_walk_req_t) == 200, "openkrw_walk_req_t must be 200 bytes");

/* Selector 8: WalkChain node record written into Arena (88 bytes). */
typedef struct openkrw_walk_node {
    uint64_t node_va;
    uint64_t next_va;
    uint32_t field_count;
    uint32_t status;
    uint64_t values[OPENKRW_MAX_WALK_FIELDS];
} openkrw_walk_node_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_walk_node_t) == 88, "openkrw_walk_node_t must be 88 bytes");

/* KCall structured arguments (96 bytes). */
typedef struct openkrw_kcall_args {
    uint64_t fn_va;
    uint64_t args[OPENKRW_MAX_KCALL_ARGS];
    uint64_t pac_context;
    uint32_t pac_mode;
    uint32_t flags;
    uint64_t reserved;
} openkrw_kcall_args_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_kcall_args_t) == 96, "openkrw_kcall_args_t must be 96 bytes");

/* Selector 11: KAlloc output (32 bytes). */
typedef struct openkrw_alloc_info {
    uint64_t kva;
    uint64_t pa;
    uint64_t size;
    uint32_t flags;
    uint32_t handle;
} openkrw_alloc_info_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_alloc_info_t) == 32, "openkrw_alloc_info_t must be 32 bytes");

/* Selector 13: Batch operation descriptor (128 bytes). */
typedef struct openkrw_batch_op {
    uint32_t op;
    uint32_t flags;
    int32_t  status;
    uint32_t aux;
    uint64_t addr;
    uint64_t size;
    uint64_t arena_offset;
    uint64_t args[OPENKRW_MAX_KCALL_ARGS];
    uint64_t out0;
    uint64_t out1;
    uint64_t reserved;
} openkrw_batch_op_t;
OPENKRW_STATIC_ASSERT(sizeof(openkrw_batch_op_t) == 128, "openkrw_batch_op_t must be 128 bytes");

#ifdef __cplusplus
}
#endif

#endif /* OPENKRW_ABI_H */

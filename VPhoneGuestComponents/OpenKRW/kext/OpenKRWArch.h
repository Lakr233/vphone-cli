/* SPDX-License-Identifier: MIT */
#ifndef OPENKRW_ARCH_H
#define OPENKRW_ARCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct openkrw_kcall_ret {
    uint64_t x0;
    uint64_t x1;
} openkrw_kcall_ret_t;

/* IRQ-masked ARM64 stage-1 EL1 address translation. */
uint64_t openkrw_arch_at_s1e1r(uint64_t va);
uint64_t openkrw_arch_at_s1e1w(uint64_t va);

/* Width-exact MMIO reads/writes with full system barrier (dsb sy). */
uint8_t  openkrw_arch_mmio_read8(volatile const void *addr);
uint16_t openkrw_arch_mmio_read16(volatile const void *addr);
uint32_t openkrw_arch_mmio_read32(volatile const void *addr);
uint64_t openkrw_arch_mmio_read64(volatile const void *addr);
void     openkrw_arch_mmio_write8(volatile void *addr, uint8_t val);
void     openkrw_arch_mmio_write16(volatile void *addr, uint16_t val);
void     openkrw_arch_mmio_write32(volatile void *addr, uint32_t val);
void     openkrw_arch_mmio_write64(volatile void *addr, uint64_t val);

/* Data cache clean to PoU + instruction cache invalidate to PoU. */
void openkrw_arch_cache_flush_exec(uint64_t addr, uint64_t size);

/* FPAC-safe PAC primitives (no aut* instructions on untrusted pointers). */
uint64_t openkrw_arch_xpaci(uint64_t ptr);
uint64_t openkrw_arch_xpacd(uint64_t ptr);
uint64_t openkrw_arch_pacia(uint64_t ptr, uint64_t ctx);
uint64_t openkrw_arch_pacib(uint64_t ptr, uint64_t ctx);
uint64_t openkrw_arch_pacda(uint64_t ptr, uint64_t ctx);
uint64_t openkrw_arch_pacdb(uint64_t ptr, uint64_t ctx);

/* Whitelisted EL1 sysreg reader (returns 0 on success, -1 on invalid id). */
int      openkrw_arch_read_sysreg(uint32_t reg_id, uint64_t *out_val);
uint64_t openkrw_arch_read_ttbr0_el1(void);

/* 8-argument KCall trampoline (BLR / BLRAA / BLRAB) returning {x0, x1}. */
openkrw_kcall_ret_t openkrw_arch_kcall(
    uint64_t fn_ptr,
    const uint64_t args[8],
    uint64_t pac_context,
    uint32_t pac_mode);

/* Spinlock hint. */
void openkrw_arch_yield(void);

#ifdef __cplusplus
}
#endif

#endif /* OPENKRW_ARCH_H */

/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEKRW_ARCH_H
#define VMAPPLEKRW_ARCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* One load, one store. What the kernel may not do panics, as it does on a phone. */
uint64_t vmapplekrw_kr64(uint64_t va);
void     vmapplekrw_kw64(uint64_t va, uint64_t value);

/* PAR_EL1 of a stage-1 translation for a read at EL1. */
uint64_t vmapplekrw_arch_at_s1e1r(uint64_t va);

uint64_t vmapplekrw_arch_xpaci(uint64_t ptr);
uint64_t vmapplekrw_arch_xpacd(uint64_t ptr);
uint64_t vmapplekrw_arch_pacia(uint64_t ptr, uint64_t context);
uint64_t vmapplekrw_arch_pacib(uint64_t ptr, uint64_t context);
uint64_t vmapplekrw_arch_pacda(uint64_t ptr, uint64_t context);
uint64_t vmapplekrw_arch_pacdb(uint64_t ptr, uint64_t context);
uint64_t vmapplekrw_arch_tcr_el1(void);
uint64_t vmapplekrw_arch_ttbr1_el1(void);
uint64_t vmapplekrw_arch_mair_el1(void);

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEKRW_ARCH_H */

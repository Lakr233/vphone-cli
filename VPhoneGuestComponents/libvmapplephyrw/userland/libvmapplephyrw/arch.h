/* SPDX-License-Identifier: MIT */
#ifndef VMAPPLEPHYRW_ARCH_H
#define VMAPPLEPHYRW_ARCH_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Invokes HVC #0 with X0..X3 and stores returned X1 in *out_value when non-NULL. */
int64_t vmapplephyrw_host_call(uint64_t function, uint64_t pa, uint64_t size,
                               uint64_t value, uint64_t *out_value);

#ifdef __cplusplus
}
#endif

#endif /* VMAPPLEPHYRW_ARCH_H */

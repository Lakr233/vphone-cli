#ifndef VPHONE_X1_EMULATION_H
#define VPHONE_X1_EMULATION_H

#include <stdbool.h>
#include <stdint.h>

bool vp_x1_is_emulated_simd_instruction(uint32_t instruction);
bool vp_x1_emulate_simd_instruction(uint32_t instruction, uint8_t vregs[32][16]);

#endif

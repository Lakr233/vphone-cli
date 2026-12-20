#ifndef VPHONE_X1_LOWERING_H
#define VPHONE_X1_LOWERING_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

bool vp_x1_lower_instruction(uint32_t instruction, uint32_t *replacement);

/// Lowers, inside one page, every PAuth_LR prologue and immediate-form
/// epilogue that pair up: the epilogue's label holds a prologue of the same
/// key. A pair is strong evidence that both words are code: data that looks
/// like one X1 instruction is left alone, but a data word shaped like an
/// immediate epilogue whose label lands on a real prologue of its key would
/// be rewritten (about 1e-7 per random word, fixed per OS build). `window`
/// is the original code around the page, `page` its `count` words starting
/// at `window[first]`, already copied by the caller; words are lowered only
/// in `page`. Returns the rewrites.
size_t vp_x1_lower_paired_page(const uint32_t *window, size_t window_count,
    size_t first, size_t count, uint32_t *page);

#endif

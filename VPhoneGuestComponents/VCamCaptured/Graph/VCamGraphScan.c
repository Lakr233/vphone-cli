#include "VCamGraphScan.h"

#include <string.h>

// The shape the scan expects, in captureSession_buildGraphWithConfiguration
// as built on iOS 27.3.1. The session has no master clock here:
//
//   loop:                                       for each camera pipeline
//     ldr  x0, [x8, x23, lsl #3]
//     bl   -[FigCaptureCameraSourcePipeline requiresMasterClock]
//     orr  w21, w21, w0
//     ...
//     b.ne loop
//     ...
//     tbz  w21, #0, build                       none requires it
//     mov  w8, #-12783                          the session fails
//     ...
//   build:
//
//   -[FigCaptureCameraSourcePipeline requiresMasterClock]:
//     cbz  x0, return
//     pacibsp
//     ...                                       x0 = [_synchronizerNodes count]
//     cmp  x0, #0
//     cset w0, ne
//     ...
//   return:
//     ret
//
// The error code alone is no anchor: it is CMCapture's common "bad
// parameter", in more than thirty functions.

// MARK: - decoding

#define VCC_CLOCK_LOOP_LIMIT 64u    // words from the collected bit to the branch
#define VCC_CLOCK_METHOD_LIMIT 32u  // words of requiresMasterClock
#define VCC_CLOCK_ERROR_LIMIT 64    // words the branch skips

static int64_t vcc_signed(uint32_t value, unsigned bits) {
  uint32_t sign = 1u << (bits - 1);
  return (int64_t)(value ^ sign) - (int64_t)sign;
}

// mov w<n>, #-12783, as movn.
static int vcc_is_bad_parameter(uint32_t w) {
  return (w & 0xFFFFFFE0u) == 0x12863DC0u;
}

// tbz w<n>, #0, <forward>
static int vcc_is_skip_unless_set(uint32_t w, unsigned *reg, int64_t *words) {
  if ((w & 0xFFF80000u) != 0x36000000u) return 0;
  *reg = w & 0x1Fu;
  *words = vcc_signed((w >> 5) & 0x3FFFu, 14);
  return *reg != 31 && *words > 1 && *words <= VCC_CLOCK_ERROR_LIMIT;
}

// orr w<reg>, w<reg>, w0, in either order.
static int vcc_is_collect(uint32_t w, unsigned reg) {
  return w == (0x2A000000u | (reg << 5) | reg) ||
         w == (0x2A000000u | (reg << 16) | reg);
}

static int vcc_is_call(uint32_t w) { return (w & 0xFC000000u) == 0x94000000u; }

static int vcc_is_pac_entry(uint32_t w) {
  // pacibsp, pacibsppc, pacnbibsppc
  return w == 0xD503237Fu || w == 0xDAC1A7FEu || w == 0xDAC187FEu;
}

static int vcc_is_return_word(uint32_t w) {
  // ret; retaa, retab and their sppcr forms; retaasppc and retabsppc.
  return w == 0xD65F03C0u || (w & 0xFFFFFBE0u) == 0xD65F0BE0u ||
         (w & 0xFFC0001Fu) == 0x5500001Fu;
}

// MARK: - scan

// A method that signs, counts something and returns whether there is any.
static int vcc_returns_any(const vcc_graph_text_t *text, uintptr_t addr) {
  if (addr < text->addr || (addr & 3)) return 0;
  size_t start = (addr - text->addr) / 4;
  if (start >= text->count || text->count - start < 4) return 0;
  const uint32_t *w = text->words + start;
  size_t limit = text->count - start;
  if (limit > VCC_CLOCK_METHOD_LIMIT) limit = VCC_CLOCK_METHOD_LIMIT;
  size_t entry = vcc_is_pac_entry(w[0]) ? 0 : 1;
  if (!vcc_is_pac_entry(w[entry])) return 0;
  int any = 0;
  for (size_t i = entry + 1; i < limit && !vcc_is_pac_entry(w[i]); i++) {
    if (vcc_is_return_word(w[i])) return any;
    // cmp x0, #0; cset w0, ne
    if (w[i - 1] == 0xF100001Fu && w[i] == 0x1A9F07E0u) any = 1;
  }
  return 0;
}

int vcc_find_clock_check(const vcc_graph_text_t *text, vcc_clock_check_t *out) {
  unsigned checks = 0;
  memset(out, 0, sizeof(*out));
  for (size_t i = 1; i < text->count; i++) {
    unsigned reg = 0;
    int64_t skip = 0;
    if (!vcc_is_bad_parameter(text->words[i]) ||
        !vcc_is_skip_unless_set(text->words[i - 1], &reg, &skip)) {
      continue;
    }
    // The bit the branch tests comes from the pipelines' answers.
    size_t branch = i - 1;
    size_t floor = branch > VCC_CLOCK_LOOP_LIMIT ? branch - VCC_CLOCK_LOOP_LIMIT : 1;
    uintptr_t requirement = 0;
    for (size_t j = branch; j-- > floor;) {
      uint32_t w = text->words[j];
      if (vcc_is_pac_entry(w) || vcc_is_return_word(w)) break;
      if (!vcc_is_collect(w, reg) || !vcc_is_call(text->words[j - 1])) continue;
      uintptr_t target = text->addr + (j - 1) * 4 +
                         (uintptr_t)(vcc_signed(text->words[j - 1] & 0x03FFFFFFu, 26) * 4);
      if (vcc_returns_any(text, target)) requirement = target;
      break;
    }
    if (!requirement) continue;
    checks++;
    out->branch = text->addr + branch * 4;
    out->original = text->words[branch];
    out->replacement = 0x14000000u | ((uint32_t)skip & 0x03FFFFFFu);
    out->requirement = requirement;
  }
  if (checks == 1) return 0;
  memset(out, 0, sizeof(*out));
  return checks ? -2 : -1;
}

#ifndef VCAM_GRAPH_SCAN_H
#define VCAM_GRAPH_SCAN_H

// Locates the check that ends the session graph of a camera without a
// hardware clock, by decoding CMCapture's instructions. It reads words only,
// never the process, so the host test runs the same code over synthetic and
// real instruction streams.

#include <stddef.h>
#include <stdint.h>

#pragma GCC visibility push(hidden)

// An image's __text: `words` as readable memory, `addr` the address the
// code runs at (the same as `words` in the guest; anything in a test).
typedef struct {
  const uint32_t *words;
  uintptr_t addr;
  size_t count;
} vcc_graph_text_t;

typedef struct {
  uintptr_t branch;       // the branch over the error, taken without a need
  uint32_t original;      // that branch
  uint32_t replacement;   // `b` to the same target
  uintptr_t requirement;  // -[FigCaptureCameraSourcePipeline requiresMasterClock]
} vcc_clock_check_t;

// Finds the check. Returns 0 and fills *out on success, or the negative
// number of the step that failed:
//   -1 no branch over the error follows a loop that collects a requirement
//   -2 more than one does
int vcc_find_clock_check(const vcc_graph_text_t *text, vcc_clock_check_t *out);

#pragma GCC visibility pop

#endif

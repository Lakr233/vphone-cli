#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// Run the native in-guest CPU (Geekbench-class) + Metal GPU (3DMark-class) + Storage benchmark.
/// `profile` may be NULL, "quick", or "standard".
/// Returns a malloc-owned UTF-8 JSON envelope (`{"ok":true,"result":{...}}`).
char *vp_benchmark_copy_json(const char *profile);

#ifdef __cplusplus
}
#endif

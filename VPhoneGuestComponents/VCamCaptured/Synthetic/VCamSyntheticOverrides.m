#include "VCamSynthetic.h"

// Whether a value of type `encoding` fits `kind`: 'p' an object or another
// pointer, 'i' a 32-bit integer, 'B' a flag.
static BOOL vcc_type_fits(const char *encoding, char kind) {
  while (*encoding && strchr("rnNoORVA", *encoding)) encoding++;
  if (!*encoding) return NO;
  switch (kind) {
    case 'p': return strchr("@#^*:", *encoding) != NULL;
    case 'i': return strchr("iI", *encoding) != NULL;
    case 'B': return strchr("Bc", *encoding) != NULL;
    default: return NO;
  }
}

BOOL vcc_add_overrides(Class cls, const vcc_override_t *overrides, unsigned count) {
  Class parent = class_getSuperclass(cls);
  NSMutableArray<NSString *> *absent = [NSMutableArray array];
  BOOL complete = YES;
  for (unsigned i = 0; i < count; i++) {
    const vcc_override_t *item = &overrides[i];
    SEL sel = sel_registerName(item->name);
    Method method = parent ? class_getInstanceMethod(parent, sel) : NULL;
    if (!method) {
      [absent addObject:@(item->name)];
      continue;
    }
    char type[128];
    size_t arguments = strlen(item->shape) - 1;
    BOOL fits = method_getNumberOfArguments(method) == arguments + 2;
    method_getReturnType(method, type, sizeof(type));
    fits = fits && vcc_type_fits(type, item->shape[0]);
    for (unsigned a = 0; fits && a < arguments; a++) {
      method_getArgumentType(method, a + 2, type, sizeof(type));
      fits = vcc_type_fits(type, item->shape[a + 1]);
    }
    if (!fits || !class_addMethod(cls, sel, item->imp, method_getTypeEncoding(method))) {
      vcc_log(@"  %s: MISSING override of -[%s %s], its types are %s", class_getName(cls),
              class_getName(parent), item->name, method_getTypeEncoding(method) ?: "unknown");
      complete = NO;
    }
  }
  if (absent.count) {
    vcc_log(@"  %s: nothing to override in %s for %@", class_getName(cls),
            parent ? class_getName(parent) : "no class", [absent componentsJoinedByString:@", "]);
  }
  return complete;
}

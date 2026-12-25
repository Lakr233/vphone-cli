/*
 * Host proof harness for the overrides of cameracaptured's synthetic device
 * and stream (VCamCaptured/Synthetic/VCamSyntheticOverrides.m): an override is
 * added only where the superclass has the method, with the types it has there.
 *
 * Build/run:  make -C VPhoneGuestComponents test-vcam-overrides
 */

#include "VCamSynthetic.h"

static int g_checks = 0;
static int g_fails = 0;
static NSMutableString *g_log;

#define CHECK(cond)                                     \
  do {                                                  \
    g_checks++;                                         \
    if (!(cond)) {                                      \
      g_fails++;                                        \
      printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
    }                                                   \
  } while (0)

void vcc_log(NSString *format, ...) {
  va_list arguments;
  va_start(arguments, format);
  [g_log appendFormat:@"%@\n", [[NSString alloc] initWithFormat:format arguments:arguments]];
  va_end(arguments);
}

// MARK: - the capture class of a release

@interface VCamTestStream : NSObject
@end

@implementation VCamTestStream
- (id)copyProperty:(id)property error:(int *)error { return @"parent"; }
- (id)getProperty:(id)property error:(int *)error { return @"parent"; }
- (id)_copyProperty:(id)property requireSupported:(BOOL)supported error:(int *)error { return @"parent"; }
- (int)setProperty:(id)property value:(id)value { return -1; }
- (id)supportedProperties { return nil; }
@end

/// `copyProperty:error:` answers a number, which an object must not replace.
@interface VCamTestOtherStream : NSObject
@end

@implementation VCamTestOtherStream
- (int)copyProperty:(id)property error:(int *)error { return 7; }
- (id)getProperty:(id)property error:(int *)error { return @"parent"; }
@end

// Copies, as their names say: ARC wants a retained object from them.
static __attribute__((ns_returns_retained)) id copies(id self, SEL _cmd, id property, int *error) {
  if (error) *error = 0;
  return property;
}
static __attribute__((ns_returns_retained)) id copies_underscore(id self, SEL _cmd, id property, BOOL supported, int *error) {
  if (error) *error = supported;
  return property;
}
static int sets(id self, SEL _cmd, id property, id value) { return 0; }
static id supports(id self, SEL _cmd) { return @[]; }

static Class subclass(Class parent, const char *name) {
  Class cls = objc_allocateClassPair(parent, name, 0);
  CHECK(cls != Nil);
  g_log = [NSMutableString string];
  return cls;
}

int main(void) {
  @autoreleasepool {
    const vcc_override_t all[] = {
        {"copyProperty:error:", (IMP)copies, "ppp"},
        {"getProperty:error:", (IMP)copies, "ppp"},
        {"_copyProperty:requireSupported:error:", (IMP)copies_underscore, "ppBp"},
        {"setProperty:value:", (IMP)sets, "ipp"},
        {"supportedProperties", (IMP)supports, "p"},
    };
    Class cls = subclass([VCamTestStream class], "VCamTestSynthStream");
    CHECK(vcc_add_overrides(cls, all, 5));
    CHECK(g_log.length == 0);
    objc_registerClassPair(cls);
    VCamTestStream *stream = [cls new];
    int error = 5;
    CHECK([[stream copyProperty:@"p" error:&error] isEqual:@"p"] && error == 0);
    CHECK([[stream _copyProperty:@"q" requireSupported:YES error:&error] isEqual:@"q"] && error == 1);
    CHECK([stream setProperty:@"p" value:@"v"] == 0);
    CHECK([[stream supportedProperties] isEqual:@[]]);
    // The override carries the types of the method it replaces.
    for (int i = 0; i < 5; i++) {
      SEL sel = sel_registerName(all[i].name);
      const char *types = method_getTypeEncoding(class_getInstanceMethod(cls, sel));
      CHECK(!strcmp(types, method_getTypeEncoding(class_getInstanceMethod([VCamTestStream class], sel))));
    }

    // A direct method is not in its class: nothing is added, and the log says so.
    const vcc_override_t direct[] = {
        {"copyProperty:error:", (IMP)copies, "ppp"},
        {"copyPropertyIfSupported:error:", (IMP)copies, "ppp"},
    };
    cls = subclass([VCamTestStream class], "VCamTestSynthDirect");
    CHECK(vcc_add_overrides(cls, direct, 2));
    CHECK([g_log containsString:@"nothing to override in VCamTestStream for copyPropertyIfSupported:error:"]);
    objc_registerClassPair(cls);
    CHECK(!class_getInstanceMethod(cls, sel_registerName("copyPropertyIfSupported:error:")));
    stream = [cls new];
    CHECK([[stream copyProperty:@"p" error:NULL] isEqual:@"p"]);

    // Another return type is refused, by name.
    cls = subclass([VCamTestOtherStream class], "VCamTestSynthOther");
    CHECK(!vcc_add_overrides(cls, all, 2));
    CHECK([g_log containsString:@"MISSING override of -[VCamTestOtherStream copyProperty:error:]"]);
    CHECK(![g_log containsString:@"getProperty"]);
    objc_disposeClassPair(cls);

    // So are other arguments.
    const vcc_override_t arguments[] = {
        {"supportedProperties", (IMP)copies, "pp"},
        {"setProperty:value:", (IMP)sets, "ipi"},
        {"_copyProperty:requireSupported:error:", (IMP)copies_underscore, "ppip"},
    };
    for (int i = 0; i < 3; i++) {
      char name[64];
      snprintf(name, sizeof(name), "VCamTestSynthArguments%d", i);
      cls = subclass([VCamTestStream class], name);
      CHECK(!vcc_add_overrides(cls, &arguments[i], 1));
      CHECK([g_log containsString:@"MISSING override"]);
      objc_disposeClassPair(cls);
    }
    printf("VCamSyntheticOverridesTests: %d checks, %d failed\n", g_checks, g_fails);
  }
  return g_fails ? 1 : 0;
}

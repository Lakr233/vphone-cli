// AVCaptureSession state guards, client-driven running/notification/KVO
// lifecycle, synchronization clock / input port fallbacks, and input
// diagnostics for vcam-bound sessions.

#import "CamFixPrivate.h"

// MARK: - AVCaptureSession state guards
//
// For virtual-camera sessions, cameracaptured builds no running capture graph.
// Calling Apple's _setRunning:YES -> _buildAndRunGraph: blocks for 9 s on
// runLoopCondition and resets _internal->running to NO without posting
// AVCaptureSessionDidStartRunningNotification or firing KVO on "running".
//
// Track explicit client start/stop transitions per session so:
//   1. Before -startRunning, -isRunning returns NO (pure read-only getter,
//      safe during -dealloc and matching real AVFoundation).
//   2. On -startRunning (or -_setRunning:YES), the session enters vcam-running
//      mode, short-circuiting Apple's 9 s graph wait while preserving
//      beginConfiguration/commitConfiguration validation, firing KVO on
//      "running", posting AVCaptureInputPortFormatDescriptionDidChangeNotification
//      and AVCaptureSessionDidStartRunningNotification, and arming delivery.
//   3. Daemon-initiated _setRunning:NO and _setInterrupted:YES are suppressed
//      until the client explicitly calls -stopRunning.
//   4. On -stopRunning, the session leaves vcam-running mode, stops delivery
//      and previewing, posts AVCaptureSessionDidStopRunningNotification, and
//      fires KVO on "running".

static IMP cfx_orig_setRunning = NULL;
static IMP cfx_orig_setInterrupted = NULL;
static IMP cfx_orig_startRunning = NULL;
static IMP cfx_orig_stopRunning = NULL;
static IMP cfx_orig_addInput = NULL;
static IMP cfx_orig_addInputNoConn = NULL;
static IMP cfx_orig_isRunning = NULL;
static IMP cfx_orig_isInterrupted = NULL;
static IMP cfx_orig_syncClock = NULL;
static IMP cfx_orig_masterClock = NULL;
static IMP cfx_orig_port_formatDesc = NULL;
static IMP cfx_orig_port_clock = NULL;

static const char kCFXClientStartedKey = 0;
static const char kCFXSessionRunningKey = 0;
static const char kCFXClientStoppedKey = 0;

BOOL cfx_session_is_client_stopped(AVCaptureSession *session) {
  if (!session) return NO;
  return [objc_getAssociatedObject(session, &kCFXClientStoppedKey) boolValue];
}

static BOOL cfx_session_has_running_flag(id session) {
  if (!session) return NO;
  return [objc_getAssociatedObject(session, &kCFXSessionRunningKey) boolValue];
}

BOOL cfx_session_is_vcam_running(AVCaptureSession *session) {
  return cfx_session_has_running_flag(session) && cfx_session_is_for_vcam(session);
}

BOOL cfx_has_session_running_hook(void) {
  return cfx_orig_setRunning != NULL;
}

static BOOL cfx_session_is_being_configured(id session) {
  SEL cfgSel = NSSelectorFromString(@"isBeingConfigured");
  if (![session respondsToSelector:cfgSel]) return NO;
  return ((BOOL (*)(id, SEL))objc_msgSend)(session, cfgSel);
}

// Diagnoses why a vcam session never reaches the daemon's graph builder:
// logs what the client thinks its session looks like at start time.
static void cfx_log_session_start(AVCaptureSession *session) {
  @try {
    Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
    NSMutableArray *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"inputs=%lu",
                      (unsigned long)session.inputs.count]];
    for (AVCaptureInput *inp in session.inputs) {
      NSString *uid = nil;
      if (devInputCls && [inp isKindOfClass:devInputCls]) {
        uid = ((AVCaptureDeviceInput *)inp).device.uniqueID;
      }
      [lines addObject:[NSString stringWithFormat:@"input %@ cls=%@ ports=%lu",
                        uid ?: @"?",
                        NSStringFromClass([inp class]),
                        (unsigned long)inp.ports.count]];
    }
    for (AVCaptureOutput *outp in session.outputs) {
      BOOL anyEnabled = NO;
      NSUInteger videoConns = 0;
      for (AVCaptureConnection *c in outp.connections) {
        if (c.enabled || c.active) anyEnabled = YES;
        for (AVCaptureInputPort *port in c.inputPorts) {
          if ([port.mediaType isEqualToString:AVMediaTypeVideo]) {
            videoConns++;
            break;
          }
        }
      }
      [lines addObject:[NSString stringWithFormat:@"output %@ conns=%lu video=%lu anyEnabled/Active=%d",
                        NSStringFromClass([outp class]),
                        (unsigned long)outp.connections.count,
                        (unsigned long)videoConns,
                        anyEnabled]];
    }
    cfxlog(@"[session start] %p %@", session, [lines componentsJoinedByString:@" | "]);
  } @catch (NSException *e) {
    cfxlog(@"[session start] dump exception: %@", e);
  }
}

static void cfx_post_vcam_port_format_notifications(AVCaptureSession *session) {
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  if (!devInputCls) return;
  @try {
    for (AVCaptureInput *inp in session.inputs) {
      if (![inp isKindOfClass:devInputCls]) continue;
      AVCaptureDevice *dev = ((AVCaptureDeviceInput *)inp).device;
      if (cfx_vcam_index_for_uid(dev.uniqueID) < 0) continue;
      for (AVCaptureInputPort *port in inp.ports) {
        if (![port.mediaType isEqualToString:AVMediaTypeVideo]) continue;
        if (port.formatDescription != NULL) {
          [[NSNotificationCenter defaultCenter]
              postNotificationName:AVCaptureInputPortFormatDescriptionDidChangeNotification
                            object:port];
        }
      }
    }
  } @catch (NSException *e) {}
}

static void cfx_activate_vcam_session(id self, BOOL callOrigStartRunning, SEL startSel) {
  BOOL wasRunning = cfx_session_has_running_flag(self);
  objc_setAssociatedObject(self, &kCFXClientStoppedKey, nil, OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self, &kCFXClientStartedKey, @YES, OBJC_ASSOCIATION_RETAIN);
  if (wasRunning) {
    cfx_track_vcam_session(self);
    cfx_preview_start_timer();
    cfx_start_scan_timer();
    if (callOrigStartRunning && cfx_orig_startRunning) {
      ((void (*)(id, SEL))cfx_orig_startRunning)(self, startSel);
    }
    return;
  }

  [self willChangeValueForKey:@"running"];
  objc_setAssociatedObject(self, &kCFXSessionRunningKey, @YES, OBJC_ASSOCIATION_RETAIN);
  // With isRunning now returning YES, Apple's -[AVCaptureSession startRunning]
  // acquires its lock, validates !isBeingConfigured, sees [self isRunning] == YES,
  // and returns immediately without entering the 9 s _buildAndRunGraph: wait.
  if (callOrigStartRunning && cfx_orig_startRunning) {
    ((void (*)(id, SEL))cfx_orig_startRunning)(self, startSel);
  }
  cfx_log_session_start(self);
  cfx_track_vcam_session(self);
  cfx_preview_start_timer();
  cfx_start_scan_timer();
  cfx_post_vcam_port_format_notifications(self);
  [[NSNotificationCenter defaultCenter]
      postNotificationName:AVCaptureSessionDidStartRunningNotification
                    object:self];
  cfxlog(@"posted session start for %p", self);
  [self didChangeValueForKey:@"running"];
}

static void cfx_session_setRunning_hook(id self, SEL _cmd, BOOL running) {
  if (running && cfx_session_is_for_vcam(self)) {
    if (!cfx_session_has_running_flag(self)) {
      cfx_activate_vcam_session(self, NO, NULL);
    }
    return;
  }
  if (!running && (cfx_session_is_for_vcam(self) || cfx_session_has_running_flag(self)) &&
      !cfx_session_is_client_stopped(self)) {
    cfxlog(@"[session _setRunning:NO] suppressed for vcam session %p", self);
    return;
  }
  typedef void (*OrigFn)(id, SEL, BOOL);
  ((OrigFn)cfx_orig_setRunning)(self, _cmd, running);
}

static void cfx_session_startRunning_hook(id self, SEL _cmd) {
  if (cfx_session_is_being_configured(self)) {
    typedef void (*OrigFn)(id, SEL);
    ((OrigFn)cfx_orig_startRunning)(self, _cmd);
    return;
  }
  if (cfx_session_is_for_vcam(self)) {
    cfx_activate_vcam_session(self, YES, _cmd);
    return;
  }
  objc_setAssociatedObject(self, &kCFXClientStoppedKey, nil, OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self, &kCFXClientStartedKey, @YES, OBJC_ASSOCIATION_RETAIN);
  typedef void (*OrigFn)(id, SEL);
  ((OrigFn)cfx_orig_startRunning)(self, _cmd);
}

static void cfx_session_note_input_added(id self) {
  if (![objc_getAssociatedObject(self, &kCFXClientStartedKey) boolValue]) return;
  if (!cfx_session_is_for_vcam(self)) return;
  if (cfx_session_has_running_flag(self)) {
    // Re-arm tracking and timers after an in-flight camera switch
    // (removeInput: followed by addInput:) where the pump may have parked
    // while no vcam input was attached.
    cfx_track_vcam_session(self);
    cfx_preview_start_timer();
    cfx_start_scan_timer();
    cfx_post_vcam_port_format_notifications(self);
    return;
  }

  BOOL real = cfx_orig_isRunning
                  ? ((BOOL (*)(id, SEL))cfx_orig_isRunning)(self, @selector(isRunning))
                  : NO;
  if (real) {
    objc_setAssociatedObject(self, &kCFXSessionRunningKey, @YES, OBJC_ASSOCIATION_RETAIN);
    cfx_log_session_start(self);
    cfx_track_vcam_session(self);
    cfx_preview_start_timer();
    cfx_start_scan_timer();
    cfx_post_vcam_port_format_notifications(self);
  } else {
    cfx_activate_vcam_session(self, NO, NULL);
  }
}

static void cfx_session_addInput_hook(id self, SEL _cmd, AVCaptureInput *input) {
  typedef void (*OrigFn)(id, SEL, AVCaptureInput *);
  ((OrigFn)cfx_orig_addInput)(self, _cmd, input);
  cfx_session_note_input_added(self);
}

static void cfx_session_addInputNoConn_hook(id self, SEL _cmd, AVCaptureInput *input) {
  typedef void (*OrigFn)(id, SEL, AVCaptureInput *);
  ((OrigFn)cfx_orig_addInputNoConn)(self, _cmd, input);
  cfx_session_note_input_added(self);
}

static void cfx_session_stopRunning_hook(id self, SEL _cmd) {
  if (cfx_session_is_being_configured(self)) {
    typedef void (*OrigFn)(id, SEL);
    ((OrigFn)cfx_orig_stopRunning)(self, _cmd);
    return;
  }
  BOOL wasVcamRunning = cfx_session_has_running_flag(self);
  BOOL realWasRunning =
      cfx_orig_isRunning
          ? ((BOOL (*)(id, SEL))cfx_orig_isRunning)(self, @selector(isRunning))
          : NO;
  objc_setAssociatedObject(self, &kCFXClientStartedKey, nil, OBJC_ASSOCIATION_RETAIN);
  objc_setAssociatedObject(self, &kCFXClientStoppedKey, @YES, OBJC_ASSOCIATION_RETAIN);
  if (wasVcamRunning) {
    if (realWasRunning) {
      // Underlying AVFoundation session was really running (e.g. started empty
      // before the vcam input was added). Let original -stopRunning emit the
      // single KVO change and AVCaptureSessionDidStopRunningNotification.
      objc_setAssociatedObject(self, &kCFXSessionRunningKey, nil, OBJC_ASSOCIATION_RETAIN);
      cfx_untrack_vcam_session(self);
      cfx_preview_note_session_stopped(self);
      typedef void (*OrigFn)(id, SEL);
      ((OrigFn)cfx_orig_stopRunning)(self, _cmd);
    } else {
      [self willChangeValueForKey:@"running"];
      objc_setAssociatedObject(self, &kCFXSessionRunningKey, nil, OBJC_ASSOCIATION_RETAIN);
      cfx_untrack_vcam_session(self);
      cfx_preview_note_session_stopped(self);
      typedef void (*OrigFn)(id, SEL);
      ((OrigFn)cfx_orig_stopRunning)(self, _cmd);
      [[NSNotificationCenter defaultCenter]
          postNotificationName:AVCaptureSessionDidStopRunningNotification
                        object:self];
      [self didChangeValueForKey:@"running"];
    }
    return;
  }
  if (cfx_session_is_for_vcam(self)) {
    cfx_untrack_vcam_session(self);
  }
  typedef void (*OrigFn)(id, SEL);
  ((OrigFn)cfx_orig_stopRunning)(self, _cmd);
}

static void cfx_session_setInterrupted_hook(id self, SEL _cmd,
                                              BOOL interrupted,
                                              long reason,
                                              id interruptor) {
  if (interrupted && cfx_session_is_for_vcam(self)) {
    cfxlog(@"[session _setInterrupted:YES reason=%ld] suppressed for vcam session %p",
           reason, self);
    return;
  }
  typedef void (*OrigFn)(id, SEL, BOOL, long, id);
  ((OrigFn)cfx_orig_setInterrupted)(self, _cmd, interrupted, reason, interruptor);
}

void cfx_install_session_guards(void) {
  Class cls = NSClassFromString(@"AVCaptureSession");
  if (!cls) { cfxlog(@"AVCaptureSession missing"); return; }
  SEL s1 = NSSelectorFromString(@"_setRunning:");
  SEL s2 = NSSelectorFromString(@"_setInterrupted:withReason:interruptor:");
  Method m1 = class_getInstanceMethod(cls, s1);
  Method m2 = class_getInstanceMethod(cls, s2);
  if (m1) {
    cfx_orig_setRunning = method_setImplementation(m1, (IMP)cfx_session_setRunning_hook);
    cfxlog(@"installed _setRunning: hook");
  } else {
    cfxlog(@"_setRunning: not in objc table");
    // Without the hook nothing would start the scan: keep the old
    // always-on fallback.
    cfx_start_scan_timer();
  }
  if (m2) {
    cfx_orig_setInterrupted = method_setImplementation(m2, (IMP)cfx_session_setInterrupted_hook);
    cfxlog(@"installed _setInterrupted: hook");
  } else {
    cfxlog(@"_setInterrupted: not in objc table");
  }
  Method mStart = class_getInstanceMethod(cls, @selector(startRunning));
  if (mStart) {
    cfx_orig_startRunning = method_setImplementation(mStart, (IMP)cfx_session_startRunning_hook);
  }
  Method mStop = class_getInstanceMethod(cls, @selector(stopRunning));
  if (mStop) {
    cfx_orig_stopRunning = method_setImplementation(mStop, (IMP)cfx_session_stopRunning_hook);
  }
  Method mAdd = class_getInstanceMethod(cls, @selector(addInput:));
  if (mAdd) {
    cfx_orig_addInput = method_setImplementation(mAdd, (IMP)cfx_session_addInput_hook);
  }
  Method mAddNoConn = class_getInstanceMethod(cls, @selector(addInputWithNoConnections:));
  if (mAddNoConn) {
    cfx_orig_addInputNoConn =
        method_setImplementation(mAddNoConn, (IMP)cfx_session_addInputNoConn_hook);
  }
}

// MARK: - device input / port diagnostics
//
// A vcam session that never reaches startRunning usually dies at addInput:
// because the client-side device object has no ports (streams missing from
// the remote source copy). Log the port count at input creation and the
// app's own canAddInput: checks.

static IMP cfx_orig_dvinput_init = NULL;
static IMP cfx_orig_canAddInput = NULL;

__attribute__((ns_returns_retained))
static id cfx_dvinput_init_hook(id self, SEL _cmd, AVCaptureDevice *device, NSError **err) {
  typedef id (*Fn)(id, SEL, AVCaptureDevice *, NSError **);
  id ret = ((Fn)cfx_orig_dvinput_init)(self, _cmd, device, err);
  if (cfx_vcam_index_for_uid(device.uniqueID) >= 0) {
    cfxlog(@"[DeviceInput init] device=%@ ports=%lu err=%@",
           device.uniqueID,
           (unsigned long)((AVCaptureDeviceInput *)ret).ports.count,
           err && *err ? *err : nil);
  }
  return ret;
}

static BOOL cfx_canAddInput_hook(id self, SEL _cmd, AVCaptureInput *input) {
  typedef BOOL (*Fn)(id, SEL, AVCaptureInput *);
  BOOL ret = ((Fn)cfx_orig_canAddInput)(self, _cmd, input);
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  NSString *uid = (devInputCls && [input isKindOfClass:devInputCls])
                      ? ((AVCaptureDeviceInput *)input).device.uniqueID
                      : nil;
  if (cfx_vcam_index_for_uid(uid) >= 0) {
    cfxlog(@"[canAddInput:%@] -> %d", uid, ret);
  }
  return ret;
}

void cfx_install_input_diagnostics(void) {
  Class cls = NSClassFromString(@"AVCaptureDeviceInput");
  Method m = cls ? class_getInstanceMethod(cls, @selector(initWithDevice:error:)) : NULL;
  if (m) {
    cfx_orig_dvinput_init = method_setImplementation(m, (IMP)cfx_dvinput_init_hook);
    cfxlog(@"installed DeviceInput init diag");
  }
  Class sessCls = NSClassFromString(@"AVCaptureSession");
  Method m2 = sessCls ? class_getInstanceMethod(sessCls, @selector(canAddInput:)) : NULL;
  if (m2) {
    cfx_orig_canAddInput = method_setImplementation(m2, (IMP)cfx_canAddInput_hook);
    cfxlog(@"installed canAddInput diag");
  }
}

// MARK: - AVCaptureSession / AVCaptureInputPort state & clock getters

static int cfx_isRunning_logged = 0;
static int cfx_isInterrupted_logged = 0;

// Pure read-only getter: never mutates tables, arms timers, or posts
// notifications (AVCaptureSession -dealloc calls -isRunning).
static BOOL cfx_session_isRunning_hook(id self, SEL _cmd) {
  typedef BOOL (*Fn)(id, SEL);
  BOOL real = ((Fn)cfx_orig_isRunning)(self, _cmd);
  if (cfx_session_has_running_flag(self)) {
    if (!real && cfx_isRunning_logged < 3) {
      cfxlog(@"[isRunning] real=%d -> forcing YES (session=%p)", real, self);
      cfx_isRunning_logged++;
    }
    return YES;
  }
  return real;
}

static BOOL cfx_session_isInterrupted_hook(id self, SEL _cmd) {
  typedef BOOL (*Fn)(id, SEL);
  BOOL real = ((Fn)cfx_orig_isInterrupted)(self, _cmd);
  if (cfx_session_is_for_vcam(self) && real) {
    if (cfx_isInterrupted_logged < 3) {
      cfxlog(@"[isInterrupted] real=%d -> forcing NO (session=%p)", real, self);
      cfx_isInterrupted_logged++;
    }
    return NO;
  }
  return real;
}

static CMClockRef cfx_session_syncClock_hook(id self, SEL _cmd) {
  typedef CMClockRef (*Fn)(id, SEL);
  CMClockRef real = ((Fn)cfx_orig_syncClock)(self, _cmd);
  if (real || !cfx_session_is_vcam_running(self)) return real;
  return CMClockGetHostTimeClock();
}

static CMClockRef cfx_session_masterClock_hook(id self, SEL _cmd) {
  typedef CMClockRef (*Fn)(id, SEL);
  CMClockRef real = ((Fn)cfx_orig_masterClock)(self, _cmd);
  if (real || !cfx_session_is_vcam_running(self)) return real;
  return CMClockGetHostTimeClock();
}

static id cfx_vcam_device_for_port(id port) {
  Class devInputCls = NSClassFromString(@"AVCaptureDeviceInput");
  if (!port || !devInputCls) return nil;
  @try {
    NSString *mediaType = [port valueForKey:@"mediaType"];
    if (![mediaType isEqualToString:AVMediaTypeVideo]) return nil;
    id inp = [port valueForKey:@"input"];
    if (![inp isKindOfClass:devInputCls]) return nil;
    id dev = [inp valueForKey:@"device"];
    if (cfx_vcam_index_for_uid([dev valueForKey:@"uniqueID"]) >= 0) return dev;
  } @catch (NSException *e) {}
  return nil;
}

static CMFormatDescriptionRef cfx_port_formatDesc_hook(id self, SEL _cmd) {
  typedef CMFormatDescriptionRef (*Fn)(id, SEL);
  CMFormatDescriptionRef real = ((Fn)cfx_orig_port_formatDesc)(self, _cmd);
  if (real) return real;
  id dev = cfx_vcam_device_for_port(self);
  if (!dev) return NULL;
  @try {
    id activeFormat = [dev valueForKey:@"activeFormat"];
    if (activeFormat && [activeFormat respondsToSelector:@selector(formatDescription)]) {
      return ((CMFormatDescriptionRef (*)(id, SEL))objc_msgSend)(
          activeFormat, @selector(formatDescription));
    }
  } @catch (NSException *e) {}
  return NULL;
}

static CMClockRef cfx_port_clock_hook(id self, SEL _cmd) {
  typedef CMClockRef (*Fn)(id, SEL);
  CMClockRef real = ((Fn)cfx_orig_port_clock)(self, _cmd);
  if (real) return real;
  if (cfx_vcam_device_for_port(self) != nil) return CMClockGetHostTimeClock();
  return NULL;
}

void cfx_install_session_state_lies(void) {
  Class cls = NSClassFromString(@"AVCaptureSession");
  if (cls) {
    Method r = class_getInstanceMethod(cls, @selector(isRunning));
    Method i = class_getInstanceMethod(cls, @selector(isInterrupted));
    Method sc = class_getInstanceMethod(cls, @selector(synchronizationClock));
    Method mc = class_getInstanceMethod(cls, @selector(masterClock));
    if (r) {
      cfx_orig_isRunning = method_setImplementation(r, (IMP)cfx_session_isRunning_hook);
      cfxlog(@"installed isRunning hook");
    }
    if (i) {
      cfx_orig_isInterrupted = method_setImplementation(i, (IMP)cfx_session_isInterrupted_hook);
      cfxlog(@"installed isInterrupted lie");
    }
    if (sc) {
      cfx_orig_syncClock = method_setImplementation(sc, (IMP)cfx_session_syncClock_hook);
    }
    if (mc) {
      cfx_orig_masterClock = method_setImplementation(mc, (IMP)cfx_session_masterClock_hook);
    }
  }
  Class portCls = NSClassFromString(@"AVCaptureInputPort");
  if (portCls) {
    Method fd = class_getInstanceMethod(portCls, @selector(formatDescription));
    Method ck = class_getInstanceMethod(portCls, @selector(clock));
    if (fd) {
      cfx_orig_port_formatDesc = method_setImplementation(fd, (IMP)cfx_port_formatDesc_hook);
    }
    if (ck) {
      cfx_orig_port_clock = method_setImplementation(ck, (IMP)cfx_port_clock_hook);
    }
  }
}

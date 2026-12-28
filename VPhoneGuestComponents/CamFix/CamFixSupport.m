// Logging and the "is this bound to our virtual camera" probes every hook
// shares.

#import "CamFixPrivate.h"

// MARK: - logging

void cfxlog(NSString *fmt, ...) {
  va_list ap; va_start(ap, fmt);
  NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
  va_end(ap);
  FILE *fp = fopen(VPHONE_VCAM_APP_LOG_PATH, "a");
  if (fp) {
    fprintf(fp, "[camfix:%d] %s\n", getpid(), line.UTF8String ?: "?");
    fclose(fp);
  } else {
    NSLog(@"camfix: %@", line);
  }
}

// MARK: - runtime overrides

// Optional knobs, read at most once a second from
// VPHONE_VCAM_DIRECTORY/camfix-video.plist so a guest can be tuned without
// redeploying the dylib (vphoned files.write can put it there). Absent keys
// keep the default behaviour.
//   zoom      (number) >= 1, crops data-output frames further into the centre
//   turns     (int)    extra clockwise quarter turns for data-output frames
//   mirror    (bool)   replaces the connection's videoMirrored
//   dumpFrame (bool)   every 3 s, saves a delivered frame as delivered.jpg
NSDictionary *cfx_overrides(void) {
  static NSDictionary *cached = nil;
  static CFAbsoluteTime readAt = 0;
  static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&lock);
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (now - readAt > 1.0) {
    readAt = now;
    NSDictionary *d = [NSDictionary
        dictionaryWithContentsOfFile:@VPHONE_VCAM_DIRECTORY "/camfix-video.plist"];
    if (!(d == cached || [d isEqual:cached])) {
      cfxlog(@"[overrides] %@", d ?: @"(none)");
    }
    cached = d;
  }
  NSDictionary *d = cached;
  pthread_mutex_unlock(&lock);
  return d;
}

// MARK: - vcam binding probes

int cfx_vcam_index_for_uid(NSString *uid) {
  if (![uid isKindOfClass:[NSString class]]) return -1;
  return vphone_vcam_index_for_uid(uid.UTF8String);
}

int cfx_session_vcam_index(AVCaptureSession *session) {
  @try {
    for (AVCaptureInput *inp in session.inputs) {
      if ([inp isKindOfClass:[AVCaptureDeviceInput class]]) {
        AVCaptureDevice *d = ((AVCaptureDeviceInput *)inp).device;
        int cam = cfx_vcam_index_for_uid(d.uniqueID);
        if (cam >= 0) return cam;
      }
    }
  } @catch (NSException *e) {}
  return -1;
}

int cfx_session_vcam_count(AVCaptureSession *session) {
  int seen = 0;
  int count = 0;
  @try {
    for (AVCaptureInput *inp in session.inputs) {
      if (![inp isKindOfClass:[AVCaptureDeviceInput class]]) continue;
      AVCaptureDevice *d = ((AVCaptureDeviceInput *)inp).device;
      int cam = cfx_vcam_index_for_uid(d.uniqueID);
      if (cam < 0 || (seen & (1 << cam))) continue;
      seen |= 1 << cam;
      count++;
    }
  } @catch (NSException *e) {}
  return count;
}

int cfx_connection_vcam_index(id connection) {
  if (!connection) return -1;
  @try {
    for (AVCaptureInputPort *port in [connection valueForKey:@"inputPorts"]) {
      id input = port.input;
      if ([input isKindOfClass:[AVCaptureDeviceInput class]]) {
        AVCaptureDevice *d = ((AVCaptureDeviceInput *)input).device;
        int cam = cfx_vcam_index_for_uid(d.uniqueID);
        if (cam >= 0) return cam;
      }
    }
  } @catch (NSException *e) {
    cfxlog(@"connection probe exception: %@", e);
  }
  return -1;
}

int cfx_output_vcam_index(id output) {
  @try {
    NSArray *conns = [output valueForKey:@"connections"];
    for (AVCaptureConnection *conn in conns) {
      int cam = cfx_connection_vcam_index(conn);
      if (cam >= 0) return cam;
    }
  } @catch (NSException *e) {
    cfxlog(@"connection probe exception: %@", e);
  }
  return -1;
}

int cfx_preview_layer_vcam_index(id layer) {
  @try {
    int cam = cfx_connection_vcam_index([layer valueForKey:@"connection"]);
    if (cam >= 0) return cam;
    return cfx_session_vcam_index([layer valueForKey:@"session"]);
  } @catch (NSException *e) {}
  return -1;
}

BOOL cfx_session_is_for_vcam(AVCaptureSession *session) {
  return cfx_session_vcam_index(session) >= 0;
}

BOOL cfx_output_is_for_vcam(id self) {
  return cfx_output_vcam_index(self) >= 0;
}

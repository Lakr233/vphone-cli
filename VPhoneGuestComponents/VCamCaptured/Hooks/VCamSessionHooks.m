#include "VCamGraphScan.h"
#include "VCamHooks.h"
#include "VCamImage.h"

// MARK: - BWFigCaptureSession graph callback observation
//
// AVCaptureSession.startRunning → cameracaptured graph build → start → these
// delegate callbacks fire on BWFigCaptureSession. If start fails (error != 0),
// the daemon reports failure back over XPC and client.isRunning stays NO.
// Hook these to see exactly where in the graph startup the failure occurs.

static IMP vcc_sess_didFinishStarting_orig = NULL;
static IMP vcc_sess_didStartSourceNode_orig = NULL;
static IMP vcc_sess_didPrepare_orig = NULL;

typedef void (*VccSessDidFinishStartingFn)(id self, SEL _cmd, id graph, int error);
typedef void (*VccSessDidStartSourceFn)(id self, SEL _cmd, id graph, id node, int error);
typedef void (*VccSessDidPrepareFn)(id self, SEL _cmd, id graph);

static void vcc_sess_didFinishStarting_hook(id self,
                                            SEL _cmd,
                                            id graph,
                                            int error) {
  vcc_log(@"  [Sess graph:didFinishStartingWithError:] self=%p graph=%p err=%d",
          self, graph, error);
  VccSessDidFinishStartingFn orig =
      (VccSessDidFinishStartingFn)vcc_sess_didFinishStarting_orig;
  orig(self, _cmd, graph, error);
}

static void vcc_sess_didStartSourceNode_hook(id self,
                                             SEL _cmd,
                                             id graph,
                                             id node,
                                             int error) {
  vcc_log(@"  [Sess graph:didStartSourceNode:error:] self=%p graph=%p node=%@ err=%d",
          self, graph, node, error);
  VccSessDidStartSourceFn orig =
      (VccSessDidStartSourceFn)vcc_sess_didStartSourceNode_orig;
  orig(self, _cmd, graph, node, error);
}

static void vcc_sess_didPrepare_hook(id self, SEL _cmd, id graph) {
  vcc_log(@"  [Sess graphDidPrepareNodes:] self=%p graph=%p", self, graph);
  VccSessDidPrepareFn orig =
      (VccSessDidPrepareFn)vcc_sess_didPrepare_orig;
  orig(self, _cmd, graph);
}

void vcc_install_session_graph_observation(void) {
  Class cls = NSClassFromString(@"BWFigCaptureSession");
  if (!cls) {
    vcc_log(@"  session-graph obs: class missing");
    return;
  }
  vcc_swizzle_method(cls,
                      @selector(graph:didFinishStartingWithError:),
                      (IMP)vcc_sess_didFinishStarting_hook,
                      &vcc_sess_didFinishStarting_orig);
  vcc_swizzle_method(cls,
                      @selector(graph:didStartSourceNode:error:),
                      (IMP)vcc_sess_didStartSourceNode_hook,
                      &vcc_sess_didStartSourceNode_orig);
  vcc_swizzle_method(cls,
                      @selector(graphDidPrepareNodes:),
                      (IMP)vcc_sess_didPrepare_hook,
                      &vcc_sess_didPrepare_orig);
}

// MARK: - BWFigCaptureSession init capture + pipelines extraction
//
// To splice our manual sink into a real session, we need a handle to its
// FigCaptureSessionPipelines instance. Hook the session's init and, post-orig,
// reach into the _pipelines ivar via KVC. Store globally so the next-stage
// injector has a live reference.

static IMP vcc_sess_initWithFigSess_orig = NULL;
typedef id (*VccSessInitWithFigSessFn)(id self, SEL _cmd, void *figSess);

__attribute__((ns_returns_retained))
static id vcc_sess_initWithFigSess_hook(id self, SEL _cmd, void *figSess) {
  VccSessInitWithFigSessFn orig =
      (VccSessInitWithFigSessFn)vcc_sess_initWithFigSess_orig;
  id ret = orig(self, _cmd, figSess);
  if (ret) {
    id pipelines = nil;
    @try {
      pipelines = [ret valueForKey:@"pipelines"];
    } @catch (NSException *e) {
      @try {
        pipelines = [ret valueForKey:@"_pipelines"];
      } @catch (NSException *e2) {
        pipelines = nil;
      }
    }
    vcc_log(@"  [BWFigCaptureSession init] -> self=%p figSess=%p _pipelines=%p (class=%@)",
            ret, figSess, pipelines,
            NSStringFromClass([pipelines class]));
  }
  return ret;
}

void vcc_install_session_init_capture(void) {
  Class cls = NSClassFromString(@"BWFigCaptureSession");
  if (!cls) {
    vcc_log(@"  session-init capture: class missing");
    return;
  }
  vcc_swizzle_method(cls,
                      @selector(initWithFigCaptureSession:),
                      (IMP)vcc_sess_initWithFigSess_hook,
                      &vcc_sess_initWithFigSess_orig);
}

// MARK: - clock check of the session graph
//
// captureSession_buildGraphWithConfiguration ends with -12783 when the session
// has no master clock and a camera pipeline requires one. A virtual camera has
// no clock hardware, so the check is taken out: its branch over the error is
// always taken. Neither the function nor -[FigCaptureCameraSourcePipeline
// requiresMasterClock], a direct method, has a name in the guest's shared
// cache, so the branch is found by its code (Graph/VCamGraphScan.c).

void vcc_install_clock_check_skip(void) {
  vcc_image_t img;
  int rc = vcc_image_resolve(&img, "FigCaptureSourceServerStart");
  if (rc != 0) {
    vcc_log(@"clock check: MISSING, CMCapture not resolved (step %d)", rc);
    return;
  }
  vcc_graph_text_t text = {img.text, (uintptr_t)img.text, img.text_words};
  vcc_clock_check_t check;
  rc = vcc_find_clock_check(&text, &check);
  if (rc != 0) {
    vcc_log(@"clock check: MISSING, %@", rc == -1 ? @"no such branch" : @"more than one branch fits");
    return;
  }
  int ok = vcc_patch_word(check.branch, check.original, check.replacement);
  // Unslid addresses, as `ipsw dyld symaddr` prints them for this cache.
  vcc_log(@"clock check: branch 0x%lx after requiresMasterClock 0x%lx: %@",
          (unsigned long)(check.branch - (uintptr_t)img.slide),
          (unsigned long)(check.requirement - (uintptr_t)img.slide),
          ok ? @"always taken" : @"patch failed, kept");
}

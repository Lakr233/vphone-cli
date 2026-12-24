#import "VphonedNative.h"

#import <dlfcn.h>
#import <errno.h>
#import <objc/message.h>
#import <stdlib.h>
#import <string.h>
#import <sys/sysctl.h>

// One application at a time. icli describes every installed application on
// each call, about 100 ms of CPU time in a guest, and one apps.launch needed
// that three times.

// libSystem exports it; the SDK ships no libproc.h.
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
// Already linked through IcliKit; returns IcliLaunchResult.
extern int icli_launch_app(const char *bundle_id, char **reason);

@interface NSObject (VPhonedAppLookup)
+ (id)applicationProxyForIdentifier:(NSString *)identifier;
@end

static id value_for_key(id object, NSString *key) {
    @try {
        return [object valueForKey:key];
    } @catch (NSException *exception) {
        (void)exception;
        return nil;
    }
}

// MARK: - Installed

NSDictionary<NSString *, NSString *> *vp_app_record(NSString *bundleID) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY);
    });
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (!bundleID.length || ![proxyClass respondsToSelector:@selector(applicationProxyForIdentifier:)]) return nil;
    @autoreleasepool {
        id proxy = [proxyClass applicationProxyForIdentifier:bundleID];
        // An unknown identifier also gets a proxy, one without a bundle, and an
        // app that is being installed gets a placeholder.
        NSString *identifier = value_for_key(proxy, @"applicationIdentifier") ?: value_for_key(proxy, @"bundleIdentifier");
        NSURL *url = value_for_key(proxy, @"bundleURL");
        if (![identifier isKindOfClass:NSString.class] || ![identifier isEqualToString:bundleID]) return nil;
        if (![url isKindOfClass:NSURL.class] || [value_for_key(proxy, @"isPlaceholder") boolValue]) return nil;
        // SpringBoard and other parts of the system have a record as well, but
        // are not among the installed apps: never launch or stop one of them.
        NSString *folder = url.path.stringByDeletingLastPathComponent;
        if (![folder.lastPathComponent isEqualToString:@"Applications"] && ![folder containsString:@"/containers/Bundle/Application/"]) return nil;
        if (![NSFileManager.defaultManager fileExistsAtPath:url.path]) return nil;
        NSString *name = value_for_key(proxy, @"localizedName");
        return @{@"bundle_path": url.path, @"name": [name isKindOfClass:NSString.class] ? name : @""};
    }
}

// MARK: - Running

// The bundle identifier of the app a process belongs to while RunningBoard
// reports it as running, or nil. A process whose executable is gone, as after
// an update of its app, must also be an application by its identity.
static NSString *running_app(pid_t pid, bool pathless) {
    static Class identifiers, handles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW);
        identifiers = NSClassFromString(@"RBSProcessIdentifier");
        handles = NSClassFromString(@"RBSProcessHandle");
    });
    @try {
        id identifier = ((id (*)(id, SEL, int))objc_msgSend)(identifiers, NSSelectorFromString(@"identifierWithPid:"), pid);
        id handle = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(handles, NSSelectorFromString(@"handleForIdentifier:error:"), identifier, NULL);
        id state = [handle valueForKey:@"currentState"], identity = [handle valueForKey:@"identity"];
        if (![state respondsToSelector:@selector(isRunning)] || !((BOOL (*)(id, SEL))objc_msgSend)(state, @selector(isRunning))) return nil;
        SEL application = NSSelectorFromString(@"isApplication");
        if (pathless && !([identity respondsToSelector:application] && ((BOOL (*)(id, SEL))objc_msgSend)(identity, application))) return nil;
        NSString *bundleID = [identity valueForKey:@"embeddedApplicationIdentifier"];
        return [bundleID isKindOfClass:NSString.class] && bundleID.length ? bundleID : nil;
    } @catch (NSException *exception) {
        (void)exception;
        return nil;
    }
}

NSArray<NSDictionary<NSString *, id> *> *vp_app_processes(NSString *executable) {
    if (![NSClassFromString(@"RBSProcessHandle") respondsToSelector:NSSelectorFromString(@"handleForIdentifier:error:")]
        && !dlopen("/System/Library/PrivateFrameworks/RunningBoardServices.framework/RunningBoardServices", RTLD_NOW)) return nil;
    if (![NSClassFromString(@"RBSProcessHandle") respondsToSelector:NSSelectorFromString(@"handleForIdentifier:error:")]) return nil;
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    size_t length = 0;
    if (sysctl(mib, 3, NULL, &length, NULL, 0) != 0) return nil;
    length += 64 * sizeof(struct kinfo_proc);
    struct kinfo_proc *processes = calloc(1, length);
    if (!processes || sysctl(mib, 3, processes, &length, NULL, 0) != 0) {
        free(processes);
        return nil;
    }
    char wanted[PATH_MAX] = {0};
    if (executable.length && !realpath(executable.fileSystemRepresentation, wanted)) wanted[0] = 0;
    NSMutableArray *rows = [NSMutableArray array];
    for (size_t i = 0; i < length / sizeof(struct kinfo_proc); i++) @autoreleasepool {
        pid_t pid = processes[i].kp_proc.p_pid;
        char path[4096] = {0};
        if (pid <= 0) continue;
        bool pathless = proc_pidpath(pid, path, sizeof(path)) <= 0;
        // Helpers and extensions nested in an application bundle are not the app.
        char *app = pathless ? NULL : strstr(path, ".app/");
        bool match = wanted[0] && !strcmp(path, wanted);
        if (!match && !pathless && (!app || strchr(app + 5, '/'))) continue;
        NSString *bundleID = running_app(pid, pathless);
        if (bundleID || match) [rows addObject:@{@"bundle_id": bundleID ?: @"", @"pid": @(pid), @"runs_executable": @(match)}];
    }
    free(processes);
    return rows;
}

// MARK: - Launch

int vp_launch_app(NSString *bundleID, NSString **reason) {
    char *refusal = NULL;
    int result = icli_launch_app(bundleID.UTF8String, &refusal);
    if (refusal) *reason = @(refusal);
    free(refusal);
    return result;
}

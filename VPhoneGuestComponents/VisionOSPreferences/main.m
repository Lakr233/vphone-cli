// One launch per boot as mobile. Data is unavailable to the offline installer.
#import "VisionOSBuddyPreferences.h"
#import "../HomePodSetup/HomePodSetupProcesses.h"
#import <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <sys/stat.h>
#include <unistd.h>

typedef BOOL (*VPPreferenceUpdate)(BOOL, NSURL *, NSDictionary<NSString *, id> *,
                                   void (^)(NSString *, id), BOOL (^)(void), NSError **);

static BOOL VPRun(VPPreferenceUpdate update, NSString *key, CFStringRef domain, NSString *journalName, BOOL enabled,
                  BOOL *changed) {
    NSURL *journal = [[NSURL fileURLWithPath:@"/var/mobile/Library/Application Support/vphone"]
        URLByAppendingPathComponent:journalName];
    struct stat metadata;
    if (!enabled && lstat(journal.fileSystemRepresentation, &metadata) != 0 && errno == ENOENT) return YES;
    id (^read)(void) = ^id {
        return CFBridgingRelease(CFPreferencesCopyValue((__bridge CFStringRef)key, domain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
    };
    BOOL (^synchronize)(void) = ^BOOL {
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    };
    if (!synchronize()) return NO;
    id value = read();
    __block id expected = value;
    NSError *error = nil;
    BOOL success = update(enabled, journal, value ? @{key: value} : @{}, ^(NSString *name, id desired) {
        expected = desired;
        *changed = YES;
        CFPreferencesSetValue((__bridge CFStringRef)name, (__bridge CFPropertyListRef)desired, domain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    }, synchronize, &error);
    if (success) {
        id stored = read();
        success = stored == expected || [stored isEqual:expected];
    }
    NSLog(@"visionOS %@ %@: %@%@", key, enabled ? @"apply" : @"restore",
          success ? @"synchronized" : @"failed", error ? [@": " stringByAppendingString:error.localizedDescription] : @"");
    return success;
}

// userexperiencemanagerd hangs in its wait for the headset camera: it notes a
// SIGTERM and never exits. It has just started and holds nothing to save.
static int VPKillProcess(pid_t pid, int signal) {
    (void)signal;
    return kill(pid, SIGKILL);
}

// Both read their preference once, when they start, and launchd starts them
// together with this job: on the first boot they still saw the old value, and the
// window stayed black until the next restart. launchd starts them again.
static BOOL VPRestartReaders(void) {
    void *library = dlopen("/usr/lib/libproc.dylib", RTLD_NOW);
    VPHomePodSetupProcessAPI api = {
        .listPIDs = library ? dlsym(library, "proc_listpids") : NULL,
        .processPath = library ? dlsym(library, "proc_pidpath") : NULL,
    };
    NSString *experience = @"/usr/libexec/userexperiencemanagerd";
    for (NSString *executable in @[experience, @"/System/Library/CoreServices/SurfBoard.app/SurfBoard"]) {
        api.signalProcess = [executable isEqualToString:experience] ? VPKillProcess : kill;
        NSUInteger signaled = 0;
        NSError *error = nil;
        BOOL success = VPHomePodRestartProcesses(api, getuid(), @[executable], &signaled, &error);
        NSLog(@"visionOS restart %@: %@, %lu signaled%@", executable.lastPathComponent, success ? @"done" : @"failed",
              (unsigned long)signaled, error ? [@": " stringByAppendingString:error.localizedDescription] : @"");
        if (!success) return NO;
    }
    return YES;
}

int main(void) {
    @autoreleasepool {
        if (getuid() != 501 || geteuid() != 501 || getgid() != 501 || getegid() != 501) {
            NSLog(@"visionOS preferences repair requires mobile UID/GID 501.");
            return 1;
        }
        const char *marker = "/usr/share/vphone/VisionOSSkipBuddy.plist";
        struct stat metadata;
        BOOL enabled = NO;
        if (lstat(marker, &metadata) == 0) {
            if (!S_ISREG(metadata.st_mode) || metadata.st_uid != 0 || metadata.st_nlink != 1
                || (metadata.st_mode & 0022) != 0 || metadata.st_size > 4096) return 1;
            NSDictionary *policy = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithUTF8String:marker]];
            id value = policy[@"Enabled"];
            if (policy.count != 1 || !value || CFGetTypeID((__bridge CFTypeRef)value) != CFBooleanGetTypeID()
                || ![value boolValue]) return 1;
            enabled = YES;
        } else if (errno != ENOENT) return 1;
        // Independent: a failure of one must not leave the other undone. The
        // plug-in list goes first, its reader starts before SurfBoard.
        BOOL changed = NO;
        BOOL plugins = VPRun(VPVisionOSPluginDenyUpdate, @"PluginDenyList", CFSTR("com.apple.userexperiencemanagerd"),
                             @"VisionOSPluginDenyListOriginal.plist", enabled, &changed);
        BOOL buddy = VPRun(VPVisionOSBuddyUpdate, @"ForceNoBuddy", CFSTR("com.apple.purplebuddy"),
                           @"VisionOSSkipBuddyOriginal.plist", enabled, &changed);
        BOOL restarted = !enabled || !changed || VPRestartReaders();
        return plugins && buddy && restarted ? 0 : 1;
    }
}

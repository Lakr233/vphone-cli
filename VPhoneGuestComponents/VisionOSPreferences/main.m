// One launch per boot as mobile. Data is unavailable to the offline installer.
#import "VisionOSBuddyPreferences.h"
#import <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

typedef BOOL (*VPPreferenceUpdate)(BOOL, NSURL *, NSDictionary<NSString *, id> *,
                                   void (^)(NSString *, id), BOOL (^)(void), NSError **);

static BOOL VPRun(VPPreferenceUpdate update, NSString *key, CFStringRef domain, NSString *journalName, BOOL enabled) {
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
        BOOL plugins = VPRun(VPVisionOSPluginDenyUpdate, @"PluginDenyList", CFSTR("com.apple.userexperiencemanagerd"),
                             @"VisionOSPluginDenyListOriginal.plist", enabled);
        BOOL buddy = VPRun(VPVisionOSBuddyUpdate, @"ForceNoBuddy", CFSTR("com.apple.purplebuddy"),
                           @"VisionOSSkipBuddyOriginal.plist", enabled);
        return plugins && buddy ? 0 : 1;
    }
}

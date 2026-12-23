#import "VisionOSBuddyPreferences.h"
#import <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static NSString *const VPBuddyKey = @"ForceNoBuddy";
static NSString *const VPPluginDenyKey = @"PluginDenyList";
static NSString *const VPCameraPlugin = @"RealityCameraUXMPlugin.plugin";

static BOOL VPBuddyError(NSError **error, NSString *description) {
    if (error) *error = [NSError errorWithDomain:@"com.vphone.visionos-preferences" code:1
                                      userInfo:@{NSLocalizedDescriptionKey: description}];
    return NO;
}

static BOOL VPBuddyBoolean(id value) {
    return value && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL VPBuddySyncDirectory(NSURL *directory) {
    int fd = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return NO;
    BOOL result = fsync(fd) == 0;
    close(fd);
    return result;
}

BOOL VPVisionOSBuddySaveJournal(NSDictionary *journal, NSURL *url, NSError **error) {
    NSURL *directory = url.URLByDeletingLastPathComponent;
    NSMutableArray<NSURL *> *missingDirectories = [NSMutableArray array];
    NSURL *ancestor = directory;
    struct stat metadata;
    while (lstat(ancestor.fileSystemRepresentation, &metadata) != 0) {
        if (errno != ENOENT) return VPBuddyError(error, @"Could not inspect the journal directory; preferences unchanged.");
        [missingDirectories addObject:ancestor];
        NSURL *parent = ancestor.URLByDeletingLastPathComponent;
        if ([parent.path isEqual:ancestor.path]) return VPBuddyError(error, @"Could not find an existing journal ancestor.");
        ancestor = parent;
    }
    if (![NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES
          attributes:@{NSFilePosixPermissions: @0700} error:error]) return NO;
    // A durable file also needs the newly created directories' parent entries.
    // Persist the chain from the existing ancestor down before publishing it.
    for (NSURL *created in missingDirectories.reverseObjectEnumerator) {
        if (!VPBuddySyncDirectory(created.URLByDeletingLastPathComponent)) {
            return VPBuddyError(error, @"Could not durably create the journal directory; preferences unchanged.");
        }
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:journal
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!data) return NO;
    char *temporary = strdup([[url.path stringByAppendingString:@".XXXXXX"] fileSystemRepresentation]);
    if (!temporary) return VPBuddyError(error, @"Could not allocate journal path.");
    int fd = mkstemp(temporary);
    BOOL success = fd >= 0;
    NSUInteger position = 0;
    while (success && position < data.length) {
        ssize_t count = write(fd, (const char *)data.bytes + position, data.length - position);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { success = NO; break; }
        position += (NSUInteger)count;
    }
    if (success) success = fchmod(fd, 0600) == 0 && fsync(fd) == 0;
    if (fd >= 0 && close(fd) != 0) success = NO;
    // A concurrent helper may have captured the original after our read.
    // link is an atomic no-replace publication; never overwrite its inverse.
    if (success) success = link(temporary, url.fileSystemRepresentation) == 0;
    if (success) success = unlink(temporary) == 0;
    if (success) success = VPBuddySyncDirectory(directory);
    if (!success) unlink(temporary);
    free(temporary);
    return success || VPBuddyError(error, @"Could not durably save the original value; preferences unchanged.");
}

// The journal holds the key's original value or its absence. `applied` gives the
// value to set, `restored` the one to go back to, from the current and the original.
static BOOL VPBuddyUpdateKey(NSString *key, BOOL (^valid)(id), id (^applied)(id), id (^restored)(id, id),
                             BOOL enabled, NSURL *journalURL, NSDictionary<NSString *, id> *current,
                             void (^setValue)(NSString *, id), BOOL (^synchronize)(void), NSError **error) {
    id existing = current[key];
    if (existing && !valid(existing)) return VPBuddyError(error, [key stringByAppendingString:@" has an unexpected type."]);
    struct stat metadata;
    NSDictionary *journal = nil;
    if (lstat(journalURL.fileSystemRepresentation, &metadata) == 0) {
        if (!S_ISREG(metadata.st_mode) || metadata.st_uid != geteuid() || metadata.st_gid != getegid() || metadata.st_nlink != 1
            || (metadata.st_mode & 0077) != 0 || metadata.st_size > 65536) {
            return VPBuddyError(error, [NSString stringWithFormat:@"Refusing an unsafe %@ journal.", key]);
        }
        NSData *data = [NSData dataWithContentsOfURL:journalURL options:0 error:error];
        if (!data) return NO;
        id decoded = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:error];
        if (![decoded isKindOfClass:NSDictionary.class]) {
            return VPBuddyError(error, [NSString stringWithFormat:@"Invalid %@ journal.", key]);
        }
        journal = decoded;
        id version = journal[@"Version"], original = journal[@"Original"], absent = journal[@"Absent"];
        if (journal.count != 3 || !version || CFGetTypeID((__bridge CFTypeRef)version) != CFNumberGetTypeID()
            || CFNumberIsFloatType((__bridge CFNumberRef)version) || ![version isEqual:@1]
            || ![original isKindOfClass:NSDictionary.class] || ![absent isKindOfClass:NSArray.class]) {
            return VPBuddyError(error, [NSString stringWithFormat:@"Invalid %@ journal schema.", key]);
        }
        BOOL originallyAbsent = [original count] == 0 && [absent isEqual:@[key]];
        BOOL originallyPresent = [original count] == 1 && original[key] && valid(original[key]) && [absent count] == 0;
        if (!originallyAbsent && !originallyPresent) {
            return VPBuddyError(error, [NSString stringWithFormat:@"Journal must own only the original %@ key.", key]);
        }
    } else if (errno != ENOENT) {
        return VPBuddyError(error, [NSString stringWithFormat:@"Could not inspect the %@ journal.", key]);
    }
    if (!enabled && !journal) return YES;
    if (enabled && !journal) {
        journal = @{@"Version": @1, @"Original": existing ? @{key: existing} : @{},
                    @"Absent": existing ? @[] : @[key]};
        // The inverse must reach disk before cfprefsd receives any mutation.
        if (!VPVisionOSBuddySaveJournal(journal, journalURL, error)) return NO;
    }
    id desired = enabled ? applied(existing) : restored(existing, journal[@"Original"][key]);
    if (existing != desired && ![existing isEqual:desired]) setValue(key, desired);
    if (!synchronize()) {
        return VPBuddyError(error, [NSString stringWithFormat:@"Could not synchronize %@; original-value journal retained.", key]);
    }
    if (!enabled && (unlink(journalURL.fileSystemRepresentation) != 0
                     || !VPBuddySyncDirectory(journalURL.URLByDeletingLastPathComponent))) {
        return VPBuddyError(error, [NSString stringWithFormat:@"Could not durably remove the restored %@ journal.", key]);
    }
    return YES;
}

BOOL VPVisionOSBuddyUpdate(BOOL enabled, NSURL *journalURL, NSDictionary<NSString *, id> *current,
                          void (^setValue)(NSString *, id), BOOL (^synchronize)(void), NSError **error) {
    return VPBuddyUpdateKey(VPBuddyKey, ^BOOL(id value) { return VPBuddyBoolean(value); },
                            ^id(id existing) { (void)existing; return @YES; },
                            ^id(id existing, id original) { (void)existing; return original; },
                            enabled, journalURL, current, setValue, synchronize, error);
}

BOOL VPVisionOSPluginDenyUpdate(BOOL enabled, NSURL *journalURL, NSDictionary<NSString *, id> *current,
                               void (^setValue)(NSString *, id), BOOL (^synchronize)(void), NSError **error) {
    return VPBuddyUpdateKey(VPPluginDenyKey, ^BOOL(id value) {
        if (![value isKindOfClass:NSArray.class]) return NO;
        for (id entry in value) if (![entry isKindOfClass:NSString.class]) return NO;
        return YES;
    }, ^id(NSArray *existing) {
        return [existing containsObject:VPCameraPlugin] ? existing : [existing ?: @[] arrayByAddingObject:VPCameraPlugin];
    }, ^id(NSArray *existing, NSArray *original) {
        if (!existing || [original containsObject:VPCameraPlugin]) return existing;
        NSMutableArray *remaining = [existing mutableCopy];
        [remaining removeObject:VPCameraPlugin];
        return remaining.count == 0 && !original ? nil : remaining;
    }, enabled, journalURL, current, setValue, synchronize, error);
}

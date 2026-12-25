#ifndef VPHONE_JETSAM_LIMITS_H
#define VPHONE_JETSAM_LIMITS_H

#include "InjectionEnvironment.h"
#include <limits.h>
#include <malloc/malloc.h>
#include <spawn.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

// Dopamine's spawn hooks, in launchd and in every injected process, multiply
// the jetsam memory limits a spawn carries by its jetsamMultiplier setting,
// 3 unless the user changed it (BaseBin/systemhook/src/common/common.c,
// spawn_exec_hook_common). They leave a limit of -1 (none) alone and skip
// what Dopamine does not inject: its process blacklist, a spawn with
// _SafeMode=1 or _MSSafeMode=1, a DriverKit driver, and every spawn while the
// hook dylib is missing. vphone does the same while a bootstrap is installed.
#define VP_JETSAM_MULTIPLIER 3

#define VP_SPAWN_PROC_TYPE_DRIVER 0x700

int posix_spawnattr_getprocesstype_np(const posix_spawnattr_t *__restrict, int *__restrict);
int posix_spawnattr_setjetsam_ext(posix_spawnattr_t *__restrict, short flags, int priority, int activeLimit,
                                  int inactiveLimit) __attribute__((weak_import));

typedef struct {
    int *limits;
    int original[2];
} VPJetsamLimits;

enum { VPJetsamLimitsUnread = 0, VPJetsamLimitsUnknown = -1 };

// Where `bytes` hold `active` followed by `inactive`, or VPJetsamLimitsUnknown
// unless each value is there once and the two are neighbours.
static long vpJetsamLimitsOffsetIn(const void *bytes, size_t size, int active, int inactive) {
    long offset = VPJetsamLimitsUnknown;
    int activeCount = 0, inactiveCount = 0;
    for (size_t at = 0; at + sizeof(int) <= size; at += sizeof(int)) {
        int value;
        memcpy(&value, (const char *)bytes + at, sizeof(value));
        if (value == active) {
            offset = (long)at;
            activeCount++;
        } else if (value == inactive) {
            if (offset < 0 || at != (size_t)offset + sizeof(int))
                return VPJetsamLimitsUnknown;
            inactiveCount++;
        }
    }
    // The first field of the structure is its flags, so a limit is never at 0.
    return activeCount == 1 && inactiveCount == 1 && offset > 0 ? offset : VPJetsamLimitsUnknown;
}

// Where this system keeps the two limits in the structure a posix_spawnattr_t
// points to. libsystem_kernel has a setter for them and no getter, so the
// setter shows the place: it writes two values into a new structure, which are
// then looked up in it. The place cannot change while the process runs.
static long vpJetsamLimitsOffset(void) {
    static _Atomic long known = VPJetsamLimitsUnread;
    long offset = atomic_load_explicit(&known, memory_order_relaxed);
    if (offset != VPJetsamLimitsUnread)
        return offset;
    offset = VPJetsamLimitsUnknown;
    posix_spawnattr_t probe = NULL;
    // Not remembered: the next spawn may find memory again.
    if (posix_spawnattr_init(&probe) != 0 || !probe)
        return offset;
    const int active = 0x2A3B4C5D, inactive = 0x1B2C3D4E;
    if (posix_spawnattr_setjetsam_ext && posix_spawnattr_setjetsam_ext(&probe, 0, -1, active, inactive) == 0)
        offset = vpJetsamLimitsOffsetIn(probe, malloc_size(probe), active, inactive);
    posix_spawnattr_destroy(&probe);
    atomic_store_explicit(&known, offset, memory_order_relaxed);
    return offset;
}

// A limit of 0 or below is none or the system's own; one too large to be
// multiplied is no limit in practice.
static int vpRaisedJetsamLimit(int limit) {
    return limit > 0 && limit <= INT_MAX / VP_JETSAM_MULTIPLIER ? limit * VP_JETSAM_MULTIPLIER : limit;
}

// Multiplies the limits in `attributes` in place for the spawn of `path`, and
// returns what vpRestoreJetsamLimits needs to put the caller's values back.
// The limits stay as they are on a system that does not show their place.
static VPJetsamLimits vpRaiseJetsamLimits(const char *root, const char *path,
                                          const posix_spawnattr_t *attributes, char *const envp[]) {
    static const char *const blacklist[] = {
        "/System/Library/Frameworks/GSS.framework/Helpers/GSSCred",
        "/System/Library/PrivateFrameworks/DataAccess.framework/Support/dataaccessd",
        "/System/Library/PrivateFrameworks/IDSBlastDoorSupport.framework/XPCServices/IDSBlastDoorService.xpc/"
        "IDSBlastDoorService",
        "/System/Library/PrivateFrameworks/MessagesBlastDoorSupport.framework/XPCServices/"
        "MessagesBlastDoorService.xpc/MessagesBlastDoorService",
    };
    VPJetsamLimits raised = {0};
    if (!root || !*root || !path || !attributes || !*attributes)
        return raised;
    for (size_t i = 0; i < sizeof(blacklist) / sizeof(blacklist[0]); i++) {
        if (strcmp(path, blacklist[i]) == 0)
            return raised;
    }
    if (vpEnvIsOne(envp, "_SafeMode") || vpEnvIsOne(envp, "_MSSafeMode"))
        return raised;
    int type = 0;
    if (posix_spawnattr_getprocesstype_np(attributes, &type) == 0 && type == VP_SPAWN_PROC_TYPE_DRIVER)
        return raised;
    if (access(VP_SYSTEM_HOOK, F_OK) != 0)
        return raised;
    const long offset = vpJetsamLimitsOffset();
    if (offset == VPJetsamLimitsUnknown)
        return raised;
    raised.limits = (int *)((char *)*attributes + offset);
    for (size_t i = 0; i < 2; i++) {
        raised.original[i] = raised.limits[i];
        raised.limits[i] = vpRaisedJetsamLimit(raised.original[i]);
    }
    return raised;
}

static void vpRestoreJetsamLimits(const VPJetsamLimits *raised) {
    if (raised->limits)
        memcpy(raised->limits, raised->original, sizeof(raised->original));
}

#endif

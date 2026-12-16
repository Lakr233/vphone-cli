#pragma once

// On an iOS 27.3+ userland over the cloudOS 26.4 kernel, backboardd's
// AttentionAwareness startup synchronously queries WirelessPerception over
// `com.apple.wirelessperception.session` on the main thread. The cloudOS 26.4
// built-in platform sandbox profile for backboardd predates this service and
// denies the mach-lookup, leaving WirelessPerception's dispatch_group_wait
// wedged before CARenderServer or backboard display services check in.
// Keep this exception scoped to the exact executable and signing identity,
// with the requesting audit token checked by the kernel to reject stale/reused
// PIDs (same pattern as InstallCoordinationPersona.h).
#define VP_WIRELESS_PERCEPTION_MARKER "/usr/lib/vphone-backboardd-wirelessperception-lookup"
#define VP_WIRELESS_PERCEPTION_SERVICE "com.apple.wirelessperception.session"
#define VP_BACKBOARDD_PATH "/usr/libexec/backboardd"
#define VP_BACKBOARDD_IDENTITY "com.apple.backboardd"

static int vpBackboardWirelessPerceptionAllowed(vp_audit_token_t token, const char *operation,
                                                unsigned int filter, const void *name) {
    // IDA: launchd sub_100037028 uses name filters 2, 3 and 12 for lookup.
    if (!operation || (filter != 2 && filter != 3 && filter != 12) || !name ||
        strcmp(operation, "mach-lookup") || strcmp(name, VP_WIRELESS_PERCEPTION_SERVICE))
        return 0;
    struct stat marker;
    if (lstat(VP_WIRELESS_PERCEPTION_MARKER, &marker) || !S_ISREG(marker.st_mode) ||
        marker.st_uid != 0 || (marker.st_mode & 022))
        return 0;
    pid_t pid = (pid_t)token.val[5];
    char path[PATH_MAX] = {0};
    if (pid <= 0 || proc_pidpath(pid, path, sizeof(path)) <= 0 || strcmp(path, VP_BACKBOARDD_PATH))
        return 0;
    // CS_OPS_IDENTITY returns an 8-byte blob header followed by a NUL string.
    unsigned char identity[256] = {0};
    if (csops_audittoken(pid, 11, identity, sizeof(identity), &token))
        return 0;
    return strcmp((const char *)identity + 8, VP_BACKBOARDD_IDENTITY) == 0;
}

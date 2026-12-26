#include "../Shared/InjectionEnvironment.h"
#include "../Shared/AttitudeProcess.h"
#include "../Shared/JetsamLimits.h"
#include "../Shared/RootHideDylibSignature.h"
#include "../Shared/RootHideLoaderLinks.h"
#include "../Shared/VPhoneX1Spawn.h"
#include <crt_externs.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int vpInXPCProxy;
static int vpInBootstrap;
extern void vpInstallSurfaceAdapter(void);
extern void vpInstallIOS18GPUTransport(void);
extern void vpInstallParavirtEncoderEndEncoding(void);
extern void vpInstallParavirtMemorylessClear(void);
extern void vpInstallIOS17AstronomyBackground(const char *marker);
extern void vpUseIOS18SafariSoftwareRendering(void);
extern bool vpUsesIOS17GPUTransport(void);

static int vpIsBootstrapPath(const char *path, const char *root) {
    if (path && strncmp(path, "/var/jb/", 8) == 0)
        return 1;
    if (path && root && strncmp(root, "/private/var/", 13) == 0 &&
        strncmp(path, "/var/", 5) == 0)
        root += 8;
    size_t length = root ? strlen(root) : 0;
    return path && length && strncmp(path, root, length) == 0 && path[length] == '/';
}

static int vpIsAppPath(const char *path) {
    return path && path[0] == '/' && strstr(path, ".app/") != NULL;
}

// The camera daemon hook serves every camera client, so the daemon is a
// target even though it is neither an app nor a bootstrap executable.
static int vpIsCameraDaemon(const char *path) {
    static const char suffix[] = "/usr/libexec/cameracaptured";
    size_t length = path ? strlen(path) : 0;
    return length >= sizeof(suffix) - 1 && strcmp(path + length - (sizeof(suffix) - 1), suffix) == 0;
}

static int vpIsMotionDaemon(const char *path) {
    return vpPathHasSuffix(path, "/usr/libexec/backboardd");
}

// The device-state relay the hinge feeds, which takes the hinge too; see
// Hinge/VPhoneHingeRelayResend.h.
static int vpIsLocationd(const char *path) {
    return vpPathHasSuffix(path, "/usr/libexec/locationd");
}

// WebKit runs camera capture for every web page in its GPU process, an XPC
// service outside any .app, so the app gate below never gives it the camera
// fix: its AVCaptureSession hit the virtual camera's nil active format and
// aborted (issue #676).
static int vpIsWebKitGPUProcess(const char *path) {
    return vpPathHasSuffix(path, "/com.apple.WebKit.GPU");
}

static int vpIsInjectionTarget(const char *path) {
    if (!path)
        return 0;
    const char *root = getenv("VPHONE_JB_ROOT");
    return vpIsBootstrapPath(path, root) || vpIsAppPath(path) || vpIsCameraDaemon(path) || vpIsMotionDaemon(path) ||
           (vpInBootstrap && path[0] != '/');
}

// Every process loads this hook, root or not, so its logs must be writable by
// all of them. The first writer is always a root xpcproxy, and a file it
// creates 0644 silently drops every line from a mobile process — SpringBoard
// and every app looked as though they never carried the hook. The owner makes
// it world-writable on each open; for anyone else fchmod fails harmlessly.
static int vpOpenLog(const char *name) {
    static int logDenied = 0;
    if (__atomic_load_n(&logDenied, __ATOMIC_RELAXED))
        return -1;
    char path[PATH_MAX];
    int used = snprintf(path, sizeof(path), "/var/mobile/Library/Caches/%s", name);
    int fd = used > 0 && (size_t)used < sizeof(path)
                 ? open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0666)
                 : -1;
    if (fd >= 0) {
        fchmod(fd, 0666);
        return fd;
    }
    int firstErrno = errno;
    const char *home = getenv("CFFIXED_USER_HOME");
    if (!home)
        home = getenv("HOME");
    if (!home) {
        if (firstErrno == EPERM || firstErrno == EACCES || firstErrno == EROFS)
            __atomic_store_n(&logDenied, 1, __ATOMIC_RELAXED);
        return -1;
    }
    used = snprintf(path, sizeof(path), "%s/Library/Caches/%s", home, name);
    fd = used > 0 && (size_t)used < sizeof(path)
             ? open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644)
             : -1;
    if (fd < 0 && (firstErrno == EPERM || firstErrno == EACCES || firstErrno == EROFS) &&
        (errno == EPERM || errno == EACCES || errno == EROFS)) {
        __atomic_store_n(&logDenied, 1, __ATOMIC_RELAXED);
    }
    return fd;
}

static void vpLogSpawn(const char *path, const char *decision) {
    int fd = vpOpenLog("vphone-systemhook-spawn.log");
    if (fd < 0)
        return;
    dprintf(fd, "pid=%d path=%s decision=%s\n", getpid(), path ? path : "<null>", decision);
    close(fd);
}

static void vpPrepareLoaderLink(const char *path) {
    const char *root = getenv("VPHONE_JB_ROOT");
    int status = vpEnsureRootHideLoaderLink(path, root);
    if (!status && (!path || !strstr(path, "/.jbroot-")))
        return;
    int fd = vpOpenLog("vphone-systemhook-spawn.log");
    if (fd >= 0) {
        dprintf(fd, "pid=%d path=%s loader_link_errno=%d\n", getpid(), path ? path : "<null>", status);
        close(fd);
    }
}

// Every child chain-loads SystemHook, whatever its environment says: a shell
// or sshd that rebuilds its child's environment would otherwise drop it.
// DISABLE_TWEAKS and safe mode are honored in the child's constructor, which
// then skips ElleKit. Only bootstrap, app and camera targets are logged and
// get their loader links prepared.
static VPInjectionEnvironment vpPrepareChild(const char *path, char *const envp[], const char *kind) {
    const VPInsertedLibraries libraries = vpInsertedLibrariesFor(path);
    VPInjectionEnvironment injected = vpInsertHooksFor(envp, getenv("VPHONE_JB_ROOT"), &libraries);
    if (vpIsInjectionTarget(path) || vpIsMISFixTarget(path) || vpIsDeviceHubFixTarget(path) ||
        vpIsDeviceNameTarget(path)) {
        vpPrepareLoaderLink(path);
        // xpcproxy is one-shot (launchd already ran the cached check right before
        // spawning it); skip its cold walk and keep root-shell/daemon spawners covered.
        if (geteuid() == 0 && !vpInXPCProxy && vpIsInjectionTarget(path))
            vpEnsureRootHideTweakSignatures(getenv("VPHONE_JB_ROOT"));
        char names[96];
        vpDescribeInsertedLibraries(&libraries, names, sizeof(names));
        char decision[160];
        snprintf(decision, sizeof(decision), "%s%s%s%s", kind, !injected.values ? "unchanged" : "inserted",
                 names, vpInjectionDisabled(envp) ? "-tweaks-disabled" : "");
        vpLogSpawn(path, decision);
    }
    return injected;
}

static int vpSpawnP(pid_t *restrict pid, const char *restrict path, const posix_spawn_file_actions_t *restrict actions,
                    const posix_spawnattr_t *restrict attributes, char *const argv[restrict],
                    char *const envp[restrict]) {
    VPInjectionEnvironment injected = vpPrepareChild(path, envp, "");
    VPJetsamLimits limits = vpRaiseJetsamLimits(getenv("VPHONE_JB_ROOT"), path, attributes, envp);
    int status = vpSpawnWithInheritedX1Port(
        posix_spawnp, pid, path, actions, attributes, argv,
        injected.values ? injected.values : envp
    );
    vpRestoreJetsamLimits(&limits);
    vpFreeEnvironment(&injected);
    return status;
}

static int vpSpawn(pid_t *restrict pid, const char *restrict path, const posix_spawn_file_actions_t *restrict actions,
                   const posix_spawnattr_t *restrict attributes, char *const argv[restrict],
                   char *const envp[restrict]) {
    VPInjectionEnvironment injected = vpPrepareChild(path, envp, "");
    VPJetsamLimits limits = vpRaiseJetsamLimits(getenv("VPHONE_JB_ROOT"), path, attributes, envp);
    int status = vpSpawnWithInheritedX1Port(
        posix_spawn, pid, path, actions, attributes, argv,
        injected.values ? injected.values : envp
    );
    vpRestoreJetsamLimits(&limits);
    vpFreeEnvironment(&injected);
    return status;
}

static int vpExecve(const char *path, char *const argv[], char *const envp[]) {
    VPInjectionEnvironment injected = vpPrepareChild(path, envp, "exec-");
    int status = execve(path, argv, injected.values ? injected.values : envp);
    int savedErrno = errno;
    vpFreeEnvironment(&injected);
    errno = savedErrno;
    return status;
}

// cfw install and the environment update place the camera hooks in /usr/lib.
// They need no tweak loader: each installs its own Objective-C hooks.
#define VP_CAMERA_DAEMON_HOOK "/usr/lib/libvcamcaptured.dylib"
#define VP_CAMERA_APP_HOOK "/usr/lib/libcamfix.dylib"
#define VP_GYROSCOPE_HOOK "/usr/lib/libvphonegyro.dylib"
#define VP_ACCELEROMETER_HOOK "/usr/lib/libvphoneaccelerometer.dylib"
#define VP_HINGE_HOOK "/usr/lib/libvphonehinge.dylib"
#define VP_BTHCI_HOOK "/usr/lib/libvphonebthci.dylib"
#define VP_FOLD_GUARD "/usr/lib/libvphonefoldguard.dylib"
// The Duo's inner display: published by backboardd, resolved and shown by
// SpringBoard. See FoldDisplay/libvphonefolddisplay.m.
#define VP_FOLD_DISPLAY "/usr/lib/libvphonefolddisplay.dylib"
#define VP_MEMORY_WARNING "/usr/lib/libvphonememorywarning.dylib"
// The iPhone's product type for MGGetProductType. See
// ProductType/libvphoneproducttype.c.
#define VP_PRODUCT_TYPE "/usr/lib/libvphoneproducttype.dylib"
#define VP_ATTITUDE_HOOK "/usr/lib/libvphoneattitude.dylib"
#define VP_VIDEO_DECODE_HOOK "/usr/lib/libvphonevideodecode.dylib"
#define VP_AVFOUNDATION "/System/Library/Frameworks/AVFoundation.framework/AVFoundation"
// The haptics fix rides the same route and needs no loader of its own. See
// HapticsFix/libhapticsfix.c for what it answers and why SpringBoard is the
// target.
#define VP_HAPTICS_FIX "/usr/lib/libhapticsfix.dylib"
// The Settings follow-up-group hider. Rides the same dlopen route; it swizzles
// (Preferences' classes are in the shared cache, so interposing would not reach
// them) and hides the CoreFollowUp suggestion/upsell groups. See
// PrefsFix/libprefsfix.m.
#define VP_PREFS_FIX "/usr/lib/libprefsfix.dylib"
// The sign-in suppressor. Loaded into every app (not daemons) and swizzles the
// in-process Apple-ID / iCloud / store sign-in presentation controllers so no
// app can present a sign-in sheet. Self-gates on each class being present.
// See SignInFix/libsigninfix.m.
#define VP_SIGNIN_FIX "/usr/lib/libsigninfix.dylib"

// The one UIKit process measured creating a CHHapticEngine without first
// asking CoreHaptics whether the hardware exists. Suffix-matched, like the
// MIS targets, so it holds however launchd names the binary.
static int vpIsSpringBoard(const char *path) {
    return vpPathHasSuffix(path, "/SpringBoard.app/SpringBoard");
}

// Settings. Suffix-matched like the other targets.
static int vpIsPreferences(const char *path) {
    return vpPathHasSuffix(path, "/Preferences.app/Preferences");
}

// A missing library is expected and stays quiet; anything else is logged.
static void vpLoadLibrary(const char *kind, const char *library) {
    if (access(library, R_OK) != 0) {
        int accessError = errno;
        if (accessError == ENOENT)
            return;
        int fd = vpOpenLog("vphone-systemhook.log");
        if (fd >= 0) {
            dprintf(fd, "pid=%d %s=%s access_errno=%d\n", getpid(), kind, library, accessError);
            close(fd);
        }
        return;
    }
    void *loaded = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    int fd = vpOpenLog("vphone-systemhook.log");
    if (fd >= 0) {
        const char *error = loaded ? NULL : dlerror();
        dprintf(fd, "pid=%d %s=%s result=%s\n", getpid(), kind, library,
                loaded ? "loaded" : error ? error : "unknown error");
        close(fd);
    }
}

// xpcproxy needs this bridge because launchd only spawns the proxy, not its target.
__attribute__((constructor)) static void vpLogProcess(void) {
    // The iOS 17 driver can load SystemHook while Metal is registering devices.
    if (vpUsesIOS17GPUTransport()) {
        vpInstallIOS18GPUTransport();
        vpInstallParavirtEncoderEndEncoding();
        if (strcmp(getprogname(), "AegirPoster") == 0)
            vpInstallIOS17AstronomyBackground("/usr/lib/vphone-ios17-astronomy-background");
        return;
    }
    vpInstallSurfaceAdapter();
    vpInstallIOS18GPUTransport();
    vpInstallParavirtEncoderEndEncoding();
    vpInstallParavirtMemorylessClear();
    // Request cross-boot reuse at constructor entry: libCoreFSCache normally
    // invalidates Metal caches when the boot session changes. Preserve an
    // explicit environment setting. See Research/Guest/gpu_acceleration.md.
    if (access("/usr/lib/vphone-metal-cache-reuse", F_OK) == 0) {
        setenv("FS_CACHE_REUSE_ON_REBOOT", "1", 0);
    }
    // The paravirtual GPU does not preserve IOSurface attachment yInvert.
    // Select AppleMetalGLRenderer's native viewport/scissor alternative before
    // an EAGLContext exists, preserving an explicit application setting.
    if (access("/usr/lib/vphone-gles-upper-left", F_OK) == 0) {
        setenv("AGX_GL_VIEWPORT_INVERT_CONFIG", "UPPER_LEFT", 0);
    }

    char path[PATH_MAX];
    uint32_t length = sizeof(path);
    if (_NSGetExecutablePath(path, &length) != 0)
        return;
    vpInXPCProxy = strcmp(path, "/usr/libexec/xpcproxy") == 0;
    vpInBootstrap = vpIsBootstrapPath(path, getenv("VPHONE_JB_ROOT"));

    // Every process loads this hook; only the ones it acts on are logged.
    int fd = vpInXPCProxy || vpInBootstrap || vpIsAppPath(path) || vpIsCameraDaemon(path) || vpIsMotionDaemon(path)
                 ? vpOpenLog("vphone-systemhook.log")
                 : -1;
    if (fd >= 0) {
        char **arguments = *_NSGetArgv();
        dprintf(fd, "pid=%d path=%s label=%s root=%s\n", getpid(), path,
                vpInXPCProxy && arguments && arguments[1] ? arguments[1] : "-",
                getenv("VPHONE_JB_ROOT") ? getenv("VPHONE_JB_ROOT") : "<absent>");
        close(fd);
    }

    // Virtual iPhones/iPads use VirtIO block storage with no AppleNVMePanicLog.
    // DumpPanic otherwise waits 120s and triggers _os_crash (SIGTRAP) in a
    // perpetual 2-minute KeepAlive.Crashed loop. Exiting 0 satisfies RunAtLoad.
    if (!vpInXPCProxy && getpid() != 1 && strcmp(path, "/usr/libexec/DumpPanic") == 0)
        _exit(0);

    if (vpInXPCProxy || getpid() == 1 || vpInjectionDisabled(*_NSGetEnviron()))
        return;
    if (vpPathHasSuffix(path, "/MobileSafari.app/MobileSafari") &&
        access("/usr/lib/vphone-ios18-safari-software", F_OK) == 0)
        vpUseIOS18SafariSoftwareRendering();
    const char *name = strrchr(path, '/');
    name = name ? name + 1 : path;
    if (strcmp(name, "vphoned") == 0 || strcmp(name, "logd") == 0 ||
        strcmp(name, "notifyd") == 0 || strcmp(name, "usermanagerd") == 0)
        return;
    if (strcmp(path, "/usr/libexec/videocodecd") == 0) {
        vpLoadLibrary("video-decoder", VP_VIDEO_DECODE_HOOK);
        return;
    }
    if (vpIsCameraDaemon(path)) {
        vpLoadLibrary("camera-hook", VP_CAMERA_DAEMON_HOOK);
        return;
    }
    if (vpIsMotionDaemon(path)) {
        // Before anything in backboardd asks MobileGestalt; see
        // ProductType/libvphoneproducttype.c.
        vpLoadLibrary("product-type", VP_PRODUCT_TYPE);
        vpLoadLibrary("gyroscope-hook", VP_GYROSCOPE_HOOK);
        vpLoadLibrary("accelerometer-hook", VP_ACCELEROMETER_HOOK);
        vpLoadLibrary("hinge-hook", VP_HINGE_HOOK);
        vpLoadLibrary("fold-display", VP_FOLD_DISPLAY);
        return;
    }
    if (vpIsLocationd(path)) {
        vpLoadLibrary("hinge-hook", VP_HINGE_HOOK);
        return;
    }
    if (vpPathHasSuffix(path, "/usr/sbin/bluetoothd")) {
        vpLoadLibrary("bthci", VP_BTHCI_HOOK);
        return;
    }
    // libcamfix installs its hooks only when AVFCapture loads, so it is
    // loaded without the AVFoundation check that keeps it out of other apps.
    if (vpIsWebKitGPUProcess(path)) {
        vpLoadLibrary("camera-hook", VP_CAMERA_APP_HOOK);
        return;
    }
    // SpringBoard needs the haptics swizzle before UIKit first asks for an
    // engine, even though attitude simulation excludes this system UI app.
    int isSpringBoard = vpIsSpringBoard(path);
    int isPreferences = vpIsPreferences(path);
    if (isSpringBoard) {
        vpLoadLibrary("product-type", VP_PRODUCT_TYPE);
        vpLoadLibrary("haptics-fix", VP_HAPTICS_FIX);
        vpLoadLibrary("cellular-status", VP_CELLULAR_HOOK);
        vpLoadLibrary("accelerometer-hook", VP_ACCELEROMETER_HOOK);
        // Inert without the foldable product identity; with it, the guard
        // keeps the secure-indicator raise from crash-looping SpringBoard.
        vpLoadLibrary("fold-guard", VP_FOLD_GUARD);
        vpLoadLibrary("fold-display", VP_FOLD_DISPLAY);
    }
    // Loaded before the app gate too: the swizzle must be in place before
    // Settings builds its follow-up section.
    if (isPreferences)
        vpLoadLibrary("prefs-fix", VP_PREFS_FIX);
    if (!vpInBootstrap && !vpIsAppPath(path))
        return;
    // Every user/system app except SpringBoard and Preferences gets the
    // sign-in suppressor; camera hook only loads into apps that link
    // AVFoundation (excluding SpringBoard/Preferences).
    if (vpIsAppPath(path) && !isSpringBoard && !isPreferences)
        vpLoadLibrary("signin-fix", VP_SIGNIN_FIX);
    // An extension or helper nested inside an app is not its UIKit process.
    const char *app = path ? strstr(path, ".app/") : NULL;
    if (app && !strchr(app + strlen(".app/"), '/') && !strstr(path, "/System/Library/"))
        vpLoadLibrary("memory-warning", VP_MEMORY_WARNING);
    if (vpIsAppPath(path) && vpAttitudeAllowsProcess(path))
        vpLoadLibrary("attitude-hook", VP_ATTITUDE_HOOK);
    // Apps lay themselves out by the product type, as SpringBoard and
    // backboardd above do; the other system UI services, which attitude
    // simulation leaves out too, keep the VM's.
    if (vpIsAppPath(path) && vpAttitudeAllowsProcess(path))
        vpLoadLibrary("product-type", VP_PRODUCT_TYPE);
    if (vpIsAppPath(path) && strstr(path, "/Bundle/Application/") && !strstr(path, ".appex/"))
        vpLoadLibrary("cellular-hook", VP_CELLULAR_HOOK);
    if (vpIsAppPath(path) && !isSpringBoard && !isPreferences &&
        dlopen(VP_AVFOUNDATION, RTLD_LAZY | RTLD_NOLOAD))
        vpLoadLibrary("camera-hook", VP_CAMERA_APP_HOOK);
    const char *root = getenv("VPHONE_JB_ROOT");
    if (!root || !*root)
        root = "/var/jb";
    char loader[PATH_MAX];
    int used = snprintf(loader, sizeof(loader), "%s/usr/lib/TweakLoader.dylib", root);
    if (used <= 0 || (size_t)used >= sizeof(loader))
        return;
    // dlopen is not a spawn: link TweakLoader's dependency directories, such
    // as usr/lib/ellekit, before dyld looks for them.
    vpEnsureRootHideLoaderLink(loader, root);
    // Ensure TweakLoader and its in-root dependencies carry CS_ADHOC (or a
    // real CMS signature) before dlopen. Under txm-cfw-executable_remap,
    // CMS-less ldid libraries under /private/var/containers/Bundle/ classify
    // as type 5 and are killed by TXM selector 38 in higher-trust hosts.
    if (access(loader, R_OK) == 0) {
        char failedPath[PATH_MAX] = {0};
        int signatureStatus = vpPrepareRootHideDylib(loader, root, failedPath, sizeof(failedPath));
        if (signatureStatus != 0) {
            int logFd = vpOpenLog("vphone-systemhook.log");
            if (logFd >= 0) {
                dprintf(logFd, "pid=%d tweakloader=%s skipped=incompatible-signature target=%s errno=%d\n",
                        getpid(), loader, failedPath[0] ? failedPath : loader, signatureStatus);
                close(logFd);
            }
            return;
        }
    }
    vpLoadLibrary("tweakloader", loader);
}

int vphone_systemhook_version(void) { return 1; }

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement;
    const void *replacee;
} vpInterpose[] = {
    {(const void *)vpSpawnP, (const void *)posix_spawnp},
    {(const void *)vpSpawn, (const void *)posix_spawn},
    {(const void *)vpSetSpawnExceptionPortsPreservingX1, (const void *)posix_spawnattr_setexceptionports_np},
    {(const void *)vpSetTaskExceptionPortsPreservingX1, (const void *)task_set_exception_ports},
    {(const void *)vpExecve, (const void *)execve},
};

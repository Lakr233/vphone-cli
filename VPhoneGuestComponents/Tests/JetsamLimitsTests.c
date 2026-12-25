// The multiplied jetsam limits of a spawn, on layouts of the spawn attributes
// this Mac does not have as well as on its own.
#include "../Shared/InjectionEnvironment.h"
#include <assert.h>
#include <errno.h>
#include <limits.h>
#include <malloc/malloc.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// Stands in for the hook library: the limits change only while it is there.
#undef VP_SYSTEM_HOOK
#define VP_SYSTEM_HOOK "/usr/lib/dyld"

static int fakeSetter(posix_spawnattr_t *restrict, short, int, int, int);
#define posix_spawnattr_setjetsam_ext fakeSetter
#include "../Shared/JetsamLimits.h"
#undef posix_spawnattr_setjetsam_ext
extern int posix_spawnattr_setjetsam_ext(posix_spawnattr_t *restrict, short, int, int, int);

// 0 is this Mac's own layout.
static size_t activeAt, inactiveAt;
static bool setterFails, valueTwice;

static int fakeSetter(posix_spawnattr_t *restrict attributes, short flags, int priority, int active, int inactive) {
    if (setterFails)
        return EINVAL;
    if (!activeAt)
        return posix_spawnattr_setjetsam_ext(attributes, flags, priority, active, inactive);
    memcpy((char *)*attributes + activeAt, &active, sizeof(active));
    memcpy((char *)*attributes + inactiveAt, &inactive, sizeof(inactive));
    if (valueTwice)
        memcpy((char *)*attributes + 0x20, &active, sizeof(active));
    return 0;
}

static const char *const root = "/private/preboot/jb";
static char *const plain[] = {"PATH=/usr/bin", NULL};

// Runs the spawn change over attributes with the given limits: `raised` are
// those the child would get. The bytes besides them must never change, and
// after the spawn none may differ from the caller's.
static void expectLimits(int active, int inactive, int raisedActive, int raisedInactive) {
    posix_spawnattr_t attributes;
    assert(posix_spawnattr_init(&attributes) == 0);
    assert(fakeSetter(&attributes, 0, 4, active, inactive) == 0 || setterFails);
    const size_t size = malloc_size(attributes);
    char *before = malloc(size), *expected = malloc(size);
    assert(before && expected);
    memcpy(before, attributes, size);
    memcpy(expected, before, size);
    const size_t at = activeAt ? activeAt : 0x48;
    if (raisedActive != active)
        memcpy(expected + at, &raisedActive, sizeof(raisedActive));
    if (raisedInactive != inactive)
        memcpy(expected + at + sizeof(int), &raisedInactive, sizeof(raisedInactive));

    VPJetsamLimits limits = vpRaiseJetsamLimits(root, "/usr/libexec/xpcproxy", &attributes, plain);
    assert(memcmp(attributes, expected, size) == 0);
    vpRestoreJetsamLimits(&limits);
    assert(memcmp(attributes, before, size) == 0);

    free(before);
    free(expected);
    posix_spawnattr_destroy(&attributes);
}

static void testOwnLayout(void) {
    expectLimits(100, 60, 300, 180);
    expectLimits(-1, 60, -1, 180);
    expectLimits(-1, -1, -1, -1);
}

static void testLimitsThatAreNotMultiplied(void) {
    expectLimits(0, -2, 0, -2);
    expectLimits(INT_MAX, INT_MAX / 3 + 1, INT_MAX, INT_MAX / 3 + 1);
    expectLimits(INT_MAX / 3, 1, INT_MAX / 3 * 3, 3);
}

static void testMovedLimits(void) {
    activeAt = 0x60;
    inactiveAt = 0x64;
    expectLimits(100, 60, 300, 180);
}

static void testSeparatedLimits(void) {
    activeAt = 0x60;
    inactiveAt = 0x68;
    expectLimits(100, 60, 100, 60);
}

static void testSwappedLimits(void) {
    activeAt = 0x64;
    inactiveAt = 0x60;
    expectLimits(100, 60, 100, 60);
}

static void testRepeatedValue(void) {
    activeAt = 0x60;
    inactiveAt = 0x64;
    valueTwice = true;
    expectLimits(100, 60, 100, 60);
}

static void testRefusedValues(void) {
    setterFails = true;
    expectLimits(-1, -1, -1, -1);
    posix_spawnattr_t attributes;
    assert(posix_spawnattr_init(&attributes) == 0);
    assert(posix_spawnattr_setjetsam_ext(&attributes, 0, 4, 100, 60) == 0);
    VPJetsamLimits limits = vpRaiseJetsamLimits(root, "/usr/libexec/xpcproxy", &attributes, plain);
    assert(!limits.limits);
    posix_spawnattr_destroy(&attributes);
}

static void testSpawnsLeftAlone(void) {
    char *const safeMode[] = {"_SafeMode=1", NULL};
    posix_spawnattr_t attributes;
    assert(posix_spawnattr_init(&attributes) == 0);
    assert(posix_spawnattr_setjetsam_ext(&attributes, 0, 4, 100, 60) == 0);
    assert(!vpRaiseJetsamLimits(root, "/usr/libexec/xpcproxy", &attributes, safeMode).limits);
    assert(!vpRaiseJetsamLimits(NULL, "/usr/libexec/xpcproxy", &attributes, plain).limits);
    assert(!vpRaiseJetsamLimits(root, "/usr/libexec/xpcproxy", NULL, plain).limits);
    assert(!vpRaiseJetsamLimits(root, "/System/Library/Frameworks/GSS.framework/Helpers/GSSCred", &attributes, plain)
                .limits);
    posix_spawnattr_destroy(&attributes);
}

int main(void) {
    static const struct {
        const char *name;
        void (*run)(void);
    } tests[] = {
        {"own layout", testOwnLayout},
        {"limits that are not multiplied", testLimitsThatAreNotMultiplied},
        {"moved limits", testMovedLimits},
        {"separated limits", testSeparatedLimits},
        {"swapped limits", testSwappedLimits},
        {"a value found twice", testRepeatedValue},
        {"a setter that refuses", testRefusedValues},
        {"spawns left alone", testSpawnsLeftAlone},
    };
    int failures = 0;
    for (size_t i = 0; i < sizeof(tests) / sizeof(tests[0]); i++) {
        // The place is looked up once in a process, so each test has its own.
        fflush(stdout);
        const pid_t child = fork();
        assert(child >= 0);
        if (child == 0) {
            tests[i].run();
            _exit(0);
        }
        int status = 0;
        assert(waitpid(child, &status, 0) == child);
        const bool passed = WIFEXITED(status) && WEXITSTATUS(status) == 0;
        printf("%s %s\n", passed ? "PASS" : "FAIL", tests[i].name);
        failures += !passed;
    }
    return failures != 0;
}

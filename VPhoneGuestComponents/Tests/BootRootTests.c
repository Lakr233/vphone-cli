#include "../LaunchHook/BootRoot.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <sys/time.h>

static char record[PATH_MAX], rootless[PATH_MAX], roothide[PATH_MAX];

static void makeDirectory(const char *base, const char *name) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "%s%s", base, name);
    assert(mkdir(path, 0755) == 0);
}

static void addRoot(const char *root) {
    makeDirectory(root, "");
    makeDirectory(root, "/usr");
    makeDirectory(root, "/usr/lib");
}

static void removeRoot(const char *root) {
    const char *const names[] = {"/usr/lib", "/usr", ""};
    for (size_t index = 0; index < 3; index++) {
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s%s", root, names[index]);
        assert(rmdir(path) == 0);
    }
}

static void writeRecord(const char *contents) {
    FILE *file = fopen(record, "w");
    assert(file && fputs(contents, file) >= 0 && fclose(file) == 0);
}

static void writeLayout(const char *layout) {
    char contents[256];
    snprintf(contents, sizeof(contents),
             "<plist version=\"1.0\"><dict><key>layout</key><string>%s</string></dict></plist>", layout);
    writeRecord(contents);
}

// A roothide record padded to exactly `size` bytes.
static void writeSizedRecord(int size) {
    const char *head = "<plist version=\"1.0\"><dict><key>layout</key><string>roothide</string>"
                       "<key>pad</key><string>";
    const char *tail = "</string></dict></plist>";
    char contents[8192];
    int padding = size - (int)(strlen(head) + strlen(tail));
    assert(snprintf(contents, sizeof(contents), "%s%*s%s", head, padding, "", tail) == size);
    writeRecord(contents);
}

static void makeRecordBinary(void) {
    char command[PATH_MAX + 64];
    snprintf(command, sizeof(command), "/usr/bin/plutil -convert binary1 '%s'", record);
    assert(system(command) == 0);
}

// NULL expects no root.
static void expect(const char *expected) {
    char root[PATH_MAX] = "stale";
    int found = vpFindBootRoot(record, rootless, roothide, root, NULL);
    assert(found == (expected != NULL));
    assert(strcmp(root, expected ? expected : "") == 0);
}

// Starting and ending with both roots present: no record chooses neither of
// two, and chooses the one that is left.
static void expectNoRecord(void) {
    expect(NULL);
    removeRoot(roothide);
    expect(rootless);
    addRoot(roothide);
}

// Rewrites the record in place with another layout of the same size and an
// mtime a few seconds on, so the identity changes whatever the clock does.
static void rewriteLayout(const char *layout) {
    static int offset;
    writeLayout(layout);
    struct timeval times[2];
    gettimeofday(&times[0], NULL);
    times[0].tv_sec += 10 * ++offset;
    times[1] = times[0];
    assert(utimes(record, times) == 0);
}

// Expects the current root, and whether it is reported as new.
static void expectCurrent(const char *expected, int expectedNew) {
    char root[PATH_MAX] = "stale";
    int isNew = -1;
    int found = vpCurrentBootRoot(record, rootless, roothide, root, &isNew);
    assert(found == (expected != NULL));
    assert(strcmp(root, expected ? expected : "") == 0);
    assert(isNew == expectedNew);
}

// Both roots present, no record.
static void testKeptRoot(void) {
    expectCurrent(NULL, 0);
    writeLayout("rootless");
    expectCurrent(rootless, 1);
    expectCurrent(rootless, 0);
    assert(vpBootRootState.valid);
    // Another layout of the same size is seen: the mtime differs.
    rewriteLayout("roothide");
    expectCurrent(roothide, 1);
    expectCurrent(roothide, 0);
    // A kept root whose usr/lib is gone is not used; no root neither reports
    // nor forgets the last reported one.
    removeRoot(roothide);
    expectCurrent(NULL, 0);
    assert(!vpBootRootState.valid);
    addRoot(roothide);
    expectCurrent(roothide, 0);
    // A removed record is seen.
    assert(unlink(record) == 0);
    expectCurrent(NULL, 0);
    // A record that does not decide the root: the root chosen by probing is
    // not kept, so it is dropped when a second root appears.
    rewriteLayout("other");
    removeRoot(rootless);
    expectCurrent(roothide, 0);
    addRoot(rootless);
    expectCurrent(NULL, 0);
}

static atomic_int newRoots;

static void *lookups(void *unused) {
    (void)unused;
    for (int index = 0; index < 200; index++) {
        char root[PATH_MAX];
        int isNew = 0;
        assert(vpCurrentBootRoot(record, rootless, roothide, root, &isNew));
        if (isNew)
            atomic_fetch_add(&newRoots, 1);
    }
    return NULL;
}

static int runThreads(void) {
    pthread_t threads[8];
    atomic_store(&newRoots, 0);
    for (int index = 0; index < 8; index++)
        assert(pthread_create(&threads[index], NULL, lookups, NULL) == 0);
    for (int index = 0; index < 8; index++)
        assert(pthread_join(threads[index], NULL) == 0);
    return atomic_load(&newRoots);
}

// Both roots present; the last root reported so far is the RootHide one.
static void testConcurrentLookups(void) {
    rewriteLayout("rootless");
    assert(runThreads() == 1);
    rewriteLayout("roothide");
    assert(runThreads() == 1);
    assert(unlink(record) == 0);
}

static void testBootstrapProgram(void) {
    const char *const rootlessTarget = "/private/preboot/x/procursus";
    assert(!vpIsBootstrapProgram("/var/jb/bin/x", VP_ROOTHIDE_ROOT));
    assert(vpIsBootstrapProgram(VP_ROOTHIDE_ROOT "/bin/x", VP_ROOTHIDE_ROOT));
    assert(vpIsBootstrapProgram("/var/jb/bin/x", rootlessTarget));
    assert(vpIsBootstrapProgram("/private/preboot/x/procursus/bin/x", rootlessTarget));
    assert(!vpIsBootstrapProgram("/var/jb/bin/x", ""));
    assert(!vpIsBootstrapProgram("/usr/bin/x", ""));
    assert(!vpIsBootstrapProgram(NULL, rootlessTarget));
}

int main(void) {
    char scratch[] = "/tmp/vphone-boot-root.XXXXXX";
    char base[PATH_MAX];
    assert(mkdtemp(scratch) && realpath(scratch, base));
    snprintf(record, sizeof(record), "%s/bootstrap.plist", base);
    snprintf(rootless, sizeof(rootless), "%s/jb", base);
    snprintf(roothide, sizeof(roothide), "%s/jbroot", base);

    expect(NULL);
    addRoot(rootless);
    expect(rootless);
    // The next lookup sees a record written after the first one.
    writeLayout("roothide");
    expect(NULL);
    assert(unlink(record) == 0);
    addRoot(roothide);
    expect(NULL);
    removeRoot(rootless);
    expect(roothide);
    makeDirectory(rootless, "");
    expect(roothide);
    assert(rmdir(rootless) == 0);

    writeLayout("rootless");
    expect(NULL);
    addRoot(rootless);
    expect(rootless);
    makeRecordBinary();
    expect(rootless);
    writeLayout("roothide");
    expect(roothide);
    makeRecordBinary();
    expect(roothide);
    assert(truncate(record, 20) == 0);
    expectNoRecord();

    writeRecord("<plist version=\"1.0\"><dict><key>installed</key><false/></dict></plist>");
    expectNoRecord();
    writeRecord("not a property list");
    expectNoRecord();
    writeRecord("<plist version=\"1.0\"><array><string>roothide</string></array></plist>");
    expectNoRecord();
    writeRecord("<plist version=\"1.0\"><dict><key>installed</key><false/>"
                "<key>layout</key><string>roothide</string></dict></plist>");
    expectNoRecord();
    writeLayout("other");
    expectNoRecord();
    writeRecord("<plist version=\"1.0\"><dict><key>layout</key><integer>1</integer></dict></plist>");
    expectNoRecord();
    writeSizedRecord(4095);
    expect(roothide);
    writeSizedRecord(4096);
    expectNoRecord();
    assert(unlink(record) == 0 && mkdir(record, 0755) == 0);
    expectNoRecord();
    assert(rmdir(record) == 0);

    // A symlinked root is reported as its target, and two names for one
    // directory are one root.
    removeRoot(rootless);
    assert(symlink(roothide, rootless) == 0);
    expect(roothide);
    writeLayout("rootless");
    expect(roothide);

    assert(unlink(record) == 0 && unlink(rootless) == 0);
    addRoot(rootless);
    testKeptRoot();
    testConcurrentLookups();
    testBootstrapProgram();
    removeRoot(rootless);
    removeRoot(roothide);
    assert(rmdir(base) == 0);
    puts("boot root selection tests passed");
}

#include "../LaunchHook/BootRoot.h"
#include <assert.h>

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
    int found = vpFindBootRoot(record, rootless, roothide, root);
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
    removeRoot(roothide);
    assert(rmdir(base) == 0);
    puts("boot root selection tests passed");
}

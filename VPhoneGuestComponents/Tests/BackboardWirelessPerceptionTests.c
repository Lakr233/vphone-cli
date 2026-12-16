#include <assert.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
typedef struct { unsigned int val[8]; } vp_audit_token_t;
static int test_stat(const char *, struct stat *);
#define lstat test_stat
#define proc_pidpath test_path
#define csops_audittoken test_csops
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern int csops_audittoken(pid_t pid, unsigned int operations, void *buffer,
                            size_t size, vp_audit_token_t *token);
#include "../LaunchHook/BackboardWirelessPerception.h"
static int markerMissing, wrongPath, staleToken, wrongIdentity;
static mode_t markerMode = S_IFREG | 0644;
static uid_t markerOwner;
static int test_stat(const char *path, struct stat *info) {
    assert(!strcmp(path, VP_WIRELESS_PERCEPTION_MARKER));
    memset(info, 0, sizeof(*info));
    info->st_mode = markerMode;
    info->st_uid = markerOwner;
    return markerMissing ? -1 : 0;
}
int test_path(int pid, void *buffer, uint32_t size) {
    assert(pid == 404);
    return snprintf(buffer, size, "%s", wrongPath ? "/tmp/backboardd" : VP_BACKBOARDD_PATH);
}
int test_csops(pid_t pid, unsigned int op, void *buffer, size_t size, vp_audit_token_t *token) {
    assert(pid == 404 && op == 11 && token->val[7] == 42);
    if (staleToken) return -1;
    snprintf((char *)buffer + 8, size - 8, "%s", wrongIdentity ? "other" : VP_BACKBOARDD_IDENTITY);
    return 0;
}
int main(void) {
    vp_audit_token_t token = {{0}};
    token.val[5] = 404;
    token.val[7] = 42;
    for (unsigned int filter = 0; filter < 32; filter++)
        assert(vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", filter, VP_WIRELESS_PERCEPTION_SERVICE) ==
               (filter == 2 || filter == 3 || filter == 12));
    assert(!vpBackboardWirelessPerceptionAllowed(token, NULL, 2, VP_WIRELESS_PERCEPTION_SERVICE));
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-register", 2, VP_WIRELESS_PERCEPTION_SERVICE));
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, NULL));
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, "com.apple.other"));
    int *failures[] = {&markerMissing, &wrongPath, &staleToken, &wrongIdentity};
    for (size_t i = 0; i < sizeof(failures)/sizeof(failures[0]); i++) {
        *failures[i] = 1;
        assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, VP_WIRELESS_PERCEPTION_SERVICE));
        *failures[i] = 0;
    }
    markerMode = S_IFLNK | 0644;
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, VP_WIRELESS_PERCEPTION_SERVICE));
    markerMode = S_IFREG | 0664;
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, VP_WIRELESS_PERCEPTION_SERVICE));
    markerMode = S_IFREG | 0644;
    markerOwner = 501;
    assert(!vpBackboardWirelessPerceptionAllowed(token, "mach-lookup", 2, VP_WIRELESS_PERCEPTION_SERVICE));
    puts("Backboard WirelessPerception lookup scope tests passed");
}

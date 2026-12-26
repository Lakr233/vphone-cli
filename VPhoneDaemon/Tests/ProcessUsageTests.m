#import "VphonedNative.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/proc_info.h>
#include <sys/sysctl.h>
#include <unistd.h>

static int failures = 0;

static void expect(bool condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        failures++;
    }
}

int main(void) {
    // Verify NULL output and invalid PIDs are rejected safely.
    expect(!vp_process_usage(getpid(), NULL), "NULL usage must fail");
    VPProcessUsage bad;
    expect(!vp_process_usage(-1, &bad), "negative PID must fail");

    // Verify self matches sysctl(KERN_PROC_PID) identity fields and has task stats.
    pid_t selfPID = getpid();
    VPProcessUsage usage;
    expect(vp_process_usage(selfPID, &usage), "vp_process_usage(self) must succeed");

    struct kinfo_proc kp;
    size_t kpsize = sizeof(kp);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, selfPID};
    expect(sysctl(mib, 4, &kp, &kpsize, NULL, 0) == 0 && kpsize > 0, "sysctl self");

    expect(usage.pid == selfPID, "self pid matches");
    expect(usage.ppid == kp.kp_eproc.e_ppid, "self ppid matches");
    expect(usage.uid == kp.kp_eproc.e_ucred.cr_uid, "self uid matches");
    expect(strcmp((const char *)usage.comm, kp.kp_proc.p_comm) == 0, "self comm matches p_comm");
    expect(usage.start_time > 0, "self start_time positive");
    expect(usage.has_task_info, "self has_task_info");

    // Verify long process names (>= 16 chars) match kinfo_proc.kp_proc.p_comm byte-for-byte
    // (16-character width from pbi_name, not 15-character truncated pbi_comm).
    int allMib[3] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    size_t allLen = 0;
    if (sysctl(allMib, 3, NULL, &allLen, NULL, 0) == 0 && allLen > 0) {
        struct kinfo_proc *all = malloc(allLen);
        if (all && sysctl(allMib, 3, all, &allLen, NULL, 0) == 0) {
            int checkedLong = 0;
            for (size_t i = 0; i < allLen / sizeof(*all) && checkedLong < 10; i++) {
                pid_t p = all[i].kp_proc.p_pid;
                if (p <= 0 || strlen(all[i].kp_proc.p_comm) < MAXCOMLEN) continue;
                VPProcessUsage u;
                if (!vp_process_usage(p, &u)) continue;
                // Re-read p_comm after vp_process_usage to guard against exec rename races.
                struct kinfo_proc confirm;
                size_t csize = sizeof(confirm);
                int cmib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, p};
                if (sysctl(cmib, 4, &confirm, &csize, NULL, 0) != 0 || csize == 0) continue;
                if (strcmp(confirm.kp_proc.p_comm, all[i].kp_proc.p_comm) != 0) continue;
                expect(strcmp((const char *)u.comm, confirm.kp_proc.p_comm) == 0,
                       "16-char process name must match kinfo_proc.p_comm exactly");
                expect(u.ppid == confirm.kp_eproc.e_ppid, "long-name process ppid matches");
                expect(u.uid == confirm.kp_eproc.e_ucred.cr_uid, "long-name process uid matches");
                checkedLong++;
            }
            expect(checkedLong > 0, "checked at least one 16-char process name on host");
        }
        free(all);
    }

    if (failures == 0) {
        printf("process usage tests passed\n");
    }
    return failures == 0 ? 0 : 1;
}

#import "Include/VphonedNative.h"
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <string.h>
#include <sys/resource.h>

// libproc is not in the iOS SDK; these are its stable libsystem_kernel exports.
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
typedef int (*vp_proc_pidinfo_fn)(int pid, int flavor, uint64_t arg, void *buffer, int buffersize);

enum {
    VP_PROC_PIDTBSDINFO = 3,
    VP_MAXCOMLEN = 16,
};

// Matches XNU's struct proc_bsdinfo (136 bytes on 64-bit Darwin).
struct vp_proc_bsdinfo {
    uint32_t pbi_flags;
    uint32_t pbi_status;
    uint32_t pbi_xstatus;
    uint32_t pbi_pid;
    uint32_t pbi_ppid;
    uid_t pbi_uid;
    gid_t pbi_gid;
    uid_t pbi_ruid;
    gid_t pbi_rgid;
    uid_t pbi_svuid;
    gid_t pbi_svgid;
    uint32_t rfu_1;
    char pbi_comm[VP_MAXCOMLEN];
    char pbi_name[2 * VP_MAXCOMLEN];
    uint32_t pbi_nfiles;
    uint32_t pbi_pgid;
    uint32_t pbi_pjobc;
    uint32_t e_tdev;
    uint32_t e_tpgid;
    int32_t pbi_nice;
    uint64_t pbi_start_tvsec;
    uint64_t pbi_start_tvusec;
};
_Static_assert(sizeof(struct vp_proc_bsdinfo) == 136, "proc_bsdinfo size mismatch");

bool vp_process_usage(int pid, VPProcessUsage *usage) {
    if (!usage) return false;
    memset(usage, 0, sizeof(*usage));
    usage->pid = pid;

    static vp_proc_pidinfo_fn pidinfo;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pidinfo = (vp_proc_pidinfo_fn)dlsym(RTLD_DEFAULT, "proc_pidinfo");
    });
    if (!pidinfo) return false;

    // proc_pidinfo looks up the process via proc_find without sysctl_proc's
    // proc_iterate transit wait.
    struct vp_proc_bsdinfo info;
    memset(&info, 0, sizeof(info));
    if (pidinfo(pid, VP_PROC_PIDTBSDINFO, 0, &info, (int)sizeof(info)) != (int)sizeof(info)) {
        return false;
    }

    // Preserve kinfo_proc.kp_proc.p_comm's 16-byte width (MAXCOMLEN): read up
    // to 16 bytes from pbi_name because pbi_comm is NUL-terminated at 15 bytes,
    // falling back to pbi_comm only when pbi_name is empty.
    _Static_assert(sizeof(usage->comm) == VP_MAXCOMLEN + 1, "comm size mismatch");
    const char *src = info.pbi_name[0] != '\0' ? info.pbi_name : info.pbi_comm;
    size_t limit = info.pbi_name[0] != '\0' ? VP_MAXCOMLEN : sizeof(info.pbi_comm);
    size_t len = strnlen(src, limit);
    memcpy(usage->comm, src, len);
    usage->comm[len] = '\0';

    usage->ppid = (int32_t)info.pbi_ppid;
    usage->uid = info.pbi_uid;
    usage->start_time = (double)info.pbi_start_tvsec + (double)info.pbi_start_tvusec / 1e6;

    // Task statistics need the target to be inspectable; a failure here still
    // leaves the identity fields above valid.
    struct rusage_info_v4 rusage;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&rusage) == 0) {
        static mach_timebase_info_data_t timebase;
        if (timebase.denom == 0) mach_timebase_info(&timebase);
        uint64_t ticks = rusage.ri_user_time + rusage.ri_system_time;
        usage->cpu_seconds = (double)ticks * timebase.numer / timebase.denom / 1e9;
        usage->footprint_bytes = rusage.ri_phys_footprint;
        usage->resident_bytes = rusage.ri_resident_size;
        usage->has_task_info = true;
    }
    return true;
}

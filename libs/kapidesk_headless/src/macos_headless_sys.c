// Minimal pure-C macOS system helpers for headless KapiDesk daemons.
// Links ONLY IOKit, CoreFoundation, and libSystem.B.dylib.
// Zero AppKit, Cocoa, Foundation, Flutter, or media frameworks.

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <libproc.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

uint32_t kapi_headless_create_idle_sleep_assertion(const char *reason_utf8) {
    const char *reason = (reason_utf8 != NULL && reason_utf8[0] != '\0')
        ? reason_utf8
        : "KapiDesk headless agent remote availability";
    CFStringRef cf_reason = CFStringCreateWithCString(
        kCFAllocatorDefault,
        reason,
        kCFStringEncodingUTF8);
    if (cf_reason == NULL) {
        return 0;
    }
    IOPMAssertionID assertion_id = 0;
    IOReturn rc = IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep,
        kIOPMAssertionLevelOn,
        cf_reason,
        &assertion_id);
    CFRelease(cf_reason);
    return (rc == kIOReturnSuccess) ? (uint32_t)assertion_id : 0;
}

void kapi_headless_release_power_assertion(uint32_t assertion_id) {
    if (assertion_id != 0) {
        (void)IOPMAssertionRelease((IOPMAssertionID)assertion_id);
    }
}

int kapi_headless_is_on_ac_power(void) {
    CFTypeRef info = IOPSCopyPowerSourcesInfo();
    if (info == NULL) {
        return 1;
    }
    CFArrayRef sources = IOPSCopyPowerSourcesList(info);
    if (sources == NULL || CFArrayGetCount(sources) == 0) {
        if (sources != NULL) {
            CFRelease(sources);
        }
        CFRelease(info);
        return 1;
    }
    CFRelease(sources);
    CFStringRef source_type = IOPSGetProvidingPowerSourceType(info);
    bool on_ac = true;
    if (source_type != NULL) {
        on_ac = CFStringCompare(source_type, CFSTR(kIOPMACPowerKey), 0) == kCFCompareEqualTo;
    }
    CFRelease(info);
    return on_ac ? 1 : 0;
}

int kapi_headless_console_user(
    uint32_t *out_uid,
    char *out_name,
    size_t name_cap,
    char *out_home,
    size_t home_cap) {
    struct stat st;
    if (stat("/dev/console", &st) != 0) {
        return -1;
    }
    if (out_uid != NULL) {
        *out_uid = (uint32_t)st.st_uid;
    }
    long buf_len = sysconf(_SC_GETPW_R_SIZE_MAX);
    if (buf_len <= 0 || buf_len > 65536) {
        buf_len = 4096;
    }
    char *buf = (char *)malloc((size_t)buf_len);
    if (buf == NULL) {
        return -1;
    }
    struct passwd pwd;
    struct passwd *res = NULL;
    int rc = getpwuid_r(st.st_uid, &pwd, buf, (size_t)buf_len, &res);
    if (rc != 0 || res == NULL) {
        free(buf);
        return -1;
    }
    if (out_name != NULL && name_cap > 0) {
        strncpy(out_name, res->pw_name != NULL ? res->pw_name : "", name_cap - 1);
        out_name[name_cap - 1] = '\0';
    }
    if (out_home != NULL && home_cap > 0) {
        strncpy(out_home, res->pw_dir != NULL ? res->pw_dir : "", home_cap - 1);
        out_home[home_cap - 1] = '\0';
    }
    free(buf);
    return 0;
}

// Resolves canonical executable path for `pid` into `out_buf`. Returns 0 on success.
int kapi_headless_pid_path(int32_t pid, char *out_buf, size_t cap) {
    if (pid <= 0 || out_buf == NULL || cap < 2) {
        return -1;
    }
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    int n = proc_pidpath((int)pid, pathbuf, sizeof(pathbuf));
    if (n <= 0 || (size_t)n >= sizeof(pathbuf)) {
        return -1;
    }
    pathbuf[n] = '\0';
    if ((size_t)n >= cap) {
        return -1;
    }
    memcpy(out_buf, pathbuf, (size_t)n + 1);
    return 0;
}

// Queries peer PID of a connected Unix domain socket via LOCAL_PEERPID.
int32_t kapi_headless_unix_peer_pid(int fd) {
    if (fd < 0) {
        return -1;
    }
    pid_t peer_pid = -1;
    socklen_t len = sizeof(peer_pid);
    if (getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer_pid, &len) != 0 || peer_pid <= 0) {
        return -1;
    }
    return (int32_t)peer_pid;
}

// Counts live processes owned by `uid` whose executable inode matches `exact_path`.
// 0-fork using proc_listpids + proc_pidinfo + proc_pidpath + stat(dev/ino).
int kapi_headless_count_user_procs_by_exact_path(uint32_t uid, const char *exact_path) {
    if (exact_path == NULL || exact_path[0] == '\0') {
        return 0;
    }
    struct stat target_st;
    if (stat(exact_path, &target_st) != 0) {
        return 0;
    }
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, NULL, 0);
    if (bytes <= 0) {
        return 0;
    }
    size_t count = (size_t)bytes / sizeof(pid_t) + 64;
    pid_t *pids = (pid_t *)calloc(count, sizeof(pid_t));
    if (pids == NULL) {
        return 0;
    }
    int actual = proc_listpids(PROC_ALL_PIDS, 0, pids, (int)(count * sizeof(pid_t)));
    if (actual <= 0) {
        free(pids);
        return 0;
    }
    size_t n_pids = (size_t)actual / sizeof(pid_t);
    int matches = 0;
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    for (size_t i = 0; i < n_pids; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) {
            continue;
        }
        struct proc_bsdshortinfo info;
        if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) <= 0) {
            continue;
        }
        if (info.pbsi_uid != uid) {
            continue;
        }
        int n = proc_pidpath((int)pid, pathbuf, sizeof(pathbuf));
        if (n <= 0 || (size_t)n >= sizeof(pathbuf)) {
            continue;
        }
        pathbuf[n] = '\0';
        struct stat proc_st;
        if (stat(pathbuf, &proc_st) == 0 &&
            proc_st.st_dev == target_st.st_dev &&
            proc_st.st_ino == target_st.st_ino) {
            matches++;
        }
    }
    free(pids);
    return matches;
}

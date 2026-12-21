// Minimal pure-C macOS system helpers for headless KapiDesk daemons.
// Links ONLY IOKit, CoreFoundation, SystemConfiguration, and libSystem.B.dylib.
// Zero AppKit, Cocoa, Foundation, Flutter, or media frameworks.

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOMessage.h>
#include <IOKit/ps/IOPSKeys.h>
#include <IOKit/ps/IOPowerSources.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <SystemConfiguration/SystemConfiguration.h>
#include <errno.h>
#include <libproc.h>
#include <limits.h>
#include <pthread/qos.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

typedef void (*kapi_headless_event_cb)(int32_t reason);

// Elevates process disk I/O priority to IOPOL_IMPORTANT (prevents throttling of
// page-ins and config/IPC I/O under heavy disk contention) and raises soft
// RLIMIT_NOFILE to at least 4096 when permitted.
int kapi_headless_elevate_process_priority(void) {
    int rc = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT);
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0) {
        rlim_t target = 4096;
        if (rl.rlim_max != RLIM_INFINITY && rl.rlim_max < target) {
            target = rl.rlim_max;
        }
        if (rl.rlim_cur < target) {
            rl.rlim_cur = target;
            (void)setrlimit(RLIMIT_NOFILE, &rl);
        }
    }
    return rc;
}

// Elevates the calling thread to QOS_CLASS_USER_INTERACTIVE (PRI ~47T on macOS)
// and IOPOL_IMPORTANT disk I/O so heartbeat/signaling/watchdog loops stay
// responsive under severe CPU/swap/APFS contention.
int kapi_headless_elevate_current_thread_qos(void) {
    (void)setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_IMPORTANT);
    return pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}

typedef struct kapi_power_ctx {
    io_connect_t root_port;
    kapi_headless_event_cb cb;
} kapi_power_ctx_t;

static void kapi_power_callback(
    void *refcon,
    io_service_t service,
    natural_t msg_type,
    void *msg_arg) {
    kapi_power_ctx_t *ctx = (kapi_power_ctx_t *)refcon;
    if (ctx == NULL) {
        return;
    }
    switch (msg_type) {
        case kIOMessageCanSystemSleep:
            if (ctx->root_port != IO_OBJECT_NULL) {
                (void)IOAllowPowerChange(ctx->root_port, (intptr_t)msg_arg);
            }
            break;
        case kIOMessageSystemWillSleep:
            if (ctx->root_port != IO_OBJECT_NULL) {
                (void)IOAllowPowerChange(ctx->root_port, (intptr_t)msg_arg);
            }
            break;
        case kIOMessageSystemHasPoweredOn:
            if (ctx->cb != NULL) {
                ctx->cb(1);
            }
            break;
        default:
            break;
    }
}

typedef struct kapi_sc_ctx {
    kapi_headless_event_cb cb;
} kapi_sc_ctx_t;

static void kapi_sc_network_callback(
    SCDynamicStoreRef store,
    CFArrayRef changed_keys,
    void *info) {
    kapi_sc_ctx_t *ctx = (kapi_sc_ctx_t *)info;
    if (ctx != NULL && ctx->cb != NULL) {
        ctx->cb(2);
    }
}

// Blocking CFRunLoop observer for macOS wake-from-sleep (reason=1) and primary
// IPv4/IPv6/DNS network changes (reason=2). Intended to run on a dedicated
// background thread for the lifetime of `kapidesk-agent`.
void kapi_headless_run_wake_and_network_observer(kapi_headless_event_cb cb) {
    if (cb == NULL) {
        return;
    }
    CFRunLoopRef rl = CFRunLoopGetCurrent();
    if (rl == NULL) {
        return;
    }

    kapi_power_ctx_t *pctx = (kapi_power_ctx_t *)calloc(1, sizeof(kapi_power_ctx_t));
    IONotificationPortRef power_notify_port = NULL;
    io_object_t power_notifier = IO_OBJECT_NULL;
    CFRunLoopSourceRef power_src = NULL;
    if (pctx != NULL) {
        pctx->cb = cb;
        pctx->root_port = IORegisterForSystemPower(
            pctx,
            &power_notify_port,
            kapi_power_callback,
            &power_notifier);
        if (pctx->root_port != IO_OBJECT_NULL && power_notify_port != NULL) {
            power_src = IONotificationPortGetRunLoopSource(power_notify_port);
            if (power_src != NULL) {
                CFRunLoopAddSource(rl, power_src, kCFRunLoopCommonModes);
            }
        }
    }

    kapi_sc_ctx_t sc_holder = { .cb = cb };
    SCDynamicStoreContext sc_ctx;
    memset(&sc_ctx, 0, sizeof(sc_ctx));
    sc_ctx.info = (void *)&sc_holder;
    SCDynamicStoreRef store = SCDynamicStoreCreate(
        kCFAllocatorDefault,
        CFSTR("work.kapi.kapidesk.netwatch"),
        kapi_sc_network_callback,
        &sc_ctx);
    CFRunLoopSourceRef sc_src = NULL;
    if (store != NULL) {
        const void *keys[3] = {
            CFSTR("State:/Network/Global/IPv4"),
            CFSTR("State:/Network/Global/IPv6"),
            CFSTR("State:/Network/Global/DNS"),
        };
        const void *patterns[2] = {
            CFSTR("State:/Network/Service/[^/]+/IPv4"),
            CFSTR("State:/Network/Service/[^/]+/IPv6"),
        };
        CFArrayRef watched = CFArrayCreate(
            kCFAllocatorDefault,
            keys,
            3,
            &kCFTypeArrayCallBacks);
        CFArrayRef watched_patterns = CFArrayCreate(
            kCFAllocatorDefault,
            patterns,
            2,
            &kCFTypeArrayCallBacks);
        if (watched != NULL || watched_patterns != NULL) {
            (void)SCDynamicStoreSetNotificationKeys(store, watched, watched_patterns);
        }
        if (watched != NULL) {
            CFRelease(watched);
        }
        if (watched_patterns != NULL) {
            CFRelease(watched_patterns);
        }
        sc_src = SCDynamicStoreCreateRunLoopSource(kCFAllocatorDefault, store, 0);
        if (sc_src != NULL) {
            CFRunLoopAddSource(rl, sc_src, kCFRunLoopCommonModes);
        }
    }

    if (power_src != NULL || sc_src != NULL) {
        CFRunLoopRun();
    }

    if (sc_src != NULL) {
        CFRunLoopRemoveSource(rl, sc_src, kCFRunLoopCommonModes);
        CFRunLoopSourceInvalidate(sc_src);
        CFRelease(sc_src);
    }
    if (store != NULL) {
        CFRelease(store);
    }
    if (pctx != NULL) {
        if (power_src != NULL) {
            CFRunLoopRemoveSource(rl, power_src, kCFRunLoopCommonModes);
        }
        if (pctx->root_port != IO_OBJECT_NULL) {
            (void)IODeregisterForSystemPower(&power_notifier);
            (void)IOServiceClose(pctx->root_port);
        }
        if (power_notify_port != NULL) {
            IONotificationPortDestroy(power_notify_port);
        }
        free(pctx);
    }
}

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

static const char *kapi_path_basename(const char *path) {
    const char *slash = strrchr(path, '/');
    return (slash != NULL) ? (slash + 1) : path;
}

// Fast-path single-PID check: verifies `pid` is owned by `uid` and executes the
// exact same inode as `exact_path` without scanning all PIDs.
int kapi_headless_pid_matches_exact_path(int32_t pid, uint32_t uid, const char *exact_path) {
    if (pid <= 0 || exact_path == NULL || exact_path[0] == '\0') {
        return 0;
    }
    struct proc_bsdshortinfo info;
    if (proc_pidinfo((int)pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
        return 0;
    }
    if (info.pbsi_uid != uid || info.pbsi_status == 5 /* SZOMB */) {
        return 0;
    }
    char pathbuf[PROC_PIDPATHINFO_MAXSIZE];
    int n = proc_pidpath((int)pid, pathbuf, sizeof(pathbuf));
    if (n <= 0 || (size_t)n >= sizeof(pathbuf)) {
        return 0;
    }
    pathbuf[n] = '\0';
    struct stat target_st;
    struct stat proc_st;
    if (stat(exact_path, &target_st) != 0 || stat(pathbuf, &proc_st) != 0) {
        return 0;
    }
    return (proc_st.st_dev == target_st.st_dev && proc_st.st_ino == target_st.st_ino) ? 1 : 0;
}

// Shared helper that counts matching processes owned by `uid` whose executable
// inode matches `exact_path`, pre-filtering by resolved basename BEFORE calling
// stat(pathbuf) so ~300 user processes only incur 1-2 disk stat() calls.
// Optionally stores the first matching PID into `*out_first_pid`.
static int kapi_headless_scan_user_procs(
    uint32_t uid,
    const char *exact_path,
    int32_t *out_first_pid) {
    if (out_first_pid != NULL) {
        *out_first_pid = 0;
    }
    if (exact_path == NULL || exact_path[0] == '\0') {
        return 0;
    }
    struct stat target_st;
    if (stat(exact_path, &target_st) != 0) {
        return 0;
    }
    char resolved_buf[PATH_MAX];
    const char *match_base = kapi_path_basename(exact_path);
    if (realpath(exact_path, resolved_buf) != NULL) {
        match_base = kapi_path_basename(resolved_buf);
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
        if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != (int)sizeof(info)) {
            continue;
        }
        if (info.pbsi_uid != uid || info.pbsi_status == 5 /* SZOMB */) {
            continue;
        }
        int n = proc_pidpath((int)pid, pathbuf, sizeof(pathbuf));
        if (n <= 0 || (size_t)n >= sizeof(pathbuf)) {
            continue;
        }
        pathbuf[n] = '\0';
        // Avoid hundreds of APFS stat() calls on unrelated binaries (case-insensitive for APFS).
        if (strcasecmp(kapi_path_basename(pathbuf), match_base) != 0) {
            continue;
        }
        struct stat proc_st;
        if (stat(pathbuf, &proc_st) == 0 &&
            proc_st.st_dev == target_st.st_dev &&
            proc_st.st_ino == target_st.st_ino) {
            if (out_first_pid != NULL && *out_first_pid == 0) {
                *out_first_pid = (int32_t)pid;
            }
            matches++;
        }
    }
    free(pids);
    return matches;
}

// Counts live processes owned by `uid` whose executable inode matches `exact_path`.
int kapi_headless_count_user_procs_by_exact_path(uint32_t uid, const char *exact_path) {
    return kapi_headless_scan_user_procs(uid, exact_path, NULL);
}

// Returns the first live PID owned by `uid` matching `exact_path` inode, or 0.
int32_t kapi_headless_find_user_proc_by_exact_path(uint32_t uid, const char *exact_path) {
    int32_t pid = 0;
    (void)kapi_headless_scan_user_procs(uid, exact_path, &pid);
    return pid;
}

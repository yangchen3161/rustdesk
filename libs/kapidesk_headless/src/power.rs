//! Pure-headless macOS IOKit power management & 0-fork system/peer-identity queries.

#[cfg(target_os = "macos")]
use hbb_common::{config::Config, log};
#[cfg(target_os = "macos")]
use std::ffi::{c_char, c_int, CStr, CString};
#[cfg(target_os = "macos")]
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
#[cfg(target_os = "macos")]
use std::sync::atomic::{AtomicU32, Ordering};
#[cfg(target_os = "macos")]
use std::time::Duration;

#[cfg(target_os = "macos")]
const OPTION_KEEP_AWAKE_IDLE_SLEEP: &str = "keep-awake-idle-system-sleep";

#[cfg(target_os = "macos")]
static IDLE_SLEEP_ASSERTION_ID: AtomicU32 = AtomicU32::new(0);

#[cfg(target_os = "macos")]
extern "C" {
    fn kapi_headless_create_idle_sleep_assertion(reason_utf8: *const c_char) -> u32;
    fn kapi_headless_release_power_assertion(assertion_id: u32);
    fn kapi_headless_is_on_ac_power() -> c_int;
    fn kapi_headless_console_user(
        out_uid: *mut u32,
        out_name: *mut c_char,
        name_cap: usize,
        out_home: *mut c_char,
        home_cap: usize,
    ) -> c_int;
    fn kapi_headless_pid_path(pid: i32, out_buf: *mut c_char, cap: usize) -> c_int;
    fn kapi_headless_unix_peer_pid(fd: c_int) -> i32;
    fn kapi_headless_count_user_procs_by_exact_path(uid: u32, exact_path: *const c_char) -> c_int;
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConsoleUserInfo {
    pub uid: u32,
    pub username: String,
    pub home_dir: String,
}

#[cfg(target_os = "macos")]
pub fn console_user() -> Option<ConsoleUserInfo> {
    let mut uid: u32 = 0;
    let mut name_buf = [0u8; 256];
    let mut home_buf = [0u8; 1024];
    let rc = unsafe {
        kapi_headless_console_user(
            &mut uid,
            name_buf.as_mut_ptr() as *mut c_char,
            name_buf.len(),
            home_buf.as_mut_ptr() as *mut c_char,
            home_buf.len(),
        )
    };
    if rc != 0 {
        return None;
    }
    let username = unsafe { CStr::from_ptr(name_buf.as_ptr() as *const c_char) }
        .to_string_lossy()
        .into_owned();
    let home_dir = unsafe { CStr::from_ptr(home_buf.as_ptr() as *const c_char) }
        .to_string_lossy()
        .into_owned();
    Some(ConsoleUserInfo {
        uid,
        username,
        home_dir,
    })
}

#[cfg(not(target_os = "macos"))]
pub fn console_user() -> Option<ConsoleUserInfo> {
    None
}

#[cfg(target_os = "macos")]
pub fn pid_executable_path(pid: i32) -> Option<PathBuf> {
    let mut buf = [0u8; 4096];
    let rc = unsafe { kapi_headless_pid_path(pid, buf.as_mut_ptr() as *mut c_char, buf.len()) };
    if rc != 0 {
        return None;
    }
    let path_str = unsafe { CStr::from_ptr(buf.as_ptr() as *const c_char) }
        .to_str()
        .ok()?;
    std::fs::canonicalize(path_str).ok()
}

#[cfg(not(target_os = "macos"))]
pub fn pid_executable_path(_pid: i32) -> Option<PathBuf> {
    None
}

#[cfg(target_os = "macos")]
pub fn unix_peer_pid(fd: i32) -> Option<i32> {
    let pid = unsafe { kapi_headless_unix_peer_pid(fd) };
    (pid > 0).then_some(pid)
}

#[cfg(not(target_os = "macos"))]
pub fn unix_peer_pid(_fd: i32) -> Option<i32> {
    None
}

#[cfg(target_os = "macos")]
fn same_file_inode(a: &Path, b: &Path) -> bool {
    if a == b {
        return true;
    }
    let (Ok(ma), Ok(mb)) = (std::fs::metadata(a), std::fs::metadata(b)) else {
        return false;
    };
    ma.dev() == mb.dev() && ma.ino() == mb.ino()
}

/// Verifies that `peer_pid` is executing one of `allowed_names` residing in the
/// exact same directory (`Contents/MacOS/`) as our own executable.
/// Matches Phase 1's same-bundle privilege boundary so arbitrary same-UID
/// processes cannot access XPC or Unix control-plane channels.
#[cfg(target_os = "macos")]
pub fn is_peer_same_bundle_executable(peer_pid: i32, allowed_names: &[&str]) -> bool {
    if peer_pid <= 0 {
        return false;
    }
    let Ok(cur_exe) = std::env::current_exe().and_then(std::fs::canonicalize) else {
        return false;
    };
    let Some(cur_dir) = cur_exe.parent() else {
        return false;
    };
    let Some(peer_exe) = pid_executable_path(peer_pid) else {
        return false;
    };
    // Exact same executable is always permitted (including self-PID in tests).
    if same_file_inode(&peer_exe, &cur_exe) {
        return true;
    }
    let Some(peer_dir) = peer_exe.parent() else {
        return false;
    };
    if !same_file_inode(peer_dir, cur_dir) {
        return false;
    }
    let Some(peer_name) = peer_exe.file_name().and_then(|s| s.to_str()) else {
        return false;
    };
    allowed_names
        .iter()
        .any(|allowed| peer_name.eq_ignore_ascii_case(allowed))
}

#[cfg(not(target_os = "macos"))]
pub fn is_peer_same_bundle_executable(_peer_pid: i32, _allowed_names: &[&str]) -> bool {
    false
}

#[cfg(target_os = "macos")]
pub fn count_user_procs_by_exact_path(uid: u32, exact_path: &Path) -> usize {
    let Ok(c_path) = CString::new(exact_path.to_string_lossy().as_bytes()) else {
        return 0;
    };
    let n = unsafe { kapi_headless_count_user_procs_by_exact_path(uid, c_path.as_ptr()) };
    if n > 0 {
        n as usize
    } else {
        0
    }
}

#[cfg(not(target_os = "macos"))]
pub fn count_user_procs_by_exact_path(_uid: u32, _exact_path: &Path) -> usize {
    0
}

#[cfg(target_os = "macos")]
fn should_hold_idle_sleep_assertion(option_val: &str, on_ac_power: bool) -> bool {
    match option_val.trim().to_ascii_lowercase().as_str() {
        "n" | "false" | "0" | "off" | "never" => false,
        "y" | "true" | "1" | "always" => true,
        _ => on_ac_power,
    }
}

#[cfg(target_os = "macos")]
fn sync_idle_sleep_assertion() {
    let stop_service =
        hbb_common::config::option2bool("stop-service", &Config::get_option("stop-service"));
    let opt = Config::get_option(OPTION_KEEP_AWAKE_IDLE_SLEEP);
    let on_ac = unsafe { kapi_headless_is_on_ac_power() != 0 };
    let want = !stop_service && should_hold_idle_sleep_assertion(&opt, on_ac);
    let current = IDLE_SLEEP_ASSERTION_ID.load(Ordering::Acquire);
    if want && current == 0 {
        let reason = CString::new("KapiDesk headless agent remote availability").unwrap();
        let id = unsafe { kapi_headless_create_idle_sleep_assertion(reason.as_ptr()) };
        if id != 0 {
            IDLE_SLEEP_ASSERTION_ID.store(id, Ordering::Release);
            log::info!(
                "[power] Acquired PreventUserIdleSystemSleep assertion id={} (on_ac={})",
                id,
                on_ac
            );
        }
    } else if !want && current != 0 {
        IDLE_SLEEP_ASSERTION_ID.store(0, Ordering::Release);
        unsafe { kapi_headless_release_power_assertion(current) };
        log::info!(
            "[power] Released PreventUserIdleSystemSleep assertion id={} (on_ac={})",
            current,
            on_ac
        );
    }
}

#[cfg(target_os = "macos")]
pub fn start_headless_power_management() {
    sync_idle_sleep_assertion();
    let _ = std::thread::Builder::new()
        .name("kapi-headless-power".to_owned())
        .spawn(|| loop {
            std::thread::sleep(Duration::from_secs(30));
            sync_idle_sleep_assertion();
        });
}

#[cfg(not(target_os = "macos"))]
pub fn start_headless_power_management() {}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn idle_sleep_policy_respects_ac_and_overrides() {
        assert!(should_hold_idle_sleep_assertion("", true));
        assert!(!should_hold_idle_sleep_assertion("", false));
        assert!(should_hold_idle_sleep_assertion("always", false));
        assert!(!should_hold_idle_sleep_assertion("never", true));
        assert!(!should_hold_idle_sleep_assertion("N", true));
    }

    #[test]
    fn same_bundle_check_allows_self_and_rejects_pid_1() {
        assert!(is_peer_same_bundle_executable(
            std::process::id() as i32,
            &["kapidesk-agent"]
        ));
        assert!(!is_peer_same_bundle_executable(1, &["kapidesk-agent"]));
    }
}

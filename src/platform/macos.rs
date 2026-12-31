// https://developer.apple.com/documentation/appkit/nscursor
// https://github.com/servo/core-foundation-rs
// https://github.com/rust-windowing/winit

mod update_temp;
mod verified_dmg;

#[cfg(test)]
#[path = "macos/verified_dmg_tests.rs"]
mod verified_dmg_tests;

use super::{validate_install_app_name, CursorData, ResultType};
use cocoa::{
    appkit::{NSApp, NSApplication, NSApplicationActivationPolicy::*},
    base::{id, nil, BOOL, NO, YES},
    foundation::{NSDictionary, NSPoint, NSSize, NSString},
};
use core_foundation::{
    array::{CFArrayGetCount, CFArrayGetValueAtIndex},
    dictionary::CFDictionaryRef,
    string::CFStringRef,
};
use core_graphics::{
    display::{kCGNullWindowID, kCGWindowListOptionOnScreenOnly, CGWindowListCopyWindowInfo},
    window::{kCGWindowName, kCGWindowOwnerPID},
};
use hbb_common::{
    anyhow::anyhow,
    bail, log,
    sysinfo::{Pid, Process, ProcessRefreshKind, System},
};
use base::message_proto::{DisplayInfo, Resolution};
use include_dir::{include_dir, Dir};
use objc::rc::autoreleasepool;
use objc::{class, msg_send, sel, sel_impl};
use scrap::{libc::c_void, quartz::ffi::*};
use std::{
    os::unix::process::CommandExt,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
};
pub use update_temp::try_remove_temp_update_dir;
use update_temp::{copy_dmg_to_update_temp_file, get_update_temp_dir_string};
use verified_dmg::{
    attach_dmg, copy_and_verify_dmg_file, extract_dmg_inner, verified_dmg_path, verify_stored_dmg,
    VerifiedDmg,
};

// macOS boolean_t is defined as `int` in <mach/boolean.h>
type BooleanT = hbb_common::libc::c_int;

static PRIVILEGES_SCRIPTS_DIR: Dir =
    include_dir!("$CARGO_MANIFEST_DIR/src/platform/privileges_scripts");
static mut LATEST_SEED: i32 = 0;
const UPDATE_CLEANUP_FAILED_AFTER_COMMIT: &str = "UPDATE_CLEANUP_FAILED_AFTER_COMMIT";
// `kill -9` may not work without administrator privileges.
// App-only update transaction used when launchd jobs are absent or intentionally stopped.
// Keep its verification, staging, bundle rollback, and cleanup aligned with update.scpt.
const PRIVILEGED_UPDATE_BODY: &str = r#"
	on run {app_name, cur_pid, source_path, user_name, restore_owner, expected_sha256, expected_bundle_id}
	    set app_bundle to "/Applications/" & app_name & ".app"
	    set app_bundle_q to quoted form of app_bundle
	    set installed_info_q to quoted form of (app_bundle & "/Contents/Info.plist")
	    set source_path_q to quoted form of source_path
	    set user_name_q to quoted form of user_name
	    set expected_sha256_q to quoted form of expected_sha256
	    set expected_bundle_id_q to quoted form of expected_bundle_id

	    set check_source to "if [ -n " & expected_sha256_q & " ]; then test -f " & source_path_q & "; else test -d " & source_path_q & "; fi;"
	    set kill_others to "pids=$(/bin/ps -axo pid=,command= | /usr/bin/awk -v root=" & quoted form of (app_bundle & "/Contents/MacOS/") & " -v gui=" & quoted form of app_name & " -v skip=" & quoted form of cur_pid & " 'function is_exe(name, path) { path = root name; return $0 == path || index($0, path \" \") == 1 } $1 ~ /^[0-9]+$/ && $1 > 1 && $1 != skip { pid = $1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, \"\"); if (is_exe(gui) || is_exe(\"kapidesk-server\") || is_exe(\"kapidesk-agent\") || is_exe(\"kapidesk-tray\") || is_exe(\"kapidesk-daemon\") || is_exe(\"service\")) print pid }' || true); if [ -n \"$pids\" ]; then echo \"$pids\" | /usr/bin/xargs /bin/kill -9 || true; fi;"
	    -- Rehash the root-owned copy in a clean environment before staging bytes.
	    set prepare_verified to "verified_dir=$(/usr/bin/mktemp -d /tmp/.rustdeskupdate-verified.XXXXXX); /bin/chmod 0700 \"$verified_dir\"; verified_app=\"$verified_dir/" & app_name & ".app\"; dmg_attached=0; if [ -n " & expected_sha256_q & " ]; then verified_dmg=\"$verified_dir/update.dmg\"; /bin/cp " & source_path_q & " \"$verified_dmg\"; /usr/sbin/chown root:wheel \"$verified_dmg\"; /bin/chmod 0400 \"$verified_dmg\"; actual_sha256=$(/usr/bin/env -i /usr/bin/shasum -a 256 \"$verified_dmg\"); actual_sha256=${actual_sha256%% *}; if [ \"$actual_sha256\" != " & expected_sha256_q & " ]; then echo 'Update DMG SHA256 mismatch' >&2; exit 1; fi; dmg_mount=\"$verified_dir/mount\"; /bin/mkdir \"$dmg_mount\"; dmg_attached=1; /usr/bin/hdiutil attach -readonly -nobrowse -mountpoint \"$dmg_mount\" \"$verified_dmg\" >/dev/null; /usr/bin/ditto \"$dmg_mount/" & app_name & ".app\" \"$verified_app\"; /usr/bin/hdiutil detach \"$dmg_mount\" -force >/dev/null; dmg_attached=0; /bin/rm -f \"$verified_dmg\"; else /usr/bin/ditto " & source_path_q & " \"$verified_app\"; fi; /usr/sbin/chown -R root:wheel \"$verified_app\"; /bin/chmod -R go-w \"$verified_app\";"
	    set validate_verified_app to "candidate_bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \"$verified_app/Contents/Info.plist\"); if [ -z " & expected_bundle_id_q & " ] || [ \"$candidate_bundle_id\" != " & expected_bundle_id_q & " ]; then echo 'Update app bundle identifier mismatch' >&2; exit 1; fi; if [ -e " & app_bundle_q & " ]; then installed_bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' " & installed_info_q & "); if [ \"$installed_bundle_id\" != " & expected_bundle_id_q & " ]; then echo 'Installed app bundle identifier mismatch' >&2; exit 1; fi; fi;"
	    set prepare_swap_paths to "temp_bundle=" & app_bundle_q & ".new.$$; old_bundle=" & app_bundle_q & ".old.$$;"
	    set cleanup_swap_paths to "rm -rf \"$temp_bundle\" \"$old_bundle\";"
	    set stage_bundle to "ditto \"$verified_app\" \"$temp_bundle\";"
	    set protect_staged_bundle to "chown -R root:wheel \"$temp_bundle\"; chmod -R go-w \"$temp_bundle\"; (xattr -r -d com.apple.quarantine \"$temp_bundle\" || true);"
	    set move_current_bundle to "if [ -e " & app_bundle_q & " ]; then mv " & app_bundle_q & " \"$old_bundle\"; bundle_backed_up=1; fi;"
	    set install_staged_bundle to "mv \"$temp_bundle\" " & app_bundle_q & "; bundle_swapped=1;"
	    set restore_installed_owner to "if [ " & quoted form of restore_owner & " = '1' ]; then chown -R " & user_name_q & ":staff " & app_bundle_q & "; fi;"
	    set rollback_bundle to "if [ \"${bundle_backed_up:-0}\" -eq 1 ]; then if [ ! -e \"$old_bundle\" ]; then rollback_status=1; elif ! rm -rf " & app_bundle_q & "; then rollback_status=1; elif ! mv \"$old_bundle\" " & app_bundle_q & "; then rollback_status=1; fi; elif [ \"${bundle_swapped:-0}\" -eq 1 ]; then rm -rf " & app_bundle_q & " || rollback_status=1; fi;"
	    set cleanup_verified to "if [ \"${dmg_attached:-0}\" -eq 1 ]; then /usr/bin/hdiutil detach \"$dmg_mount\" -force >/dev/null 2>&1 || cleanup_status=1; fi; if [ -n \"${temp_bundle:-}\" ]; then rm -rf \"$temp_bundle\" || cleanup_status=1; fi; if [ -n \"${verified_dir:-}\" ]; then rm -rf \"$verified_dir\" || cleanup_status=1; fi;"
	    set rollback_update to "status=$?; trap - EXIT; set +e; cleanup_status=0; if [ \"${transaction_started:-0}\" -eq 1 ] && [ \"${transaction_committed:-0}\" -ne 1 ]; then rollback_status=0;" & rollback_bundle & "if [ \"$rollback_status\" -ne 0 ]; then status=1; fi; fi; if [ \"${rollback_status:-0}\" -eq 0 ]; then " & cleanup_verified & "fi; if [ \"$cleanup_status\" -ne 0 ] && [ \"${transaction_committed:-0}\" -ne 1 ]; then status=1; elif [ \"$cleanup_status\" -ne 0 ]; then echo 'UPDATE_CLEANUP_FAILED_AFTER_COMMIT'; fi; exit \"$status\";"
	    set commit_update to "transaction_committed=1; if ! rm -rf \"$old_bundle\"; then echo 'UPDATE_CLEANUP_FAILED_AFTER_COMMIT'; fi;"
	    set copy_files to prepare_swap_paths & cleanup_swap_paths & stage_bundle & protect_staged_bundle & "transaction_started=1;" & move_current_bundle & install_staged_bundle & restore_installed_owner & commit_update
	    set sh to "set -e; transaction_started=0; transaction_committed=0; bundle_backed_up=0; bundle_swapped=0; trap " & quoted form of rollback_update & " EXIT;" & check_source & prepare_verified & validate_verified_app & kill_others & copy_files

	    do shell script sh with prompt app_name & " wants to update itself" with administrator privileges
	end run
	        "#;

/// Global mutex to serialize CoreGraphics cursor operations.
/// This prevents race conditions between cursor visibility (hide depth tracking)
/// and cursor positioning/clipping operations.
static CG_CURSOR_MUTEX: Mutex<()> = Mutex::new(());

extern "C" {
    fn CGSCurrentCursorSeed() -> i32;
    fn CGEventCreate(r: *const c_void) -> *const c_void;
    fn CGEventGetLocation(e: *const c_void) -> CGPoint;
    static kAXTrustedCheckOptionPrompt: CFStringRef;
    fn AXIsProcessTrustedWithOptions(options: CFDictionaryRef) -> BOOL;
    fn InputMonitoringAuthStatus(_: BOOL) -> BOOL;
    fn IsCanScreenRecording(_: BOOL) -> BOOL;
    fn CanUseNewApiForScreenCaptureCheck() -> BOOL;
    fn MacCheckAdminAuthorization() -> BOOL;
    fn MacGetModeNum(display: u32, numModes: *mut u32) -> BOOL;
    fn MacGetModes(
        display: u32,
        widths: *mut u32,
        heights: *mut u32,
        hidpis: *mut BOOL,
        max: u32,
        numModes: *mut u32,
    ) -> BOOL;
    fn majorVersion() -> u32;
    fn MacGetMode(display: u32, width: *mut u32, height: *mut u32) -> BOOL;
    fn MacIsCurrentModeHiDPI(display: u32) -> BOOL;
    fn MacSetMode(display: u32, width: u32, height: u32, tryHiDPI: bool) -> BOOL;
    fn CGWarpMouseCursorPosition(newCursorPosition: CGPoint) -> CGError;
    fn CGAssociateMouseAndMouseCursorPosition(connected: BooleanT) -> CGError;
    fn MacActivateProcessByPid(pid: i32);
    fn MacIsScreenLocked() -> bool;
    fn MacDisableAppNapAndTermination();
    fn MacElevateMediaWorkerPriority();
    fn MacElevateNativeServerPriority();
    fn MacPrepareMainRunLoop();
    fn MacRunMainRunLoop();
    fn MacStopMainRunLoop();
    fn MacCreateIdleSleepAssertion(reason: *const hbb_common::libc::c_char) -> u32;
    fn MacReleasePowerAssertion(assertion_id: u32);
    fn MacIsOnACPower() -> bool;
}

pub fn major_version() -> u32 {
    unsafe { majorVersion() }
}

pub fn is_process_trusted(prompt: bool) -> bool {
    autoreleasepool(|| unsafe_is_process_trusted(prompt))
}

fn unsafe_is_process_trusted(prompt: bool) -> bool {
    unsafe {
        let value = if prompt { YES } else { NO };
        let value: id = msg_send![class!(NSNumber), numberWithBool: value];
        let options = NSDictionary::dictionaryWithObject_forKey_(
            nil,
            value,
            kAXTrustedCheckOptionPrompt as _,
        );
        AXIsProcessTrustedWithOptions(options as _) == YES
    }
}

pub fn is_can_input_monitoring(prompt: bool) -> bool {
    unsafe {
        let value = if prompt { YES } else { NO };
        InputMonitoringAuthStatus(value) == YES
    }
}

pub fn is_can_screen_recording(prompt: bool) -> bool {
    autoreleasepool(|| unsafe_is_can_screen_recording(prompt))
}

// macOS >= 10.15
// https://stackoverflow.com/questions/56597221/detecting-screen-recording-settings-on-macos-catalina/
// remove just one app from all the permissions: tccutil reset All com.carriez.rustdesk
fn unsafe_is_can_screen_recording(prompt: bool) -> bool {
    // we got some report that we show no permission even after set it, so we try to use new api for screen recording check
    // the new api is only available on macOS >= 10.15, but on stackoverflow, some people said it works on >= 10.16 (crash on 10.15),
    // but also some said it has bug on 10.16, so we just use it on 11.0.
    unsafe {
        if CanUseNewApiForScreenCaptureCheck() == YES {
            return IsCanScreenRecording(if prompt { YES } else { NO }) == YES;
        }
    }
    let mut can_record_screen: bool = false;
    unsafe {
        let our_pid: i32 = std::process::id() as _;
        let our_pid: id = msg_send![class!(NSNumber), numberWithInteger: our_pid];
        let window_list =
            CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
        let n = CFArrayGetCount(window_list);
        let dock = NSString::alloc(nil).init_str("Dock");
        for i in 0..n {
            let w: id = CFArrayGetValueAtIndex(window_list, i) as _;
            let name: id = msg_send![w, valueForKey: kCGWindowName as id];
            if name.is_null() {
                continue;
            }
            let pid: id = msg_send![w, valueForKey: kCGWindowOwnerPID as id];
            let is_me: BOOL = msg_send![pid, isEqual: our_pid];
            if is_me == YES {
                continue;
            }
            let pid: i32 = msg_send![pid, intValue];
            let p: id = msg_send![
                class!(NSRunningApplication),
                runningApplicationWithProcessIdentifier: pid
            ];
            if p.is_null() {
                // ignore processes we don't have access to, such as WindowServer, which manages the windows named "Menubar" and "Backstop Menubar"
                continue;
            }
            let url: id = msg_send![p, executableURL];
            let exe_name: id = msg_send![url, lastPathComponent];
            if exe_name.is_null() {
                continue;
            }
            let is_dock: BOOL = msg_send![exe_name, isEqual: dock];
            if is_dock == YES {
                // ignore the Dock, which provides the desktop picture
                continue;
            }
            can_record_screen = true;
            break;
        }
    }
    if !can_record_screen && prompt {
        use scrap::{Capturer, Display};
        if let Ok(d) = Display::primary() {
            Capturer::new(d).ok();
        }
    }
    can_record_screen
}

pub fn install_service() -> bool {
    is_installed_daemon(false)
}

/// Resolve the enclosing `/Applications/<Name>.app` bundle from an executable path
/// such as `/Applications/RustDesk.app/Contents/MacOS/RustDesk` or
/// `/Applications/KapiDesk.app/Contents/MacOS/service`.
/// Rejects relative paths, traversal (`..`), paths outside `/Applications`, nested
/// subdirectories, and invalid bundle names.
pub(crate) fn resolve_installed_app_bundle_from_exe(exe: &Path) -> Option<PathBuf> {
    use std::ffi::OsStr;
    use std::path::Component;

    let mut comps = exe.components();
    if comps.next() != Some(Component::RootDir) {
        return None;
    }
    if comps.next() != Some(Component::Normal(OsStr::new("Applications"))) {
        return None;
    }
    let Component::Normal(bundle_os) = comps.next()? else {
        return None;
    };
    let bundle_name = bundle_os.to_str()?;
    let stem = bundle_name.strip_suffix(".app")?;
    if validate_install_app_name(stem).is_err() {
        return None;
    }
    if comps.next() != Some(Component::Normal(OsStr::new("Contents"))) {
        return None;
    }
    if comps.next() != Some(Component::Normal(OsStr::new("MacOS"))) {
        return None;
    }
    let Component::Normal(exe_name) = comps.next()? else {
        return None;
    };
    if exe_name.is_empty() || comps.next().is_some() {
        return None;
    }
    Some(PathBuf::from("/Applications").join(bundle_name))
}

pub(crate) fn active_installed_app_bundle() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|exe| resolve_installed_app_bundle_from_exe(&exe))
        .unwrap_or_else(|| PathBuf::from(format!("/Applications/{}.app", crate::get_app_name())))
}

fn decode_xml_entities(raw: &str) -> String {
    raw.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
}

fn extract_first_plist_string(slice: &str) -> Option<String> {
    let open = slice.find("<string>")?;
    let after_open = &slice[open + "<string>".len()..];
    let close = after_open.find("</string>")?;
    let decoded = decode_xml_entities(&after_open[..close]);
    if decoded.is_empty() {
        return None;
    }
    Some(decoded)
}

/// Extract the executable path (`ProgramArguments[0]`, falling back to `Program`)
/// from an XML launchd plist body.
fn extract_plist_executable_from_xml(plist_xml: &str) -> Option<PathBuf> {
    if let Some(key_pos) = plist_xml.find("<key>ProgramArguments</key>") {
        let after_key = &plist_xml[key_pos + "<key>ProgramArguments</key>".len()..];
        let value_scope = match after_key.find("<key>") {
            Some(next_key) => &after_key[..next_key],
            None => after_key,
        };
        if let Some(arr_start) = value_scope.find("<array>") {
            let after_arr = &value_scope[arr_start + "<array>".len()..];
            if let Some(arr_end) = after_arr.find("</array>") {
                if let Some(exe) = extract_first_plist_string(&after_arr[..arr_end]) {
                    let path = PathBuf::from(exe);
                    if path.is_absolute() {
                        return Some(path);
                    }
                }
            }
        }
    }
    if let Some(key_pos) = plist_xml.find("<key>Program</key>") {
        let after_key = &plist_xml[key_pos + "<key>Program</key>".len()..];
        let value_scope = match after_key.find("<key>") {
            Some(next_key) => &after_key[..next_key],
            None => after_key,
        };
        if let Some(exe) = extract_first_plist_string(value_scope) {
            let path = PathBuf::from(exe);
            if path.is_absolute() {
                return Some(path);
            }
        }
    }
    None
}

fn extract_plist_executable_from_file(plist_path: &Path) -> Option<PathBuf> {
    let bytes = std::fs::read(plist_path).ok()?;
    if bytes.starts_with(b"bplist") {
        for key in ["Print :ProgramArguments:0", "Print :Program"] {
            if let Ok(output) = Command::new("/usr/libexec/PlistBuddy")
                .args(["-c", key])
                .arg(plist_path)
                .output()
            {
                if output.status.success() {
                    let value = String::from_utf8_lossy(&output.stdout).trim().to_owned();
                    let path = PathBuf::from(value);
                    if path.is_absolute() {
                        return Some(path);
                    }
                }
            }
        }
        return None;
    }
    let xml = std::str::from_utf8(&bytes).ok()?;
    extract_plist_executable_from_xml(xml)
}

fn executable_belongs_to_bundle(exe_path: &Path, expected_bundle: &Path) -> bool {
    use std::path::Component;

    if !exe_path.is_file() {
        return false;
    }
    if exe_path
        .components()
        .any(|c| matches!(c, Component::ParentDir))
    {
        return false;
    }
    match (
        std::fs::canonicalize(exe_path),
        std::fs::canonicalize(expected_bundle),
    ) {
        (Ok(canon_exe), Ok(canon_bundle)) => canon_exe.starts_with(&canon_bundle),
        _ => false,
    }
}

fn plist_references_existing_executable(plist_path: &Path, expected_bundle: &Path) -> bool {
    if !plist_path.is_file() {
        return false;
    }
    let Some(exe_path) = extract_plist_executable_from_file(plist_path) else {
        return false;
    };
    executable_belongs_to_bundle(&exe_path, expected_bundle)
}

fn plist_contains_phase2_markers(
    plist_path: &Path,
    expected_exe_name: &str,
    expected_mach_service: &str,
) -> bool {
    let Ok(content) = std::fs::read_to_string(plist_path) else {
        return false;
    };
    let Some(exe_path) = extract_plist_executable_from_file(plist_path) else {
        return false;
    };
    let name_ok = exe_path
        .file_name()
        .and_then(|n| n.to_str())
        .map(|n| n == expected_exe_name)
        .unwrap_or(false);
    name_ok && content.contains(expected_mach_service)
}

fn are_daemon_plists_valid(
    daemon_plist_path: &Path,
    agent_plist_path: &Path,
    expected_bundle: &Path,
) -> bool {
    if !plist_references_existing_executable(daemon_plist_path, expected_bundle)
        || !plist_references_existing_executable(agent_plist_path, expected_bundle)
    {
        return false;
    }
    let macos = expected_bundle.join("Contents/MacOS");
    let host = if macos.join("kapidesk-server").is_file() {
        "kapidesk-server"
    } else {
        "kapidesk-agent"
    };
    let bundle_is_phase2 = macos.join(host).is_file() && macos.join("kapidesk-daemon").is_file();
    if bundle_is_phase2 {
        return plist_contains_phase2_markers(
            daemon_plist_path,
            "kapidesk-daemon",
            kapidesk_xpc::MACH_SERVICE_DAEMON,
        ) && plist_contains_phase2_markers(
            agent_plist_path,
            host,
            kapidesk_xpc::MACH_SERVICE_AGENT,
        );
    }
    true
}

// Remember to check if `update_daemon_agent()` need to be changed if changing `is_installed_daemon()`.
// No need to merge the existing dup code, because the code in these two functions are too critical.
// New code should be written in a common function.
pub fn is_installed_daemon(prompt: bool) -> bool {
    let daemon = format!("{}_service.plist", crate::get_full_name());
    let agent = format!("{}_server.plist", crate::get_full_name());
    let daemon_plist_file = format!("/Library/LaunchDaemons/{}", daemon);
    let agent_plist_file = format!("/Library/LaunchAgents/{}", agent);
    if !prompt {
        // in macos 13, there is new way to check if they are running or enabled, https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos#Respond-to-changes-in-System-Settings
        let expected_bundle = active_installed_app_bundle();
        return are_daemon_plists_valid(
            Path::new(&daemon_plist_file),
            Path::new(&agent_plist_file),
            &expected_bundle,
        );
    }

    let Some(install_script) = PRIVILEGES_SCRIPTS_DIR.get_file("install.scpt") else {
        return false;
    };
    let Some(install_script_body) = install_script.contents_utf8().map(correct_app_name) else {
        return false;
    };

    let Some(daemon_plist) = PRIVILEGES_SCRIPTS_DIR.get_file("daemon.plist") else {
        return false;
    };
    let Some(daemon_plist_body) = daemon_plist
        .contents_utf8()
        .map(render_plist_for_current_app)
    else {
        return false;
    };

    let Some(agent_plist) = PRIVILEGES_SCRIPTS_DIR.get_file("agent.plist") else {
        return false;
    };
    let Some(agent_plist_body) = agent_plist
        .contents_utf8()
        .map(render_plist_for_current_app)
    else {
        return false;
    };

    let tray_plist_body = PRIVILEGES_SCRIPTS_DIR
        .get_file("tray.plist")
        .and_then(|f| f.contents_utf8())
        .map(render_plist_for_current_app)
        .unwrap_or_default();
    let tray_plist_file = "/Library/LaunchAgents/work.kapi.kapidesk.tray.plist".to_owned();
    let tray_label = "work.kapi.kapidesk.tray".to_owned();

    let agent_label = format!("{}_server", crate::get_full_name());
    std::thread::spawn(move || {
        let mut cmd = std::process::Command::new("osascript");
        cmd.arg("-e")
            .arg(install_script_body)
            .arg(daemon_plist_body)
            .arg(agent_plist_body)
            .arg(&get_active_username());
        if !tray_plist_body.is_empty() {
            cmd.arg(tray_plist_body);
        }
        match cmd.status() {
            Err(e) => {
                log::error!("run osascript failed: {}", e);
            }
            Ok(status) if !status.success() => {
                log::warn!("install daemon osascript failed with status: {}", status);
            }
            Ok(_) => {
                let installed = std::path::Path::new(&agent_plist_file).exists();
                log::info!("Agent file {} installed: {}", agent_plist_file, installed);
                if installed {
                    log::info!("launch server");
                    let active_uid = get_active_userid();
                    if !active_uid.is_empty() && active_uid != "0" {
                        let gui_domain = format!("gui/{}", active_uid);
                        let gui_target = format!("{}/{}", gui_domain, agent_label);
                        // Unload any previous agent registration under the shared label
                        // (e.g. switching between RustDesk.app and KapiDesk.app) and wait briefly
                        // for launchd teardown before bootstrapping the newly installed plist.
                        std::process::Command::new("launchctl")
                            .args(["bootout", &gui_target])
                            .status()
                            .ok();
                        for _ in 0..10 {
                            let still_loaded = std::process::Command::new("launchctl")
                                .args(["print", &gui_target])
                                .stdout(Stdio::null())
                                .stderr(Stdio::null())
                                .status()
                                .is_ok_and(|s| s.success());
                            if !still_loaded {
                                break;
                            }
                            std::thread::sleep(std::time::Duration::from_millis(200));
                        }
                        let mut bootstrapped = std::process::Command::new("launchctl")
                            .args(["bootstrap", &gui_domain, &agent_plist_file])
                            .status()
                            .is_ok_and(|s| s.success());
                        if !bootstrapped {
                            std::thread::sleep(std::time::Duration::from_millis(500));
                            bootstrapped = std::process::Command::new("launchctl")
                                .args(["bootstrap", &gui_domain, &agent_plist_file])
                                .status()
                                .is_ok_and(|s| s.success());
                        }
                        if !bootstrapped {
                            std::process::Command::new("launchctl")
                                .args(["load", "-w", &agent_plist_file])
                                .status()
                                .ok();
                        }
                        if std::path::Path::new(&tray_plist_file).exists() {
                            let tray_target = format!("{}/{}", gui_domain, tray_label);
                            std::process::Command::new("launchctl")
                                .args(["bootout", &tray_target])
                                .status()
                                .ok();
                            let tray_bootstrapped = std::process::Command::new("launchctl")
                                .args(["bootstrap", &gui_domain, &tray_plist_file])
                                .status()
                                .is_ok_and(|s| s.success());
                            if !tray_bootstrapped {
                                std::process::Command::new("launchctl")
                                    .args(["load", "-w", &tray_plist_file])
                                    .status()
                                    .ok();
                            }
                        }
                    } else {
                        std::process::Command::new("launchctl")
                            .args(["unload", "-w", &agent_plist_file])
                            .status()
                            .ok();
                        std::process::Command::new("launchctl")
                            .args(["load", "-w", &agent_plist_file])
                            .status()
                            .ok();
                    }
                }
            }
        }
    });
    false
}

enum UpdateSource {
    AppDir(String),
    VerifiedDmg {
        path: String,
        expected_sha256: String,
    },
}

fn log_update_cleanup_warning(output: &std::process::Output) {
    if String::from_utf8_lossy(&output.stdout).contains(UPDATE_CLEANUP_FAILED_AFTER_COMMIT) {
        log::warn!("Update committed, but temporary update cleanup failed");
    }
}

impl UpdateSource {
    fn into_script_args(self) -> (String, String) {
        match self {
            Self::AppDir(path) => (path, String::new()),
            Self::VerifiedDmg {
                path,
                expected_sha256,
            } => (path, expected_sha256),
        }
    }
}

fn update_daemon_agent(agent_plist_file: String, update_source: UpdateSource) -> ResultType<()> {
    let update_script_file = "update.scpt";
    let Some(update_script) = PRIVILEGES_SCRIPTS_DIR.get_file(update_script_file) else {
        bail!("Failed to find {}", update_script_file);
    };
    let Some(update_script_body) = update_script.contents_utf8().map(correct_app_name) else {
        bail!("Failed to read {}", update_script_file);
    };

    let current_pid = std::process::id().to_string();
    let (update_source_path, expected_sha256) = update_source.into_script_args();
    let func = move || -> ResultType<()> {
        let mut binding = std::process::Command::new("osascript");
        let cmd = binding
            .arg("-e")
            .arg(update_script_body)
            .arg(&get_active_username())
            .arg(&current_pid)
            .arg(update_source_path)
            .arg(expected_sha256);
        match cmd.output() {
            Err(e) => {
                log::error!("run osascript failed: {}", e);
                bail!("run osascript failed: {}", e);
            }
            Ok(output) if !output.status.success() => {
                let stderr = String::from_utf8_lossy(&output.stderr);
                log::warn!(
                    "run osascript failed with status: {}, stderr: {}",
                    output.status,
                    stderr.trim()
                );
                bail!(
                    "run osascript failed with status: {}, stderr: {}",
                    output.status,
                    stderr.trim()
                );
            }
            Ok(output) => {
                log_update_cleanup_warning(&output);
                let installed = std::path::Path::new(&agent_plist_file).exists();
                log::info!("Agent file {} installed: {}", &agent_plist_file, installed);
            }
        }
        Ok(())
    };
    func()
}

fn correct_app_name_with(s: &str, app_name: &str, bundle_id: Option<&str>) -> String {
    let mut s = s.to_owned();
    if let Some(bundleid) = bundle_id {
        s = s.replace("com.carriez.rustdesk", bundleid);
    }
    s = s.replace("rustdesk", &app_name.to_lowercase());
    s = s.replace("RustDesk", app_name);
    s
}

fn correct_app_name(s: &str) -> String {
    correct_app_name_with(s, &crate::get_app_name(), get_bundle_id().as_deref())
}

fn render_plist_for_app_bundle(
    template: &str,
    app_name: &str,
    bundle_id: Option<&str>,
    app_bundle: &Path,
) -> String {
    let mut rendered = correct_app_name_with(template, app_name, bundle_id);
    let default_bundle = format!("/Applications/{}.app", app_name);
    if let Some(bundle_str) = app_bundle.to_str() {
        if !bundle_str.is_empty() && bundle_str != default_bundle {
            rendered = rendered.replace(&default_bundle, bundle_str);
        }
    }
    rendered
}

fn render_plist_for_current_app(template: &str) -> String {
    render_plist_for_app_bundle(
        template,
        &crate::get_app_name(),
        get_bundle_id().as_deref(),
        &active_installed_app_bundle(),
    )
}

fn write_plist_atomically(path: &str, body: &str) -> ResultType<()> {
    use std::io::Write;
    use std::os::unix::fs::PermissionsExt;

    let temporary = format!("{}.tmp.{}", path, std::process::id());
    let result = (|| {
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)?;
        file.set_permissions(std::fs::Permissions::from_mode(0o644))?;
        file.write_all(body.as_bytes())?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)?;
        Ok::<(), std::io::Error>(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(&temporary);
    }
    result.map_err(Into::into)
}

pub fn write_plists() -> ResultType<()> {
    let daemon_plist_path = format!(
        "/Library/LaunchDaemons/com.carriez.{}_service.plist",
        crate::get_app_name()
    );
    let agent_plist_path = format!(
        "/Library/LaunchAgents/com.carriez.{}_server.plist",
        crate::get_app_name()
    );
    let Some(daemon_plist) = PRIVILEGES_SCRIPTS_DIR.get_file("daemon.plist") else {
        bail!("daemon.plist not found in embedded resources");
    };
    let Some(daemon_plist_body) = daemon_plist
        .contents_utf8()
        .map(render_plist_for_current_app)
    else {
        bail!("Failed to read daemon.plist");
    };
    let Some(agent_plist) = PRIVILEGES_SCRIPTS_DIR.get_file("agent.plist") else {
        bail!("agent.plist not found in embedded resources");
    };
    let Some(agent_plist_body) = agent_plist
        .contents_utf8()
        .map(render_plist_for_current_app)
    else {
        bail!("Failed to read agent.plist");
    };
    let tray_plist_path = "/Library/LaunchAgents/work.kapi.kapidesk.tray.plist";
    write_plist_atomically(&daemon_plist_path, &daemon_plist_body)?;
    write_plist_atomically(&agent_plist_path, &agent_plist_body)?;
    if let Some(tray_plist) = PRIVILEGES_SCRIPTS_DIR.get_file("tray.plist") {
        if let Some(tray_plist_body) = tray_plist.contents_utf8().map(render_plist_for_current_app) {
            write_plist_atomically(tray_plist_path, &tray_plist_body)?;
        }
    }
    log::info!("[write-plists] Wrote daemon, agent, and tray plists");
    Ok(())
}

pub fn uninstall_service(show_new_window: bool, sync: bool) -> bool {
    // to-do: do together with win/linux about refactory start/stop service
    if !is_installed_daemon(false) {
        return false;
    }

    let Some(script_file) = PRIVILEGES_SCRIPTS_DIR.get_file("uninstall.scpt") else {
        return false;
    };
    let Some(script_body) = script_file.contents_utf8().map(correct_app_name) else {
        return false;
    };

    let func = move || {
        let caller_uid = unsafe { hbb_common::libc::getuid() };
        let mut cmd = std::process::Command::new("osascript");
        cmd.arg("-e").arg(script_body);
        // When invoked from `--server` (e.g. menu bar tray), defer booting out our
        // own LaunchAgent until after close_all_instances() and stop-service=Y are saved.
        if crate::is_server() && caller_uid != 0 {
            cmd.arg(caller_uid.to_string());
        }
        match cmd.status() {
            Err(e) => {
                log::error!("run osascript failed: {}", e);
            }
            _ => {
                let agent = format!("{}_server.plist", crate::get_full_name());
                let agent_plist_file = format!("/Library/LaunchAgents/{}", agent);
                let uninstalled = !std::path::Path::new(&agent_plist_file).exists();
                log::info!(
                    "Agent file {} uninstalled: {}",
                    agent_plist_file,
                    uninstalled
                );
                if uninstalled {
                    if !show_new_window {
                        let _ = crate::ipc::close_all_instances();
                        // leave ipc a little time
                        std::thread::sleep(std::time::Duration::from_millis(300));
                    }
                    crate::ipc::set_option("stop-service", "Y");
                    hbb_common::config::Config::set_option("stop-service".into(), "Y".into());
                    let _ = kapidesk_xpc::send_rpc(
                        &kapidesk_xpc::active_agent_mach_service(),
                        false,
                        &kapidesk_xpc::XpcRpcRequest::StopService,
                        1000,
                    );
                    let label = format!("{}_server", crate::get_full_name());
                    let uid = unsafe { hbb_common::libc::getuid() };
                    if uid != 0 {
                        let _ = std::process::Command::new("/bin/launchctl")
                            .args(["bootout", &format!("gui/{}/work.kapi.kapidesk.tray", uid)])
                            .status();
                    }
                    let booted_out = if uid != 0 {
                        let target = format!("gui/{}/{}", uid, label);
                        std::process::Command::new("/bin/launchctl")
                            .args(["bootout", &target])
                            .status()
                            .is_ok_and(|s| s.success())
                    } else {
                        false
                    };
                    if !booted_out {
                        std::process::Command::new("/bin/launchctl")
                            .args(["remove", &label])
                            .status()
                            .ok();
                    }
                    if show_new_window {
                        std::process::Command::new("open")
                            .arg("-n")
                            .arg(active_installed_app_bundle())
                            .spawn()
                            .ok();
                        // leave open a little time
                        std::thread::sleep(std::time::Duration::from_millis(300));
                    }
                    quit_gui();
                }
            }
        }
    };
    if sync {
        func();
    } else {
        std::thread::spawn(func);
    }
    true
}

pub fn get_cursor_pos() -> Option<(i32, i32)> {
    unsafe {
        let e = CGEventCreate(0 as _);
        let point = CGEventGetLocation(e);
        CFRelease(e);
        Some((point.x as _, point.y as _))
    }
    /*
    let mut pt: NSPoint = unsafe { msg_send![class!(NSEvent), mouseLocation] };
    let screen: id = unsafe { msg_send![class!(NSScreen), currentScreenForMouseLocation] };
    let frame: NSRect = unsafe { msg_send![screen, frame] };
    pt.x -= frame.origin.x;
    pt.y -= frame.origin.y;
    Some((pt.x as _, pt.y as _))
    */
}

/// Warp the mouse cursor to the specified screen position.
///
/// # Thread Safety
/// This function affects global cursor state and acquires `CG_CURSOR_MUTEX`.
/// Callers must ensure no nested calls occur while the mutex is held.
///
/// # Arguments
/// * `x` - X coordinate in screen points (macOS uses points, not pixels)
/// * `y` - Y coordinate in screen points
pub fn set_cursor_pos(x: i32, y: i32) -> bool {
    // Acquire lock with deadlock detection in debug builds.
    // In debug builds, try_lock detects re-entrant calls early; on failure we return immediately.
    // In release builds, we use blocking lock() which will wait if contended.
    #[cfg(debug_assertions)]
    let _guard = match CG_CURSOR_MUTEX.try_lock() {
        Ok(guard) => guard,
        Err(std::sync::TryLockError::WouldBlock) => {
            log::error!(
                "[BUG] set_cursor_pos: CG_CURSOR_MUTEX is already held - potential deadlock!"
            );
            debug_assert!(false, "Re-entrant call to set_cursor_pos detected");
            return false;
        }
        Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
    };
    #[cfg(not(debug_assertions))]
    let _guard = CG_CURSOR_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    unsafe {
        let result = CGWarpMouseCursorPosition(CGPoint {
            x: x as f64,
            y: y as f64,
        });
        if result != CGError::Success {
            log::error!(
                "CGWarpMouseCursorPosition({}, {}) returned error: {:?}",
                x,
                y,
                result
            );
        }
        result == CGError::Success
    }
}

/// Toggle pointer lock (dissociate/associate mouse from cursor position).
///
/// On macOS, cursor clipping is not supported directly like Windows ClipCursor.
/// Instead, we use CGAssociateMouseAndMouseCursorPosition to dissociate mouse
/// movement from cursor position, achieving a "pointer lock" effect.
///
/// # Thread Safety
/// This function affects global cursor state and acquires `CG_CURSOR_MUTEX`.
/// Callers must ensure only one owner toggles pointer lock at a time;
/// nested Some/None transitions from different call sites may cause unexpected behavior.
///
/// # Arguments
/// * `rect` - When `Some(_)`, dissociates mouse from cursor (enables pointer lock).
///            When `None`, re-associates mouse with cursor (disables pointer lock).
///            The rect coordinate values are ignored on macOS; only `Some`/`None` matters.
///            The parameter signature matches Windows for API consistency.
pub fn clip_cursor(rect: Option<(i32, i32, i32, i32)>) -> bool {
    // Acquire lock with deadlock detection in debug builds.
    // In debug builds, try_lock detects re-entrant calls early; on failure we return immediately.
    // In release builds, we use blocking lock() which will wait if contended.
    #[cfg(debug_assertions)]
    let _guard = match CG_CURSOR_MUTEX.try_lock() {
        Ok(guard) => guard,
        Err(std::sync::TryLockError::WouldBlock) => {
            log::error!("[BUG] clip_cursor: CG_CURSOR_MUTEX is already held - potential deadlock!");
            debug_assert!(false, "Re-entrant call to clip_cursor detected");
            return false;
        }
        Err(std::sync::TryLockError::Poisoned(e)) => e.into_inner(),
    };
    #[cfg(not(debug_assertions))]
    let _guard = CG_CURSOR_MUTEX.lock().unwrap_or_else(|e| e.into_inner());
    // CGAssociateMouseAndMouseCursorPosition takes a boolean_t:
    //   1 (true)  = associate mouse with cursor position (normal mode)
    //   0 (false) = dissociate mouse from cursor position (pointer lock mode)
    // When rect is Some, we want pointer lock (dissociate), so associate = false (0).
    // When rect is None, we want normal mode (associate), so associate = true (1).
    let associate: BooleanT = if rect.is_some() { 0 } else { 1 };
    unsafe {
        let result = CGAssociateMouseAndMouseCursorPosition(associate);
        if result != CGError::Success {
            log::warn!(
                "CGAssociateMouseAndMouseCursorPosition({}) returned error: {:?}",
                associate,
                result
            );
        }
        result == CGError::Success
    }
}

pub fn get_focused_display(displays: Vec<DisplayInfo>) -> Option<usize> {
    autoreleasepool(|| unsafe_get_focused_display(displays))
}

fn unsafe_get_focused_display(displays: Vec<DisplayInfo>) -> Option<usize> {
    unsafe {
        let main_screen: id = msg_send![class!(NSScreen), mainScreen];
        let screen: id = msg_send![main_screen, deviceDescription];
        let id: id =
            msg_send![screen, objectForKey: NSString::alloc(nil).init_str("NSScreenNumber")];
        let display_name: u32 = msg_send![id, unsignedIntValue];

        displays
            .iter()
            .position(|d| d.name == display_name.to_string())
    }
}

pub fn get_cursor() -> ResultType<Option<u64>> {
    autoreleasepool(|| unsafe_get_cursor())
}

// The seed names a change of cursor, not a cursor: the shape is named by its content once
// captured, as on every platform. A fingerprint of its size, hotspot and two pixels named the open
// and the closed hand alike, and the arrows with a badge, so a switch between them went unsent.
fn unsafe_get_cursor() -> ResultType<Option<u64>> {
    unsafe {
        let seed = CGSCurrentCursorSeed();
        if seed == LATEST_SEED {
            return Ok(None);
        }
        LATEST_SEED = seed;
        Ok(Some(seed as u32 as u64))
    }
}

pub fn reset_input_cache() {
    unsafe {
        LATEST_SEED = 0;
    }
}

pub fn get_cursor_data(hcursor: u64) -> ResultType<CursorData> {
    autoreleasepool(|| unsafe_get_cursor_data(hcursor))
}

// https://github.com/stweil/OSXvnc/blob/master/OSXvnc-server/mousecursor.c
fn unsafe_get_cursor_data(hcursor: u64) -> ResultType<CursorData> {
    unsafe {
        // The cursor shown is captured even if it changed after get_cursor read the seed: the
        // content names the shape, and that change moved the seed on, so the next poll captures it.
        let c: id = msg_send![class!(NSCursor), currentSystemCursor];
        if c == nil {
            bail!("Failed to call [NSCursor currentSystemCursor]");
        }
        let hotspot: NSPoint = msg_send![c, hotSpot];
        let img: id = msg_send![c, image];
        let size: NSSize = msg_send![img, size];
        let reps: id = msg_send![img, representations];
        if reps == nil {
            bail!("Failed to call [NSImage representations]");
        }
        let nreps: usize = msg_send![reps, count];
        if nreps == 0 {
            bail!("Get empty [NSImage representations]");
        }
        let rep: id = msg_send![reps, objectAtIndex: 0];
        /*
        let n: id = msg_send![class!(NSNumber), numberWithFloat:1.0];
        let props: id = msg_send![class!(NSDictionary), dictionaryWithObject:n forKey:NSString::alloc(nil).init_str("NSImageCompressionFactor")];
        let image_data: id = msg_send![rep, representationUsingType:2 properties:props];
        let () = msg_send![image_data, writeToFile:NSString::alloc(nil).init_str("cursor.jpg") atomically:0];
        */
        let mut colors: Vec<u8> = Vec::new();
        colors.reserve((size.height * size.width) as usize * 4);
        // TIFF is rgb colorspace, no need to convert
        // let cs: id = msg_send![class!(NSColorSpace), sRGBColorSpace];
        for y in 0..(size.height as _) {
            for x in 0..(size.width as _) {
                let color: id = msg_send![rep, colorAtX:x as cocoa::foundation::NSInteger y:y as cocoa::foundation::NSInteger];
                // let color: id = msg_send![color, colorUsingColorSpace: cs];
                if color == nil {
                    continue;
                }
                let r: f64 = msg_send![color, redComponent];
                let g: f64 = msg_send![color, greenComponent];
                let b: f64 = msg_send![color, blueComponent];
                let a: f64 = msg_send![color, alphaComponent];
                colors.push((r * 255.) as _);
                colors.push((g * 255.) as _);
                colors.push((b * 255.) as _);
                colors.push((a * 255.) as _);
            }
        }
        Ok(CursorData {
            id: hcursor,
            colors: colors.into(),
            hotx: hotspot.x as _,
            hoty: hotspot.y as _,
            width: size.width as _,
            height: size.height as _,
            ..Default::default()
        })
    }
}

fn console_owner_uid() -> Option<u32> {
    let mut st: hbb_common::libc::stat = unsafe { std::mem::zeroed() };
    let path = b"/dev/console\0";
    let rc = unsafe {
        hbb_common::libc::stat(
            path.as_ptr() as *const hbb_common::libc::c_char,
            &mut st as *mut _,
        )
    };
    if rc == 0 {
        Some(st.st_uid as u32)
    } else {
        None
    }
}

fn lookup_passwd_by_uid(uid: u32) -> Option<(String, Option<PathBuf>)> {
    let mut pwd: hbb_common::libc::passwd = unsafe { std::mem::zeroed() };
    let mut result: *mut hbb_common::libc::passwd = std::ptr::null_mut();
    let mut buf = vec![0u8; 4096];
    let rc = unsafe {
        hbb_common::libc::getpwuid_r(
            uid as hbb_common::libc::uid_t,
            &mut pwd as *mut _,
            buf.as_mut_ptr() as *mut hbb_common::libc::c_char,
            buf.len(),
            &mut result as *mut _,
        )
    };
    if rc != 0 || result.is_null() || pwd.pw_name.is_null() {
        return None;
    }
    let name = unsafe { std::ffi::CStr::from_ptr(pwd.pw_name) }
        .to_string_lossy()
        .into_owned();
    let home = if pwd.pw_dir.is_null() {
        None
    } else {
        let dir = unsafe { std::ffi::CStr::from_ptr(pwd.pw_dir) }
            .to_string_lossy()
            .into_owned();
        if dir.is_empty() {
            None
        } else {
            Some(PathBuf::from(dir))
        }
    };
    Some((name, home))
}

pub fn get_active_username() -> String {
    console_owner_uid()
        .and_then(lookup_passwd_by_uid)
        .map(|(name, _)| name)
        .unwrap_or_default()
}

pub fn get_active_userid() -> String {
    console_owner_uid()
        .map(|uid| uid.to_string())
        .unwrap_or_default()
}

/// Return every UID with a login-window/session entry. Fast user switching
/// can leave several GUI bootstrap domains alive at once, so updating only
/// the console user can leave another user's agent on the old bundle.
pub(crate) fn get_logged_in_uids() -> Vec<u32> {
    let mut uids = std::collections::BTreeSet::new();
    if let Ok(output) = std::process::Command::new("/usr/bin/who").output() {
        for line in String::from_utf8_lossy(&output.stdout).lines() {
            let Some(username) = line.split_whitespace().next() else {
                continue;
            };
            let Ok(output) = std::process::Command::new("/usr/bin/id")
                .args(["-u", username])
                .output()
            else {
                continue;
            };
            let Ok(uid) = String::from_utf8_lossy(&output.stdout)
                .trim()
                .parse::<u32>()
            else {
                continue;
            };
            let gui_domain = format!("gui/{}", uid);
            if std::process::Command::new("/bin/launchctl")
                .args(["print", &gui_domain])
                .output()
                .is_ok_and(|output| output.status.success())
            {
                uids.insert(uid);
            }
        }
    }
    if let Ok(active_uid) = get_active_userid().parse::<u32>() {
        if active_uid == 0 {
            // UID 0 owns /dev/console while the LoginWindow session is active.
            // Query that server even when fast-switched GUI domains also exist.
            uids.insert(0);
        } else {
            let gui_domain = format!("gui/{}", active_uid);
            if std::process::Command::new("/bin/launchctl")
                .args(["print", &gui_domain])
                .output()
                .is_ok_and(|output| output.status.success())
            {
                uids.insert(active_uid);
            }
        }
    }
    if uids.is_empty() {
        // The login window has no ordinary gui/0 bootstrap domain.
        uids.insert(0);
    }
    uids.into_iter().collect()
}

pub fn get_active_user_home() -> Option<PathBuf> {
    if let Some((_, Some(home))) = console_owner_uid().and_then(lookup_passwd_by_uid) {
        if home.exists() {
            return Some(home);
        }
    }
    let username = get_active_username();
    if !username.is_empty() {
        let home = PathBuf::from(format!("/Users/{}", username));
        if home.exists() {
            return Some(home);
        }
    }
    None
}

pub fn is_prelogin() -> bool {
    get_active_userid() == "0"
}

pub fn is_locked() -> bool {
    unsafe { MacIsScreenLocked() }
}

pub fn is_logon_screen() -> bool {
    is_prelogin() || is_locked()
}

pub fn is_root() -> bool {
    crate::username() == "root"
}

pub fn run_as_user(arg: Vec<&str>) -> ResultType<Option<std::process::Child>> {
    let uid = get_active_userid();
    let cmd = std::env::current_exe()?;
    let mut args = vec!["asuser", &uid, cmd.to_str().unwrap_or("")];
    args.append(&mut arg.clone());
    let task = std::process::Command::new("launchctl").args(args).spawn()?;
    Ok(Some(task))
}

pub fn lock_screen() {
    std::process::Command::new(
        "/System/Library/CoreServices/Menu Extras/User.menu/Contents/Resources/CGSession",
    )
    .arg("-suspend")
    .output()
    .ok();
}

const OPTION_KEEP_AWAKE_IDLE_SYSTEM_SLEEP: &str = "keep-awake-idle-system-sleep";

pub(crate) fn should_hold_idle_sleep_assertion(option_val: &str, on_ac_power: bool) -> bool {
    let trimmed = option_val.trim();
    if trimmed.eq_ignore_ascii_case("N")
        || trimmed.eq_ignore_ascii_case("false")
        || trimmed == "0"
    {
        return false;
    }
    if trimmed.eq_ignore_ascii_case("always") {
        return true;
    }
    on_ac_power
}

/// Disables macOS App Nap, Sudden Termination, and Automatic Termination without
/// acquiring a separate idle-system-sleep assertion (used by on-demand `--media-worker`).
pub fn disable_macos_app_nap_and_termination() {
    unsafe {
        MacDisableAppNapAndTermination();
    }
}

/// Elevates the `--media-worker` process/thread disk I/O policy (`IOPOL_IMPORTANT`)
/// and QoS (`QOS_CLASS_USER_INTERACTIVE`) so incoming remote-rescue sessions stay
/// responsive even under heavy host APFS/CPU/swap load.
pub fn elevate_media_worker_priority() {
    unsafe {
        MacElevateMediaWorkerPriority();
    }
}

pub fn elevate_native_server_priority() {
    unsafe { MacElevateNativeServerPriority() }
}

/// Resets the stop flag before spawning the background server thread.
pub fn prepare_macos_main_runloop() {
    unsafe {
        MacPrepareMainRunLoop();
    }
}

/// Pumps the macOS main thread AppKit / CFRunLoop in `NSApplicationActivationPolicyAccessory`
/// mode so `dispatch_sync(dispatch_get_main_queue())` (ScreenCaptureKit, PrivacyMode overlays,
/// CGDisplay callbacks) never deadlocks during `--media-worker` sessions.
pub fn run_macos_main_runloop() {
    unsafe {
        MacRunMainRunLoop();
    }
}

/// Signals `run_macos_main_runloop()` to exit cleanly from any thread.
pub fn stop_macos_main_runloop() {
    unsafe {
        MacStopMainRunLoop();
    }
}

/// Disables macOS App Nap / Sudden Termination / Automatic Termination for the
/// background `--server` process and holds a configurable
/// `kIOPMAssertionTypePreventUserIdleSystemSleep` assertion (default enabled on
/// AC power) so unattended macOS hosts stay reachable during idle periods.
/// Decoupled from active-session `PreventUserIdleDisplaySleep` in `connection.rs`.
pub fn start_macos_server_power_management() {
    disable_macos_app_nap_and_termination();
    static POWER_GUARD_STARTED: std::sync::Once = std::sync::Once::new();
    POWER_GUARD_STARTED.call_once(|| {
        if let Err(err) = std::thread::Builder::new()
            .name("macos-idle-sleep-guard".into())
            .spawn(|| {
                let reason = b"KapiDesk Unattended Host Idle Sleep Guard\0";
                let mut assertion_id: u32 = 0;
                loop {
                    let stop_service = hbb_common::config::option2bool(
                        "stop-service",
                        &hbb_common::config::Config::get_option("stop-service"),
                    );
                    let opt = hbb_common::config::Config::get_option(
                        OPTION_KEEP_AWAKE_IDLE_SYSTEM_SLEEP,
                    );
                    let on_ac = unsafe { MacIsOnACPower() };
                    let want_assertion =
                        !stop_service && should_hold_idle_sleep_assertion(&opt, on_ac);
                    if want_assertion && assertion_id == 0 {
                        assertion_id = unsafe {
                            MacCreateIdleSleepAssertion(
                                reason.as_ptr() as *const hbb_common::libc::c_char,
                            )
                        };
                        if assertion_id != 0 {
                            log::info!(
                                "[power] Acquired PreventUserIdleSystemSleep assertion id={} (on_ac={})",
                                assertion_id,
                                on_ac
                            );
                        }
                    } else if !want_assertion && assertion_id != 0 {
                        let old_id = assertion_id;
                        assertion_id = 0;
                        unsafe {
                            MacReleasePowerAssertion(old_id);
                        }
                        log::info!(
                            "[power] Released PreventUserIdleSystemSleep assertion id={} (stop_service={}, on_ac={})",
                            old_id,
                            stop_service,
                            on_ac
                        );
                    }
                    std::thread::sleep(std::time::Duration::from_secs(30));
                }
            })
        {
            log::warn!("Failed to spawn macos-idle-sleep-guard thread: {err}");
        }
    });
}

fn is_pid_alive(pid: u32) -> bool {
    if pid == 0 || pid > i32::MAX as u32 {
        return false;
    }
    let rc = unsafe { hbb_common::libc::kill(pid as hbb_common::libc::pid_t, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().raw_os_error() == Some(hbb_common::libc::EPERM)
}

/// Removes orphaned `confy` temporary config files (`<stem>.<pid>_ThreadId(*`)
/// left behind when a previous config write failed with `ENOSPC` / I/O error.
pub(crate) fn cleanup_stale_config_temp_files(dir: &Path) -> usize {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return 0;
    };
    let mut removed = 0usize;
    let now = std::time::SystemTime::now();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.file_type().is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        // confy writes `<stem>.<pid>_ThreadId(...)_<nanos>`.
        let Some(dot_pos) = name.rfind('.') else {
            continue;
        };
        let ext = &name[dot_pos + 1..];
        let Some((pid_str, rest)) = ext.split_once("_ThreadId(") else {
            continue;
        };
        if !rest.contains(')') {
            continue;
        }
        let Ok(owner_pid) = pid_str.parse::<u32>() else {
            continue;
        };
        let is_zero_and_old = meta.len() == 0
            && meta
                .modified()
                .ok()
                .and_then(|m| now.duration_since(m).ok())
                .is_some_and(|age| age >= std::time::Duration::from_secs(30));
        if !is_pid_alive(owner_pid) || is_zero_and_old {
            if std::fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
    }
    removed
}

pub fn cleanup_stale_config_temp_files_default() {
    let cfg_file = hbb_common::config::Config::file();
    if let Some(parent) = cfg_file.parent() {
        let removed = cleanup_stale_config_temp_files(parent);
        if removed > 0 {
            log::info!(
                "[config] Cleaned up {} stale temporary config file(s) in {}",
                removed,
                parent.display()
            );
        }
    }
}

pub(crate) fn parse_stop_service_toml(content: &str) -> bool {
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        if k.trim() != "stop-service" {
            continue;
        }
        let val = v.split('#').next().unwrap_or("").trim();
        let unquoted = val
            .strip_prefix('\'')
            .and_then(|s| s.strip_suffix('\''))
            .or_else(|| val.strip_prefix('"').and_then(|s| s.strip_suffix('"')))
            .unwrap_or(val)
            .trim();
        return unquoted.eq_ignore_ascii_case("Y")
            || unquoted.eq_ignore_ascii_case("true")
            || unquoted == "1";
    }
    false
}

fn read_regular_file_bounded_nofollow(path: &Path, max_bytes: usize) -> Option<String> {
    use std::io::Read;
    use std::os::unix::{ffi::OsStrExt, io::FromRawFd};

    let c_path = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    let flags = hbb_common::libc::O_RDONLY
        | hbb_common::libc::O_NOFOLLOW
        | hbb_common::libc::O_NONBLOCK
        | hbb_common::libc::O_CLOEXEC;
    let fd = unsafe { hbb_common::libc::open(c_path.as_ptr(), flags) };
    if fd < 0 {
        return None;
    }
    let file = unsafe { std::fs::File::from_raw_fd(fd) };
    let mut st: hbb_common::libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { hbb_common::libc::fstat(fd, &mut st as *mut _) } != 0 {
        return None;
    }
    let is_reg = (st.st_mode & (hbb_common::libc::S_IFMT as hbb_common::libc::mode_t))
        == hbb_common::libc::S_IFREG;
    if !is_reg || (st.st_size as usize) > max_bytes {
        return None;
    }
    let mut buf = String::new();
    file.take(max_bytes as u64).read_to_string(&mut buf).ok()?;
    Some(buf)
}

fn is_user_stop_service_enabled(uid: u32) -> bool {
    let Some((_, Some(home))) = lookup_passwd_by_uid(uid) else {
        return false;
    };
    let app = crate::get_app_name();
    let cfg_path = home
        .join("Library")
        .join("Preferences")
        .join(format!("com.carriez.{}", app))
        .join(format!("{}2.toml", app));
    match read_regular_file_bounded_nofollow(&cfg_path, 256 * 1024) {
        Some(content) => parse_stop_service_toml(&content),
        None => false,
    }
}

#[derive(Debug, Clone)]
pub(crate) struct WatchdogBackoff {
    base_secs: u64,
    max_secs: u64,
    consecutive_recoveries: u32,
    healthy_since: Option<std::time::Instant>,
}

impl WatchdogBackoff {
    pub(crate) fn new(base_secs: u64, max_secs: u64) -> Self {
        Self {
            base_secs: base_secs.max(1),
            max_secs: max_secs.max(base_secs.max(1)),
            consecutive_recoveries: 0,
            healthy_since: None,
        }
    }

    pub(crate) fn record_healthy(&mut self, now: std::time::Instant) {
        let since = *self.healthy_since.get_or_insert(now);
        if now.duration_since(since) >= std::time::Duration::from_secs(60) {
            self.consecutive_recoveries = 0;
        }
    }

    pub(crate) fn record_recovery_attempt(&mut self, _now: std::time::Instant) -> std::time::Duration {
        self.healthy_since = None;
        self.consecutive_recoveries = self.consecutive_recoveries.saturating_add(1);
        let shift = self.consecutive_recoveries.saturating_sub(1).min(6);
        let delay = self
            .base_secs
            .saturating_mul(1u64 << shift)
            .min(self.max_secs);
        std::time::Duration::from_secs(delay)
    }

    pub(crate) fn reset(&mut self) {
        self.consecutive_recoveries = 0;
        self.healthy_since = None;
    }

    pub(crate) fn base_interval(&self) -> std::time::Duration {
        std::time::Duration::from_secs(self.base_secs)
    }
}

fn has_live_server_process_for_uid(uid: u32, expected_exe: &Path) -> bool {
    if matches!(
        expected_exe.file_name().and_then(|name| name.to_str()),
        Some("kapidesk-server" | "kapidesk-agent")
    ) {
        return kapidesk_headless::power::find_user_proc_by_exact_path(uid, expected_exe).is_some();
    }
    let mut sys = System::new();
    sys.refresh_processes_specifics(ProcessRefreshKind::new());
    let expected_canon = std::fs::canonicalize(expected_exe).ok();
    for proc_ in sys.processes().values() {
        let Some(proc_uid) = proc_.user_id() else {
            continue;
        };
        if **proc_uid != uid {
            continue;
        }
        if !proc_.cmd().iter().skip(1).any(|arg| arg == "--server") {
            continue;
        }
        if let Some(ref want) = expected_canon {
            if let Ok(actual) = std::fs::canonicalize(proc_.exe()) {
                if &actual == want {
                    return true;
                }
            }
        } else {
            return true;
        }
    }
    false
}

fn ensure_gui_agent_running(uid: u32, label: &str, agent_plist_path: &str) -> bool {
    let domain = format!("gui/{}", uid);
    let target = format!("{}/{}", domain, label);
    let print_out = std::process::Command::new("/bin/launchctl")
        .args(["print", &target])
        .output();
    match print_out {
        Ok(out) if out.status.success() => {
            let stdout = String::from_utf8_lossy(&out.stdout);
            if stdout.lines().any(|l| l.trim() == "state = running") {
                return true;
            }
            log::warn!(
                "[watchdog] {} is loaded but not running; kickstarting",
                target
            );
            let _ = std::process::Command::new("/bin/launchctl")
                .args(["enable", &target])
                .status();
            std::process::Command::new("/bin/launchctl")
                .args(["kickstart", &target])
                .status()
                .is_ok_and(|s| s.success())
        }
        _ => {
            log::warn!(
                "[watchdog] {} is not loaded; bootstrapping {}",
                target,
                agent_plist_path
            );
            let _ = std::process::Command::new("/bin/launchctl")
                .args(["enable", &target])
                .status();
            let bootstrapped = std::process::Command::new("/bin/launchctl")
                .args(["bootstrap", &domain, agent_plist_path])
                .status()
                .is_ok_and(|s| s.success());
            let kickstarted = std::process::Command::new("/bin/launchctl")
                .args(["kickstart", &target])
                .status()
                .is_ok_and(|s| s.success());
            bootstrapped || kickstarted
        }
    }
}

fn start_macos_agent_watchdog() {
    if let Err(err) = std::thread::Builder::new()
        .name("macos-agent-watchdog".into())
        .spawn(|| {
            let mut backoff = WatchdogBackoff::new(20, 300);
            // Allow boot/loginwindow or .pkg postinstall a short grace window.
            std::thread::sleep(std::time::Duration::from_secs(10));
            let label = format!("com.carriez.{}_server", crate::get_app_name());
            let agent_plist_path = format!("/Library/LaunchAgents/{}.plist", label);
            let macos = active_installed_app_bundle().join("Contents/MacOS");
            let expected_exe = ["kapidesk-server", "kapidesk-agent"]
                .iter()
                .map(|name| macos.join(name))
                .find(|exe| exe.is_file())
                .unwrap_or_else(|| macos.join(crate::get_app_name()));

            loop {
                let mut next_sleep = backoff.base_interval();
                let now = std::time::Instant::now();
                let plist_meta = std::fs::symlink_metadata(&agent_plist_path);
                let plist_valid = plist_meta.is_ok_and(|m| m.file_type().is_file());

                if !plist_valid {
                    backoff.reset();
                } else if let Some(uid) = console_owner_uid().filter(|&u| u != 0) {
                    if is_user_stop_service_enabled(uid) {
                        backoff.reset();
                    } else if has_live_server_process_for_uid(uid, &expected_exe) {
                        backoff.record_healthy(now);
                    } else {
                        let recovered = ensure_gui_agent_running(uid, &label, &agent_plist_path);
                        next_sleep = backoff.record_recovery_attempt(now);
                        log::info!(
                            "[watchdog] Recovery attempt for gui/{}/{} finished (ok={}, next_check={}s)",
                            uid,
                            label,
                            recovered,
                            next_sleep.as_secs()
                        );
                    }
                } else {
                    backoff.reset();
                }
                std::thread::sleep(next_sleep);
            }
        })
    {
        log::error!("[watchdog] Failed to spawn macos-agent-watchdog thread: {err}");
    }
}

/// Starts the macOS system service IPC listener, lightweight user-agent
/// watchdog, and background silent auto-update thread.
pub fn start_os_service() {
    log::info!("Username: {}", crate::username());
    // Silent auto-update — runs as root via LaunchDaemon, no osascript dialog needed
    crate::updater::start_auto_update_macos();
    // Lightweight root watchdog ensures the user LaunchAgent recovers if unloaded
    // or lost while the plist is installed and stop-service != Y.
    start_macos_agent_watchdog();

    let mut backoff_secs: u64 = 2;
    let mut attempts: u32 = 0;
    loop {
        match crate::ipc::start("_service") {
            Ok(()) => break,
            Err(err) => {
                attempts = attempts.saturating_add(1);
                if attempts <= 3 || backoff_secs >= 60 {
                    log::error!(
                        "Failed to start ipc_service (attempt {}, retry in {}s): {:#}",
                        attempts,
                        backoff_secs,
                        err
                    );
                }
                cleanup_stale_config_temp_files_default();
                std::thread::sleep(std::time::Duration::from_secs(backoff_secs));
                backoff_secs = (backoff_secs.saturating_mul(2)).min(60);
            }
        }
    }
}

pub fn toggle_blank_screen(_v: bool) {
    // https://unix.stackexchange.com/questions/17115/disable-keyboard-mouse-temporarily
}

pub fn block_input(_v: bool) -> (bool, String) {
    (true, "".to_owned())
}

pub fn is_installed() -> bool {
    if let Ok(p) = std::env::current_exe() {
        if resolve_installed_app_bundle_from_exe(&p).is_some() {
            return true;
        }
        return p
            .to_str()
            .unwrap_or_default()
            .starts_with(&format!("/Applications/{}.app/", crate::get_app_name()));
    }
    false
}

pub fn quit_gui() {
    unsafe {
        let () = msg_send!(NSApp(), terminate: nil);
    };
}

pub fn update_me() -> ResultType<()> {
    let cmd = std::env::current_exe()?;
    // RustDesk.app/Contents/MacOS/RustDesk
    let app_dir = cmd
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .map(|d| d.to_string_lossy().to_string());
    let Some(app_dir) = app_dir else {
        bail!("Unknown app directory of current exe file: {:?}", cmd);
    };
    update_me_from_app_dir(app_dir)
}

fn update_me_from_app_dir(app_dir: String) -> ResultType<()> {
    update_me_from_source(UpdateSource::AppDir(app_dir))
}

fn update_me_from_source(update_source: UpdateSource) -> ResultType<()> {
    let app_name = crate::get_app_name();
    validate_install_app_name(&app_name)?;
    let is_installed_daemon = is_installed_daemon(false);
    let option_stop_service = "stop-service";
    let is_service_stopped = hbb_common::config::option2bool(
        option_stop_service,
        &crate::ui_interface::get_option(option_stop_service),
    );

    // Include launchd jobs in the transaction only while the installed service is enabled.
    if is_installed_daemon && !is_service_stopped {
        let agent = format!("{}_server.plist", crate::get_full_name());
        let agent_plist_file = format!("/Library/LaunchAgents/{}", agent);
        update_daemon_agent(agent_plist_file, update_source)?;
    } else {
        let (update_source_path, expected_sha256) = update_source.into_script_args();
        let expected_bundle_id = get_bundle_id()
            .filter(|value| !value.is_empty())
            .ok_or_else(|| anyhow!("client bundle identifier is missing"))?;
        let output = Command::new("osascript")
            .arg("-e")
            .arg(PRIVILEGED_UPDATE_BODY)
            .arg(app_name.to_string())
            .arg(std::process::id().to_string())
            .arg(update_source_path)
            .arg(get_active_username())
            .arg(if is_installed_daemon { "0" } else { "1" })
            .arg(expected_sha256)
            .arg(expected_bundle_id)
            .output();
        match output {
            Ok(output) if !output.status.success() => {
                let stderr = String::from_utf8_lossy(&output.stderr);
                log::error!(
                    "osascript execution failed with status: {}, stderr: {}",
                    output.status,
                    stderr.trim()
                );
                bail!(
                    "osascript execution failed with status: {}, stderr: {}",
                    output.status,
                    stderr.trim()
                );
            }
            Err(e) => {
                log::error!("run osascript failed: {}", e);
                bail!("run osascript failed: {}", e);
            }
            Ok(output) => log_update_cleanup_warning(&output),
        }
        if crate::common::is_server_running() {
            // This process hosts the backend. A new GUI could reuse our IPC and
            // skip starting its own backend, leaving it "Not ready" when we exit.
            return relaunch_after_update_exit(&app_name);
        }
    }
    match Command::new("open")
        .arg("-n")
        .arg(&format!("/Applications/{}.app", app_name))
        .status()
    {
        Ok(status) if !status.success() => {
            log::warn!("Failed to relaunch updated app: {}", status);
        }
        Err(err) => {
            log::warn!("Failed to relaunch updated app: {}", err);
        }
        _ => {}
    }
    // leave open a little time
    std::thread::sleep(std::time::Duration::from_millis(300));
    Ok(())
}

fn relaunch_after_update_exit(app_name: &str) -> ResultType<()> {
    // The update caller cleans up and quits this GUI after we return. Waiting
    // in a separate process lets that caller finish instead of blocking its exit.
    // The shell's kill -0 only checks whether our PID exists; it does not kill us.
    const RELAUNCH: &str = r#"
poll_interval=0.1
while /bin/kill -0 "$1" 2>/dev/null; do
    /bin/sleep "$poll_interval"
done
if ! output=$(/usr/bin/open -n "$2" 2>&1); then
    /usr/bin/logger -t "$0" "Failed to relaunch updated app: $output"
    exit 1
fi
"#;
    Command::new("/bin/sh")
        .args(["-c", RELAUNCH, app_name])
        .arg(std::process::id().to_string())
        .arg(format!("/Applications/{}.app", app_name))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        // Children normally inherit their parent's process group, allowing a
        // supervisor to signal the whole group. If launchd cleans up the old
        // app's group on exit, it could kill this helper before it runs `open`.
        // Passing 0 creates a new group whose ID is the child's own PID, so
        // cleanup of the old group does not affect the helper or its children.
        // It remains our child; ordinary parent exit alone does not kill it.
        .process_group(0)
        .spawn()
        .map_err(|err| {
            anyhow!(
                "The new version is installed, but automatic restart failed. Please quit and reopen the application. Error: {}",
                err
            )
        })?;
    Ok(())
}

pub fn update_from_dmg(dmg_path: &str) -> ResultType<()> {
    let update_temp_dir = get_update_temp_dir_string();
    println!("Starting update from DMG: {}", dmg_path);
    let update_result = (|| {
        let copied_dmg = copy_dmg_to_update_temp_file(dmg_path)?;
        let guard = attach_dmg(&copied_dmg.to_string_lossy())?;
        update_me_from_app_dir(format!(
            "{}/{}.app",
            guard.mount_point(),
            crate::get_app_name()
        ))
    })();
    try_remove_temp_update_dir(Some(&update_temp_dir));
    update_result?;
    println!("Update process started");
    Ok(())
}

pub fn update_to_verified_dmg(
    file: &str,
    expected_sha256: &str,
    expected_size: Option<u64>,
) -> ResultType<()> {
    let verified_dmg = copy_and_verify_dmg_file(file, expected_sha256, expected_size)?;
    update_from_verified_dmg(&verified_dmg)?;
    // Remove the private DMG copy before this process exits.
    drop(verified_dmg);
    quit_gui();
    Ok(())
}

fn update_from_verified_dmg(verified_dmg: &VerifiedDmg) -> ResultType<()> {
    println!("Starting update from verified DMG");
    update_me_from_source(verified_dmg_update_source(verified_dmg)?)?;
    println!("Update process started");
    Ok(())
}

fn backup_update_plist(source: &str, backup: &str) -> ResultType<()> {
    match std::fs::symlink_metadata(source) {
        Ok(metadata) => {
            if !metadata.file_type().is_file() {
                bail!("[root-update] plist is not a regular file: {}", source);
            }
            std::fs::copy(source, backup)?;
            Ok(())
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            bail!("[root-update] required installed plist is missing: {}", source)
        }
        Err(err) => Err(err.into()),
    }
}

fn validate_update_tree(path: &Path, framework_root: Option<&Path>) -> ResultType<()> {
    let metadata = std::fs::symlink_metadata(path)?;
    if metadata.file_type().is_symlink() {
        // Frameworks legitimately use internal symlinks (Resources,
        // Versions/Current), but never allow a link to leave its framework.
        let Some(framework_root) = framework_root else {
            bail!("[root-update] symlink outside framework: {}", path.display());
        };
        let target = std::fs::read_link(path)?;
        let target = if target.is_absolute() {
            target
        } else {
            path.parent().unwrap_or(Path::new("/")).join(target)
        };
        let target = std::fs::canonicalize(target)?;
        let framework_root = std::fs::canonicalize(framework_root)?;
        if target.starts_with(&framework_root) {
            return Ok(());
        }
        bail!("[root-update] symlink in update bundle: {}", path.display());
    }
    if metadata.file_type().is_dir() {
        for entry in std::fs::read_dir(path)? {
            let child = entry?.path();
            let child_framework_root = if child
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.ends_with(".framework"))
                && std::fs::symlink_metadata(&child)?.file_type().is_dir()
            {
                Some(child.as_path())
            } else {
                framework_root
            };
            validate_update_tree(&child, child_framework_root)?;
        }
    } else if !metadata.file_type().is_file() {
        bail!(
            "[root-update] unsupported file in update bundle: {}",
            path.display()
        );
    }
    Ok(())
}

fn read_bundle_plist_value(app: &Path, key: &str) -> ResultType<String> {
    let info_plist = app.join("Contents/Info.plist");
    let plist_command = format!("Print :{key}");
    let output = Command::new("/usr/libexec/PlistBuddy")
        .args(["-c", plist_command.as_str()])
        .arg(info_plist)
        .output()?;
    if !output.status.success() {
        bail!(
            "[root-update] failed to read bundle plist value {key}: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    let value = String::from_utf8(output.stdout)
        .map_err(|err| anyhow!("[root-update] bundle plist value {key} is not UTF-8: {err}"))?;
    if value.trim().is_empty() {
        bail!("[root-update] bundle plist value {key} is empty");
    }
    Ok(value.trim().to_owned())
}

fn verify_update_app_identity(installed: &Path, candidate: &Path) -> ResultType<()> {
    let installed_id = read_bundle_plist_value(installed, "CFBundleIdentifier")?;
    let candidate_id = read_bundle_plist_value(candidate, "CFBundleIdentifier")?;
    if installed_id != candidate_id {
        bail!("[root-update] candidate bundle identifier mismatch");
    }
    Ok(())
}

/// Performs a silent update from a DMG file without any osascript dialog.
/// Must be called from a process running as root (e.g. the service binary).
pub fn update_from_dmg_as_root(dmg_path: &str, expected_version: &str) -> ResultType<()> {
    let app_name = crate::get_app_name();
    validate_install_app_name(&app_name)?;
    let app_bundle = format!("/Applications/{}.app", app_name);
    let tmp_dir_output = std::process::Command::new("/usr/bin/mktemp")
        .args(&["-d", "/tmp/.rustdeskupdate-root-XXXXXX"])
        .output()?;
    let tmp_dir = String::from_utf8(tmp_dir_output.stdout)
        .map_err(|e| anyhow!("[root-update] mktemp output error: {}", e))?
        .trim()
        .to_string();
    if tmp_dir.is_empty() {
        bail!("[root-update] Failed to create temp directory");
    }
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&tmp_dir, std::fs::Permissions::from_mode(0o700))?;
    }
    let agent_plist = format!("/Library/LaunchAgents/com.carriez.{}_server.plist", app_name);
    let daemon_plist = format!("/Library/LaunchDaemons/com.carriez.{}_service.plist", app_name);

    log::info!("[root-update] Starting silent root update from {}", dmg_path);
    // Check sessions before extracting to avoid unnecessary work
    if !crate::updater::has_no_active_conns_ipc() {
        bail!("[root-update] Active session detected, deferring update.");
    }
    // Extract DMG to temp dir
    extract_dmg_into_existing_dir(dmg_path, &tmp_dir)?;
    let src_app = format!("{}/{}.app", tmp_dir, app_name);
    log::info!("[root-update] DMG extracted to {}", tmp_dir);
    validate_update_tree(Path::new(&src_app), None)?;
    verify_update_app_identity(Path::new(&app_bundle), Path::new(&src_app))?;

    // Bind the downloaded asset to the version returned by the update
    // service before changing plists or executing anything from the staged
    // bundle. A release asset with the right filename but the wrong bundle
    // must not be allowed to replace the installed application.
    let info_plist = format!("{}/Contents/Info.plist", src_app);
    let staged_version_result = (|| -> ResultType<String> {
        let output = Command::new("/usr/libexec/PlistBuddy")
            .args(["-c", "Print :CFBundleShortVersionString", &info_plist])
            .output()?;
        if !output.status.success() {
            bail!(
                "[root-update] failed to read staged bundle version: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            );
        }
        let version = String::from_utf8(output.stdout)
            .map_err(|err| anyhow!("[root-update] staged bundle version is not UTF-8: {}", err))?;
        if version.trim().is_empty() {
            bail!("[root-update] staged bundle version is empty");
        }
        Ok(version.trim().to_owned())
    })();
    let staged_version = match staged_version_result {
        Ok(version) => version,
        Err(err) => {
            if let Err(cleanup_err) = std::fs::remove_dir_all(&tmp_dir) {
                log::warn!(
                    "[root-update] Failed to remove temp dir {}: {}",
                    tmp_dir,
                    cleanup_err
                );
            }
            return Err(err);
        }
    };
    if staged_version != expected_version {
        if let Err(err) = std::fs::remove_dir_all(&tmp_dir) {
            log::warn!(
                "[root-update] Failed to remove temp dir {}: {}",
                tmp_dir,
                err
            );
        }
        bail!(
            "[root-update] staged bundle version mismatch: expected {:?}, found {:?}",
            expected_version,
            staged_version
        );
    }

    // A leftover backup makes `mv app app.bak` nest the live bundle inside
    // the old directory instead of creating a transaction backup. Never
    // overwrite or guess at recovery state left by an earlier interrupted
    // update; require an administrator to inspect it first.
    let app_backup = format!("{}.bak", app_bundle);
    let failed_bundle = format!("{}.failed-update", app_bundle);
    for recovery_path in [&app_backup, &failed_bundle] {
        match std::fs::symlink_metadata(recovery_path) {
            Ok(_) => {
                let _ = std::fs::remove_dir_all(&tmp_dir);
                bail!(
                    "[root-update] stale application recovery path requires inspection: {}",
                    recovery_path
                );
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(err) => {
                let _ = std::fs::remove_dir_all(&tmp_dir);
                return Err(err.into());
            }
        }
    }

    // Backup current plists before overwriting — needed for restore on reload failure
    let daemon_plist_bak = format!("{}/daemon_plist.bak", tmp_dir);
    let agent_plist_bak = format!("{}/agent_plist.bak", tmp_dir);
    let tray_plist = "/Library/LaunchAgents/work.kapi.kapidesk.tray.plist";
    let tray_plist_bak = format!("{}/tray_plist.bak", tmp_dir);
    let tray_label = "work.kapi.kapidesk.tray";
    // Backups are part of the update transaction. Do not allow the new
    // service binary to overwrite either live plist unless both installed
    // definitions have been captured successfully.
    backup_update_plist(&daemon_plist, &daemon_plist_bak)?;
    backup_update_plist(&agent_plist, &agent_plist_bak)?;
    let tray_plist_existed = std::path::Path::new(tray_plist).exists();
    if tray_plist_existed {
        backup_update_plist(tray_plist, &tray_plist_bak)?;
    }

    // Ensure the staged release contains the daemon/service executable before we
    // proceed. Plist generation itself is done after the bundle is moved into place.
    let new_daemon = format!("{}/Contents/MacOS/kapidesk-daemon", src_app);
    let new_service = format!("{}/Contents/MacOS/service", src_app);
    if !std::path::Path::new(&new_daemon).is_file() && !std::path::Path::new(&new_service).is_file()
    {
        bail!(
            "[root-update] staged daemon/service binary is missing: {} / {}",
            new_daemon,
            new_service
        );
    }
    // The new binary writes its own plist definitions after the bundle is
    // moved into its final root-owned location.  This avoids executing code
    // directly from /tmp while ensuring the plist matches the new release.

    // Final session check after extraction — minimize race window
    if !crate::updater::has_no_active_conns_ipc() {
        let _ = std::fs::remove_dir_all(&tmp_dir);
        bail!("[root-update] Active session detected after extraction, deferring update.");
    }

    // Let the detached-script launch settle before taking the affected-user
    // snapshot. The final IPC check then happens after the delay and as close
    // as possible to stopping those exact launchd domains.
    std::thread::sleep(std::time::Duration::from_secs(3));
    if !crate::updater::has_no_active_conns_ipc() {
        bail!("[root-update] active session started before update launch");
    }
    let logged_in_uids = get_logged_in_uids();
    // UIDs are parsed as integers before embedding in the root-run shell
    // script, so they cannot alter its command structure.
    let uid_list = logged_in_uids
        .iter()
        .map(u32::to_string)
        .collect::<Vec<_>>()
        .join(" ");

    // Write a shell script that runs detached after this function returns.
    // We cannot directly replace /Applications/RustDesk.app while it is running,
    // so we spawn a script that waits, kills processes, copies, and restarts.
    let daemon_label = format!("com.carriez.{}_service", app_name);
    let agent_label = format!("com.carriez.{}_server", app_name);
    let script_path = format!("{}/rustdesk_update.sh", tmp_dir);
    let script = format!(
        r#"#!/bin/sh
rollback_done=0
bundle_swapped=0
bootstrap_agent() {{
    agent_uid="$1"
    if [ "$agent_uid" != "0" ]; then
        launchctl bootstrap gui/"$agent_uid" "{agent_plist}" 2>/dev/null || \
            launchctl bootstrap user/"$agent_uid" "{agent_plist}" 2>/dev/null || \
            launchctl load -w "{agent_plist}" 2>/dev/null || return 1
        if [ -f "{tray_plist}" ]; then
            launchctl bootstrap gui/"$agent_uid" "{tray_plist}" 2>/dev/null || \
                launchctl load -w "{tray_plist}" 2>/dev/null || true
        fi
    else
        # At the login window there is no gui/0 domain.  launchctl load uses
        # the plist's LoginWindow/Aqua session policy instead.
        launchctl load -w -S LoginWindow "{agent_plist}" 2>/dev/null || \
            launchctl load -w "{agent_plist}" 2>/dev/null
    fi
}}
bootstrap_agents() {{
    for agent_uid in {uid_list}; do
        bootstrap_agent "$agent_uid" || return 1
    done
}}
loginwindow_asid() {{
    root_user_info=$(launchctl print user/0 2>/dev/null || true)
    root_login_asid=$(printf '%s\n' "$root_user_info" | \
        awk '/^[[:space:]]*asid = [0-9]+[[:space:]]*$/ {{print $3; exit}}')
    case "$root_login_asid" in
        ''|*[!0-9]*) return 1 ;;
    esac
    printf '%s\n' "$root_login_asid"
}}
bootout_agents() {{
    # Legacy launchctl commands can report success despite operational
    # failure. Treat these as requests; stop_agents verifies the result.
    stopping_loginwindow_asid=""
    for agent_uid in {uid_list}; do
        if [ "$agent_uid" != "0" ]; then
            launchctl bootout gui/"$agent_uid"/{tray_label} 2>/dev/null || true
            launchctl bootout gui/"$agent_uid"/{agent_label} 2>/dev/null || true
            launchctl bootout user/"$agent_uid"/{agent_label} 2>/dev/null || true
        else
            # LoginWindow jobs run in a login/<asid> domain even though
            # legacy root `launchctl load` is issued from the system context.
            # Remove every applicable registration before killing the process
            # so KeepAlive cannot immediately respawn it.
            launchctl unload -w -S LoginWindow "{agent_plist}" 2>/dev/null || true
            stopping_loginwindow_asid=$(loginwindow_asid || true)
            if [ -n "$stopping_loginwindow_asid" ]; then
                launchctl bootout login/"$stopping_loginwindow_asid"/{agent_label} 2>/dev/null || true
            fi
            launchctl bootout user/0/{agent_label} 2>/dev/null || true
            launchctl bootout system/{agent_label} 2>/dev/null || true
            launchctl unload -w "{agent_plist}" 2>/dev/null || true
        fi
    done
}}
agent_process_matches() {{
    agent_uid="$1"
    agent_pid="$2"
    process_uid=$(ps -p "$agent_pid" -o uid= 2>/dev/null | tr -d '[:space:]')
    process_args=$(ps -p "$agent_pid" -o args= 2>/dev/null || true)
    [ "$process_uid" = "$agent_uid" ] || return 1
    case "$process_args" in
        "/Applications/{app_name}.app/Contents/MacOS/kapidesk-server"|\
        "/Applications/{app_name}.app/Contents/MacOS/kapidesk-server "*|\
        "/Applications/{app_name}.app/Contents/MacOS/kapidesk-agent"|\
        "/Applications/{app_name}.app/Contents/MacOS/kapidesk-agent "*) return 0 ;;
    esac
    printf '%s\n' "$process_args" | grep -F "/Applications/{app_name}.app/Contents/MacOS/{app_name}" >/dev/null && \
        printf '%s\n' "$process_args" | grep -E '(^|[[:space:]])--server([[:space:]]|$)' >/dev/null
}}
find_agent_pid() {{
    agent_uid="$1"
    for proc_name in kapidesk-server kapidesk-agent {app_name}; do
        for candidate_pid in $(pgrep -u "$agent_uid" -x "$proc_name" 2>/dev/null || true); do
            if agent_process_matches "$agent_uid" "$candidate_pid"; then
                printf '%s\n' "$candidate_pid"
                return 0
            fi
        done
    done
    return 1
}}
launchd_agent_pid() {{
    agent_uid="$1"
    agent_info=$(launchctl print gui/"$agent_uid"/{agent_label} 2>/dev/null || \
        launchctl print user/"$agent_uid"/{agent_label} 2>/dev/null || true)
    agent_job_pid=$(printf '%s\n' "$agent_info" | awk '/^[[:space:]]*pid = / {{print $3; exit}}')
    if [ -n "$agent_job_pid" ] && \
       printf '%s\n' "$agent_info" | grep -E '^[[:space:]]*state = running[[:space:]]*$' >/dev/null; then
        printf '%s\n' "$agent_job_pid"
        return 0
    fi
    return 1
}}
agent_pid_for_uid() {{
    agent_uid="$1"
    if [ "$agent_uid" = "0" ]; then
        # LoginWindow agents have no ordinary gui/0 bootstrap domain. Locate
        # the root-owned agent process and validate it below instead.
        find_agent_pid "$agent_uid"
    else
        launchd_agent_pid "$agent_uid"
    fi
}}
capture_stopping_agent_pids() {{
    stopping_agent_pids=""
    for agent_uid in {uid_list}; do
        for proc_name in kapidesk-server kapidesk-agent {app_name}; do
            for candidate_pid in $(pgrep -u "$agent_uid" -x "$proc_name" 2>/dev/null || true); do
                if agent_process_matches "$agent_uid" "$candidate_pid"; then
                    stopping_agent_pids="$stopping_agent_pids $candidate_pid"
                fi
            done
        done
    done
}}
terminate_agent_processes() {{
    for agent_uid in {uid_list}; do
        for proc_name in kapidesk-server kapidesk-agent kapidesk-tray {app_name}; do
            for candidate_pid in $(pgrep -u "$agent_uid" -x "$proc_name" 2>/dev/null || true); do
                if [ "$proc_name" = "kapidesk-tray" ] || agent_process_matches "$agent_uid" "$candidate_pid"; then
                    kill -KILL "$candidate_pid" 2>/dev/null || true
                fi
            done
        done
    done
}}
terminate_user_bundle_processes() {{
    for agent_uid in {uid_list}; do
        for proc_name in {app_name} kapidesk-server kapidesk-agent kapidesk-daemon kapidesk-tray service; do
            for candidate_pid in $(pgrep -u "$agent_uid" -x "$proc_name" 2>/dev/null || true); do
                process_args=$(ps -p "$candidate_pid" -o args= 2>/dev/null || true)
                if printf '%s\n' "$process_args" | grep -F "/Applications/{app_name}.app/" >/dev/null; then
                    kill -KILL "$candidate_pid" 2>/dev/null || true
                fi
            done
        done
    done
}}
user_bundle_processes_absent() {{
    for agent_uid in {uid_list}; do
        for proc_name in {app_name} kapidesk-server kapidesk-agent kapidesk-daemon kapidesk-tray service; do
            for candidate_pid in $(pgrep -u "$agent_uid" -x "$proc_name" 2>/dev/null || true); do
                process_args=$(ps -p "$candidate_pid" -o args= 2>/dev/null || true)
                if printf '%s\n' "$process_args" | grep -F "/Applications/{app_name}.app/" >/dev/null; then
                    return 1
                fi
            done
        done
    done
    return 0
}}
stop_user_bundle_processes() {{
    terminate_user_bundle_processes
    for _ in $(/usr/bin/seq 1 30); do
        if user_bundle_processes_absent; then
            sleep 2
            user_bundle_processes_absent && return 0
        fi
        terminate_user_bundle_processes
        sleep 1
    done
    return 1
}}
agent_jobs_absent() {{
    for agent_uid in {uid_list}; do
        if [ "$agent_uid" != "0" ]; then
            if launchctl print gui/"$agent_uid"/{agent_label} >/dev/null 2>&1 || \
               launchctl print user/"$agent_uid"/{agent_label} >/dev/null 2>&1; then
                return 1
            fi
        else
            if launchctl print system/{agent_label} >/dev/null 2>&1 || \
               launchctl print user/0/{agent_label} >/dev/null 2>&1; then
                return 1
            fi
            if [ -n "$stopping_loginwindow_asid" ] && \
               launchctl print login/"$stopping_loginwindow_asid"/{agent_label} >/dev/null 2>&1; then
                return 1
            fi
        fi
        find_agent_pid "$agent_uid" >/dev/null 2>&1 && return 1
    done
    return 0
}}
captured_agent_pids_gone() {{
    for stopped_pid in $stopping_agent_pids; do
        kill -0 "$stopped_pid" 2>/dev/null && return 1
    done
    return 0
}}
agents_stopped() {{
    captured_agent_pids_gone && agent_jobs_absent
}}
stop_agents() {{
    bootout_agents
    terminate_agent_processes
    for _ in $(/usr/bin/seq 1 30); do
        if agents_stopped; then
            sleep 2
            agents_stopped && return 0
        fi
        terminate_agent_processes
        sleep 1
    done
    return 1
}}
capture_agent_snapshot() {{
    agent_pids=""
    for agent_uid in {uid_list}; do
        agent_pid=$(agent_pid_for_uid "$agent_uid" || true)
        [ -n "$agent_pid" ] || return 1
        kill -0 "$agent_pid" 2>/dev/null || return 1
        agent_process_matches "$agent_uid" "$agent_pid" || return 1
        agent_pids="$agent_pids $agent_uid:$agent_pid"
    done
    return 0
}}
agent_snapshot_stable() {{
    for agent_entry in $agent_pids; do
        agent_uid=$(printf '%s\n' "$agent_entry" | cut -d: -f1)
        expected_pid=$(printf '%s\n' "$agent_entry" | cut -d: -f2)
        current_pid=$(agent_pid_for_uid "$agent_uid" || true)
        [ -n "$current_pid" ] && [ "$current_pid" = "$expected_pid" ] || return 1
        kill -0 "$current_pid" 2>/dev/null || return 1
        agent_process_matches "$agent_uid" "$current_pid" || return 1
    done
    return 0
}}
agent_ready() {{
    for _ in $(/usr/bin/seq 1 30); do
        if capture_agent_snapshot; then
            sleep 2
            agent_snapshot_stable && return 0
        fi
        sleep 1
    done
    return 1
}}
daemon_snapshot_stable() {{
    stable_daemon_info=$(launchctl print system/{daemon_label} 2>/dev/null || true)
    stable_daemon_pid=$(printf '%s\n' "$stable_daemon_info" | awk '/^[[:space:]]*pid = / {{print $3; exit}}')
    [ -n "$daemon_pid" ] && \
        [ "$stable_daemon_pid" = "$daemon_pid" ] && \
        printf '%s\n' "$stable_daemon_info" | grep -E '^[[:space:]]*state = running[[:space:]]*$' >/dev/null && \
        kill -0 "$daemon_pid" 2>/dev/null
}}
daemon_ready() {{
    daemon_pid=""
    for _ in $(/usr/bin/seq 1 30); do
        daemon_info=$(launchctl print system/{daemon_label} 2>/dev/null || true)
        daemon_pid=$(printf '%s\n' "$daemon_info" | awk '/^[[:space:]]*pid = / {{print $3; exit}}')
        if [ -n "$daemon_pid" ] && \
           printf '%s\n' "$daemon_info" | grep -E '^[[:space:]]*state = running[[:space:]]*$' >/dev/null && \
           kill -0 "$daemon_pid" 2>/dev/null; then
            sleep 2
            daemon_snapshot_stable && return 0
        fi
        sleep 1
    done
    return 1
}}
capture_stopping_daemon_pid() {{
    stopping_daemon_info=$(launchctl print system/{daemon_label} 2>/dev/null || true)
    stopping_daemon_pid=$(printf '%s\n' "$stopping_daemon_info" | awk '/^[[:space:]]*pid = / {{print $3; exit}}')
}}
daemon_stopped() {{
    if [ -n "$stopping_daemon_pid" ] && kill -0 "$stopping_daemon_pid" 2>/dev/null; then
        return 1
    fi
    ! launchctl print system/{daemon_label} >/dev/null 2>&1
}}
stop_daemon() {{
    capture_stopping_daemon_pid
    # Command status is advisory. daemon_stopped verifies that both the
    # captured process generation and launchd registration are gone.
    launchctl bootout system/{daemon_label} 2>/dev/null || \
        launchctl unload -w "{daemon_plist}" 2>/dev/null || true
    for _ in $(/usr/bin/seq 1 30); do
        if daemon_stopped; then
            sleep 2
            daemon_stopped && return 0
        fi
        sleep 1
    done
    return 1
}}
write_new_plists() {{
    plist_helper="/Applications/{app_name}.app/Contents/MacOS/kapidesk-daemon"
    [ -x "$plist_helper" ] || plist_helper="/Applications/{app_name}.app/Contents/MacOS/service"
    "$plist_helper" --write-plists \
        >"{tmp_dir}/write-plists.log" 2>&1 &
    write_pid=$!
    for _ in $(/usr/bin/seq 1 60); do
        if ! kill -0 "$write_pid" 2>/dev/null; then
            wait "$write_pid"
            return $?
        fi
        sleep 1
    done
    kill -TERM "$write_pid" 2>/dev/null || true
    sleep 1
    kill -KILL "$write_pid" 2>/dev/null || true
    wait "$write_pid" 2>/dev/null || true
    return 124
}}
restore_old_bundle() {{
    [ "$bundle_swapped" -eq 1 ] || return 0
    if [ ! -d "{app_bundle}.bak" ] || [ -L "{app_bundle}.bak" ]; then
        echo "[root-update] CRITICAL: valid application backup is unavailable" >> {tmp_dir}/rustdesk_root_update.log
        return 1
    fi
    if [ -e "{app_bundle}" ] || [ -L "{app_bundle}" ]; then
        if [ -e "{app_bundle}.failed-update" ] || [ -L "{app_bundle}.failed-update" ] || \
           ! mv "{app_bundle}" "{app_bundle}.failed-update"; then
            echo "[root-update] CRITICAL: could not vacate failed bundle safely" >> {tmp_dir}/rustdesk_root_update.log
            return 1
        fi
    fi
    if ! mv "{app_bundle}.bak" "{app_bundle}"; then
        echo "[root-update] CRITICAL: failed to restore application bundle" >> {tmp_dir}/rustdesk_root_update.log
        if [ ! -e "{app_bundle}" ] && [ ! -L "{app_bundle}" ]; then
            mv "{app_bundle}.failed-update" "{app_bundle}" 2>/dev/null || true
        fi
        return 1
    fi
    rm -rf "{app_bundle}.failed-update" 2>/dev/null || true
    bundle_swapped=0
    return 0
}}
rollback_transaction() {{
    # Rollback restores and verifies unattended service state. It does not
    # guarantee relaunching GUI windows that were stopped by the transaction.
    [ "$rollback_done" -eq 0 ] || return 0
    rollback_done=1
    restore_failed=0
    stop_daemon || restore_failed=1
    capture_stopping_agent_pids
    stop_agents || restore_failed=1
    restore_old_bundle || restore_failed=1
    cp "{daemon_plist_bak}" "{daemon_plist}" || restore_failed=1
    cp "{agent_plist_bak}" "{agent_plist}" || restore_failed=1
    if [ "{tray_plist_existed}" = "1" ]; then
        cp "{tray_plist_bak}" "{tray_plist}" || restore_failed=1
    else
        rm -f "{tray_plist}" || restore_failed=1
    fi
    touch /var/root/.rustdeskupdate_failed || restore_failed=1
    if ! launchctl load -w "{daemon_plist}" 2>/dev/null && \
       ! launchctl bootstrap system "{daemon_plist}" 2>/dev/null; then
        restore_failed=1
    fi
    daemon_ready || restore_failed=1
    bootstrap_agents || restore_failed=1
    agent_ready || restore_failed=1
    if [ "$restore_failed" -eq 0 ] && \
       {{ ! daemon_snapshot_stable || ! agent_snapshot_stable; }}; then
        restore_failed=1
    fi
    if [ "$restore_failed" -ne 0 ]; then
        echo "[root-update] CRITICAL: rollback restoration failed" >> {tmp_dir}/rustdesk_root_update.log
    else
        echo "[root-update] Rollback daemon and agents verified healthy" >> {tmp_dir}/rustdesk_root_update.log
    fi
}}
trap rollback_transaction EXIT
gui_uids=""
for agent_uid in {uid_list}; do
    for pid in $(pgrep -u "$agent_uid" -x {app_name} || true); do
        process_args=$(ps -p "$pid" -o args= 2>/dev/null || true)
        if printf '%s\n' "$process_args" | grep -F "/Applications/{app_name}.app/" >/dev/null && \
           ! printf '%s\n' "$process_args" | grep -E "(^|[[:space:]])(--server|--service|--update|--media-worker|--cm|--tray)([[:space:]]|$)" >/dev/null; then
            gui_uids="$gui_uids $agent_uid"
            break
        fi
    done
done
if ! capture_agent_snapshot; then
    echo "[root-update] old LaunchAgent readiness check failed before shutdown" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
capture_stopping_agent_pids
if ! stop_daemon; then
    echo "[root-update] daemon did not stop before bundle swap" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
if ! stop_agents; then
    echo "[root-update] old LaunchAgent did not stop before bundle swap" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
# Agents have already been verified absent. Stop and verify any remaining GUI
# processes as well so no process keeps the old bundle mapped across the swap.
if ! stop_user_bundle_processes; then
    echo "[root-update] RustDesk GUI process did not stop before bundle swap" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
staged_bundle="{tmp_dir}/staged.app"
if [ -e "$staged_bundle" ] || [ -L "$staged_bundle" ]; then
    echo "[root-update] staged bundle path already exists, aborting" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
if ! ditto {src_app} "$staged_bundle" 2>/dev/null; then
    echo "[root-update] ditto failed, aborting update" >> {tmp_dir}/rustdesk_root_update.log
    rm -rf "$staged_bundle"
    exit 1
fi
# Validate staged bundle before atomic swap
if [ ! -d "$staged_bundle/Contents/MacOS" ] || \
   [ ! -f "$staged_bundle/Contents/MacOS/{app_name}" ] || \
   [ ! -f "$staged_bundle/Contents/MacOS/service" ] || \
   [ ! -f "$staged_bundle/Contents/Info.plist" ]; then
    echo "[root-update] staged bundle validation failed, aborting" >> {tmp_dir}/rustdesk_root_update.log
    rm -rf "$staged_bundle"
    exit 1
fi
if ! mv {app_bundle} {app_bundle}.bak; then
    echo "[root-update] backup mv failed, aborting" >> {tmp_dir}/rustdesk_root_update.log
    rm -rf "$staged_bundle"
    exit 1
fi
bundle_swapped=1
if ! mv "$staged_bundle" {app_bundle}; then
    echo "[root-update] replacement mv failed, restoring backup" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
# Install the entire bundle as root-owned.  The LaunchDaemon executes code
# from this bundle, so no nested framework, helper, or resource may remain
# user-writable.
if ! chown -R root:wheel {app_bundle} || ! chmod -R go-w {app_bundle}; then
    echo "[root-update] chown failed, restoring backup" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
xattr -r -d com.apple.quarantine {app_bundle} || true
# Keep root-executed files AND entire ancestor chain root-owned — prevent privilege escalation
if ! chown root:wheel {app_bundle} || \
   ! chmod 755 {app_bundle} || \
   ! chown root:wheel {app_bundle}/Contents || \
   ! chmod 755 {app_bundle}/Contents || \
   ! chown root:wheel {app_bundle}/Contents/MacOS || \
   ! chmod 755 {app_bundle}/Contents/MacOS || \
   ! chown root:wheel {app_bundle}/Contents/MacOS/{app_name} || \
   ! chmod 755 {app_bundle}/Contents/MacOS/{app_name}; then
    echo "[root-update] hardening failed, restoring backup" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
for helper_bin in service kapidesk-daemon kapidesk-server kapidesk-agent kapidesk-tray; do
    if [ -e "{app_bundle}/Contents/MacOS/$helper_bin" ]; then
        if ! chown root:wheel "{app_bundle}/Contents/MacOS/$helper_bin" || \
           ! chmod 755 "{app_bundle}/Contents/MacOS/$helper_bin"; then
            echo "[root-update] hardening failed for $helper_bin, restoring backup" >> {tmp_dir}/rustdesk_root_update.log
            exit 1
        fi
    fi
done
# Generate launchd definitions from the new, final-location binary.  The
# subprocess is bounded and its output is retained for diagnosis; failure
# causes the existing bundle/plists to be restored by the EXIT trap.
if ! write_new_plists; then
    echo "[root-update] CRITICAL: new binary failed to write plists" >> {tmp_dir}/rustdesk_root_update.log
    cat "{tmp_dir}/write-plists.log" >> {tmp_dir}/rustdesk_root_update.log 2>/dev/null || true
    exit 1
fi
echo "[root-update] Plist definitions written by new binary" >> {tmp_dir}/rustdesk_root_update.log
# Check daemon registration and readiness BEFORE removing backup.  launchctl
# load/bootstrap only registers the job; the service can still exit immediately.
if ! launchctl load -w {daemon_plist} 2>/dev/null && \
   ! launchctl bootstrap system {daemon_plist} 2>/dev/null; then
    echo "[root-update] CRITICAL: daemon reload failed, restoring backup" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
if ! daemon_ready; then
    echo "[root-update] CRITICAL: daemon failed readiness check, restoring" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
# Bootstrap agent BEFORE removing backup — needed for rollback on failure.
# This also uses launchctl load for the login-window/no-console-user case.
if ! bootstrap_agents || ! agent_ready; then
    echo "[root-update] CRITICAL: agent bootstrap failed, rolling back" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
# Recheck daemon liveness after the agent is restored and immediately before
# deleting the only rollback bundle.
if ! daemon_snapshot_stable || ! agent_snapshot_stable; then
    echo "[root-update] CRITICAL: daemon or agent stopped before commit, restoring" >> {tmp_dir}/rustdesk_root_update.log
    exit 1
fi
# Only remove backup after BOTH daemon AND agent confirmed running
rollback_done=1
bundle_swapped=0
if ! rm -rf "{app_bundle}.bak"; then
    echo "[root-update] WARNING: committed update but could not remove backup" >> {tmp_dir}/rustdesk_root_update.log
fi
for gui_uid in $gui_uids; do
    launchctl asuser "$gui_uid" open -a "{app_bundle}" || true
done
echo "[root-update] Done!" >> {tmp_dir}/rustdesk_root_update.log
rm -rf {tmp_dir}
"#,
        app_name = app_name,
        app_bundle = app_bundle,
        src_app = src_app,
        uid_list = uid_list,
        daemon_plist = daemon_plist,
        agent_plist = agent_plist,
        tmp_dir = tmp_dir,
        daemon_label = daemon_label,
        agent_label = agent_label,
        daemon_plist_bak = daemon_plist_bak,
        agent_plist_bak = agent_plist_bak,
        tray_plist = tray_plist,
        tray_plist_bak = tray_plist_bak,
        tray_label = tray_label,
        tray_plist_existed = if tray_plist_existed { "1" } else { "0" },
    );

    {
        use std::io::Write;
        if let Err(err) = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&script_path)
            .and_then(|mut f| f.write_all(script.as_bytes()))
        {
            return Err(err.into());
        }
    }
    match Command::new("/bin/chmod")
        .args(&["+x", &script_path])
        .status()
    {
        Ok(status) if status.success() => {}
        Ok(status) => {
            bail!(
                "[root-update] failed to make update script executable: {}",
                status
            );
        }
        Err(err) => {
            return Err(err.into());
        }
    }
    // Reject session changes observed before launch, but this snapshot is
    // best-effort: it is not atomic with shutdown in the detached script.
    if get_logged_in_uids() != logged_in_uids {
        bail!("[root-update] GUI session set changed before update launch");
    }
    if !crate::updater::has_no_active_conns_ipc() {
        bail!("[root-update] active session started before update launch");
    }
    if let Err(err) = Command::new("/bin/bash")
        .arg(&script_path)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .process_group(0)
        .spawn()
    {
        return Err(err.into());
    }

    log::info!("[root-update] Update script launched.");
    Ok(())
}

fn extract_dmg_into_existing_dir(dmg_path: &str, target_dir: &str) -> ResultType<()> {
    let target_path = Path::new(target_dir);
    if !target_path.exists() {
        bail!(
            "[root-update] Temp directory does not exist: {:?}",
            target_path
        );
    }
    extract_dmg_inner(dmg_path, target_dir)
}

fn verified_dmg_update_source(verified_dmg: &VerifiedDmg) -> ResultType<UpdateSource> {
    verify_stored_dmg(verified_dmg)?;
    Ok(UpdateSource::VerifiedDmg {
        path: verified_dmg_path(verified_dmg)?.to_owned(),
        expected_sha256: verified_dmg.expected_sha256.clone(),
    })
}

pub fn get_double_click_time() -> u32 {
    // to-do: https://github.com/servo/core-foundation-rs/blob/786895643140fa0ee4f913d7b4aeb0c4626b2085/cocoa/src/appkit.rs#L2823
    500 as _
}

pub fn hide_dock() {
    unsafe {
        NSApp().setActivationPolicy_(NSApplicationActivationPolicyAccessory);
    }
}

#[inline]
#[allow(dead_code)]
fn get_server_start_time_of(p: &Process, path: &Path) -> Option<i64> {
    let cmd = p.cmd();
    if cmd.len() <= 1 {
        return None;
    }
    if &cmd[1] != "--server" {
        return None;
    }
    let Ok(cur) = std::fs::canonicalize(p.exe()) else {
        return None;
    };
    if &cur != path {
        return None;
    }
    Some(p.start_time() as _)
}

#[inline]
#[allow(dead_code)]
fn get_server_start_time(sys: &mut System, path: &Path) -> Option<(i64, Pid)> {
    sys.refresh_processes_specifics(ProcessRefreshKind::new());
    for (_, p) in sys.processes() {
        if let Some(t) = get_server_start_time_of(p, path) {
            return Some((t, p.pid() as _));
        }
    }
    None
}

pub fn is_macos_background_helper_arg(arg: &str) -> bool {
    matches!(
        arg,
        "--server"
            | "--media-worker"
            | "--cm"
            | "--tray"
            | "--service"
            | "--whiteboard"
            | "--install"
            | "--uninstall"
            | "--silent-install"
            | "--install-service"
            | "--uninstall-service"
            | "--update"
            | "--remove"
            | "--import-config"
            | "--version"
            | "--build-date"
            | "--check-hwcodec-config"
            | "--password"
            | "--set-unlock-pin"
            | "--get-id"
            | "--set-id"
            | "--config"
            | "--option"
            | "--assign"
            | "--deploy"
    )
}

pub fn activate_process_by_pid(pid: i32) {
    if pid > 0 {
        unsafe {
            MacActivateProcessByPid(pid);
        }
    }
}

pub fn find_running_gui_pid() -> Option<i32> {
    let cur_exe = std::env::current_exe()
        .ok()
        .and_then(|p| std::fs::canonicalize(p).ok())?;
    let cur_pid = std::process::id();
    let mut sys = System::new();
    sys.refresh_processes_specifics(ProcessRefreshKind::new());
    let my_uid = sys
        .process((cur_pid as usize).into())
        .and_then(|p| p.user_id())?;
    let mut best: Option<(u64, i32)> = None;
    for (pid, proc_) in sys.processes() {
        let raw_pid = pid.as_u32();
        if raw_pid == cur_pid || raw_pid > i32::MAX as u32 {
            continue;
        }
        // Only match same-UID processes with readable cmd/start_time so foreign-UID
        // or root processes (which sysinfo exposes with empty cmd and start_time == 0)
        // can never shadow the current user's GUI window.
        if proc_.user_id() != Some(my_uid) {
            continue;
        }
        if proc_.cmd().is_empty() || proc_.start_time() == 0 {
            continue;
        }
        let Ok(exe) = std::fs::canonicalize(proc_.exe()) else {
            continue;
        };
        if exe != cur_exe {
            continue;
        }
        if proc_
            .cmd()
            .iter()
            .skip(1)
            .any(|arg| is_macos_background_helper_arg(arg))
        {
            continue;
        }
        let candidate = (proc_.start_time(), raw_pid as i32);
        if best.map_or(true, |prev| candidate < prev) {
            best = Some(candidate);
        }
    }
    best.map(|(_, pid)| pid)
}

pub fn activate_running_gui_process() -> bool {
    if let Some(pid) = find_running_gui_pid() {
        activate_process_by_pid(pid);
        true
    } else {
        false
    }
}

pub fn handle_application_should_open_untitled_file() {
    hbb_common::log::debug!("icon clicked on finder");
    let x = std::env::args().nth(1).unwrap_or_default();
    if x == "--server" || x == "--cm" || x == "--tray" || x == "--media-worker" {
        // Yield activation on the helper's main thread while LaunchServices focus
        // belongs to us, then ask the GUI process via ipc_url (or spawn it).
        activate_running_gui_process();
        std::thread::spawn(move || crate::handle_url_scheme("".to_lowercase()));
    } else if !is_macos_background_helper_arg(&x) {
        activate_process_by_pid(std::process::id() as i32);
    }
}

/// Get all resolutions of the display. The resolutions are:
/// 1. Sorted by width and height in descending order, with duplicates removed.
/// 2. Filtered out if the width is less than 800 (800x600) if there are too many (e.g., >15).
/// 3. Contain HiDPI resolutions and the real resolutions.
///
/// We don't need to distinguish between HiDPI and real resolutions.
/// When the controlling side changes the resolution, it will call `change_resolution_directly()`.
/// `change_resolution_directly()` will try to use the HiDPI resolution first.
/// This is how teamviewer does it for now.
///
/// If we need to distinguish HiDPI and real resolutions, we can add a flag to the `Resolution` struct.
pub fn resolutions(name: &str) -> Vec<Resolution> {
    let mut v = vec![];
    if let Ok(display) = name.parse::<u32>() {
        let mut num = 0;
        unsafe {
            if YES == MacGetModeNum(display, &mut num) {
                let (mut widths, mut heights, mut _hidpis) =
                    (vec![0; num as _], vec![0; num as _], vec![NO; num as _]);
                let mut real_num = 0;
                if YES
                    == MacGetModes(
                        display,
                        widths.as_mut_ptr(),
                        heights.as_mut_ptr(),
                        _hidpis.as_mut_ptr(),
                        num,
                        &mut real_num,
                    )
                {
                    if real_num <= num {
                        v = (0..real_num)
                            .map(|i| Resolution {
                                width: widths[i as usize] as _,
                                height: heights[i as usize] as _,
                                ..Default::default()
                            })
                            .collect::<Vec<_>>();
                        // Sort by (w, h), desc
                        v.sort_by(|a, b| {
                            if a.width == b.width {
                                b.height.cmp(&a.height)
                            } else {
                                b.width.cmp(&a.width)
                            }
                        });
                        // Remove duplicates
                        v.dedup_by(|a, b| a.width == b.width && a.height == b.height);
                        // Filter out the ones that are less than width 800 (800x600) if there are too many.
                        // We can also do this filtering on the client side, but it is better not to change the client side to reduce the impact.
                        if v.len() > 15 {
                            // Most width > 800, so it's ok to remove the small ones.
                            v.retain(|r| r.width >= 800);
                        }
                        if v.len() > 15 {
                            // Ignore if the length is still too long.
                        }
                    }
                }
            }
        }
    }
    v
}

pub fn current_resolution(name: &str) -> ResultType<Resolution> {
    let display = name.parse::<u32>().map_err(|e| anyhow!(e))?;
    unsafe {
        let (mut width, mut height) = (0, 0);
        if NO == MacGetMode(display, &mut width, &mut height) {
            bail!("MacGetMode failed");
        }
        Ok(Resolution {
            width: width as _,
            height: height as _,
            ..Default::default()
        })
    }
}

pub fn is_current_mode_hidpi(name: &str) -> bool {
    let Ok(display) = name.parse::<u32>() else {
        return false;
    };
    unsafe { MacIsCurrentModeHiDPI(display) == YES }
}

pub fn change_resolution_directly(name: &str, width: usize, height: usize) -> ResultType<()> {
    let display = name.parse::<u32>().map_err(|e| anyhow!(e))?;
    unsafe {
        if NO == MacSetMode(display, width as _, height as _, true) {
            bail!("MacSetMode failed");
        }
    }
    Ok(())
}

pub fn restore_resolution_directly(
    name: &str,
    width: usize,
    height: usize,
    prefer_hidpi: bool,
) -> ResultType<()> {
    let display = name.parse::<u32>().map_err(|e| anyhow!(e))?;
    unsafe {
        if NO == MacSetMode(display, width as _, height as _, prefer_hidpi) {
            bail!("MacSetMode restore failed");
        }
    }
    Ok(())
}

pub fn check_super_user_permission() -> ResultType<bool> {
    unsafe { Ok(MacCheckAdminAuthorization() == YES) }
}

pub fn elevate(args: Vec<&str>, prompt: &str) -> ResultType<bool> {
    let cmd = std::env::current_exe()?;
    match cmd.to_str() {
        Some(cmd) => {
            let mut cmd_with_args = cmd.to_string();
            for arg in args {
                cmd_with_args = format!("{} {}", cmd_with_args, arg);
            }
            let script = format!(
                r#"do shell script "{}" with prompt "{}" with administrator privileges"#,
                cmd_with_args, prompt
            );
            match std::process::Command::new("osascript")
                .arg("-e")
                .arg(script)
                .arg(&get_active_username())
                .status()
            {
                Err(e) => {
                    bail!("Failed to run osascript: {}", e);
                }
                Ok(status) => Ok(status.success() && status.code() == Some(0)),
            }
        }
        None => {
            bail!("Failed to get current exe str");
        }
    }
}

pub struct WakeLock(Option<keepawake::AwakeHandle>);

impl WakeLock {
    pub fn new(display: bool, idle: bool, sleep: bool) -> Self {
        WakeLock(
            keepawake::Builder::new()
                .display(display)
                .idle(idle)
                .sleep(sleep)
                .create()
                .ok(),
        )
    }

    pub fn set_display(&mut self, display: bool) -> ResultType<()> {
        self.0
            .as_mut()
            .map(|h| h.set_display(display))
            .ok_or(anyhow!("no AwakeHandle"))?
    }
}

pub(crate) fn get_bundle_id() -> Option<String> {
    unsafe {
        let bundle: id = msg_send![class!(NSBundle), mainBundle];
        if bundle.is_null() {
            return None;
        }

        let bundle_id: id = msg_send![bundle, bundleIdentifier];
        if bundle_id.is_null() {
            return None;
        }

        let c_str: *const std::os::raw::c_char = msg_send![bundle_id, UTF8String];
        if c_str.is_null() {
            return None;
        }

        let bundle_id_str = std::ffi::CStr::from_ptr(c_str)
            .to_string_lossy()
            .to_string();
        Some(bundle_id_str)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kapidesk_headless::plists;

    #[test]
    fn updater_selects_only_installed_bundle_processes_except_itself() {
        use std::{
            io::Write,
            process::{Command, Stdio},
        };

        for script in [
            PRIVILEGED_UPDATE_BODY,
            include_str!("privileges_scripts/update.scpt"),
        ] {
            let line = script
                .lines()
                .find(|s| s.contains("set kill_others to"))
                .unwrap();
            assert!(line.contains("/bin/ps -axo pid=,command="));
            assert!(line.contains(r#"quoted form of (app_bundle & "/Contents/MacOS/")"#));
            assert!(line.contains("quoted form of cur_pid"));
            assert!(!line.contains("pgrep"));
            // Run only the real awk selector against synthetic ps output, never the kill command.
            let selector = line.split('\'').nth(1).unwrap().replace("\\\"", "\"");
            let root = "/Applications/Kapi Desk.app/Contents/MacOS/";
            let mut awk = Command::new("/usr/bin/awk")
                .args([
                    "-v",
                    &format!("root={root}"),
                    "-v",
                    "gui=Kapi Desk",
                    "-v",
                    "skip=22",
                ])
                .arg(selector)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .spawn()
                .unwrap();
            let input = format!(
                "  11 {root}kapidesk-server --server\n12 {root}Kapi Desk\n\
                 13 {root}kapidesk-agent\n14 {root}kapidesk-tray\n\
                 15 {root}kapidesk-daemon\n16 {root}service --arg\n\
                 21 /tmp/Test.app/Contents/MacOS/kapidesk-server --server\n\
                 22 {root}kapidesk-server\n23 {root}kapidesk-server-debug\n\
                 24 /bin/sh {root}kapidesk-server\n25 {root}Other/kapidesk-tray\n"
            );
            awk.stdin
                .take()
                .unwrap()
                .write_all(input.as_bytes())
                .unwrap();
            let output = awk.wait_with_output().unwrap();
            assert!(output.status.success());
            assert_eq!(output.stdout, b"11\n12\n13\n14\n15\n16\n");
        }
    }

    #[test]
    fn installer_and_watchdog_agree_on_native_agent() {
        let bundle = Path::new("/Applications/KapiDesk.app");
        let template = include_str!("privileges_scripts/agent.plist");
        let bundle_id = "work.kapi.kapidesk";
        let installer = render_plist_for_app_bundle(template, "RustDesk", Some(bundle_id), bundle);
        let watchdog = plists::render_agent_plist(bundle, bundle_id);
        for plist in [installer, watchdog] {
            assert!(plists::is_phase2_agent_plist(&plist, bundle));
            assert_eq!(
                extract_plist_executable_from_xml(&plist),
                Some(bundle.join("Contents/MacOS/kapidesk-server"))
            );
            assert!(plist.contains("<string>--server</string>"));
            assert!(plist.contains("<key>LowPriorityBackgroundIO</key>\n        <false/>"));
        }
    }
}

#[cfg(test)]
mod update_tests {
    use super::*;

    #[test]
    fn update_tree_rejects_framework_root_symlink() {
        let test_dir = std::env::temp_dir().join(format!(
            "rustdesk-update-tree-framework-link-test-{}-{}",
            std::process::id(),
            hbb_common::rand::random::<u64>()
        ));
        let app_dir = test_dir.join("RustDesk.app");
        let frameworks_dir = app_dir.join("Contents/Frameworks");
        let external_framework = test_dir.join("External.framework");
        std::fs::create_dir_all(&frameworks_dir).unwrap();
        std::fs::create_dir_all(&external_framework).unwrap();
        std::os::unix::fs::symlink(
            &external_framework,
            frameworks_dir.join("External.framework"),
        )
        .unwrap();

        let result = validate_update_tree(&app_dir, None);

        std::fs::remove_dir_all(test_dir).unwrap();
        assert!(result.is_err());
    }

    #[test]
    fn update_tree_allows_internal_framework_symlink() {
        let test_dir = std::env::temp_dir().join(format!(
            "rustdesk-update-tree-internal-link-test-{}-{}",
            std::process::id(),
            hbb_common::rand::random::<u64>()
        ));
        let framework_dir = test_dir.join("RustDesk.app/Contents/Frameworks/Test.framework");
        let versions_dir = framework_dir.join("Versions");
        std::fs::create_dir_all(versions_dir.join("A")).unwrap();
        std::os::unix::fs::symlink("A", versions_dir.join("Current")).unwrap();

        let result = validate_update_tree(&test_dir.join("RustDesk.app"), None);

        std::fs::remove_dir_all(test_dir).unwrap();
        assert!(result.is_ok());
    }

    #[test]
    fn update_app_identity_requires_matching_bundles() {
        let test_dir = std::env::temp_dir().join(format!(
            "rustdesk-update-identity-test-{}-{}",
            std::process::id(),
            hbb_common::rand::random::<u64>()
        ));
        let installed = test_dir.join("installed.app");
        let candidate = test_dir.join("candidate.app");
        let info = |bundle_id| {
            format!("<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>{bundle_id}</string></dict></plist>")
        };
        for app in [&installed, &candidate] {
            std::fs::create_dir_all(app.join("Contents")).unwrap();
        }
        std::fs::write(
            installed.join("Contents/Info.plist"),
            info("com.carriez.rustdesk"),
        )
        .unwrap();

        for (bundle_id, accepted) in [("com.carriez.rustdesk", true), ("example.other", false)] {
            std::fs::write(candidate.join("Contents/Info.plist"), info(bundle_id)).unwrap();
            assert_eq!(
                verify_update_app_identity(&installed, &candidate).is_ok(),
                accepted
            );
        }

        std::fs::remove_dir_all(test_dir).unwrap();
    }

    #[test]
    fn resolve_installed_app_bundle_accepts_rustdesk_and_kapidesk_and_rejects_untrusted() {
        assert_eq!(
            resolve_installed_app_bundle_from_exe(Path::new(
                "/Applications/RustDesk.app/Contents/MacOS/RustDesk"
            )),
            Some(PathBuf::from("/Applications/RustDesk.app"))
        );
        assert_eq!(
            resolve_installed_app_bundle_from_exe(Path::new(
                "/Applications/RustDesk.app/Contents/MacOS/service"
            )),
            Some(PathBuf::from("/Applications/RustDesk.app"))
        );
        assert_eq!(
            resolve_installed_app_bundle_from_exe(Path::new(
                "/Applications/KapiDesk.app/Contents/MacOS/RustDesk"
            )),
            Some(PathBuf::from("/Applications/KapiDesk.app"))
        );
        assert_eq!(
            resolve_installed_app_bundle_from_exe(Path::new(
                "/Applications/KapiDesk.app/Contents/MacOS/service"
            )),
            Some(PathBuf::from("/Applications/KapiDesk.app"))
        );

        for rejected in [
            "/Users/alice/Applications/KapiDesk.app/Contents/MacOS/RustDesk",
            "/Volumes/KapiDesk/KapiDesk.app/Contents/MacOS/RustDesk",
            "/tmp/RustDesk.app/Contents/MacOS/RustDesk",
            "/Applications2/KapiDesk.app/Contents/MacOS/RustDesk",
            "Applications/KapiDesk.app/Contents/MacOS/RustDesk",
            "/Applications/../tmp/KapiDesk.app/Contents/MacOS/RustDesk",
            "/Applications/KapiDesk.app/Contents/MacOS/../../evil",
            "/Applications/KapiDesk.app/Contents/MacOS/..",
            "/Applications/SubDir/KapiDesk.app/Contents/MacOS/RustDesk",
            "/Applications/KapiDesk.app/Contents/MacOS/sub/RustDesk",
            "/Applications/KapiDesk.app",
            "/Applications/KapiDesk.app/Contents",
            "/Applications/.app/Contents/MacOS/RustDesk",
            "/Applications/-bad.app/Contents/MacOS/RustDesk",
            "/Applications/Kapi&Desk.app/Contents/MacOS/RustDesk",
            "/Applications/KapiDesk.app/Contents/Resources/RustDesk",
        ] {
            assert_eq!(
                resolve_installed_app_bundle_from_exe(Path::new(rejected)),
                None,
                "expected path to be rejected: {rejected}"
            );
        }
    }

    #[test]
    fn render_plists_substitutes_kapidesk_bundle_while_preserving_shared_labels() {
        let daemon_tpl = PRIVILEGES_SCRIPTS_DIR
            .get_file("daemon.plist")
            .unwrap()
            .contents_utf8()
            .unwrap();
        let agent_tpl = PRIVILEGES_SCRIPTS_DIR
            .get_file("agent.plist")
            .unwrap()
            .contents_utf8()
            .unwrap();

        let kapi_bundle = Path::new("/Applications/KapiDesk.app");
        let daemon_kapi = render_plist_for_app_bundle(
            daemon_tpl,
            "RustDesk",
            Some("work.kapi.kapidesk"),
            kapi_bundle,
        );
        let agent_kapi = render_plist_for_app_bundle(
            agent_tpl,
            "RustDesk",
            Some("work.kapi.kapidesk"),
            kapi_bundle,
        );

        assert!(daemon_kapi.contains("<string>com.carriez.RustDesk_service</string>"));
        assert!(daemon_kapi.contains("<string>work.kapi.kapidesk</string>"));
        assert!(
            daemon_kapi.contains("<string>/Applications/KapiDesk.app/Contents/MacOS/kapidesk-daemon</string>")
        );
        assert!(daemon_kapi.contains("<string>/Applications/KapiDesk.app/Contents/MacOS/</string>"));
        assert!(!daemon_kapi.contains("/Applications/RustDesk.app"));
        assert_eq!(
            extract_plist_executable_from_xml(&daemon_kapi),
            Some(PathBuf::from(
                "/Applications/KapiDesk.app/Contents/MacOS/kapidesk-daemon"
            ))
        );

        assert!(agent_kapi.contains("<string>com.carriez.RustDesk_server</string>"));
        assert!(agent_kapi.contains("<string>work.kapi.kapidesk</string>"));
        assert!(
            agent_kapi.contains("<string>/Applications/KapiDesk.app/Contents/MacOS/kapidesk-server</string>")
        );
        assert!(agent_kapi.contains("<string>/Applications/KapiDesk.app/Contents/MacOS/</string>"));
        assert!(!agent_kapi.contains("/Applications/RustDesk.app"));
        assert_eq!(
            extract_plist_executable_from_xml(&agent_kapi),
            Some(PathBuf::from(
                "/Applications/KapiDesk.app/Contents/MacOS/kapidesk-server"
            ))
        );

        // Standard RustDesk bundle stays fully intact.
        let rd_bundle = Path::new("/Applications/RustDesk.app");
        let daemon_rd = render_plist_for_app_bundle(
            daemon_tpl,
            "RustDesk",
            Some("com.carriez.rustdesk"),
            rd_bundle,
        );
        assert!(daemon_rd.contains("<string>com.carriez.RustDesk_service</string>"));
        assert!(daemon_rd.contains("<string>com.carriez.rustdesk</string>"));
        assert_eq!(
            extract_plist_executable_from_xml(&daemon_rd),
            Some(PathBuf::from(
                "/Applications/RustDesk.app/Contents/MacOS/kapidesk-daemon"
            ))
        );
    }

    #[test]
    fn daemon_plist_validation_detects_missing_ghost_or_other_bundle_executables() {
        let test_dir = std::env::temp_dir().join(format!(
            "rustdesk-plist-validation-test-{}-{}",
            std::process::id(),
            hbb_common::rand::random::<u64>()
        ));
        let kapi_bundle = test_dir.join("KapiDesk.app");
        let rustdesk_bundle = test_dir.join("RustDesk.app");
        let kapi_macos = kapi_bundle.join("Contents/MacOS");
        let rustdesk_macos = rustdesk_bundle.join("Contents/MacOS");
        std::fs::create_dir_all(&kapi_macos).unwrap();
        std::fs::create_dir_all(&rustdesk_macos).unwrap();

        let kapi_service = kapi_macos.join("service");
        let kapi_server = kapi_macos.join("RustDesk");
        let rd_service = rustdesk_macos.join("service");
        let rd_server = rustdesk_macos.join("RustDesk");
        for bin in [&kapi_service, &kapi_server, &rd_service, &rd_server] {
            std::fs::write(bin, b"#!/bin/sh\n").unwrap();
        }

        let daemon_plist = test_dir.join("com.carriez.RustDesk_service.plist");
        let agent_plist = test_dir.join("com.carriez.RustDesk_server.plist");

        let make_plist = |exe: &Path| {
            format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>ProgramArguments</key>
  <array>
    <string>{}</string>
    <string>--server</string>
  </array>
</dict></plist>"#,
                exe.display()
            )
        };

        // Both plists match KapiDesk.app and referenced executables exist -> valid for KapiDesk.
        std::fs::write(&daemon_plist, make_plist(&kapi_service)).unwrap();
        std::fs::write(&agent_plist, make_plist(&kapi_server)).unwrap();
        assert!(are_daemon_plists_valid(&daemon_plist, &agent_plist, &kapi_bundle));
        // But NOT valid when expected bundle is RustDesk.app (allows takeover).
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &rustdesk_bundle
        ));

        // Dual-install case: both RustDesk.app and KapiDesk.app exist on disk, while plists
        // still point to RustDesk.app -> valid for RustDesk.app, FALSE for KapiDesk.app so
        // KapiDesk offers 1-click daemon takeover!
        std::fs::write(&daemon_plist, make_plist(&rd_service)).unwrap();
        std::fs::write(&agent_plist, make_plist(&rd_server)).unwrap();
        assert!(are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &rustdesk_bundle
        ));
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Mixed plists (daemon points to KapiDesk, agent still points to RustDesk) -> invalid!
        std::fs::write(&daemon_plist, make_plist(&kapi_service)).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Restore both to KapiDesk, then test ghost plist pointing to a deleted binary -> invalid!
        std::fs::write(&agent_plist, make_plist(&kapi_server)).unwrap();
        let missing_service = test_dir.join("DeletedRustDesk.app/Contents/MacOS/service");
        std::fs::write(&daemon_plist, make_plist(&missing_service)).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Restore daemon plist, break agent plist -> invalid!
        std::fs::write(&daemon_plist, make_plist(&kapi_service)).unwrap();
        let missing_server = test_dir.join("DeletedRustDesk.app/Contents/MacOS/RustDesk");
        std::fs::write(&agent_plist, make_plist(&missing_server)).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // ParentDir traversal out of expected bundle -> rejected!
        let traversal = kapi_macos.join("../../../RustDesk.app/Contents/MacOS/RustDesk");
        std::fs::write(&agent_plist, make_plist(&traversal)).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Program key fallback works when ProgramArguments is absent and path matches bundle.
        let program_only_plist = format!(
            r#"<plist version="1.0"><dict><key>Program</key><string>{}</string></dict></plist>"#,
            kapi_server.display()
        );
        std::fs::write(&agent_plist, program_only_plist).unwrap();
        assert!(are_daemon_plists_valid(&daemon_plist, &agent_plist, &kapi_bundle));

        // Phase 2 bundle (contains kapidesk-agent + kapidesk-daemon): legacy
        // `service` + `RustDesk --server` plists MUST be rejected so migration runs.
        let kapi_daemon_bin = kapi_bundle.join("Contents/MacOS/kapidesk-daemon");
        let kapi_agent_bin = kapi_bundle.join("Contents/MacOS/kapidesk-agent");
        std::fs::write(&kapi_daemon_bin, b"#!/bin/sh\n").unwrap();
        std::fs::write(&kapi_agent_bin, b"#!/bin/sh\n").unwrap();
        std::fs::write(&daemon_plist, make_plist(&kapi_service)).unwrap();
        std::fs::write(&agent_plist, make_plist(&kapi_server)).unwrap();
        assert!(
            !are_daemon_plists_valid(&daemon_plist, &agent_plist, &kapi_bundle),
            "Phase 2 bundle must reject legacy service/RustDesk plists"
        );
        let make_phase2_plist = |exe: &Path, mach: &str| {
            format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>MachServices</key><dict><key>{mach}</key><true/></dict>
  <key>ProgramArguments</key><array><string>{}</string></array>
</dict></plist>"#,
                exe.display()
            )
        };
        std::fs::write(
            &daemon_plist,
            make_phase2_plist(&kapi_daemon_bin, kapidesk_xpc::MACH_SERVICE_DAEMON),
        )
        .unwrap();
        std::fs::write(
            &agent_plist,
            make_phase2_plist(&kapi_agent_bin, kapidesk_xpc::MACH_SERVICE_AGENT),
        )
        .unwrap();
        assert!(
            are_daemon_plists_valid(&daemon_plist, &agent_plist, &kapi_bundle),
            "Phase 2 bundle must accept Phase 2 plists with MachServices"
        );

        let native = kapi_bundle.join("Contents/MacOS/kapidesk-server");
        std::fs::write(&native, b"").unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));
        std::fs::write(
            &agent_plist,
            make_phase2_plist(&native, kapidesk_xpc::MACH_SERVICE_AGENT),
        )
        .unwrap();
        assert!(are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Malformed plist where ProgramArguments has no <array> must not bleed into next key's <array>.
        let malformed = r#"<plist version="1.0"><dict>
            <key>ProgramArguments</key>
            <key>LimitLoadToSessionType</key>
            <array><string>/bin/sh</string></array>
        </dict></plist>"#;
        assert_eq!(extract_plist_executable_from_xml(malformed), None);
        std::fs::write(&agent_plist, malformed).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        // Missing plist file -> invalid.
        std::fs::remove_file(&agent_plist).unwrap();
        assert!(!are_daemon_plists_valid(
            &daemon_plist,
            &agent_plist,
            &kapi_bundle
        ));

        std::fs::remove_dir_all(test_dir).unwrap();
    }

    #[test]
    fn install_script_ensures_root_prefs_dir_and_shared_labels() {
        let install_tpl = PRIVILEGES_SCRIPTS_DIR
            .get_file("install.scpt")
            .unwrap()
            .contents_utf8()
            .unwrap();
        let rendered = correct_app_name_with(install_tpl, "RustDesk", Some("work.kapi.kapidesk"));
        assert!(rendered.contains("mkdir -p"));
        assert!(rendered.contains("/var/root/Library/Preferences/com.carriez.RustDesk"));
        assert!(rendered.contains("/Library/LaunchDaemons/com.carriez.RustDesk_service.plist"));
        assert!(rendered.contains("/Library/LaunchAgents/com.carriez.RustDesk_server.plist"));
        assert!(rendered.contains("/Library/LaunchAgents/work.kapi.kapidesk.tray.plist"));
        assert!(rendered.contains("launchctl print system/com.carriez.RustDesk_service"));
        assert!(rendered.contains("launchctl bootstrap system /Library/LaunchDaemons/com.carriez.RustDesk_service.plist"));
    }

    #[test]
    fn macos_background_helper_arg_classification() {
        for flag in [
            "--server",
            "--media-worker",
            "--cm",
            "--tray",
            "--service",
            "--whiteboard",
            "--install",
            "--uninstall",
            "--silent-install",
            "--install-service",
            "--uninstall-service",
            "--update",
            "--remove",
            "--import-config",
            "--version",
            "--build-date",
            "--check-hwcodec-config",
            "--password",
            "--set-unlock-pin",
            "--get-id",
            "--set-id",
            "--config",
            "--option",
            "--assign",
            "--deploy",
        ] {
            assert!(
                is_macos_background_helper_arg(flag),
                "expected {flag} to be classified as background helper"
            );
        }
        for gui_arg in ["", "kapidesk://123456", "rustdesk://123456", "--connect"] {
            assert!(
                !is_macos_background_helper_arg(gui_arg),
                "expected {gui_arg:?} to be classified as GUI process"
            );
        }
    }

    #[test]
    fn phase1_plists_and_uninstall_script_contract() {
        let agent = PRIVILEGES_SCRIPTS_DIR
            .get_file("agent.plist")
            .unwrap()
            .contents_utf8()
            .unwrap();
        let rendered_agent = render_plist_for_app_bundle(
            agent,
            "RustDesk",
            Some("work.kapi.kapidesk"),
            Path::new("/Applications/KapiDesk.app"),
        );
        assert!(rendered_agent.contains("<key>KeepAlive</key>\n        <true/>"));
        assert!(!rendered_agent.contains("SuccessfulExit"));
        assert!(rendered_agent.contains("<key>ProcessType</key>\n        <string>Interactive</string>"));
        assert!(rendered_agent.contains("<key>Nice</key>\n        <integer>-10</integer>"));
        assert!(rendered_agent.contains("<key>LegacyTimers</key>\n        <true/>"));
        assert!(rendered_agent.contains("<key>LowPriorityIO</key>\n        <false/>"));
        assert!(rendered_agent.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(
            rendered_agent.contains("/Applications/KapiDesk.app/Contents/MacOS/kapidesk-server")
        );
        assert!(rendered_agent.contains("<key>work.kapi.kapidesk.agent</key>"));

        let daemon = PRIVILEGES_SCRIPTS_DIR
            .get_file("daemon.plist")
            .unwrap()
            .contents_utf8()
            .unwrap();
        let rendered_daemon = render_plist_for_app_bundle(
            daemon,
            "RustDesk",
            Some("work.kapi.kapidesk"),
            Path::new("/Applications/KapiDesk.app"),
        );
        assert!(rendered_daemon.contains("<key>ProcessType</key>\n        <string>Interactive</string>"));
        assert!(rendered_daemon.contains("<key>Nice</key>\n        <integer>-10</integer>"));
        assert!(rendered_daemon.contains("<key>LegacyTimers</key>\n        <true/>"));
        assert!(rendered_daemon.contains("<key>LowPriorityIO</key>\n        <false/>"));
        assert!(rendered_daemon.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(rendered_daemon.contains("<string>/dev/null</string>"));
        assert!(!rendered_daemon.contains("/var/log/rustdesk_service."));
        assert!(rendered_daemon.contains("/Applications/KapiDesk.app/Contents/MacOS/kapidesk-daemon"));
        assert!(rendered_daemon.contains("<key>work.kapi.kapidesk.daemon</key>"));

        let tray = PRIVILEGES_SCRIPTS_DIR
            .get_file("tray.plist")
            .unwrap()
            .contents_utf8()
            .unwrap();
        let rendered_tray = render_plist_for_app_bundle(
            tray,
            "RustDesk",
            Some("work.kapi.kapidesk"),
            Path::new("/Applications/KapiDesk.app"),
        );
        assert!(rendered_tray.contains("/Applications/KapiDesk.app/Contents/MacOS/kapidesk-tray"));
        assert!(rendered_tray.contains("<key>KeepAlive</key>\n        <true/>"));
        assert!(rendered_tray.contains("<key>ExitTimeOut</key>\n        <integer>5</integer>"));
        assert!(!rendered_tray.contains("LoginWindow"));

        let uninstall = PRIVILEGES_SCRIPTS_DIR
            .get_file("uninstall.scpt")
            .unwrap()
            .contents_utf8()
            .unwrap();
        assert!(uninstall.contains("launchctl bootout gui/$uid/com.carriez.RustDesk_server"));
        assert!(uninstall.contains("launchctl remove com.carriez.RustDesk_server"));
    }

    #[test]
    fn parse_stop_service_toml_handles_variants() {
        assert!(parse_stop_service_toml("[options]\nstop-service = 'Y'\n"));
        assert!(parse_stop_service_toml("stop-service = \"Y\" # comment\n"));
        assert!(parse_stop_service_toml("  stop-service = true  "));
        assert!(!parse_stop_service_toml("stop-service = 'N'\n"));
        assert!(!parse_stop_service_toml("stop-service = ''\n"));
        assert!(!parse_stop_service_toml("# stop-service = 'Y'\n"));
        assert!(!parse_stop_service_toml("[options]\nother = 'Y'\n"));
    }

    #[test]
    fn idle_sleep_assertion_policy_matrix() {
        assert!(should_hold_idle_sleep_assertion("", true));
        assert!(!should_hold_idle_sleep_assertion("", false));
        assert!(should_hold_idle_sleep_assertion("Y", true));
        assert!(!should_hold_idle_sleep_assertion("Y", false));
        assert!(!should_hold_idle_sleep_assertion("N", true));
        assert!(!should_hold_idle_sleep_assertion("false", true));
        assert!(should_hold_idle_sleep_assertion("always", false));
        assert!(should_hold_idle_sleep_assertion("ALWAYS", true));
    }

    #[test]
    fn watchdog_backoff_grows_on_rapid_failures_and_resets_after_healthy_window() {
        let mut wb = WatchdogBackoff::new(20, 300);
        let t0 = std::time::Instant::now();
        assert_eq!(
            wb.record_recovery_attempt(t0),
            std::time::Duration::from_secs(20)
        );
        assert_eq!(
            wb.record_recovery_attempt(t0 + std::time::Duration::from_secs(25)),
            std::time::Duration::from_secs(40)
        );
        assert_eq!(
            wb.record_recovery_attempt(t0 + std::time::Duration::from_secs(50)),
            std::time::Duration::from_secs(80)
        );
        assert_eq!(
            wb.record_recovery_attempt(t0 + std::time::Duration::from_secs(130)),
            std::time::Duration::from_secs(160)
        );
        assert_eq!(
            wb.record_recovery_attempt(t0 + std::time::Duration::from_secs(290)),
            std::time::Duration::from_secs(300)
        );
        wb.record_healthy(t0 + std::time::Duration::from_secs(310));
        wb.record_healthy(t0 + std::time::Duration::from_secs(375));
        assert_eq!(
            wb.record_recovery_attempt(t0 + std::time::Duration::from_secs(380)),
            std::time::Duration::from_secs(20)
        );
    }

    #[test]
    fn cleanup_stale_config_temp_files_only_removes_orphaned_confy_temps() {
        let dir = std::env::temp_dir().join(format!(
            "kapi-stale-cfg-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let valid_cfg = dir.join("RustDesk2.toml");
        let dead_pid_tmp = dir.join("RustDesk2.999999_ThreadId(7)_1700000000000");
        let live_nonempty_tmp = dir.join(format!(
            "RustDesk2.{}_ThreadId(1)_1700000000001",
            std::process::id()
        ));
        std::fs::write(&valid_cfg, "[options]\n").unwrap();
        std::fs::write(&dead_pid_tmp, "").unwrap();
        std::fs::write(&live_nonempty_tmp, "in-progress").unwrap();

        let removed = cleanup_stale_config_temp_files(&dir);
        assert_eq!(removed, 1);
        assert!(valid_cfg.exists());
        assert!(!dead_pid_tmp.exists());
        assert!(live_nonempty_tmp.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn native_console_user_lookup_runs_without_fork() {
        // Smoke test that native stat("/dev/console") + getpwuid_r works cleanly.
        let uid = get_active_userid();
        let name = get_active_username();
        if !uid.is_empty() {
            assert!(uid.parse::<u32>().is_ok());
            assert!(!name.is_empty());
        }
    }
}

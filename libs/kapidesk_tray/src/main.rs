//! `kapidesk-tray`: Independent lightweight macOS menu bar tray helper.
//!
//! Subscribes to the pure-headless `kapidesk-agent` over MachServices/XPC
//! (`work.kapi.kapidesk.agent`). Crashing or killing this process never
//! interrupts `kapidesk-agent`, `hbbs` heartbeats, or active remote sessions.

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
mod macos_main {
    use kapidesk_xpc::{active_agent_mach_service, send_rpc, XpcRpcRequest, XpcRpcResponse};
    use std::ffi::c_char;
    use std::io::Write;
    use std::os::unix::net::UnixStream;
    use std::path::{Path, PathBuf};
    use std::process::Command;
    use std::time::Duration;

    const TRAY_ICON_PNG: &[u8] = include_bytes!("../../../res/mac-tray-dark-x2.png");

    type PollCb = extern "C" fn(*mut c_char, usize, *mut c_char, usize);
    type ActionCb = extern "C" fn();

    extern "C" {
        fn geteuid() -> u32;
        fn kapi_tray_activate_pid(pid: i32);
        fn kapi_tray_run(
            icon_bytes: *const u8,
            icon_len: usize,
            poll_cb: PollCb,
            open_cb: ActionCb,
            stop_cb: ActionCb,
        ) -> i32;
    }

    fn write_c_str(buf: *mut c_char, cap: usize, text: &str) {
        if buf.is_null() || cap == 0 {
            return;
        }
        let max_len = cap - 1;
        let mut n = text.len().min(max_len);
        while n > 0 && !text.is_char_boundary(n) {
            n -= 1;
        }
        let bytes = &text.as_bytes()[..n];
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, n);
            *buf.add(n) = 0;
        }
    }

    fn resolve_app_bundle() -> PathBuf {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(macos_dir) = exe.parent() {
                if let Some(contents_dir) = macos_dir.parent() {
                    if let Some(app_dir) = contents_dir.parent() {
                        if app_dir.extension().and_then(|s| s.to_str()) == Some("app") {
                            return app_dir.to_path_buf();
                        }
                    }
                }
            }
        }
        if Path::new("/Applications/KapiDesk.app").is_dir() {
            PathBuf::from("/Applications/KapiDesk.app")
        } else {
            PathBuf::from("/Applications/RustDesk.app")
        }
    }

    fn is_background_helper_arg(arg: &str) -> bool {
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

    /// Returns `Some(pid)` when a non-helper GUI instance of `RustDesk` from `bundle`
    /// is already running for the current user. Never invokes `/usr/bin/open -a` when
    /// a GUI is already running because LaunchServices may deliver reopen events back
    /// to `kapidesk-tray` (oldest process under bundle ID `work.kapi.kapidesk`), which
    /// would cause an infinite reopen loop.
    fn find_running_gui_pid(bundle: &Path) -> Option<i32> {
        let main_exe = bundle.join("Contents/MacOS/RustDesk");
        let main_exe_str = main_exe.to_string_lossy();
        let uid = unsafe { geteuid() };
        let Ok(out) = Command::new("/bin/ps")
            .args(["-u", &uid.to_string(), "-o", "pid=,args="])
            .output()
        else {
            return None;
        };
        if !out.status.success() {
            return None;
        }
        let stdout = String::from_utf8_lossy(&out.stdout);
        for line in stdout.lines() {
            let trimmed = line.trim();
            let mut parts = trimmed.splitn(2, char::is_whitespace);
            let Some(pid_str) = parts.next() else {
                continue;
            };
            let Ok(pid) = pid_str.parse::<i32>() else {
                continue;
            };
            if pid <= 0 {
                continue;
            }
            let cmdline = parts.next().unwrap_or("").trim_start();
            let Some(rest) = cmdline.strip_prefix(main_exe_str.as_ref()) else {
                continue;
            };
            if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
                continue;
            }
            if !rest
                .split_whitespace()
                .any(|arg| is_background_helper_arg(arg))
            {
                return Some(pid);
            }
        }
        None
    }

    /// Sends an empty `UrlLink` wake frame (`{"t":"UrlLink","c":""}`) to the GUI
    /// process's `_url` Unix socket so a hidden main window is un-hidden and focused.
    fn wake_running_gui_via_url_ipc() {
        let uid = unsafe { geteuid() };
        let payload = br#"{"t":"UrlLink","c":""}"#;
        // BytesCodec framing: 1-byte length prefix when len <= 63 (matches hbb_common::bytes_codec)
        if payload.len() > 63 {
            return;
        }
        let header = (payload.len() as u8) << 2;
        for app in ["KapiDesk", "RustDesk"] {
            let path = format!("/tmp/{app}-{uid}/ipc_url");
            let Ok(mut stream) = UnixStream::connect(&path) else {
                continue;
            };
            let _ = stream.set_write_timeout(Some(Duration::from_millis(300)));
            if stream.write_all(&[header]).is_ok() && stream.write_all(payload).is_ok() {
                return;
            }
        }
    }

    extern "C" fn on_poll_status(
        status_buf: *mut c_char,
        status_cap: usize,
        tooltip_buf: *mut c_char,
        tooltip_cap: usize,
    ) {
        let svc = active_agent_mach_service();
        let (status_text, tooltip_text) =
            match send_rpc(&svc, false, &XpcRpcRequest::Status, 1000) {
                Ok(XpcRpcResponse::Status(st)) => {
                    if st.stop_service {
                        (
                            "KapiDesk · 后台服务已暂停".to_owned(),
                            "KapiDesk 服务已暂停".to_owned(),
                        )
                    } else if st.active_sessions > 0 {
                        (
                            format!("KapiDesk · 远控中 ({} 个会话)", st.active_sessions),
                            format!("KapiDesk - {} 个活跃会话", st.active_sessions),
                        )
                    } else if st.online_state == 1 && st.key_confirmed {
                        (
                            format!("KapiDesk · 在线待命 (PID {})", st.agent_pid),
                            "KapiDesk 后台守护运行中".to_owned(),
                        )
                    } else {
                        (
                            format!("KapiDesk · 重连中 (PID {})", st.agent_pid),
                            "KapiDesk 正在连接中枢...".to_owned(),
                        )
                    }
                }
                _ => (
                    "KapiDesk · 后台守护未就绪".to_owned(),
                    "KapiDesk 后台守护重连中".to_owned(),
                ),
            };
        write_c_str(status_buf, status_cap, &status_text);
        write_c_str(tooltip_buf, tooltip_cap, &tooltip_text);
    }

    extern "C" fn on_open_app() {
        let bundle = resolve_app_bundle();
        if let Some(pid) = find_running_gui_pid(&bundle) {
            // Directly activate the existing GUI PID and send an empty _url wake
            // instead of invoking `/usr/bin/open -a` (which could loop back to tray).
            unsafe {
                kapi_tray_activate_pid(pid);
            }
            wake_running_gui_via_url_ipc();
            return;
        }
        // Runs on GCD background queue; `.status()` reaps child immediately (zero zombies).
        let _ = Command::new("/usr/bin/open")
            .arg("-n")
            .arg("-a")
            .arg(&bundle)
            .status();
    }

    extern "C" fn on_stop_service() {
        // Do NOT send `XpcRpcRequest::StopService` before administrator approval:
        // if the user cancels the macOS auth prompt, the headless agent must stay online.
        // `RustDesk --uninstall-service` prompts for admin first and only persists
        // `stop-service=Y`, notifies XPC `StopService`, and boots out services upon approval.
        let bundle = resolve_app_bundle();
        let main_bin = bundle.join("Contents/MacOS/RustDesk");
        if main_bin.is_file() {
            let _ = Command::new(&main_bin).arg("--uninstall-service").status();
        }
    }

    pub fn run() {
        unsafe {
            kapi_tray_run(
                TRAY_ICON_PNG.as_ptr(),
                TRAY_ICON_PNG.len(),
                on_poll_status,
                on_open_app,
                on_stop_service,
            );
        }
    }
}

#[cfg(target_os = "macos")]
fn main() {
    macos_main::run();
}

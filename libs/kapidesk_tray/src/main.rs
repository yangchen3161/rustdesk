//! Independent AppKit menu bar and controlled-device panel for the native host.

use kapidesk_xpc::{ActiveSessionSnapshot, AgentStatus};
use serde::Serialize;
#[cfg(any(target_os = "macos", test))]
use std::sync::atomic::{AtomicBool, Ordering};

#[cfg(any(target_os = "macos", test))]
struct PanelShownAckState(AtomicBool);

// AppKit serializes panel notifications and polls on the same RPC queue.
#[cfg(any(target_os = "macos", test))]
impl PanelShownAckState {
    const fn new() -> Self {
        Self(AtomicBool::new(false))
    }

    fn on_panel_shown_with(&self, send: impl FnOnce() -> bool) -> bool {
        self.0.store(true, Ordering::Relaxed);
        self.try_send(send)
    }

    fn on_poll_with(&self, active_sessions: usize, send: impl FnOnce() -> bool) -> bool {
        if active_sessions == 0 {
            self.0.store(false, Ordering::Relaxed);
            return false;
        }
        self.0.load(Ordering::Relaxed) && self.try_send(send)
    }

    fn try_send(&self, send: impl FnOnce() -> bool) -> bool {
        let ack = send();
        if ack {
            self.0.store(false, Ordering::Relaxed);
        }
        ack
    }
}

#[derive(Serialize)]
struct TraySessionRow {
    conn_id: i32,
    display_name: String,
    platform_tag: String,
    subtitle: String,
    state_code: String,
    state_label: String,
    transport_label: String,
    duration_text: String,
    menu_row_title: String,
}

#[derive(Serialize)]
struct TrayUiModel {
    status_text: String,
    tooltip_text: String,
    badge_text: String,
    active_count: usize,
    connecting_count: usize,
    total_count: usize,
    menu_header: String,
    breakdown: String,
    pill_summary: String,
    sessions: Vec<TraySessionRow>,
}

fn duration_text(start: u64, now: u64) -> String {
    if start == 0 {
        return String::new();
    }
    let elapsed = now.saturating_sub(start);
    let mmss = format!("{:02}:{:02}", elapsed / 60 % 60, elapsed % 60);
    if elapsed < 3600 {
        mmss
    } else {
        format!("{}:{mmss}", elapsed / 3600)
    }
}

fn platform_tag(platform: &str) -> &'static str {
    match platform.trim().to_ascii_lowercase().as_str() {
        "ios" | "ipados" | "iphone" | "ipad" => "iOS",
        "android" => "Android",
        "macos" | "mac" | "osx" | "mac os x" | "darwin" => "macOS",
        "windows" | "win32" | "win64" => "Windows",
        "linux" => "Linux",
        _ => "其他",
    }
}

fn join_labels(parts: &[&str]) -> String {
    parts
        .iter()
        .copied()
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join(" · ")
}

fn single_line(value: &str) -> String {
    value
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .replace(
            |c: char| {
                c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            },
            "",
        )
}

impl TraySessionRow {
    fn new(session: &ActiveSessionSnapshot, now: u64) -> Self {
        let controller = single_line(&session.controller_name);
        let actor = single_line(&session.actor_name);
        let id = single_line(&session.controller_peer_id);
        let display_name = [&controller, &actor, &id]
            .into_iter()
            .find(|s| !s.is_empty())
            .cloned()
            .unwrap_or_else(|| "远控设备".into());
        let platform_tag = platform_tag(&session.controller_platform);
        let subtitle = join_labels(&[&actor, &id, session.peer_addr.trim()]);
        let state_label = match session.state.as_str() {
            _ if session.privacy_active => "隐私屏",
            "view_only" => "仅观看",
            "controlling" if session.view_only => "仅观看",
            "controlling" if session.co_connect => "协同控制",
            "controlling" => "控制中",
            "file_transfer" => "文件传输",
            "port_forward" => "端口转发",
            "camera" => "摄像头",
            "terminal" => "终端",
            _ => "连接中",
        };
        let transport_label = match session.transport.as_str() {
            "udp_relay" => "UDP中继",
            "tcp_relay" => "TCP中继",
            "wss_relay" => "WSS中继",
            "direct" => "直连",
            "webrtc" => "WebRTC",
            _ => "",
        };
        let duration_text = duration_text(session.connected_at_epoch_secs, now);
        let menu_row_title = join_labels(&[
            &format!("[{platform_tag}] {display_name}"),
            state_label,
            transport_label,
            &duration_text,
        ]);
        Self {
            conn_id: session.conn_id,
            display_name,
            platform_tag: platform_tag.into(),
            subtitle,
            state_code: session.state.clone(),
            state_label: state_label.into(),
            transport_label: transport_label.into(),
            duration_text,
            menu_row_title,
        }
    }
}

impl TrayUiModel {
    fn new(status: Option<&AgentStatus>, now: u64) -> Self {
        let sessions: Vec<_> = status
            .into_iter()
            .flat_map(|st| &st.sessions)
            .map(|s| TraySessionRow::new(s, now))
            .collect();
        let total_count = sessions.len();
        let connecting_count = sessions
            .iter()
            .filter(|s| s.state_code == "connecting")
            .count();
        let active_count = total_count - connecting_count;
        let status_text = match status {
            None => "KapiDesk · 后台守护未就绪".into(),
            Some(st) if st.stop_service => "KapiDesk · 后台服务已暂停".into(),
            Some(st) if st.active_sessions.max(total_count) > 0 => format!(
                "KapiDesk · 远控中 ({} 个会话)",
                st.active_sessions.max(total_count)
            ),
            Some(st) if st.online_state == 1 && st.key_confirmed => {
                format!("KapiDesk · 在线待命 (PID {})", st.agent_pid)
            }
            Some(st) => format!("KapiDesk · 重连中 (PID {})", st.agent_pid),
        };
        let mut counts = Vec::new();
        for label in [
            "控制中",
            "协同控制",
            "仅观看",
            "隐私屏",
            "文件传输",
            "端口转发",
            "摄像头",
            "终端",
            "连接中",
        ] {
            let n = sessions.iter().filter(|s| s.state_label == label).count();
            if n > 0 {
                counts.push(format!("{n} {label}"));
            }
        }
        let breakdown = counts.join(" · ");
        let (badge_text, menu_header, pill_summary) = match sessions.first() {
            Some(first) => (
                format!(" · {total_count}"),
                format!("正在被 {total_count} 台控制端连接 ({breakdown})"),
                if total_count == 1 {
                    format!("正在被 {} 远控", first.display_name)
                } else {
                    format!(
                        "正在被 {total_count} 台设备远控 · {} 等",
                        first.display_name
                    )
                },
            ),
            None => (String::new(), status_text.clone(), String::new()),
        };
        Self {
            tooltip_text: menu_header.clone(),
            status_text,
            badge_text,
            active_count,
            connecting_count,
            total_count,
            menu_header,
            breakdown,
            pill_summary,
            sessions,
        }
    }
}

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
mod macos_main {
    use super::{PanelShownAckState, TrayUiModel};
    use kapidesk_xpc::{active_agent_mach_service, send_rpc, XpcRpcRequest, XpcRpcResponse};
    use std::{
        ffi::{c_char, CString},
        io::Write,
        os::unix::net::UnixStream,
        path::{Path, PathBuf},
        process::Command,
        time::{Duration, SystemTime, UNIX_EPOCH},
    };

    const TRAY_ICON_PNG: &[u8] = include_bytes!("../../../res/mac-tray-dark-x2.png");
    static PANEL_SHOWN_ACK_PENDING: PanelShownAckState = PanelShownAckState::new();

    type PollCb = extern "C" fn() -> *mut c_char;
    type DisconnectCb = extern "C" fn(i32);
    type ActionCb = extern "C" fn();

    extern "C" {
        fn geteuid() -> u32;
        fn kapi_tray_activate_pid(pid: i32);
        fn kapi_tray_run(
            icon_bytes: *const u8,
            icon_len: usize,
            poll_cb: PollCb,
            panel_shown_cb: ActionCb,
            disconnect_session_cb: DisconnectCb,
            disconnect_all_cb: ActionCb,
            open_cb: ActionCb,
            stop_cb: ActionCb,
        ) -> i32;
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

    fn model_json(model: &TrayUiModel) -> *mut c_char {
        serde_json::to_vec(model)
            .ok()
            .and_then(|bytes| CString::new(bytes).ok())
            .map_or(std::ptr::null_mut(), CString::into_raw)
    }

    extern "C" fn on_poll_json() -> *mut c_char {
        let status = match send_rpc(
            &active_agent_mach_service(),
            false,
            &XpcRpcRequest::Status,
            1000,
        ) {
            Ok(XpcRpcResponse::Status(st)) => Some(st),
            _ => None,
        };
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        let model = TrayUiModel::new(status.as_ref(), now);
        PANEL_SHOWN_ACK_PENDING.on_poll_with(model.total_count, send_tray_panel_shown);
        model_json(&model)
    }

    #[no_mangle]
    unsafe extern "C" fn kapi_tray_free_string(raw: *mut c_char) {
        if !raw.is_null() {
            // AppKit copies the JSON before returning this allocation exactly once.
            drop(unsafe { CString::from_raw(raw) });
        }
    }

    fn send_tray_panel_shown() -> bool {
        matches!(
            send_rpc(
                &active_agent_mach_service(),
                false,
                &XpcRpcRequest::TrayPanelShown,
                1000,
            ),
            Ok(XpcRpcResponse::Ack { ok: true, .. })
        )
    }

    extern "C" fn on_panel_shown() {
        if !PANEL_SHOWN_ACK_PENDING.on_panel_shown_with(send_tray_panel_shown) {
            eprintln!("KapiDesk could not confirm the tray capture exclusion refresh");
        }
    }

    fn disconnect(request: XpcRpcRequest) {
        if !matches!(
            send_rpc(&active_agent_mach_service(), false, &request, 1500),
            Ok(XpcRpcResponse::Ack { ok: true, .. })
        ) {
            eprintln!("KapiDesk could not confirm the disconnect request");
        }
    }

    extern "C" fn on_disconnect_session(conn_id: i32) {
        disconnect(XpcRpcRequest::DisconnectSession { conn_id });
    }

    extern "C" fn on_disconnect_all() {
        disconnect(XpcRpcRequest::DisconnectAllSessions);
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
                on_poll_json,
                on_panel_shown,
                on_disconnect_session,
                on_disconnect_all,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn active_polls_retry_panel_shown_until_acknowledged() {
        let state = PanelShownAckState::new();
        let mut attempts = 0;
        let mut send = || {
            attempts += 1;
            attempts == 3
        };
        assert!(!state.on_panel_shown_with(&mut send));
        assert!(!state.on_poll_with(1, &mut send));
        assert!(state.on_poll_with(1, &mut send));
        assert!(!state.on_poll_with(1, || panic!("already acknowledged")));
    }

    #[test]
    fn zero_sessions_cancel_pending_panel_notification() {
        let state = PanelShownAckState::new();
        assert!(!state.on_panel_shown_with(|| false));
        assert!(!state.on_poll_with(0, || panic!("panel hidden")));
        assert!(!state.on_poll_with(1, || panic!("previous panel destroyed")));
    }

    #[test]
    fn acknowledged_panel_needs_no_poll_retry() {
        let state = PanelShownAckState::new();
        assert!(state.on_panel_shown_with(|| true));
        assert!(!state.on_poll_with(1, || panic!("unexpected retry")));
    }

    fn status(sessions: Vec<ActiveSessionSnapshot>) -> AgentStatus {
        AgentStatus {
            agent_pid: 27,
            online_state: 1,
            key_confirmed: true,
            active_sessions: sessions.len(),
            sessions,
            media_worker_pid: None,
            app_name: "KapiDesk".into(),
            stop_service: false,
        }
    }

    fn session(conn_id: i32, state: &str) -> ActiveSessionSnapshot {
        ActiveSessionSnapshot {
            conn_id,
            state: state.into(),
            controller_name: "Mi 的 iPhone".into(),
            controller_peer_id: "123456".into(),
            controller_platform: "iOS".into(),
            actor_name: "Mi".into(),
            peer_addr: "192.0.2.3:45".into(),
            transport: "udp_relay".into(),
            view_only: state == "view_only",
            co_connect: false,
            privacy_active: false,
            connected_at_epoch_secs: 100,
        }
    }

    #[test]
    fn idle_has_no_badge_or_floating_summary() {
        let mut st = status(vec![]);
        let model = TrayUiModel::new(Some(&st), 100);
        assert_eq!(model.total_count, 0);
        assert_eq!(model.menu_header, "KapiDesk · 在线待命 (PID 27)");
        assert_eq!(model.menu_header, model.status_text);
        assert!(model.badge_text.is_empty() && model.pill_summary.is_empty());
        st.stop_service = true;
        assert!(TrayUiModel::new(Some(&st), 100)
            .status_text
            .contains("已暂停"));
        assert!(TrayUiModel::new(None, 100).status_text.contains("未就绪"));
    }

    #[test]
    fn single_controller_and_display_name_fallbacks() {
        let mut s = session(1, "controlling");
        let model = TrayUiModel::new(Some(&status(vec![s.clone()])), 292);
        assert_eq!(model.badge_text, " · 1");
        assert_eq!(model.pill_summary, "正在被 Mi 的 iPhone 远控");
        let row = &model.sessions[0];
        assert_eq!(
            row.menu_row_title,
            "[iOS] Mi 的 iPhone · 控制中 · UDP中继 · 03:12"
        );
        assert_eq!(row.subtitle, "Mi · 123456 · 192.0.2.3:45");
        s.controller_name = "  \n".into();
        assert_eq!(TraySessionRow::new(&s, 100).display_name, "Mi");
        s.actor_name.clear();
        assert_eq!(TraySessionRow::new(&s, 100).display_name, "123456");
        s.controller_peer_id.clear();
        assert_eq!(TraySessionRow::new(&s, 100).display_name, "远控设备");
    }

    #[test]
    fn view_only_takes_precedence_over_co_connect() {
        let mut s = session(7, "controlling");
        s.co_connect = true;
        s.view_only = true;
        assert_eq!(TraySessionRow::new(&s, 100).state_label, "仅观看");

        s.state = "view_only".into();
        s.view_only = false;
        assert_eq!(TraySessionRow::new(&s, 100).state_label, "仅观看");
    }

    #[test]
    fn every_controller_keeps_its_own_state_and_action_id() {
        let mut sessions = vec![session(11, "controlling"), session(21, "connecting")];
        let model = TrayUiModel::new(Some(&status(sessions.clone())), 292);
        assert_eq!(
            model.menu_header,
            "正在被 2 台控制端连接 (1 控制中 · 1 连接中)"
        );
        assert_eq!(model.pill_summary, "正在被 2 台设备远控 · Mi 的 iPhone 等");
        let mut co = session(33, "controlling");
        co.co_connect = true;
        let mut privacy = co.clone();
        privacy.conn_id = 44;
        privacy.privacy_active = true;
        sessions.extend([
            co,
            privacy,
            session(55, "view_only"),
            session(66, "file_transfer"),
            session(77, "camera"),
            session(88, "port_forward"),
            session(99, "terminal"),
        ]);
        let model = TrayUiModel::new(Some(&status(sessions)), 292);
        assert_eq!(
            (
                model.total_count,
                model.active_count,
                model.connecting_count
            ),
            (9, 8, 1)
        );
        assert_eq!(model.badge_text, " · 9");
        assert_eq!(
            model
                .sessions
                .iter()
                .map(|r| (r.conn_id, r.state_label.as_str()))
                .collect::<Vec<_>>(),
            [
                (11, "控制中"),
                (21, "连接中"),
                (33, "协同控制"),
                (44, "隐私屏"),
                (55, "仅观看"),
                (66, "文件传输"),
                (77, "摄像头"),
                (88, "端口转发"),
                (99, "终端")
            ]
        );
    }

    #[test]
    fn platform_transport_and_elapsed_time() {
        assert_eq!(duration_text(100, 105), "00:05");
        assert_eq!(duration_text(100, 370), "04:30");
        assert_eq!(duration_text(100, 3823), "1:02:03");
        assert_eq!(duration_text(0, 50), "");
        assert_eq!(duration_text(101, 100), "00:00");
        for (os, tag, transport, label) in [
            ("macOS", "macOS", "direct", "直连"),
            ("ANDROID", "Android", "tcp_relay", "TCP中继"),
            ("Windows", "Windows", "wss_relay", "WSS中继"),
            ("Linux", "Linux", "webrtc", "WebRTC"),
            ("", "其他", "", ""),
        ] {
            let mut s = session(7, "connecting");
            s.controller_platform = os.into();
            s.transport = transport.into();
            let row = TraySessionRow::new(&s, 100);
            assert_eq!(row.platform_tag, tag);
            assert_eq!(row.transport_label, label);
        }
    }

    #[test]
    fn large_utf8_snapshot_keeps_the_last_controller() {
        let st = status((1..=300).map(|id| session(id, "controlling")).collect());
        let model = TrayUiModel::new(Some(&st), 370);
        let bytes = serde_json::to_vec(&model).unwrap();
        assert!(bytes.len() > 65_536);
        let value: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(value["sessions"][299]["conn_id"], 300);
        assert_eq!(value["sessions"][299]["display_name"], "Mi 的 iPhone");
    }
}

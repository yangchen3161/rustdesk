//! `kapidesk-daemon`: Pure-headless macOS root LaunchDaemon.
//!
//! - Zero AppKit / Cocoa / Flutter / VideoToolbox / ScreenCaptureKit linkage
//! - Elevates process disk I/O priority (`IOPOL_IMPORTANT`) and watchdog QoS
//!   (`QOS_CLASS_USER_INTERACTIVE`)
//! - Supports `--write-plists` (writes Phase 2 daemon, agent, and tray plists)
//! - Runs fast-path 0-fork exact-inode watchdog + XPC `AgentHeartbeat` liveness
//!   monitor across both logged-in `Aqua` sessions and pre-login `LoginWindow`,
//!   restarting dead or hung native hosts under exponential backoff
//! - Registers privileged MachServices/XPC (`work.kapi.kapidesk.daemon`) + legacy
//!   `_service` SyncConfig-only IPC with same-bundle executable verification

use std::{
    collections::HashMap,
    fs::OpenOptions,
    io::Read,
    os::unix::{fs::OpenOptionsExt, net::UnixStream as StdUnixStream},
    path::{Path, PathBuf},
    process::Command,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use hbb_common::{log, sodiumoxide, tokio};
use kapidesk_headless::{common_shim, control_plane, disk_log, plists, power};
use kapidesk_xpc::{
    PeerCredentials, XpcMachServer, XpcRpcReply, XpcRpcRequest, XpcRpcResponse, XpcServerHandler,
};

const WATCHDOG_POLL_INTERVAL: Duration = Duration::from_secs(10);
const WATCHDOG_STALL_GUARD_SLEEP: Duration = Duration::from_secs(30);
const WATCHDOG_DISK_RECHECK_INTERVAL: Duration = Duration::from_secs(60);
const AGENT_HEARTBEAT_STALE: Duration = Duration::from_secs(75);
const AGENT_ACTIVE_SESSION_STALE: Duration = Duration::from_secs(150);
const HEARTBEAT_PRUNE_AGE: Duration = Duration::from_secs(300);

#[derive(Clone, Debug)]
struct HeartbeatRecord {
    pid: u32,
    seq: u64,
    last_seen: Instant,
    last_seq_advance: Instant,
    #[allow(dead_code)]
    online_state: i64,
    active_sessions: usize,
    stop_service: bool,
}

#[derive(Default)]
struct HeartbeatRegistry {
    by_uid_pid: Mutex<HashMap<(u32, u32), HeartbeatRecord>>,
}

impl HeartbeatRegistry {
    fn record(
        &self,
        uid: u32,
        pid: u32,
        seq: u64,
        online_state: i64,
        active_sessions: usize,
        stop_service: bool,
        now: Instant,
    ) {
        let mut map = self.by_uid_pid.lock().unwrap();
        // Prune stale entries from long-exited PIDs to keep the map bounded.
        map.retain(|_, r| now.saturating_duration_since(r.last_seen) < HEARTBEAT_PRUNE_AGE);
        let key = (uid, pid);
        let last_seq_advance = match map.get(&key) {
            Some(prev) if seq <= prev.seq => prev.last_seq_advance,
            _ => now,
        };
        map.insert(
            key,
            HeartbeatRecord {
                pid,
                seq,
                last_seen: now,
                last_seq_advance,
                online_state,
                active_sessions,
                stop_service,
            },
        );
    }

    fn get(&self, uid: u32, pid: u32) -> Option<HeartbeatRecord> {
        self.by_uid_pid.lock().unwrap().get(&(uid, pid)).cloned()
    }

    fn clear(&self, uid: u32, pid: u32) {
        self.by_uid_pid.lock().unwrap().remove(&(uid, pid));
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum AgentHealthDecision {
    Healthy,
    StartupGrace,
    XpcUnavailable,
    Hung { stale_secs: u64 },
}

fn evaluate_agent_liveness(
    xpc_listener_alive: bool,
    running_pid: u32,
    first_seen_at: Instant,
    hb: Option<&HeartbeatRecord>,
    now: Instant,
) -> AgentHealthDecision {
    if !xpc_listener_alive {
        return AgentHealthDecision::XpcUnavailable;
    }
    let uptime = now.saturating_duration_since(first_seen_at);
    match hb {
        Some(rec) if rec.pid == running_pid => {
            let limit = if rec.active_sessions > 0 {
                AGENT_ACTIVE_SESSION_STALE
            } else {
                AGENT_HEARTBEAT_STALE
            };
            let stale = now.saturating_duration_since(rec.last_seq_advance);
            if stale >= limit {
                AgentHealthDecision::Hung {
                    stale_secs: stale.as_secs(),
                }
            } else {
                AgentHealthDecision::Healthy
            }
        }
        _ => {
            if uptime < AGENT_HEARTBEAT_STALE {
                AgentHealthDecision::StartupGrace
            } else {
                AgentHealthDecision::Hung {
                    stale_secs: uptime.as_secs(),
                }
            }
        }
    }
}

struct DaemonXpcHandler {
    ipc_tx: tokio::sync::mpsc::UnboundedSender<StdUnixStream>,
    heartbeats: Arc<HeartbeatRegistry>,
}

impl XpcServerHandler for DaemonXpcHandler {
    fn on_open_ipc(&self, peer: PeerCredentials, server_stream: StdUnixStream) -> bool {
        let uid_ok = if peer.euid == 0 {
            true
        } else {
            power::console_user()
                .map(|u| u.uid == peer.euid)
                .unwrap_or(false)
        };
        let exe_ok = power::is_peer_same_bundle_executable(
            peer.pid,
            control_plane::ALLOWED_BUNDLE_EXECUTABLES,
        );
        if !uid_ok || !exe_ok {
            log::warn!(
                "[xpc-daemon] rejected open_ipc from unauthorized euid={} pid={} (uid_ok={} exe_ok={})",
                peer.euid,
                peer.pid,
                uid_ok,
                exe_ok
            );
            return false;
        }
        self.ipc_tx.send(server_stream).is_ok()
    }

    fn on_rpc(&self, peer: PeerCredentials, req: XpcRpcRequest) -> Result<XpcRpcReply, String> {
        match req {
            XpcRpcRequest::AgentHeartbeat {
                agent_pid,
                console_uid,
                event_loop_seq,
                online_state,
                active_sessions,
                stop_service,
            } => {
                if peer.pid <= 0 || peer.pid as u32 != agent_pid {
                    return Err(format!(
                        "heartbeat pid mismatch (peer={} claimed={})",
                        peer.pid, agent_pid
                    ));
                }
                if !power::is_peer_same_bundle_executable(
                    peer.pid,
                    &["kapidesk-server", "kapidesk-agent"],
                ) {
                    return Err(format!(
                        "unauthorized heartbeat executable pid={}",
                        peer.pid
                    ));
                }
                if peer.euid != 0 && peer.euid != console_uid {
                    return Err(format!(
                        "heartbeat uid mismatch (peer_euid={} claimed={})",
                        peer.euid, console_uid
                    ));
                }
                self.heartbeats.record(
                    peer.euid,
                    agent_pid,
                    event_loop_seq,
                    online_state,
                    active_sessions,
                    stop_service,
                    Instant::now(),
                );
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "heartbeat recorded".to_owned(),
                }))
            }
            XpcRpcRequest::Ping => {
                if !power::is_peer_same_bundle_executable(
                    peer.pid,
                    control_plane::ALLOWED_BUNDLE_EXECUTABLES,
                ) {
                    return Err(format!("unauthorized peer pid={}", peer.pid));
                }
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Pong {
                    agent_pid: std::process::id(),
                }))
            }
            _ => Err("unsupported daemon rpc".to_owned()),
        }
    }
}

fn read_regular_file_bounded_nofollow(path: &Path, max_bytes: usize) -> Option<String> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
        .ok()?;
    let meta = f.metadata().ok()?;
    if !meta.file_type().is_file() || meta.len() as usize > max_bytes {
        return None;
    }
    let mut buf = Vec::with_capacity(meta.len() as usize);
    let mut limited = f.take((max_bytes + 1) as u64);
    limited.read_to_end(&mut buf).ok()?;
    if buf.len() > max_bytes {
        return None;
    }
    String::from_utf8(buf).ok()
}

fn is_stop_service_enabled_for_home(home: &str) -> bool {
    let cfg = Path::new(home).join("Library/Preferences/com.carriez.RustDesk/RustDesk2.toml");
    let Some(content) = read_regular_file_bounded_nofollow(&cfg, 256 * 1024) else {
        return false;
    };
    for line in content.lines() {
        let trimmed = line.split('#').next().unwrap_or("").trim();
        let Some((k, v)) = trimmed.split_once('=') else {
            continue;
        };
        if k.trim().trim_matches(|c| c == '\'' || c == '"') == "stop-service" {
            let val = v.trim().trim_matches(|c| c == '\'' || c == '"');
            return matches!(val, "Y" | "y" | "1") || val.eq_ignore_ascii_case("true");
        }
    }
    false
}

fn kick_user_launch_agent(uid: u32, label: &str, plist_path: &str) {
    if !Path::new(plist_path).is_file() {
        return;
    }
    let domain = format!("gui/{uid}");
    let target = format!("{domain}/{label}");
    let _ = Command::new("/bin/launchctl")
        .args(["enable", &target])
        .status();
    let st = Command::new("/bin/launchctl")
        .args(["bootstrap", &domain, plist_path])
        .status();
    if !st.map(|s| s.success()).unwrap_or(false) {
        let _ = Command::new("/bin/launchctl")
            .args(["kickstart", "-k", &target])
            .status();
    }
}

fn force_restart_user_launch_agent(uid: u32, label: &str, plist_path: &str) {
    let domain = format!("gui/{uid}");
    let target = format!("{domain}/{label}");
    let _ = Command::new("/bin/launchctl")
        .args(["enable", &target])
        .status();
    let st = Command::new("/bin/launchctl")
        .args(["kickstart", "-k", &target])
        .status();
    if !st.map(|s| s.success()).unwrap_or(false) {
        kick_user_launch_agent(uid, label, plist_path);
    }
}

/// Safely terminates a verified hung `uid == 0` LoginWindow host
/// (re-checking exact executable inode right before each signal) so `launchd`
/// `KeepAlive=true` immediately respawns a fresh LoginWindow agent.
fn terminate_hung_loginwindow_agent(pid: u32, agent_exe: &Path) {
    if !power::pid_matches_exact_path(pid, 0, agent_exe) {
        return;
    }
    unsafe {
        libc::kill(pid as libc::pid_t, libc::SIGTERM);
    }
    for _ in 0..15 {
        std::thread::sleep(Duration::from_millis(200));
        if !power::pid_matches_exact_path(pid, 0, agent_exe) {
            return;
        }
    }
    if power::pid_matches_exact_path(pid, 0, agent_exe) {
        unsafe {
            libc::kill(pid as libc::pid_t, libc::SIGKILL);
        }
    }
}

struct WatchdogTracker {
    initial_backoff_secs: u64,
    backoff_secs: u64,
    next_kick: Instant,
    healthy_since: Option<Instant>,
}

impl WatchdogTracker {
    fn new(initial_backoff_secs: u64) -> Self {
        Self {
            initial_backoff_secs,
            backoff_secs: initial_backoff_secs,
            next_kick: Instant::now(),
            healthy_since: None,
        }
    }

    fn note_healthy(&mut self) {
        if let Some(since) = self.healthy_since {
            if since.elapsed() >= Duration::from_secs(60) {
                self.backoff_secs = self.initial_backoff_secs;
            }
        } else {
            self.healthy_since = Some(Instant::now());
        }
    }

    fn ready_for_action(&self, now: Instant) -> bool {
        now >= self.next_kick
    }

    fn record_action(&mut self, now: Instant) {
        self.healthy_since = None;
        self.next_kick = now + Duration::from_secs(self.backoff_secs);
        self.backoff_secs = (self.backoff_secs * 2).min(300);
    }

    fn tick(&mut self, alive: bool, label: &str, uid: u32, plist_path: &str) {
        if alive {
            self.note_healthy();
            return;
        }
        self.healthy_since = None;
        let now = Instant::now();
        if self.ready_for_action(now) {
            log::warn!(
                "[watchdog] {} missing for uid={}; healing (next backoff {}s)",
                label,
                uid,
                self.backoff_secs
            );
            kick_user_launch_agent(uid, label, plist_path);
            self.record_action(now);
        }
    }
}

fn is_user_launch_agent_loaded(uid: u32, label: &str) -> bool {
    let target = format!("gui/{uid}/{label}");
    Command::new("/bin/launchctl")
        .args(["print", &target])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn bootout_and_bootstrap_user_agent(uid: u32, label: &str, plist_path: &str) {
    if !Path::new(plist_path).is_file() {
        return;
    }
    let domain = format!("gui/{uid}");
    let target = format!("{domain}/{label}");
    let _ = Command::new("/bin/launchctl")
        .args(["bootout", &target])
        .status();
    // Wait up to 3s for legacy monolithic `RustDesk --server` to exit cleanly
    // before bootstrapping the Phase 2 LaunchAgent.
    for _ in 0..15 {
        if !is_user_launch_agent_loaded(uid, label) {
            break;
        }
        std::thread::sleep(Duration::from_millis(200));
    }
    let _ = Command::new("/bin/launchctl")
        .args(["enable", &target])
        .status();
    let st = Command::new("/bin/launchctl")
        .args(["bootstrap", &domain, plist_path])
        .status();
    if st.map(|s| s.success()).unwrap_or(false) {
        // `RunAtLoad=true` + `KeepAlive=true` already started the fresh job;
        // do not immediately `kickstart -k` and kill it mid-startup.
        return;
    }
    std::thread::sleep(Duration::from_millis(500));
    let st2 = Command::new("/bin/launchctl")
        .args(["bootstrap", &domain, plist_path])
        .status();
    if !st2.map(|s| s.success()).unwrap_or(false) {
        let _ = Command::new("/bin/launchctl")
            .args(["kickstart", "-k", &target])
            .status();
    }
}

fn loginwindow_launchctl(args: &[&str]) -> bool {
    Command::new("/bin/launchctl")
        .args(args)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .is_ok_and(|status| status.success())
}

fn reload_loginwindow_agent_plist(bundle: &Path) {
    let plist = plists::AGENT_PLIST_PATH;
    if !Path::new(plist).is_file() || is_stop_service_enabled_for_home("/var/root") {
        return;
    }
    let target = format!("user/0/{}", plists::AGENT_LABEL);
    let system = format!("system/{}", plists::AGENT_LABEL);
    // A loaded job can still name the removed legacy binary even with no running PID.
    loginwindow_launchctl(&["bootout", &target]);
    loginwindow_launchctl(&["bootout", &system]);
    loginwindow_launchctl(&["unload", "-S", "LoginWindow", plist]);
    for _ in 0..10 {
        if !loginwindow_launchctl(&["print", &target])
            && !loginwindow_launchctl(&["print", &system])
        {
            break;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    let legacy = bundle.join("Contents/MacOS/kapidesk-agent");
    if let Some(pid) = power::find_user_proc_by_exact_path(0, &legacy) {
        terminate_hung_loginwindow_agent(pid, &legacy);
    }
    loginwindow_launchctl(&["enable", &target]);
    loginwindow_launchctl(&["enable", &system]);
    // A successful bootstrap already starts the job. Only kick an existing job as a fallback.
    if !loginwindow_launchctl(&["bootstrap", "loginwindow", plist])
        && !loginwindow_launchctl(&["load", "-S", "LoginWindow", plist])
        && !loginwindow_launchctl(&["kickstart", "-k", &target])
    {
        log::warn!("[watchdog] could not start the LoginWindow LaunchAgent");
    }
}

/// Automatically migrates legacy or older Phase 2 plists (e.g. when a user
/// upgrades via in-app DMG self-updater that swaps `/Applications/KapiDesk.app`
/// without rewriting launchd plists).
///
/// Safe & non-looping:
/// - Only runs as `root` when `/Library/LaunchDaemons/com.carriez.RustDesk_service.plist`
///   already exists (never reinstalls a service the user explicitly uninstalled).
/// - Respects `stop-service=Y` (updates on-disk plists without starting services).
/// - Never triggers repeated daemon reloads (only reloads daemon on next reboot/update;
///   reloads user LaunchAgent once when `agent.plist` lacked required Phase 2 keys).
/// Returns true when a GUI or LoginWindow agent reload was attempted. Skipped
/// migrations (including ENOSPC) must preserve watchdog liveness timers.
fn auto_migrate_legacy_plists_if_needed(bundle: &Path) -> bool {
    if unsafe { libc::geteuid() } != 0
        || disk_log::is_disk_shedding()
        || !bundle.join("Contents/MacOS/kapidesk-server").is_file()
    {
        return false;
    }
    let daemon_path = Path::new(plists::DAEMON_PLIST_PATH);
    if !daemon_path.is_file() {
        return false;
    }
    let agent_path = Path::new(plists::AGENT_PLIST_PATH);
    let tray_path = Path::new(plists::TRAY_PLIST_PATH);

    let daemon_ok = plists::read_plist_bounded(daemon_path)
        .map(|s| plists::is_phase2_daemon_plist(&s, bundle))
        .unwrap_or(false);
    let agent_ok = plists::read_plist_bounded(agent_path)
        .map(|s| plists::is_phase2_agent_plist(&s, bundle))
        .unwrap_or(false);
    let tray_ok = plists::read_plist_bounded(tray_path)
        .map(|s| plists::is_phase2_tray_plist(&s, bundle))
        .unwrap_or(false);

    let console = power::console_user().filter(|u| {
        u.uid != 0 && !u.username.is_empty() && u.username != "root" && u.username != "loginwindow"
    });
    let removed_stale_user_plist = console
        .as_ref()
        .map(|u| plists::remove_stale_user_agent_plist(&u.home_dir, u.uid))
        .unwrap_or(false);

    // The updater may already have replaced the plist while launchd still
    // has the old LoginWindow job loaded.
    let legacy_loginwindow = console.is_none()
        && agent_ok
        && resolve_loginwindow_agent_pid_and_exe(&mut None, bundle)
            .is_some_and(|(_, exe)| exe.ends_with("kapidesk-agent"));
    if !daemon_ok || !agent_ok || !tray_ok || removed_stale_user_plist {
        log::warn!(
            "[migration] detected legacy/outdated launchd plists (daemon_ok={daemon_ok} agent_ok={agent_ok} tray_ok={tray_ok} stale_user_removed={removed_stale_user_plist}); migrating atomically"
        );
        if let Err(err) = plists::write_all_plists_for_bundle(bundle) {
            log::error!("[migration] failed writing Phase 2 plists: {err:#}");
            return false;
        }
    }

    let mut reloaded_agent = false;
    if let Some(u) = console {
        if !is_stop_service_enabled_for_home(&u.home_dir) {
            if !agent_ok || removed_stale_user_plist {
                bootout_and_bootstrap_user_agent(
                    u.uid,
                    plists::AGENT_LABEL,
                    plists::AGENT_PLIST_PATH,
                );
                reloaded_agent = true;
            }
            if !tray_ok {
                bootout_and_bootstrap_user_agent(
                    u.uid,
                    plists::TRAY_LABEL,
                    plists::TRAY_PLIST_PATH,
                );
            }
        }
    } else if (!agent_ok || legacy_loginwindow) && !is_stop_service_enabled_for_home("/var/root") {
        reload_loginwindow_agent_plist(bundle);
        reloaded_agent = true;
    }

    if !daemon_ok {
        log::info!(
            "[migration] daemon.plist upgraded on disk (active daemon remains healthy until next reboot/update)"
        );
    }
    reloaded_agent
}

fn active_agent_executable(bundle: &Path) -> PathBuf {
    let macos = bundle.join("Contents/MacOS");
    let server = macos.join("kapidesk-server");
    if server.is_file() {
        server
    } else {
        macos.join("kapidesk-agent")
    }
}

fn resolve_agent_pid_fast(
    cached_pid: &mut Option<u32>,
    uid: u32,
    agent_exe: &Path,
) -> Option<u32> {
    if let Some(pid) = *cached_pid {
        if power::pid_matches_exact_path(pid, uid, agent_exe) {
            return Some(pid);
        }
    }
    let found = power::find_user_proc_by_exact_path(uid, agent_exe);
    *cached_pid = found;
    found
}

fn resolve_bundle_host(
    cached: &mut Option<u32>,
    uid: u32,
    bundle: &Path,
) -> Option<(u32, PathBuf)> {
    let dir = bundle.join("Contents/MacOS");
    for name in ["kapidesk-server", "kapidesk-agent"] {
        let exe = dir.join(name);
        if let Some(pid) = resolve_agent_pid_fast(cached, uid, &exe) {
            return Some((pid, exe));
        }
    }
    None
}

fn resolve_loginwindow_agent_pid_and_exe(
    cached: &mut Option<u32>,
    bundle: &Path,
) -> Option<(u32, PathBuf)> {
    resolve_bundle_host(cached, 0, bundle)
}

#[derive(Debug, PartialEq, Eq)]
enum LoginWindowAction {
    Noop,
    Monitor,
    Migrate,
    RecoverMissing,
}

fn decide_loginwindow_action(
    running_exe: Option<&Path>,
    plist_exists: bool,
    plist_current: bool,
    stop_service: bool,
    ready: bool,
) -> LoginWindowAction {
    match running_exe {
        _ if stop_service => LoginWindowAction::Noop,
        Some(exe) if ready && exe.ends_with("kapidesk-agent") => LoginWindowAction::Migrate,
        Some(_) => LoginWindowAction::Monitor,
        None if !ready => LoginWindowAction::Noop,
        None if !plist_exists || !plist_current => LoginWindowAction::Migrate,
        None => LoginWindowAction::RecoverMissing,
    }
}

fn should_audit_loginwindow_plist(agent_exists: bool, daemon_exists: bool) -> bool {
    agent_exists || daemon_exists
}

#[derive(Default)]
struct LoginWindowPlist {
    exists: bool,
    current: bool,
    stopped: bool,
}

fn run_loginwindow_action(
    action: LoginWindowAction,
    plist: LoginWindowPlist,
    missing_tracker: Option<&mut WatchdogTracker>,
    now: Instant,
    migrate: impl FnOnce() -> bool,
    reload: impl FnOnce(),
) -> bool {
    let migrated = match action {
        // Migration owns its reload. A skipped migration may leave RustDesk --server running.
        LoginWindowAction::Migrate => migrate(),
        LoginWindowAction::RecoverMissing
            if missing_tracker.is_some() && plist.exists && plist.current && !plist.stopped =>
        {
            reload();
            false
        }
        _ => return false,
    };
    if let Some(tracker) = missing_tracker {
        tracker.record_action(now);
    }
    migrated
}

fn spawn_headless_watchdog(
    heartbeats: Arc<HeartbeatRegistry>,
    xpc_server: Option<Arc<XpcMachServer>>,
) {
    let _ = std::thread::Builder::new()
        .name("kapidesk-daemon-watchdog".to_owned())
        .spawn(move || {
            power::elevate_current_thread_qos();
            let bundle = plists::active_app_bundle();
            // Run initial plist migration inside the watchdog thread AFTER the
            // daemon XPC MachService is already bound so migration never delays
            // XPC check-in or agent root-sync startup.
            auto_migrate_legacy_plists_if_needed(&bundle);

            let tray_exe = bundle.join("Contents/MacOS/kapidesk-tray");

            let mut agent_tracker = WatchdogTracker::new(15);
            let mut hung_tracker = WatchdogTracker::new(30);
            let mut tray_tracker = WatchdogTracker::new(20);
            let mut loginwindow_hung_tracker = WatchdogTracker::new(30);
            let mut loginwindow_missing_tracker = WatchdogTracker::new(15);

            let mut tracked_gui_uid: Option<u32> = None;
            let mut cached_gui_agent_pid: Option<u32> = None;
            let mut cached_gui_tray_pid: Option<u32> = None;
            let mut gui_agent_first_seen: Option<(u32, Instant)> = None;
            let mut cached_stop_service: Option<(u32, Instant, bool)> = None;
            let mut last_plist_audit: Option<Instant> = None;

            let mut cached_lw_agent_pid: Option<u32> = None;
            let mut lw_agent_first_seen: Option<(u32, Instant)> = None;
            let mut cached_lw_stop_service: Option<(Instant, bool)> = None;
            let mut suppress_hung_until: Option<Instant> = None;
            let mut logged_xpc_degraded = false;

            loop {
                let before_sleep = Instant::now();
                std::thread::sleep(WATCHDOG_POLL_INTERVAL);
                let now = Instant::now();

                let xpc_listener_alive = xpc_server.as_ref().is_some_and(|s| s.is_alive());
                if !xpc_listener_alive {
                    // Never execute heartbeat-absence kills when the daemon's own
                    // XPC MachService listener failed check-in or was invalidated.
                    gui_agent_first_seen = None;
                    lw_agent_first_seen = None;
                    if !logged_xpc_degraded {
                        logged_xpc_degraded = true;
                        log::warn!(
                            "[watchdog] daemon XPC MachService listener inactive; disabling heartbeat hung-kills (PID-existence watchdog remains active)"
                        );
                    }
                } else if logged_xpc_degraded {
                    logged_xpc_degraded = false;
                }

                // If the watchdog thread itself was starved/paused by an OS-wide
                // stall (sleep > 30s for a 10s interval), give the host
                // a 30s grace window to emit a fresh heartbeat before judging it hung.
                if now.saturating_duration_since(before_sleep) >= WATCHDOG_STALL_GUARD_SLEEP {
                    suppress_hung_until = Some(now + Duration::from_secs(30));
                    log::info!(
                        "[watchdog] detected host scheduling stall; deferring hung-agent check for 30s"
                    );
                }

                let hung_check_allowed = suppress_hung_until.map_or(true, |until| now >= until);

                let agent_exe = active_agent_executable(&bundle);
                let console = power::console_user();
                let active_gui = console.filter(|u| {
                    u.uid != 0
                        && !u.username.is_empty()
                        && u.username != "root"
                        && u.username != "loginwindow"
                });

                // Pre-login LoginWindow mode: monitor `uid == 0` host liveness
                // so a rebooted unattended Mac never stays silently hung at LoginWindow.
                let Some(console) = active_gui else {
                    if tracked_gui_uid.take().is_some() {
                        last_plist_audit = None;
                    }
                    cached_gui_agent_pid = None;
                    cached_gui_tray_pid = None;
                    gui_agent_first_seen = None;

                    let running = resolve_loginwindow_agent_pid_and_exe(&mut cached_lw_agent_pid, &bundle);
                    let ready = if running.is_some() {
                        loginwindow_missing_tracker.note_healthy();
                        agent_exe.ends_with("kapidesk-server") && last_plist_audit.map_or(true, |ts| {
                            now.saturating_duration_since(ts) >= WATCHDOG_DISK_RECHECK_INTERVAL
                        })
                    } else {
                        loginwindow_missing_tracker.healthy_since = None;
                        lw_agent_first_seen = None;
                        cached_lw_stop_service = None;
                        loginwindow_missing_tracker.ready_for_action(now)
                    };
                    let plist = if running.is_none() && ready {
                        let path = Path::new(plists::AGENT_PLIST_PATH);
                        let exists = path.is_file();
                        if !should_audit_loginwindow_plist(
                            exists,
                            Path::new(plists::DAEMON_PLIST_PATH).is_file(),
                        ) {
                            continue;
                        }
                        let current = exists && plists::read_plist_bounded(path)
                            .is_some_and(|s| plists::is_phase2_agent_plist(&s, &bundle));
                        LoginWindowPlist {
                            exists,
                            current,
                            stopped: is_stop_service_enabled_for_home("/var/root"),
                        }
                    } else {
                        LoginWindowPlist::default()
                    };
                    let action = decide_loginwindow_action(
                        running.as_ref().map(|(_, exe)| exe.as_path()),
                        plist.exists,
                        plist.current,
                        plist.stopped,
                        ready,
                    );
                    if matches!(action, LoginWindowAction::Migrate | LoginWindowAction::RecoverMissing) {
                        last_plist_audit = Some(now);
                        let migrated = run_loginwindow_action(
                            action,
                            plist,
                            running.is_none().then_some(&mut loginwindow_missing_tracker),
                            now,
                            || auto_migrate_legacy_plists_if_needed(&bundle),
                            || reload_loginwindow_agent_plist(&bundle),
                        );
                        if migrated {
                            cached_lw_agent_pid = None;
                            lw_agent_first_seen = None;
                            cached_lw_stop_service = None;
                            continue;
                        }
                    }
                    if let Some((lw_pid, running_exe)) = running {
                        let first_seen = match lw_agent_first_seen {
                            Some((p, ts)) if p == lw_pid => ts,
                            _ => {
                                lw_agent_first_seen = Some((lw_pid, now));
                                now
                            }
                        };
                        let hb = heartbeats.get(0, lw_pid);
                        let stop_svc = if let Some(rec) = hb
                            .as_ref()
                            .filter(|r| now.saturating_duration_since(r.last_seen) < WATCHDOG_DISK_RECHECK_INTERVAL)
                        {
                            rec.stop_service
                        } else if let Some((ts, v)) = cached_lw_stop_service {
                            if now.saturating_duration_since(ts) < WATCHDOG_DISK_RECHECK_INTERVAL {
                                v
                            } else {
                                let fresh = is_stop_service_enabled_for_home("/var/root");
                                cached_lw_stop_service = Some((now, fresh));
                                fresh
                            }
                        } else {
                            let fresh = is_stop_service_enabled_for_home("/var/root");
                            cached_lw_stop_service = Some((now, fresh));
                            fresh
                        };
                        if !stop_svc && hung_check_allowed {
                            match evaluate_agent_liveness(
                                xpc_listener_alive,
                                lw_pid,
                                first_seen,
                                hb.as_ref(),
                                now,
                            ) {
                                AgentHealthDecision::Healthy => loginwindow_hung_tracker.note_healthy(),
                                AgentHealthDecision::StartupGrace
                                | AgentHealthDecision::XpcUnavailable => {}
                                AgentHealthDecision::Hung { stale_secs } => {
                                    if loginwindow_hung_tracker.ready_for_action(now) {
                                        // Re-verify stop-service from disk right before killing.
                                        if is_stop_service_enabled_for_home("/var/root") {
                                            cached_lw_stop_service = Some((now, true));
                                            continue;
                                        }
                                        log::warn!(
                                            "[watchdog] LoginWindow host pid={} unresponsive for {}s; restarting (next backoff {}s)",
                                            lw_pid,
                                            stale_secs,
                                            loginwindow_hung_tracker.backoff_secs
                                        );
                                        heartbeats.clear(0, lw_pid);
                                        terminate_hung_loginwindow_agent(lw_pid, &running_exe);
                                        cached_lw_agent_pid = None;
                                        lw_agent_first_seen = None;
                                        loginwindow_hung_tracker.record_action(now);
                                    }
                                }
                            }
                        }
                    }
                    continue;
                };

                // Reset LoginWindow tracking when a GUI user is logged in.
                cached_lw_agent_pid = None;
                lw_agent_first_seen = None;
                cached_lw_stop_service = None;

                if tracked_gui_uid != Some(console.uid) {
                    loginwindow_missing_tracker = WatchdogTracker::new(15);
                    tracked_gui_uid = Some(console.uid);
                    cached_gui_agent_pid = None;
                    cached_gui_tray_pid = None;
                    gui_agent_first_seen = None;
                    cached_stop_service = None;
                    last_plist_audit = None;
                    // Fast User Switching: do not carry previous user's backoff onto the new user.
                    agent_tracker = WatchdogTracker::new(15);
                    hung_tracker = WatchdogTracker::new(30);
                    tray_tracker = WatchdogTracker::new(20);
                }

                // Fast-path 0-scan exact-inode check for the active host FIRST so
                // heartbeat lookup is strictly bound to `(console.uid, running_pid)`.
                let agent_pid_opt =
                    resolve_agent_pid_fast(&mut cached_gui_agent_pid, console.uid, &agent_exe);
                let hb = agent_pid_opt.and_then(|pid| heartbeats.get(console.uid, pid));

                // Resolve `stop-service` without hitting disk every 10s:
                // prefer fresh XPC heartbeat state, falling back to a 60s disk cache.
                let stop_service = if let Some(rec) = hb
                    .as_ref()
                    .filter(|r| now.saturating_duration_since(r.last_seen) < WATCHDOG_DISK_RECHECK_INTERVAL)
                {
                    rec.stop_service
                } else if let Some((u, ts, v)) = cached_stop_service {
                    if u == console.uid && now.saturating_duration_since(ts) < WATCHDOG_DISK_RECHECK_INTERVAL {
                        v
                    } else {
                        let fresh = is_stop_service_enabled_for_home(&console.home_dir);
                        cached_stop_service = Some((console.uid, now, fresh));
                        fresh
                    }
                } else {
                    let fresh = is_stop_service_enabled_for_home(&console.home_dir);
                    cached_stop_service = Some((console.uid, now, fresh));
                    fresh
                };

                if stop_service {
                    continue;
                }

                // Audit stale per-user plists & Phase 2 plist integrity every 60s
                // (or immediately whenever the agent is missing). Only reset liveness
                // tracking if migration actually reloaded the agent (never on ENOSPC).
                let need_plist_audit = agent_pid_opt.is_none()
                    || last_plist_audit
                        .map_or(true, |ts| now.saturating_duration_since(ts) >= WATCHDOG_DISK_RECHECK_INTERVAL);
                if need_plist_audit {
                    last_plist_audit = Some(now);
                    if plists::remove_stale_user_agent_plist(&console.home_dir, console.uid) {
                        log::warn!(
                            "[watchdog] removed stale per-user LaunchAgent plist for uid={}; reloading Phase 2 agent",
                            console.uid
                        );
                        bootout_and_bootstrap_user_agent(
                            console.uid,
                            plists::AGENT_LABEL,
                            plists::AGENT_PLIST_PATH,
                        );
                        cached_gui_agent_pid = None;
                        gui_agent_first_seen = None;
                        continue;
                    }

                    let agent_plist_content =
                        plists::read_plist_bounded(Path::new(plists::AGENT_PLIST_PATH));
                    let targets_headless = agent_plist_content
                        .as_deref()
                        .map(|s| plists::is_agent_plist_targeting_headless(s, &bundle))
                        .unwrap_or(false);
                    let agent_plist_is_phase2 = agent_plist_content
                        .as_deref()
                        .map(|s| plists::is_phase2_agent_plist(s, &bundle))
                        .unwrap_or(false);
                    if !agent_plist_is_phase2 {
                        if auto_migrate_legacy_plists_if_needed(&bundle) {
                            cached_gui_agent_pid = None;
                            gui_agent_first_seen = None;
                            continue;
                        }
                        // If the on-disk plist still points at legacy `RustDesk --server`
                        // and migration was skipped/failed (e.g. disk shedding), do NOT
                        // fall through into `agent_pid_opt == None` and kill-loop the legacy server.
                        if !targets_headless {
                            continue;
                        }
                        // The old LaunchAgent can still be serving during ENOSPC or a
                        // failed migration. Never boot it out just because the new
                        // executable has already arrived in the bundle.
                        if agent_pid_opt.is_none()
                            && agent_exe.ends_with("kapidesk-server")
                            && power::find_user_proc_by_exact_path(
                                console.uid, &bundle.join("Contents/MacOS/kapidesk-agent"),
                            ).is_some()
                        {
                            continue;
                        }
                    }
                }

                match agent_pid_opt {
                    None => {
                        gui_agent_first_seen = None;
                        // Re-verify `stop-service` from disk before restarting a missing agent.
                        if is_stop_service_enabled_for_home(&console.home_dir) {
                            cached_stop_service = Some((console.uid, now, true));
                            continue;
                        }
                        if is_user_launch_agent_loaded(console.uid, plists::AGENT_LABEL)
                            && agent_tracker.ready_for_action(now)
                        {
                            log::warn!(
                                "[watchdog] gui/{}/{} loaded without host; re-bootstrapping plist (next backoff {}s)",
                                console.uid,
                                plists::AGENT_LABEL,
                                agent_tracker.backoff_secs
                            );
                            bootout_and_bootstrap_user_agent(
                                console.uid,
                                plists::AGENT_LABEL,
                                plists::AGENT_PLIST_PATH,
                            );
                            agent_tracker.record_action(now);
                            continue;
                        }
                        agent_tracker.tick(
                            false,
                            plists::AGENT_LABEL,
                            console.uid,
                            plists::AGENT_PLIST_PATH,
                        );
                    }
                    Some(agent_pid) => {
                        agent_tracker.note_healthy();
                        let first_seen = match gui_agent_first_seen {
                            Some((p, ts)) if p == agent_pid => ts,
                            _ => {
                                gui_agent_first_seen = Some((agent_pid, now));
                                now
                            }
                        };
                        if hung_check_allowed {
                            match evaluate_agent_liveness(
                                xpc_listener_alive,
                                agent_pid,
                                first_seen,
                                hb.as_ref(),
                                now,
                            ) {
                                AgentHealthDecision::Healthy => hung_tracker.note_healthy(),
                                AgentHealthDecision::StartupGrace
                                | AgentHealthDecision::XpcUnavailable => {}
                                AgentHealthDecision::Hung { stale_secs } => {
                                    if hung_tracker.ready_for_action(now) {
                                        // Re-verify stop-service from disk right before killing.
                                        if is_stop_service_enabled_for_home(&console.home_dir) {
                                            cached_stop_service = Some((console.uid, now, true));
                                            continue;
                                        }
                                        log::warn!(
                                            "[watchdog] host pid={} uid={} unresponsive (no heartbeat advance for {}s); force-restarting via launchctl kickstart -k (next backoff {}s)",
                                            agent_pid,
                                            console.uid,
                                            stale_secs,
                                            hung_tracker.backoff_secs
                                        );
                                        heartbeats.clear(console.uid, agent_pid);
                                        force_restart_user_launch_agent(
                                            console.uid,
                                            plists::AGENT_LABEL,
                                            plists::AGENT_PLIST_PATH,
                                        );
                                        cached_gui_agent_pid = None;
                                        gui_agent_first_seen = None;
                                        hung_tracker.record_action(now);
                                    }
                                }
                            }
                        }
                    }
                }

                // Fast-path exact-inode check with backoff for isolated `kapidesk-tray`
                if Path::new(plists::TRAY_PLIST_PATH).is_file() {
                    let tray_alive =
                        resolve_agent_pid_fast(&mut cached_gui_tray_pid, console.uid, &tray_exe)
                            .is_some();
                    tray_tracker.tick(
                        tray_alive,
                        plists::TRAY_LABEL,
                        console.uid,
                        plists::TRAY_PLIST_PATH,
                    );
                }
            }
        });
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() > 1 && args[1] == "--write-plists" {
        if let Err(err) = plists::write_all_plists() {
            eprintln!("Failed to write Phase 2 plists: {err:#}");
            std::process::exit(1);
        }
        std::process::exit(0);
    }

    power::elevate_process_priority();
    let _ = sodiumoxide::init();
    common_shim::load_custom_client();
    disk_log::init_bounded_disk_log("service");
    let _ = std::thread::Builder::new()
        .name("kapidesk-daemon-housekeeping".to_owned())
        .spawn(|| {
            if !disk_log::is_disk_shedding() {
                let _ = disk_log::cleanup_stale_config_temp_files_default();
            }
        });

    log::info!(
        "[kapidesk-daemon] starting pure-headless root daemon pid={} uid={}",
        std::process::id(),
        unsafe { libc::geteuid() }
    );

    let heartbeats = Arc::new(HeartbeatRegistry::default());

    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("kapidesk-daemon-rt")
        .on_thread_start(|| {
            power::elevate_current_thread_qos();
        })
        .enable_all()
        .build()
        .expect("failed to create tokio runtime for kapidesk-daemon");

    rt.block_on(async move {
        let (tx, mut xpc_rx) = tokio::sync::mpsc::unbounded_channel();
        let service_name = kapidesk_xpc::active_daemon_mach_service();
        let xpc_guard = match XpcMachServer::start_mach_service(
            &service_name,
            Arc::new(DaemonXpcHandler {
                ipc_tx: tx,
                heartbeats: heartbeats.clone(),
            }),
        ) {
            Ok(server) => {
                log::info!("[xpc-daemon] MachService '{}' initialized", service_name);
                tokio::spawn(async move {
                    while let Some(std_stream) = xpc_rx.recv().await {
                        if let Ok(tokio_stream) = tokio::net::UnixStream::from_std(std_stream) {
                            tokio::spawn(control_plane::serve_daemon_sync_only_ipc_stream(
                                tokio_stream,
                            ));
                        }
                    }
                });
                Some(Arc::new(server))
            }
            Err(err) => {
                log::warn!("[xpc-daemon] MachService unavailable: {err}");
                None
            }
        };

        // Start watchdog AFTER XPC MachService is bound and share live listener state
        // so heartbeat-absence kills are disabled if XPC check-in failed/invalidated.
        spawn_headless_watchdog(heartbeats.clone(), xpc_guard.clone());

        control_plane::run_legacy_unix_ipc_loop("_service".to_owned(), true).await;
        drop(xpc_guard);
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loginwindow_migration_backs_off_without_a_fallback_reload() {
        for success in [false, true] {
            let mut tracker = WatchdogTracker::new(15);
            let now = Instant::now();
            let mut attempted = false;
            let reset = run_loginwindow_action(
                LoginWindowAction::Migrate,
                LoginWindowPlist {
                    exists: true,
                    ..Default::default()
                },
                Some(&mut tracker),
                now,
                || {
                    attempted = true;
                    success
                },
                || panic!("migration must never fall through to reload"),
            );
            assert!(attempted);
            assert_eq!(reset, success);
            assert!(!tracker.ready_for_action(now));
            assert!(tracker.ready_for_action(now + Duration::from_secs(15)));
        }
    }

    #[test]
    fn loginwindow_recovery_only_reloads_a_current_enabled_plist() {
        for (exists, current, stopped, expected) in [
            (true, true, false, 1),
            (false, true, false, 0),
            (true, false, false, 0),
            (true, true, true, 0),
        ] {
            let mut tracker = WatchdogTracker::new(15);
            let now = Instant::now();
            let mut reloads = 0;
            assert!(!run_loginwindow_action(
                LoginWindowAction::RecoverMissing,
                LoginWindowPlist {
                    exists,
                    current,
                    stopped
                },
                Some(&mut tracker),
                now,
                || panic!("recovery must not migrate"),
                || reloads += 1,
            ));
            assert_eq!(reloads, expected);
            assert_eq!(tracker.ready_for_action(now), expected == 0);
        }
    }

    #[test]
    fn absent_loginwindow_plist_is_migrated_unless_service_is_stopped() {
        use LoginWindowAction::*;
        assert!(!should_audit_loginwindow_plist(false, false));
        assert!(should_audit_loginwindow_plist(false, true));
        assert_eq!(
            decide_loginwindow_action(None, false, false, false, true),
            Migrate
        );
        assert_eq!(
            decide_loginwindow_action(None, false, false, true, true),
            Noop
        );
    }

    #[test]
    fn missing_loginwindow_host_recovers_even_with_a_current_plist() {
        use LoginWindowAction::*;
        assert_eq!(
            decide_loginwindow_action(None, true, true, false, true),
            RecoverMissing
        );
        assert_eq!(
            decide_loginwindow_action(None, true, true, true, true),
            Noop
        );
        assert_eq!(
            decide_loginwindow_action(None, true, true, false, false),
            Noop
        );
        assert_eq!(
            decide_loginwindow_action(None, true, false, false, true),
            Migrate
        );
    }

    #[test]
    fn loginwindow_migrates_legacy_and_monitors_native_hosts() {
        let legacy = Some(Path::new("Contents/MacOS/kapidesk-agent"));
        let native = Some(Path::new("Contents/MacOS/kapidesk-server"));
        for current in [false, true] {
            assert_eq!(
                decide_loginwindow_action(legacy, true, current, false, true),
                LoginWindowAction::Migrate
            );
            assert_eq!(
                decide_loginwindow_action(native, true, current, false, true),
                LoginWindowAction::Monitor
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn loginwindow_prefers_running_native_host_but_finds_legacy_during_upgrade() {
        use std::{fs, os::unix::fs::symlink};

        let bundle =
            std::env::temp_dir().join(format!("kapi-loginwindow-{}", uuid::Uuid::new_v4()));
        let dir = bundle.join("Contents/MacOS");
        fs::create_dir_all(&dir).unwrap();
        let legacy = dir.join("kapidesk-agent");
        let native = dir.join("kapidesk-server");
        let exe = std::env::current_exe().unwrap();
        let uid = unsafe { libc::geteuid() };
        let pid = std::process::id();
        let mut cached = Some(pid);
        // Exercise the real inode and uid checks without bootstrapping a root job.
        symlink(&exe, &legacy).unwrap();
        fs::write(&native, b"installed but not running").unwrap();
        assert_eq!(
            resolve_bundle_host(&mut cached, uid, &bundle),
            Some((pid, legacy))
        );
        fs::remove_file(&native).unwrap();
        symlink(&exe, &native).unwrap();
        assert_eq!(
            resolve_bundle_host(&mut cached, uid, &bundle),
            Some((pid, native.clone()))
        );
        let loginwindow = resolve_loginwindow_agent_pid_and_exe(&mut cached, &bundle);
        assert_eq!(loginwindow, (uid == 0).then_some((pid, native)));
        fs::remove_dir_all(bundle).unwrap();
    }

    #[test]
    fn watchdog_switches_target_when_native_binary_arrives() {
        let bundle = std::env::temp_dir().join(format!("kapi-watchdog-{}", uuid::Uuid::new_v4()));
        let macos = bundle.join("Contents/MacOS");
        std::fs::create_dir_all(&macos).unwrap();
        let legacy = macos.join("kapidesk-agent");
        let server = macos.join("kapidesk-server");
        std::fs::write(&legacy, b"").unwrap();
        assert_eq!(active_agent_executable(&bundle), legacy);
        std::fs::write(&server, b"").unwrap();
        assert_eq!(active_agent_executable(&bundle), server);
        let mut cached = Some(std::process::id());
        let uid = unsafe { libc::geteuid() };
        assert_eq!(resolve_agent_pid_fast(&mut cached, uid, &server), None);
        std::fs::remove_dir_all(bundle).unwrap();
    }

    #[test]
    fn liveness_allows_startup_grace_and_catches_never_beating_hung_agent() {
        let t0 = Instant::now();
        // Just started: grace period
        assert_eq!(
            evaluate_agent_liveness(true, 100, t0, None, t0 + Duration::from_secs(20)),
            AgentHealthDecision::StartupGrace
        );
        // 50s in, still below 75s stale threshold
        assert_eq!(
            evaluate_agent_liveness(true, 100, t0, None, t0 + Duration::from_secs(50)),
            AgentHealthDecision::StartupGrace
        );
        // 80s in with zero heartbeats -> hung on startup
        assert_eq!(
            evaluate_agent_liveness(true, 100, t0, None, t0 + Duration::from_secs(80)),
            AgentHealthDecision::Hung { stale_secs: 80 }
        );
        // When daemon's own XPC listener is down/invalidated, never return Hung
        assert_eq!(
            evaluate_agent_liveness(false, 100, t0, None, t0 + Duration::from_secs(500)),
            AgentHealthDecision::XpcUnavailable
        );
    }

    #[test]
    fn liveness_detects_frozen_seq_and_honors_active_session_extended_grace() {
        let reg = HeartbeatRegistry::default();
        let t0 = Instant::now();
        reg.record(501, 200, 1, 1, 0, false, t0 + Duration::from_secs(10));
        reg.record(501, 200, 2, 1, 0, false, t0 + Duration::from_secs(25));
        let hb = reg.get(501, 200);
        assert_eq!(
            evaluate_agent_liveness(true, 200, t0, hb.as_ref(), t0 + Duration::from_secs(40)),
            AgentHealthDecision::Healthy
        );

        // Same frozen seq=2 arriving again must NOT reset `last_seq_advance`
        reg.record(501, 200, 2, 1, 0, false, t0 + Duration::from_secs(105));
        let hb_frozen = reg.get(501, 200);
        assert_eq!(
            evaluate_agent_liveness(true, 200, t0, hb_frozen.as_ref(), t0 + Duration::from_secs(105)),
            AgentHealthDecision::Hung { stale_secs: 80 }
        );

        // Active remote session gets extended 150s threshold before force-restart
        reg.record(501, 200, 3, 1, 1, false, t0 + Duration::from_secs(110));
        let hb_active = reg.get(501, 200);
        assert_eq!(
            evaluate_agent_liveness(true, 200, t0, hb_active.as_ref(), t0 + Duration::from_secs(200)),
            AgentHealthDecision::Healthy
        );
        assert_eq!(
            evaluate_agent_liveness(true, 200, t0, hb_active.as_ref(), t0 + Duration::from_secs(265)),
            AgentHealthDecision::Hung { stale_secs: 155 }
        );
    }

    #[test]
    fn liveness_isolates_concurrent_pids_under_same_uid_and_rejects_mismatched_pid_rpc() {
        let reg = HeartbeatRegistry::default();
        let t0 = Instant::now();
        // Production PID 1000 is healthy; a second PID 2000 under same uid 501 sends heartbeats.
        reg.record(501, 1000, 5, 1, 1, false, t0 + Duration::from_secs(10));
        reg.record(501, 2000, 1, 1, 0, false, t0 + Duration::from_secs(12));
        // PID 1000's entry must remain intact and healthy (never clobbered by PID 2000).
        let hb1000 = reg.get(501, 1000);
        assert_eq!(
            evaluate_agent_liveness(true, 1000, t0, hb1000.as_ref(), t0 + Duration::from_secs(20)),
            AgentHealthDecision::Healthy
        );
        // New PID 1001 with no entry yet enters StartupGrace.
        assert_eq!(
            evaluate_agent_liveness(
                true,
                1001,
                t0 + Duration::from_secs(100),
                reg.get(501, 1001).as_ref(),
                t0 + Duration::from_secs(115)
            ),
            AgentHealthDecision::StartupGrace
        );

        // Verify DaemonXpcHandler::on_rpc rejects spoofed agent_pid.
        let (tx, _rx) = tokio::sync::mpsc::unbounded_channel();
        let handler = DaemonXpcHandler {
            ipc_tx: tx,
            heartbeats: Arc::new(HeartbeatRegistry::default()),
        };
        let self_pid = std::process::id() as i32;
        let self_uid = unsafe { libc::geteuid() };
        let spoof_res = handler.on_rpc(
            PeerCredentials {
                euid: self_uid,
                pid: self_pid,
            },
            XpcRpcRequest::AgentHeartbeat {
                agent_pid: (self_pid as u32).saturating_add(1),
                console_uid: self_uid,
                event_loop_seq: 1,
                online_state: 1,
                active_sessions: 0,
                stop_service: false,
            },
        );
        assert!(spoof_res.is_err(), "spoofed agent_pid must be rejected");
    }
}

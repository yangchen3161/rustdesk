//! `kapidesk-daemon`: Pure-headless macOS root LaunchDaemon.
//!
//! - Zero AppKit / Cocoa / Flutter / VideoToolbox / ScreenCaptureKit linkage
//! - Supports `--write-plists` (writes Phase 2 daemon, agent, and tray plists)
//! - Runs 0-fork exact-inode watchdog monitoring `kapidesk-agent` and `kapidesk-tray`
//!   with exponential backoff
//! - Registers privileged MachServices/XPC (`work.kapi.kapidesk.daemon`) + legacy
//!   `_service` SyncConfig-only IPC with same-bundle executable verification

use std::{
    fs::OpenOptions,
    io::Read,
    os::unix::{fs::OpenOptionsExt, net::UnixStream as StdUnixStream},
    path::Path,
    process::Command,
    sync::Arc,
    time::{Duration, Instant},
};

use hbb_common::{log, sodiumoxide, tokio};
use kapidesk_headless::{common_shim, control_plane, disk_log, plists, power};
use kapidesk_xpc::{
    PeerCredentials, XpcMachServer, XpcRpcReply, XpcRpcRequest, XpcRpcResponse, XpcServerHandler,
};

struct DaemonXpcHandler {
    ipc_tx: tokio::sync::mpsc::UnboundedSender<StdUnixStream>,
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
        if !power::is_peer_same_bundle_executable(
            peer.pid,
            control_plane::ALLOWED_BUNDLE_EXECUTABLES,
        ) {
            return Err(format!("unauthorized peer pid={}", peer.pid));
        }
        match req {
            XpcRpcRequest::Ping => Ok(XpcRpcReply::json_only(XpcRpcResponse::Pong {
                agent_pid: std::process::id(),
            })),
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
            return matches!(val, "Y" | "y" | "true" | "1");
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

struct WatchdogTracker {
    backoff_secs: u64,
    next_kick: Instant,
    healthy_since: Option<Instant>,
}

impl WatchdogTracker {
    fn new() -> Self {
        Self {
            backoff_secs: 20,
            next_kick: Instant::now(),
            healthy_since: None,
        }
    }

    fn tick(&mut self, alive: bool, label: &str, uid: u32, plist_path: &str) {
        if alive {
            if let Some(since) = self.healthy_since {
                if since.elapsed() >= Duration::from_secs(60) {
                    self.backoff_secs = 20;
                }
            } else {
                self.healthy_since = Some(Instant::now());
            }
            return;
        }
        self.healthy_since = None;
        let now = Instant::now();
        if now >= self.next_kick {
            log::warn!(
                "[watchdog] {} missing for uid={}; healing (next backoff {}s)",
                label,
                uid,
                self.backoff_secs
            );
            kick_user_launch_agent(uid, label, plist_path);
            self.next_kick = now + Duration::from_secs(self.backoff_secs);
            self.backoff_secs = (self.backoff_secs * 2).min(300);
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
    if !st.map(|s| s.success()).unwrap_or(false) {
        std::thread::sleep(Duration::from_millis(500));
        let st2 = Command::new("/bin/launchctl")
            .args(["bootstrap", &domain, plist_path])
            .status();
        if !st2.map(|s| s.success()).unwrap_or(false) {
            let _ = Command::new("/bin/launchctl")
                .args(["kickstart", "-k", &target])
                .status();
            return;
        }
    }
    let _ = Command::new("/bin/launchctl")
        .args(["kickstart", "-k", &target])
        .status();
}

/// Automatically migrates legacy pre-Phase-2 plists (e.g. when a user on
/// `kapi.29`/`kapi.30` upgrades via the older in-app DMG self-updater that
/// swaps `/Applications/KapiDesk.app` without rewriting launchd plists).
///
/// Safe & non-looping:
/// - Only runs as `root` when `/Library/LaunchDaemons/com.carriez.RustDesk_service.plist`
///   already exists (never reinstalls a service the user explicitly uninstalled).
/// - Respects `stop-service=Y` (updates on-disk plists without starting services).
/// - Never triggers repeated daemon reloads (only reloads daemon once when
///   `daemon.plist` itself lacked Phase 2 `kapidesk-daemon` + `MachServices`).
fn auto_migrate_legacy_plists_if_needed(bundle: &Path) {
    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    let daemon_path = Path::new(plists::DAEMON_PLIST_PATH);
    if !daemon_path.is_file() {
        return;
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

    if daemon_ok && agent_ok && tray_ok && !removed_stale_user_plist {
        return;
    }

    log::warn!(
        "[migration] detected legacy/incomplete Phase 2 plists (daemon_ok={daemon_ok} agent_ok={agent_ok} tray_ok={tray_ok} stale_user_removed={removed_stale_user_plist}); migrating atomically"
    );
    if let Err(err) = plists::write_all_plists_for_bundle(bundle) {
        log::error!("[migration] failed writing Phase 2 plists: {err:#}");
        return;
    }

    if let Some(u) = console {
        if !is_stop_service_enabled_for_home(&u.home_dir) {
            if !agent_ok || removed_stale_user_plist {
                bootout_and_bootstrap_user_agent(
                    u.uid,
                    plists::AGENT_LABEL,
                    plists::AGENT_PLIST_PATH,
                );
            }
            if !tray_ok {
                bootout_and_bootstrap_user_agent(
                    u.uid,
                    plists::TRAY_LABEL,
                    plists::TRAY_PLIST_PATH,
                );
            }
        }
    }

    if !daemon_ok {
        log::info!(
            "[migration] daemon.plist upgraded to Phase 2 on disk (active _service IPC fallback remains healthy until next reboot/update)"
        );
    }
}

fn spawn_headless_watchdog() {
    let _ = std::thread::Builder::new()
        .name("kapidesk-daemon-watchdog".to_owned())
        .spawn(|| {
            let bundle = plists::active_app_bundle();
            let agent_exe = bundle.join("Contents/MacOS/kapidesk-agent");
            let tray_exe = bundle.join("Contents/MacOS/kapidesk-tray");
            let mut agent_tracker = WatchdogTracker::new();
            let mut tray_tracker = WatchdogTracker::new();

            loop {
                std::thread::sleep(Duration::from_secs(20));
                let Some(console) = power::console_user() else {
                    continue;
                };
                if console.uid == 0
                    || console.username.is_empty()
                    || console.username == "root"
                    || console.username == "loginwindow"
                {
                    continue;
                }
                if is_stop_service_enabled_for_home(&console.home_dir) {
                    continue;
                }

                // Always remove any stale per-user `~/Library/LaunchAgents/com.carriez.RustDesk_server.plist`
                // (e.g. if daemon started at LoginWindow before user logged in) so it
                // cannot shadow `/Library/LaunchAgents/` and cause a watchdog kill-loop.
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
                    continue;
                }

                // Never enter a kill-loop if the on-disk agent plist is still legacy
                // (e.g. if a stale user plist or legacy upgrade survived); migrate first.
                let agent_plist_is_phase2 =
                    plists::read_plist_bounded(Path::new(plists::AGENT_PLIST_PATH))
                        .map(|s| plists::is_phase2_agent_plist(&s, &bundle))
                        .unwrap_or(false);
                if !agent_plist_is_phase2 {
                    auto_migrate_legacy_plists_if_needed(&bundle);
                    continue;
                }

                // 0-fork exact-inode check for pure-headless `kapidesk-agent`
                let agent_alive =
                    power::count_user_procs_by_exact_path(console.uid, &agent_exe) > 0;
                if !agent_alive
                    && is_user_launch_agent_loaded(console.uid, plists::AGENT_LABEL)
                    && Instant::now() >= agent_tracker.next_kick
                {
                    // Loaded job is not running `kapidesk-agent` (e.g. legacy job still registered
                    // under `com.carriez.RustDesk_server`); bootout & bootstrap cleanly under
                    // exponential backoff instead of `kickstart -k` which would keep restarting
                    // the legacy executable.
                    log::warn!(
                        "[watchdog] gui/{}/{} loaded without kapidesk-agent; re-bootstrapping Phase 2 plist (next backoff {}s)",
                        console.uid,
                        plists::AGENT_LABEL,
                        agent_tracker.backoff_secs
                    );
                    agent_tracker.healthy_since = None;
                    bootout_and_bootstrap_user_agent(
                        console.uid,
                        plists::AGENT_LABEL,
                        plists::AGENT_PLIST_PATH,
                    );
                    agent_tracker.next_kick =
                        Instant::now() + Duration::from_secs(agent_tracker.backoff_secs);
                    agent_tracker.backoff_secs = (agent_tracker.backoff_secs * 2).min(300);
                    continue;
                }
                agent_tracker.tick(
                    agent_alive,
                    plists::AGENT_LABEL,
                    console.uid,
                    plists::AGENT_PLIST_PATH,
                );

                // 0-fork exact-inode check with backoff for isolated `kapidesk-tray`
                if Path::new(plists::TRAY_PLIST_PATH).is_file() {
                    let tray_alive =
                        power::count_user_procs_by_exact_path(console.uid, &tray_exe) > 0;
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

    let _ = sodiumoxide::init();
    common_shim::load_custom_client();
    disk_log::init_bounded_disk_log("service");
    let _ = disk_log::cleanup_stale_config_temp_files_default();

    log::info!(
        "[kapidesk-daemon] starting pure-headless root daemon pid={} uid={}",
        std::process::id(),
        unsafe { libc::geteuid() }
    );

    auto_migrate_legacy_plists_if_needed(&plists::active_app_bundle());
    spawn_headless_watchdog();

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("failed to create tokio runtime for kapidesk-daemon");

    rt.block_on(async move {
        let (tx, mut xpc_rx) = tokio::sync::mpsc::unbounded_channel();
        let service_name = kapidesk_xpc::active_daemon_mach_service();
        let _xpc_guard = match XpcMachServer::start_mach_service(
            &service_name,
            Arc::new(DaemonXpcHandler { ipc_tx: tx }),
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
                Some(server)
            }
            Err(err) => {
                log::warn!("[xpc-daemon] MachService unavailable: {err}");
                None
            }
        };

        control_plane::run_legacy_unix_ipc_loop("_service".to_owned(), true).await;
    });
}

//! `kapidesk-agent`: Pure-headless macOS user LaunchAgent.
//!
//! - Zero AppKit / Cocoa / Flutter / VideoToolbox / ScreenCaptureKit linkage
//! - Physical footprint ~4–11 MB (target idle RSS < 12 MB)
//! - Elevates process disk I/O priority (`IOPOL_IMPORTANT`) and heartbeat thread
//!   QoS (`QOS_CLASS_USER_INTERACTIVE`) to survive heavy APFS/CPU/swap contention
//! - Runs `RendezvousMediator` + daemon XPC liveness heartbeats on a dedicated
//!   isolated OS thread & Tokio runtime completely decoupled from disk I/O and
//!   control-plane IPC
//! - Watches macOS IOKit system wake & SystemConfiguration IPv4/IPv6/DNS changes
//!   for immediate post-boot / post-sleep / VPN-switch online recovery
//! - Registers MachServices/XPC control plane (`work.kapi.kapidesk.agent`)
//!   with same-bundle binary + kernel EUID verification, surviving read-only/full `/tmp`
//! - Syncs user config to root `kapidesk-daemon` for LoginWindow unattended parity
//! - Spawns `/Applications/KapiDesk.app/Contents/MacOS/RustDesk --media-worker`
//!   strictly on demand for active remote sessions (inheriting `work.kapi.kapidesk`
//!   TCC Screen Recording & Accessibility grants) via in-kernel XPC fd handoff

use std::time::Duration;

use hbb_common::{
    config::{self, Config},
    log, sodiumoxide, tokio,
};
use kapidesk_headless::{
    common_shim, control_plane, disk_log,
    media_supervisor::MediaSupervisor,
    power::{self, ReconnectReason},
    rendezvous_mediator::RendezvousMediator,
};
use kapidesk_xpc::XpcRpcRequest;

const DAEMON_HEARTBEAT_INTERVAL: Duration = Duration::from_secs(15);

/// Pushes periodic liveness heartbeats UP from the dedicated heartbeat Tokio
/// runtime to root `kapidesk-daemon` (`work.kapi.kapidesk.daemon`).
///
/// Because `event_loop_seq` is advanced inside this exact Tokio runtime, a
/// stalled or deadlocked heartbeat loop stops advancing `event_loop_seq` and
/// triggers watchdog `kickstart -k` recovery in `kapidesk-daemon`.
async fn run_daemon_liveness_heartbeat_loop() {
    let mut tick = tokio::time::interval(DAEMON_HEARTBEAT_INTERVAL);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    let mut seq: u64 = 0;
    let agent_pid = std::process::id();
    let console_uid = unsafe { libc::geteuid() };

    loop {
        tick.tick().await;
        seq = seq.saturating_add(1);
        let online_state = config::get_online_state();
        let active_sessions = MediaSupervisor::global().active_sessions();
        let stop_service = control_plane::cached_stop_service();
        let daemon_svc = kapidesk_xpc::active_daemon_mach_service();
        let cur_seq = seq;
        // Offload blocking XPC send and use lock-free cached `stop_service` so
        // neither `CONFIG2` write-lock contention on slow APFS nor a busy daemon
        // can ever stall the liveness heartbeat loop.
        let _ = tokio::task::spawn_blocking(move || {
            let req = XpcRpcRequest::AgentHeartbeat {
                agent_pid,
                console_uid,
                event_loop_seq: cur_seq,
                online_state,
                active_sessions,
                stop_service,
            };
            let _ = kapidesk_xpc::send_rpc(&daemon_svc, true, &req, 1_500);
        })
        .await;
    }
}

fn should_send_daemon_liveness_heartbeat() -> bool {
    let custom_agent = std::env::var(kapidesk_xpc::ENV_AGENT_MACH_SERVICE)
        .map(|v| !v.trim().is_empty())
        .unwrap_or(false);
    let custom_daemon = std::env::var(kapidesk_xpc::ENV_DAEMON_MACH_SERVICE)
        .map(|v| !v.trim().is_empty())
        .unwrap_or(false);
    // Do not push heartbeats to production `work.kapi.kapidesk.daemon` from an
    // isolated test agent that overrode only `KAPIDESK_AGENT_MACH_SERVICE`.
    !custom_agent || custom_daemon
}

fn spawn_isolated_heartbeat_runtime() {
    let send_daemon_hb = should_send_daemon_liveness_heartbeat();
    let _ = std::thread::Builder::new()
        .name("kapidesk-heartbeat-main".to_owned())
        .spawn(move || {
            power::elevate_current_thread_qos();
            let rt = tokio::runtime::Builder::new_multi_thread()
                .worker_threads(2)
                .thread_name("kapidesk-heartbeat-rt")
                .on_thread_start(|| {
                    power::elevate_current_thread_qos();
                })
                .enable_all()
                .build()
                .expect("failed to create isolated heartbeat tokio runtime for kapidesk-agent");
            rt.block_on(async move {
                if send_daemon_hb {
                    tokio::spawn(run_daemon_liveness_heartbeat_loop());
                }
                RendezvousMediator::start_all().await;
            });
        });
}

fn main() {
    power::elevate_process_priority();
    let _ = sodiumoxide::init();
    common_shim::load_custom_client();
    disk_log::init_bounded_disk_log("server");
    power::start_headless_power_management();

    log::info!(
        "[kapidesk-agent] starting pure-headless macOS agent pid={} uid={} id={}",
        std::process::id(),
        unsafe { libc::geteuid() },
        Config::get_id()
    );

    // Non-critical dead-PID temp cleanup runs off the startup critical path so
    // OOM/crash restarts return online in < 1s even on a full APFS volume.
    // (`trusted_devices_store::initialize()` runs strictly AFTER Phase 1 root sync
    // inside `run_root_config_sync_loop`, or directly below when `euid == 0`.)
    let _ = std::thread::Builder::new()
        .name("kapidesk-startup-housekeeping".to_owned())
        .spawn(|| {
            if !disk_log::is_disk_shedding() {
                let _ = disk_log::cleanup_stale_config_temp_files_default();
            }
        });

    control_plane::refresh_cached_stop_service();

    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("kapidesk-ctrl-rt")
        .on_thread_start(|| {
            power::elevate_current_thread_qos();
        })
        .enable_all()
        .build()
        .expect("failed to create control-plane tokio runtime for kapidesk-agent");

    rt.block_on(async move {
        // Cleanly stop any live `--media-worker` child when launchd sends SIGTERM.
        if let Ok(mut sigterm) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            tokio::spawn(async move {
                sigterm.recv().await;
                log::info!(
                    "[kapidesk-agent] SIGTERM received; terminating media worker and exiting"
                );
                MediaSupervisor::global().terminate_worker_if_running();
                std::process::exit(0);
            });
        }

        // 1. Primary in-kernel MachServices / XPC control plane (survives read-only/full /tmp)
        let _xpc_server_guard = match control_plane::start_agent_xpc_server() {
            Ok((server, mut xpc_ipc_rx)) => {
                tokio::spawn(async move {
                    while let Some(std_stream) = xpc_ipc_rx.recv().await {
                        match tokio::net::UnixStream::from_std(std_stream) {
                            Ok(tokio_stream) => {
                                tokio::spawn(control_plane::serve_ipc_stream(tokio_stream));
                            }
                            Err(err) => {
                                log::warn!("[xpc-agent] failed to wrap socketpair stream: {err}");
                            }
                        }
                    }
                });
                Some(server)
            }
            Err(err) => {
                log::warn!("[xpc-agent] MachService unavailable (non-launchd/dev mode?): {err}");
                None
            }
        };

        // 2. Legacy `/tmp/RustDesk-<uid>/ipc` listener (best-effort fallback, never exits on ENOSPC).
        // Skip binding the global `/tmp` path when running under an isolated custom test MachService.
        if std::env::var(kapidesk_xpc::ENV_AGENT_MACH_SERVICE)
            .map(|v| v.trim().is_empty())
            .unwrap_or(true)
        {
            tokio::spawn(control_plane::run_legacy_unix_ipc_loop(
                String::new(),
                false,
            ));
        }

        // 3. Initial root -> user reconciliation & background user -> root sync
        // (skipped when running as root in LoginWindow session, which already shares /var/root).
        // Bounded to 1.5s before starting online heartbeats; if root sync completes
        // later and updates ID/keypair, it automatically triggers RendezvousMediator::restart().
        if unsafe { libc::geteuid() } != 0 {
            let (sync_done_tx, sync_done_rx) = tokio::sync::oneshot::channel::<()>();
            tokio::spawn(control_plane::run_root_config_sync_loop(Some(sync_done_tx)));
            let _ = tokio::time::timeout(Duration::from_millis(1_500), sync_done_rx).await;
        } else if !disk_log::is_disk_shedding() {
            tokio::task::spawn_blocking(|| {
                if let Err(err) = kapidesk_headless::trusted_devices_store::initialize() {
                    log::warn!("[kapidesk-agent] LoginWindow trusted_devices initialize failed: {err}");
                }
            });
        }

        // 4. Headless `/api/sysinfo` & `/api/heartbeat` reporting on dedicated QoS thread
        kapidesk_headless::hbbs_sync::start();

        // 5. Continuous `hbbs` heartbeat & incoming connection signaling on dedicated
        // isolated OS thread (completely decoupled from disk I/O and control-plane IPC).
        spawn_isolated_heartbeat_runtime();

        // 6. Pure-IOKit wake-from-sleep & SystemConfiguration network-change observer
        // for instant post-boot / post-sleep / Wi-Fi / VPN reconnect.
        power::start_wake_and_network_observer(|reason| {
            let tag = match reason {
                ReconnectReason::SystemWake => "system-wake",
                ReconnectReason::NetworkChange => "network-change",
            };
            log::info!(
                "[kapidesk-agent] detected {tag}; triggering immediate hbbs & API reconnect"
            );
            RendezvousMediator::restart();
            kapidesk_headless::hbbs_sync::trigger_immediate_reconnect();
        });

        // Keep control-plane & media-bridge runtime alive indefinitely.
        std::future::pending::<()>().await;
    });
}

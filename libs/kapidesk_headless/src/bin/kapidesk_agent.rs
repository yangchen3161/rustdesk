//! `kapidesk-agent`: Pure-headless macOS user LaunchAgent.
//!
//! - Zero AppKit / Cocoa / Flutter / VideoToolbox / ScreenCaptureKit linkage
//! - Physical footprint ~4 MB (target idle RSS < 10 MB)
//! - Registers MachServices/XPC control plane (`work.kapi.kapidesk.agent`)
//!   with same-bundle binary + kernel EUID verification, surviving read-only/full `/tmp`
//! - Syncs user config to root `kapidesk-daemon` for LoginWindow unattended parity
//! - Maintains continuous `hbbs` heartbeat & signaling via `RendezvousMediator`
//! - Spawns `/Applications/KapiDesk.app/Contents/MacOS/RustDesk --media-worker`
//!   strictly on demand for active remote sessions (inheriting `work.kapi.kapidesk`
//!   TCC Screen Recording & Accessibility grants) via in-kernel XPC fd handoff

use hbb_common::{config::Config, log, sodiumoxide, tokio};
use kapidesk_headless::{
    common_shim, control_plane, disk_log, media_supervisor::MediaSupervisor, power,
    rendezvous_mediator::RendezvousMediator,
};

fn main() {
    let _ = sodiumoxide::init();
    common_shim::load_custom_client();
    disk_log::init_bounded_disk_log("server");
    let _ = disk_log::cleanup_stale_config_temp_files_default();
    power::start_headless_power_management();

    log::info!(
        "[kapidesk-agent] starting pure-headless macOS agent pid={} uid={} id={}",
        std::process::id(),
        unsafe { libc::geteuid() },
        Config::get_id()
    );

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("failed to create tokio runtime for kapidesk-agent");

    rt.block_on(async move {
        // Cleanly stop any live `--media-worker` child when launchd sends SIGTERM.
        if let Ok(mut sigterm) =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            tokio::spawn(async move {
                sigterm.recv().await;
                log::info!("[kapidesk-agent] SIGTERM received; terminating media worker and exiting");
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
        if unsafe { libc::geteuid() } != 0 {
            let (sync_done_tx, sync_done_rx) = tokio::sync::oneshot::channel::<()>();
            tokio::spawn(control_plane::run_root_config_sync_loop(Some(sync_done_tx)));
            let _ = tokio::time::timeout(std::time::Duration::from_secs(3), sync_done_rx).await;
        }
        if let Err(err) = kapidesk_headless::trusted_devices_store::initialize() {
            log::warn!("[kapidesk-agent] trusted_devices initialize failed: {err}");
        }

        // 4. Headless `/api/sysinfo` & `/api/heartbeat` reporting for idle Macs
        kapidesk_headless::hbbs_sync::start();

        // 5. Continuous `hbbs` heartbeat & incoming connection signaling loop
        RendezvousMediator::start_all().await;
    });
}

#[cfg(not(target_os = "macos"))]
fn main() {}

#[cfg(target_os = "macos")]
use {
    hbb_common::{libc, log, tokio},
    kapidesk_headless::power,
    librustdesk::{common, kapi_disk_log, native_host, platform::macos, RendezvousMediator},
    std::{io, os::unix::process::CommandExt, process::Command, thread, time::Duration},
};

#[cfg(target_os = "macos")]
fn main() -> io::Result<()> {
    macos::elevate_native_server_priority();
    match std::env::args().nth(1).as_deref() {
        Some("--version") => {
            println!("{}", librustdesk::VERSION);
            return Ok(());
        }
        // run_me() re-executes the current binary for auxiliary processes.
        Some("--cm" | "--connect" | "--whiteboard") => {
            let gui = std::env::current_exe()?.with_file_name("RustDesk");
            return Err(Command::new(gui).args(std::env::args_os().skip(1)).exec());
        }
        #[cfg(feature = "hwcodec")]
        Some("--check-hwcodec-config") => {
            common::global_init();
            common::load_custom_client();
            // #[tokio::main(flavor = "current_thread")] already runs this to completion.
            let () = librustdesk::ipc::hwcodec_process();
            return Ok(());
        }
        Some("--server") => {}
        // common::is_server() checks argv[1], including for a manual launch.
        None => {
            return Err(Command::new(std::env::current_exe()?)
                .arg("--server")
                .exec())
        }
        _ => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid host argument",
            ))
        }
    }
    common::global_init();
    common::load_custom_client();
    common::apply_kapi_desktop_display_defaults();
    common::set_server_running(true);
    kapi_disk_log::init_bounded_disk_log("server");
    macos::start_macos_server_power_management();
    if let Err(err) = thread::Builder::new()
        .name("kapidesk-housekeeping".into())
        .spawn(|| {
            if !kapi_disk_log::is_host_disk_critically_low() {
                macos::cleanup_stale_config_temp_files_default();
            }
        })
    {
        log::warn!("Could not start config housekeeping: {err}");
    }
    librustdesk::check_zombie();
    librustdesk::input_service::fix_key_down_timeout_loop();
    macos::prepare_macos_main_runloop();
    thread::Builder::new()
        .name("kapidesk-ctrl".into())
        .spawn(|| {
            if let Err(err) = run_control_plane() {
                log::error!("Native host control plane stopped: {err}");
                native_host::shutdown();
            }
        })?;
    macos::run_macos_main_runloop();
    Ok(())
}

#[cfg(target_os = "macos")]
fn run_control_plane() -> io::Result<()> {
    power::elevate_current_thread_qos();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("kapidesk-ctrl-rt")
        .on_thread_start(power::elevate_current_thread_qos)
        .enable_all()
        .build()?;
    runtime.block_on(async {
        let mut terminate =
            tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
        tokio::spawn(async move {
            terminate.recv().await;
            native_host::shutdown();
        });
        let _xpc = native_host::start_native_agent_xpc_server()
            .map_err(|err| {
                log::warn!("Agent MachService unavailable: {err}");
            })
            .ok();
        tokio::spawn(native_host::run_legacy_unix_ipc_loop());
        if unsafe { libc::geteuid() } == 0 {
            native_host::initialize_trusted_devices().await;
        } else {
            let (tx, rx) = tokio::sync::oneshot::channel();
            tokio::spawn(native_host::run_root_config_sync_loop(tx));
            if !matches!(
                tokio::time::timeout(Duration::from_millis(1500), rx).await,
                Ok(Ok(()))
            ) {
                log::info!("Starting host before initial root sync completed");
            }
        }
        thread::Builder::new()
            .name("kapidesk-heartbeat".into())
            .spawn(|| {
                if let Err(err) = run_host() {
                    log::error!("Native host runtime stopped: {err}");
                }
                native_host::shutdown();
            })?;
        power::start_wake_and_network_observer(|_| RendezvousMediator::restart());
        std::future::pending().await
    })
}

#[cfg(target_os = "macos")]
fn run_host() -> io::Result<()> {
    power::elevate_current_thread_qos();
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .thread_name("kapidesk-heartbeat-rt")
        .on_thread_start(power::elevate_current_thread_qos)
        .enable_all()
        .build()?;
    runtime.block_on(async {
        tokio::spawn(native_host::run_daemon_heartbeat_loop());
        RendezvousMediator::start_all().await;
    });
    Ok(())
}

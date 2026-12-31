//! Pure-headless local control plane serving BOTH:
//! 1. macOS `MachServices` / XPC (`work.kapi.kapidesk.agent` / `work.kapi.kapidesk.daemon`),
//!    which requires ZERO `/tmp` disk I/O and survives read-only / 0-byte full filesystems.
//! 2. Legacy `/tmp/RustDesk-<uid>/ipc` (and `_service`) Unix domain socket with
//!    dirfd-anchored `O_NOFOLLOW` symlink defense, live-listener preservation,
//!    same-bundle peer executable verification, and ENOSPC non-exit backoff.

use std::{
    collections::HashMap,
    ffi::CString,
    io::Write as _,
    os::unix::{
        io::{AsRawFd, FromRawFd, OwnedFd},
        net::UnixStream as StdUnixStream,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use bytes::Bytes;
use hbb_common::{
    bytes_codec::BytesCodec,
    config::{self, Config, Config2},
    futures::{SinkExt, StreamExt},
    log, password_security,
    tokio::{
        self,
        net::UnixStream as TokioUnixStream,
        sync::{mpsc, Notify},
    },
    tokio_util::codec::Framed,
    ResultType,
};
use kapidesk_xpc::{
    AgentStatus, PeerCredentials, XpcMachServer, XpcRpcReply, XpcRpcRequest, XpcRpcResponse,
    XpcServerHandler,
};
use serde_json::{json, Value};

use crate::media_supervisor::{MediaSupervisor, WorkerPullOutcome};
use crate::rendezvous_mediator::RendezvousMediator;
use serde::{Deserialize, Serialize};
use uuid::Uuid;

pub const ALLOWED_BUNDLE_EXECUTABLES: &[&str] = &[
    "RustDesk",
    "KapiDesk",
    "kapidesk-server",
    "kapidesk-agent",
    "kapidesk-daemon",
    "kapidesk-tray",
    "service",
];

const OPTION_KAPI_AUTO_UNLOCK_PASSWORD: &str = "kapi-auto-unlock-password";
const OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET: &str = "kapi-auto-unlock-password-set";

static CONTROLLING_SESSION_COUNT: AtomicUsize = AtomicUsize::new(0);
static ROOT_SYNC_NOTIFY: Notify = Notify::const_new();
static LOCAL_CONFIG_MUTATED: AtomicBool = AtomicBool::new(false);
static CACHED_STOP_SERVICE: AtomicBool = AtomicBool::new(false);
static HWCODEC_PROBE_IN_FLIGHT: AtomicBool = AtomicBool::new(false);
lazy_static::lazy_static! {
    static ref CACHED_HWCODEC_CONFIG: Mutex<Option<String>> = Mutex::new(None);
    static ref LAST_HWCODEC_PROBE: Mutex<Option<Instant>> = Mutex::new(None);
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct HwCodecFileConfig {
    #[serde(default)]
    config: String,
}

fn load_cached_hwcodec_from_disk() -> Option<String> {
    let loaded: HwCodecFileConfig = hbb_common::config::common_load("_hwcodec");
    if loaded.config.trim().is_empty() {
        None
    } else {
        Some(loaded.config)
    }
}

fn resolve_sibling_rustdesk_binary() -> PathBuf {
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            let sibling = dir.join("RustDesk");
            if sibling.is_file() {
                return sibling;
            }
        }
    }
    crate::plists::active_app_bundle().join("Contents/MacOS/RustDesk")
}

/// Spawns `Contents/MacOS/RustDesk --check-hwcodec-config` detached so
/// VideoToolbox capabilities are probed without linking VideoToolbox into
/// pure-headless `kapidesk-agent`. Single-flight with 30s cooldown.
fn spawn_hwcodec_probe_if_needed() {
    {
        let mut last = LAST_HWCODEC_PROBE.lock().unwrap();
        if let Some(t) = *last {
            if t.elapsed() < Duration::from_secs(30) {
                return;
            }
        }
        if HWCODEC_PROBE_IN_FLIGHT
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            return;
        }
        *last = Some(Instant::now());
    }
    let bin = resolve_sibling_rustdesk_binary();
    if !bin.is_file() {
        HWCODEC_PROBE_IN_FLIGHT.store(false, Ordering::Release);
        return;
    }
    std::thread::Builder::new()
        .name("kapidesk-hwcodec-probe".to_owned())
        .spawn(move || {
            let mut cmd = Command::new(&bin);
            cmd.arg("--check-hwcodec-config")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            if let Ok(svc) = std::env::var(kapidesk_xpc::ENV_AGENT_MACH_SERVICE) {
                if !svc.trim().is_empty() {
                    cmd.env(kapidesk_xpc::ENV_AGENT_MACH_SERVICE, svc);
                }
            }
            match cmd.spawn() {
                Ok(mut child) => {
                    let start = Instant::now();
                    let exit_status = loop {
                        match child.try_wait() {
                            Ok(Some(st)) => break Some(st),
                            Ok(None) => {
                                if start.elapsed() >= Duration::from_secs(30) {
                                    log::warn!(
                                        "[agent-ipc] --check-hwcodec-config timed out after 30s; killing pid={}",
                                        child.id()
                                    );
                                    let _ = child.kill();
                                    let _ = child.wait();
                                    break None;
                                }
                                std::thread::sleep(Duration::from_millis(100));
                            }
                            Err(err) => {
                                log::warn!("[agent-ipc] --check-hwcodec-config wait error: {err}");
                                break None;
                            }
                        }
                    };
                    if let Some(st) = exit_status {
                        log::info!("[agent-ipc] --check-hwcodec-config exited: {st}");
                        if let Some(disk_cfg) = load_cached_hwcodec_from_disk() {
                            *CACHED_HWCODEC_CONFIG.lock().unwrap() = Some(disk_cfg);
                        }
                    }
                }
                Err(err) => {
                    log::warn!("[agent-ipc] failed spawning --check-hwcodec-config: {err}");
                }
            }
            HWCODEC_PROBE_IN_FLIGHT.store(false, Ordering::Release);
        })
        .ok();
}

fn scrub_auto_unlock_secret_options(map: &mut HashMap<String, String>) {
    map.remove(OPTION_KAPI_AUTO_UNLOCK_PASSWORD);
    map.remove(OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET);
}

fn revoke_trusted_devices_on_auth_change() {
    if let Err(err) = crate::trusted_devices_store::clear() {
        log::warn!("[agent-ipc] failed revoking trusted devices after auth change: {err}");
    }
}

/// Refreshes the lock-free cached `stop-service` flag from `Config2` so
/// `kapidesk-agent`'s liveness heartbeat loop never blocks on `CONFIG2.read()`
/// during a slow APFS write on the control-plane runtime.
pub fn refresh_cached_stop_service() {
    let stopped = config::option2bool("stop-service", &Config::get_option("stop-service"));
    CACHED_STOP_SERVICE.store(stopped, Ordering::Release);
}

pub fn cached_stop_service() -> bool {
    CACHED_STOP_SERVICE.load(Ordering::Acquire)
}

fn notify_root_sync() {
    LOCAL_CONFIG_MUTATED.store(true, Ordering::Release);
    refresh_cached_stop_service();
    ROOT_SYNC_NOTIFY.notify_one();
}

pub struct AgentXpcHandler {
    ipc_tx: mpsc::UnboundedSender<StdUnixStream>,
    self_euid: u32,
}

impl AgentXpcHandler {
    pub fn new_for_test(ipc_tx: mpsc::UnboundedSender<StdUnixStream>) -> Self {
        Self {
            ipc_tx,
            self_euid: unsafe { libc::geteuid() },
        }
    }

    fn authorize_peer(&self, peer: PeerCredentials) -> bool {
        if peer.euid != self.self_euid && peer.euid != 0 {
            return false;
        }
        crate::power::is_peer_same_bundle_executable(peer.pid, ALLOWED_BUNDLE_EXECUTABLES)
    }
}

impl XpcServerHandler for AgentXpcHandler {
    fn on_open_ipc(&self, peer: PeerCredentials, server_stream: StdUnixStream) -> bool {
        if !self.authorize_peer(peer) {
            log::warn!(
                "[xpc-agent] rejected open_ipc from unauthorized euid={} pid={}",
                peer.euid,
                peer.pid
            );
            return false;
        }
        self.ipc_tx.send(server_stream).is_ok()
    }

    fn on_rpc(&self, peer: PeerCredentials, req: XpcRpcRequest) -> Result<XpcRpcReply, String> {
        if !self.authorize_peer(peer) {
            return Err(format!(
                "unauthorized peer euid={} pid={}",
                peer.euid, peer.pid
            ));
        }
        let sup = MediaSupervisor::global();
        match req {
            XpcRpcRequest::Ping => Ok(XpcRpcReply::json_only(XpcRpcResponse::Pong {
                agent_pid: std::process::id(),
            })),
            XpcRpcRequest::TrayPanelShown => Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                ok: false,
                message: "unsupported by legacy agent".to_owned(),
            })),
            XpcRpcRequest::Status => {
                let stop_service = config::option2bool(
                    "stop-service",
                    &Config::get_option("stop-service"),
                );
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Status(AgentStatus {
                    agent_pid: std::process::id(),
                    online_state: config::get_online_state(),
                    key_confirmed: Config::get_key_confirmed(),
                    active_sessions: sup.active_sessions(),
                    sessions: Vec::new(),
                    media_worker_pid: sup.media_worker_pid(),
                    app_name: "KapiDesk".to_owned(),
                    stop_service,
                })))
            }
            XpcRpcRequest::DisconnectSession { .. } | XpcRpcRequest::DisconnectAllSessions => {
                Err("Session controls require kapidesk-server".to_owned())
            }
            XpcRpcRequest::StopService => {
                log::info!(
                    "[xpc-agent] StopService requested by pid={} euid={}",
                    peer.pid,
                    peer.euid
                );
                let _ = Config::set_option("stop-service".to_owned(), "Y".to_owned());
                sup.terminate_worker_if_running();
                RendezvousMediator::restart();
                notify_root_sync();
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "stop-service set".to_owned(),
                }))
            }
            XpcRpcRequest::WorkerHello { .. } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "registered".to_owned(),
                }))
            }
            XpcRpcRequest::WorkerSessionCount {
                remote_video_sessions,
                ..
            } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                if let Some(v) = remote_video_sessions {
                    sup.set_remote_video_sessions(v);
                }
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "ok".to_owned(),
                }))
            }
            XpcRpcRequest::WorkerTempPasswordRotated { new_password, .. } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                if !new_password.is_empty() {
                    if let Ok(mut guard) = password_security::TEMPORARY_PASSWORD.write() {
                        *guard = new_password;
                    }
                } else {
                    password_security::update_temporary_password();
                }
                let new_gen = sup.bump_temp_password_gen();
                Ok(XpcRpcReply::json_only(XpcRpcResponse::TempPasswordSynced {
                    temp_password_gen: new_gen,
                }))
            }
            XpcRpcRequest::WorkerRuntimeState {
                mouse_move_time,
                click_time,
                remote_modify_perm,
                remote_video_sessions,
                ..
            } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                sup.update_worker_runtime_state(
                    mouse_move_time,
                    click_time,
                    remote_modify_perm,
                    remote_video_sessions,
                );
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "runtime state synced".to_owned(),
                }))
            }
            XpcRpcRequest::WorkerKeyUnconfirmed { .. } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                log::info!(
                    "[xpc-agent] worker pid={} requested key re-confirmation; resetting key_confirmed",
                    peer.pid
                );
                Config::set_key_confirmed(false);
                RendezvousMediator::restart();
                Ok(XpcRpcReply::json_only(XpcRpcResponse::Ack {
                    ok: true,
                    message: "key reconfirm scheduled".to_owned(),
                }))
            }
            XpcRpcRequest::WorkerClaimOutboundSwitchSides { id, uuid, .. } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                let allowed = uuid
                    .parse::<Uuid>()
                    .map(|parsed| sup.claim_outbound_switch_sides_uuid(&id, &parsed))
                    .unwrap_or(false);
                Ok(XpcRpcReply::json_only(XpcRpcResponse::BoolResult {
                    allowed,
                }))
            }
            XpcRpcRequest::WorkerInsertPendingSwitchSides { id, uuid, .. } => {
                if !sup.is_authorized_worker_pid(peer.pid) {
                    return Err(format!("unauthorized worker pid={}", peer.pid));
                }
                let allowed = uuid
                    .parse::<Uuid>()
                    .map(|parsed| sup.insert_pending_switch_sides_uuid(id, parsed))
                    .unwrap_or(false);
                Ok(XpcRpcReply::json_only(XpcRpcResponse::BoolResult {
                    allowed,
                }))
            }
            XpcRpcRequest::WorkerPullSession {
                wait_ms,
                last_config_gen,
                ..
            } => {
                // Strictly bind WorkerPullSession to the exact spawned worker PID;
                // never trust caller-supplied worker_pid in the JSON payload.
                match sup.pull_session_or_reload_for_worker(peer.pid, wait_ms, last_config_gen)? {
                    WorkerPullOutcome::Session(desc, client_fd) => Ok(XpcRpcReply::with_fd(
                        XpcRpcResponse::SessionHandoff(Some(desc)),
                        client_fd,
                    )),
                    WorkerPullOutcome::ConfigReload(reload) => {
                        Ok(XpcRpcReply::json_only(XpcRpcResponse::ConfigReload(reload)))
                    }
                    WorkerPullOutcome::Empty => {
                        Ok(XpcRpcReply::json_only(XpcRpcResponse::SessionHandoff(None)))
                    }
                }
            }
            XpcRpcRequest::AgentHeartbeat { .. } => {
                Err("AgentHeartbeat is only accepted by kapidesk-daemon".to_owned())
            }
        }
    }
}

pub fn start_agent_xpc_server(
) -> ResultType<(XpcMachServer, mpsc::UnboundedReceiver<StdUnixStream>)> {
    let (tx, rx) = mpsc::unbounded_channel();
    let self_euid = unsafe { libc::geteuid() };
    let service_name = kapidesk_xpc::active_agent_mach_service();
    let handler = Arc::new(AgentXpcHandler {
        ipc_tx: tx,
        self_euid,
    });
    let server = XpcMachServer::start_mach_service(&service_name, handler)?;
    log::info!(
        "[xpc-agent] MachService '{}' initialized (pid={}, euid={})",
        service_name,
        std::process::id(),
        self_euid
    );
    Ok((server, rx))
}

async fn send_json(framed: &mut Framed<TokioUnixStream, BytesCodec>, val: &Value) -> ResultType<()> {
    let bytes = serde_json::to_vec(val)?;
    framed.send(Bytes::from(bytes)).await?;
    Ok(())
}

/// Strict SyncConfig-only IPC stream handler for the privileged root
/// `kapidesk-daemon` `_service` channel. Mirrors `src/ipc.rs:679` by rejecting
/// any non-`SyncConfig` tag and syncing `trusted_devices` via `Config2::get_for_sync()`
/// / `Config2::sync_trusted_devices()`.
pub async fn serve_daemon_sync_only_ipc_stream(stream: TokioUnixStream) {
    let mut framed = Framed::new(stream, BytesCodec::new());
    while let Some(item) = framed.next().await {
        let bytes = match item {
            Ok(b) => b,
            Err(err) => {
                log::trace!("[daemon-ipc] stream closed: {err}");
                break;
            }
        };
        let Ok(val) = serde_json::from_slice::<Value>(&bytes) else {
            break;
        };
        let tag = val.get("t").and_then(Value::as_str).unwrap_or("");
        if tag != "SyncConfig" {
            log::warn!(
                "[daemon-ipc] rejected non-SyncConfig message tag '{}' on privileged _service channel",
                tag
            );
            break;
        }
        let content = val.get("c");
        match content {
            None | Some(Value::Null) => {
                let cfg2 = tokio::task::spawn_blocking(|| {
                    crate::trusted_devices_store::snapshot_config2_for_sync(true)
                })
                .await
                .unwrap_or_else(|_| crate::trusted_devices_store::snapshot_config2_for_sync(false));
                let pair = (Config::get(), cfg2);
                if send_json(&mut framed, &json!({"t": "SyncConfig", "c": pair}))
                    .await
                    .is_err()
                {
                    break;
                }
            }
            Some(v) => {
                if let Ok((cfg, mut cfg2)) = serde_json::from_value::<(Config, Config2)>(v.clone())
                {
                    scrub_auto_unlock_secret_options(&mut cfg2.options);
                    let _ = tokio::task::spawn_blocking(move || {
                        if let Err(err) = crate::trusted_devices_store::sync_config_locked(cfg, cfg2)
                        {
                            log::warn!("[daemon-ipc] sync_config_locked failed: {err}");
                        }
                    })
                    .await;
                    if send_json(&mut framed, &json!({"t": "SyncConfig", "c": null}))
                        .await
                        .is_err()
                    {
                        break;
                    }
                } else {
                    break;
                }
            }
        }
    }
}

pub async fn serve_ipc_stream(stream: TokioUnixStream) {
    let mut framed = Framed::new(stream, BytesCodec::new());
    while let Some(item) = framed.next().await {
        let bytes = match item {
            Ok(b) => b,
            Err(err) => {
                log::trace!("[agent-ipc] stream closed: {err}");
                break;
            }
        };
        let Ok(val) = serde_json::from_slice::<Value>(&bytes) else {
            continue;
        };
        if let Err(err) = handle_ipc_json(&mut framed, val).await {
            log::debug!("[agent-ipc] handler error: {err}");
            break;
        }
    }
}

fn check_restart_needed(
    prev_stop: &str,
    prev_rs: &[String],
    prev_ws: &str,
    prev_disable_udp: &str,
    prev_insecure_tls: &str,
    prev_api: &str,
    prev_key: &str,
    prev_relay: &str,
) {
    let tls_changed = prev_insecure_tls
        != Config::get_option(base::config::keys::OPTION_ALLOW_INSECURE_TLS_FALLBACK);
    if tls_changed
        || prev_stop != Config::get_option("stop-service")
        || prev_rs != crate::configured_rendezvous_servers().as_slice()
        || prev_ws != Config::get_option(base::config::keys::OPTION_ALLOW_WEBSOCKET)
        || prev_disable_udp != Config::get_option(base::config::keys::OPTION_DISABLE_UDP)
        || prev_api != Config::get_option("api-server")
        || prev_key != Config::get_option("key")
        || prev_relay != Config::get_option("relay-server")
    {
        if tls_changed {
            hbb_common::tls::reset_tls_cache();
        }
        RendezvousMediator::restart();
    }
}

async fn handle_ipc_json(
    framed: &mut Framed<TokioUnixStream, BytesCodec>,
    val: Value,
) -> ResultType<()> {
    let tag = val.get("t").and_then(Value::as_str).unwrap_or("");
    let content = val.get("c");

    match tag {
        "SystemInfo" => {
            let info = format!(
                "log_path: {}, config: {}, username: {}",
                Config::log_path().to_str().unwrap_or(""),
                Config::file().to_str().unwrap_or(""),
                crate::power::console_user()
                    .map(|u| u.username)
                    .unwrap_or_default(),
            );
            send_json(framed, &json!({"t": "SystemInfo", "c": info})).await?;
        }
        "OnlineStatus" => {
            let state = config::get_online_state();
            let confirmed = Config::get_key_confirmed();
            send_json(framed, &json!({"t": "OnlineStatus", "c": [state, confirmed]})).await?;
        }
        "ConfirmedKey" => {
            let out = if Config::get_key_confirmed() {
                let (sk, pk) = Config::get_key_pair();
                Some((sk, pk))
            } else {
                None
            };
            send_json(framed, &json!({"t": "ConfirmedKey", "c": out})).await?;
        }
        "NatType" => {
            send_json(framed, &json!({"t": "NatType", "c": Config::get_nat_type()})).await?;
        }
        "VideoConnCount" => {
            let n = MediaSupervisor::global().remote_video_sessions();
            send_json(framed, &json!({"t": "VideoConnCount", "c": n})).await?;
        }
        "ControllingSessionCount" => {
            if let Some(n) = content.and_then(Value::as_u64) {
                CONTROLLING_SESSION_COUNT.store(n as usize, Ordering::Release);
            }
        }
        "HasNoActiveConns" => {
            let empty = MediaSupervisor::global().active_sessions() == 0
                && CONTROLLING_SESSION_COUNT.load(Ordering::Acquire) == 0;
            send_json(framed, &json!({"t": "HasNoActiveConns", "c": empty})).await?;
        }
        "ControlPermissionsRemoteModify" => {
            let perm = MediaSupervisor::global().worker_remote_modify_perm();
            send_json(
                framed,
                &json!({"t": "ControlPermissionsRemoteModify", "c": perm}),
            )
            .await?;
        }
        "CheckHwcodec" => {
            if !crate::disk_log::is_disk_shedding() {
                spawn_hwcodec_probe_if_needed();
            }
        }
        "HwCodecConfig" => match content {
            None | Some(Value::Null) => {
                let mut cfg = CACHED_HWCODEC_CONFIG.lock().unwrap().clone();
                if cfg.is_none() && !crate::disk_log::is_disk_shedding() {
                    if let Ok(Some(disk_cfg)) =
                        tokio::task::spawn_blocking(load_cached_hwcodec_from_disk).await
                    {
                        *CACHED_HWCODEC_CONFIG.lock().unwrap() = Some(disk_cfg.clone());
                        cfg = Some(disk_cfg);
                    }
                }
                send_json(framed, &json!({"t": "HwCodecConfig", "c": cfg})).await?;
            }
            Some(v) => {
                if let Some(s) = v.as_str() {
                    *CACHED_HWCODEC_CONFIG.lock().unwrap() = Some(s.to_owned());
                    if !crate::disk_log::is_disk_shedding() {
                        let owned = s.to_owned();
                        tokio::task::spawn_blocking(move || {
                            let disk = HwCodecFileConfig { config: owned };
                            hbb_common::config::common_store(&disk, "_hwcodec");
                        });
                    }
                }
            }
        },
        "TrustedDeviceManagement" => {
            let parsed_req: Result<crate::trusted_devices_store::Request, _> = match content {
                Some(v) => serde_json::from_value(v.clone()),
                None => Err(serde_json::Error::io(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "missing TrustedDeviceManagement payload",
                ))),
            };
            let is_mutation = matches!(
                parsed_req,
                Ok(crate::trusted_devices_store::Request::Clear
                    | crate::trusted_devices_store::Request::Remove(_)
                    | crate::trusted_devices_store::Request::Renew(_))
            );
            let result: Result<crate::trusted_devices_store::Response, String> = match parsed_req {
                Ok(req) => match tokio::task::spawn_blocking(move || {
                    crate::trusted_devices_store::handle(req)
                })
                .await
                {
                    Ok(Ok(ok)) => {
                        if is_mutation {
                            MediaSupervisor::global().notify_config_reload();
                            notify_root_sync();
                        }
                        Ok(ok)
                    }
                    Ok(Err(err)) => Err(err.to_string()),
                    Err(err) => Err(format!("trusted-device task failed: {err}")),
                },
                Err(err) => Err(format!("Invalid trusted-device management request: {err}")),
            };
            send_json(framed, &json!({"t": "TrustedDeviceResponse", "c": result})).await?;
        }
        "ClickTime" => {
            let t = MediaSupervisor::global().worker_click_time();
            send_json(framed, &json!({"t": "ClickTime", "c": t})).await?;
        }
        "MouseMoveTime" => {
            let t = MediaSupervisor::global().worker_mouse_move_time();
            send_json(framed, &json!({"t": "MouseMoveTime", "c": t})).await?;
        }
        "Socks" => match content {
            None | Some(Value::Null) => {
                send_json(framed, &json!({"t": "Socks", "c": Config::get_socks()})).await?;
            }
            Some(v) => {
                if let Ok(s) = serde_json::from_value::<config::Socks5Server>(v.clone()) {
                    if s.proxy.is_empty() {
                        Config::set_socks(None);
                    } else {
                        Config::set_socks(Some(s));
                    }
                    RendezvousMediator::restart();
                    MediaSupervisor::global().notify_config_reload();
                    notify_root_sync();
                }
            }
        },
        "SocksWs" => {
            let socks = Config::get_socks();
            let ws = Config::get_option(base::config::keys::OPTION_ALLOW_WEBSOCKET);
            send_json(framed, &json!({"t": "SocksWs", "c": [socks, ws]})).await?;
        }
        "Options" => match content {
            None | Some(Value::Null) => {
                let mut opts = Config::get_options();
                scrub_auto_unlock_secret_options(&mut opts);
                send_json(framed, &json!({"t": "Options", "c": opts})).await?;
            }
            Some(v) => {
                if let Ok(mut map) = serde_json::from_value::<HashMap<String, String>>(v.clone()) {
                    scrub_auto_unlock_secret_options(&mut map);
                    let prev_stop = Config::get_option("stop-service");
                    let prev_rs = crate::configured_rendezvous_servers();
                    let prev_ws = Config::get_option(base::config::keys::OPTION_ALLOW_WEBSOCKET);
                    let prev_udp = Config::get_option(base::config::keys::OPTION_DISABLE_UDP);
                    let prev_insecure_tls = Config::get_option(
                        base::config::keys::OPTION_ALLOW_INSECURE_TLS_FALLBACK,
                    );
                    let prev_api = Config::get_option("api-server");
                    let prev_key = Config::get_option("key");
                    let prev_relay = Config::get_option("relay-server");
                    if let Err(err) = crate::trusted_devices_store::apply_options_update(map) {
                        log::warn!("[agent-ipc] options update rejected: {err}");
                        send_json(
                            framed,
                            &json!({"t": "SecurityConfigError", "c": err.to_string()}),
                        )
                        .await?;
                        return Ok(());
                    }
                    let configured_empty = crate::configured_rendezvous_servers().is_empty();
                    if config::option2bool("stop-service", &Config::get_option("stop-service"))
                        || configured_empty
                    {
                        if configured_empty {
                            Config::set_key_confirmed(false);
                            Config::reset_online();
                        }
                        MediaSupervisor::global().terminate_worker_if_running();
                    } else {
                        MediaSupervisor::global().notify_config_reload();
                    }
                    check_restart_needed(
                        &prev_stop,
                        &prev_rs,
                        &prev_ws,
                        &prev_udp,
                        &prev_insecure_tls,
                        &prev_api,
                        &prev_key,
                        &prev_relay,
                    );
                    notify_root_sync();
                    // Mandatory ACK expected by `ipc::update_option_strict` and `ipc::set_options`.
                    send_json(framed, &json!({"t": "Options", "c": null})).await?;
                }
            }
        },
        "Config" => {
            if let Some(arr) = content.and_then(Value::as_array) {
                if arr.len() == 2 {
                    let name = arr[0].as_str().unwrap_or("");
                    let val_opt = arr[1].as_str();
                    match val_opt {
                        None => {
                            let res: Option<String> = match name {
                                "id" => Some(Config::get_id()),
                                "temporary-password" => Some(password_security::temporary_password()),
                                "permanent-password-storage-and-salt" => {
                                    let (storage, salt) =
                                        Config::get_local_permanent_password_storage_and_salt();
                                    Some(format!("{storage}\n{salt}"))
                                }
                                "permanent-password-set" => Some(
                                    if Config::has_permanent_password() { "Y" } else { "N" }
                                        .to_owned(),
                                ),
                                "permanent-password-is-preset" => Some(
                                    if Config::is_using_preset_password() { "Y" } else { "N" }
                                        .to_owned(),
                                ),
                                "salt" => Some(Config::get_salt()),
                                "rendezvous_server" => Some(format!(
                                    "{},{}",
                                    crate::configured_rendezvous_server(),
                                    crate::configured_rendezvous_servers().join(",")
                                )),
                                "rendezvous_servers" => {
                                    Some(crate::configured_rendezvous_servers().join(","))
                                }
                                "fingerprint" => {
                                    if Config::get_key_confirmed() {
                                        Some(crate::common::pk_to_fingerprint(
                                            Config::get_key_pair().1,
                                        ))
                                    } else {
                                        None
                                    }
                                }
                                "hide_cm" => Some(password_security::hide_cm().to_string()),
                                "voice-call-input" => {
                                    let v = Config::get_option("voice-call-input");
                                    if v.is_empty() { None } else { Some(v) }
                                }
                                "unlock-pin" => Some(Config::get_unlock_pin()),
                                _ => None,
                            };
                            send_json(framed, &json!({"t": "Config", "c": [name, res]})).await?;
                        }
                        Some(new_val) => {
                            if name == "id" && !new_val.is_empty() {
                                Config::set_key_confirmed(false);
                                Config::set_id(new_val);
                                RendezvousMediator::restart();
                                notify_root_sync();
                            } else if name == "temporary-password" {
                                password_security::update_temporary_password();
                                MediaSupervisor::global().bump_temp_password_gen();
                                MediaSupervisor::global().notify_config_reload();
                            } else if name == "voice-call-input" {
                                let _ = Config::set_option(
                                    "voice-call-input".to_owned(),
                                    new_val.to_owned(),
                                );
                                MediaSupervisor::global().notify_config_reload();
                                notify_root_sync();
                            } else if name == "permanent-password" {
                                let ok = if Config::is_disable_change_permanent_password() {
                                    false
                                } else {
                                    let old_storage =
                                        Config::get_local_permanent_password_storage_and_salt();
                                    let updated = Config::set_permanent_password(new_val);
                                    if updated {
                                        if Config::get_local_permanent_password_storage_and_salt()
                                            != old_storage
                                        {
                                            revoke_trusted_devices_on_auth_change();
                                        }
                                        MediaSupervisor::global().notify_config_reload();
                                        notify_root_sync();
                                    }
                                    updated
                                };
                                let ack = if ok { "Y" } else { "N" };
                                send_json(framed, &json!({"t": "Config", "c": [name, ack]})).await?;
                            } else if name == "salt" {
                                let changed =
                                    Config::get_local_permanent_password_storage_and_salt().1
                                        != new_val;
                                Config::set_salt(new_val);
                                if changed {
                                    revoke_trusted_devices_on_auth_change();
                                }
                                MediaSupervisor::global().notify_config_reload();
                                notify_root_sync();
                            } else if name == "unlock-pin" {
                                Config::set_unlock_pin(new_val);
                                MediaSupervisor::global().notify_config_reload();
                                notify_root_sync();
                            }
                        }
                    }
                }
            }
        }
        "SyncConfig" => match content {
            None | Some(Value::Null) => {
                let cfg2 = tokio::task::spawn_blocking(|| {
                    crate::trusted_devices_store::snapshot_config2_for_sync(true)
                })
                .await
                .unwrap_or_else(|_| crate::trusted_devices_store::snapshot_config2_for_sync(false));
                let pair = (Config::get(), cfg2);
                send_json(framed, &json!({"t": "SyncConfig", "c": pair})).await?;
            }
            Some(v) => {
                if let Ok((cfg, mut cfg2)) = serde_json::from_value::<(Config, Config2)>(v.clone())
                {
                    scrub_auto_unlock_secret_options(&mut cfg2.options);
                    let prev_id = Config::get_id();
                    let prev_pk = Config::get_key_pair().1;
                    let prev_rs = crate::configured_rendezvous_servers();
                    let _ = tokio::task::spawn_blocking(move || {
                        if let Err(err) = crate::trusted_devices_store::sync_config_locked(cfg, cfg2)
                        {
                            log::warn!("[agent-ipc] sync_config_locked failed: {err}");
                        }
                    })
                    .await;
                    let cur_rs = crate::configured_rendezvous_servers();
                    if prev_id != Config::get_id()
                        || prev_pk != Config::get_key_pair().1
                        || prev_rs != cur_rs
                    {
                        RendezvousMediator::restart();
                    }
                    if cur_rs.is_empty() {
                        Config::set_key_confirmed(false);
                        Config::reset_online();
                        MediaSupervisor::global().terminate_worker_if_running();
                    } else {
                        MediaSupervisor::global().notify_config_reload();
                    }
                    notify_root_sync();
                    send_json(framed, &json!({"t": "SyncConfig", "c": null})).await?;
                }
            }
        },
        "SwitchSidesRequest" => {
            if let Some(id) = content.and_then(Value::as_str) {
                let uuid = Uuid::new_v4();
                MediaSupervisor::global().insert_outbound_switch_sides_uuid(id.to_owned(), uuid);
                crate::hbbs_sync::register_switch_grant(uuid.to_string());
                send_json(
                    framed,
                    &json!({"t": "SwitchSidesRequest", "c": uuid.to_string()}),
                )
                .await?;
            }
        }
        "SwitchSidesUuid" => {
            if let Some(arr) = content.and_then(Value::as_array) {
                if arr.len() >= 3 {
                    let uuid_str = arr[0].as_str().unwrap_or("").to_owned();
                    let id = arr[1].as_str().unwrap_or("").to_owned();
                    let action_val = arr[2].clone();
                    let consume = action_val.as_str() == Some("Consume");
                    let allowed = uuid_str
                        .parse::<Uuid>()
                        .map(|u| {
                            if consume {
                                MediaSupervisor::global().claim_pending_switch_sides_uuid(&id, &u)
                            } else {
                                MediaSupervisor::global().has_pending_switch_sides_uuid(&id, &u)
                            }
                        })
                        .unwrap_or(false);
                    send_json(
                        framed,
                        &json!({"t": "SwitchSidesUuid", "c": [uuid_str, id, action_val, allowed]}),
                    )
                    .await?;
                }
            }
        }
        "TestRendezvousServer" => {
            crate::test_rendezvous_server();
        }
        "Deployed" => {
            RendezvousMediator::restart();
        }
        "Close" => {
            log::info!("[agent-ipc] received Close; terminating worker & exiting cleanly");
            MediaSupervisor::global().terminate_worker_if_running();
            std::process::exit(0);
        }
        _ => {
            log::trace!("[agent-ipc] ignoring unhandled ipc tag '{}'", tag);
        }
    }
    Ok(())
}

/// Connects to the privileged root `kapidesk-daemon` over MachServices/XPC,
/// falling back to `/tmp/RustDesk-service/ipc_service` ONLY after strictly
/// verifying `peer_cred().uid() == 0` AND same-bundle executable identity via
/// `LOCAL_PEERPID` so private keys (`sk`) and password hashes can NEVER leak
/// to an unprivileged listener.
pub async fn connect_root_daemon_verified() -> Option<TokioUnixStream> {
    let daemon_svc = kapidesk_xpc::active_daemon_mach_service();
    if let Ok(Ok(std_s)) = tokio::task::spawn_blocking(move || {
        kapidesk_xpc::open_ipc_stream(&daemon_svc, true, 1500)
    })
    .await
    {
        if let Ok(stream) = TokioUnixStream::from_std(std_s) {
            return Some(stream);
        }
    }

    if std::env::var(kapidesk_xpc::ENV_DAEMON_MACH_SERVICE)
        .is_ok_and(|name| !name.trim().is_empty())
    {
        return None;
    }
    let legacy_path = Config::ipc_path("_service");
    let stream = TokioUnixStream::connect(&legacy_path).await.ok()?;
    let peer_uid = stream.peer_cred().ok()?.uid();
    let peer_pid = crate::power::unix_peer_pid(stream.as_raw_fd()).unwrap_or(-1);
    if peer_uid != 0
        || !crate::power::is_peer_same_bundle_executable(peer_pid, ALLOWED_BUNDLE_EXECUTABLES)
    {
        log::warn!(
            "[root-sync] refusing unverified _service fallback socket (peer_uid={}, peer_pid={})",
            peer_uid,
            peer_pid
        );
        return None;
    }
    Some(stream)
}

/// Synchronizes user config (`Config`, `Config2` including trusted devices) with
/// the root `kapidesk-daemon` over privileged MachServices/XPC (with authenticated
/// root-only Unix fallback).
///
/// Mirrors `src/server.rs::sync_and_watch_config_dir`:
/// 1. Never runs as root (LoginWindow already shares `/var/root/...`).
/// 2. Always performs initial root -> user `SyncConfig(None)` pull FIRST so an
///    MDM-preconfigured or LoginWindow-configured ID/keypair/password is never
///    clobbered by a newly logged-in user's fresh auto-generated config.
/// 3. Only after initial reconciliation succeeds does it watch and push user
///    changes to root.
pub async fn run_root_config_sync_loop(mut sync_done_tx: Option<tokio::sync::oneshot::Sender<()>>) {
    if unsafe { libc::geteuid() } == 0 {
        if let Some(tx) = sync_done_tx.take() {
            let _ = tx.send(());
        }
        return;
    }

    let mut last_synced_pair: Option<(Config, Config2)> = None;
    let mut is_root_config_empty = false;

    // Phase 1: initial root -> user reconciliation.
    // Bounded to the startup window (~15s / 10 attempts) once local user config
    // exists or has been mutated, so a late-recovering `kapidesk-daemon` with a
    // stale `/var/root` snapshot can NEVER roll back user password rotations,
    // 2FA/trusted-device revocations, or `stop-service=Y`.
    // Only a completely empty, unmutated user config continues waiting for root
    // seeding in the background.
    let mut attempt: u64 = 0;
    loop {
        if LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
            log::info!("[root-sync] local config mutated before root sync; advancing to user -> root sync");
            break;
        }
        attempt = attempt.saturating_add(1);
        if let Some(stream) = connect_root_daemon_verified().await {
            let mut framed = Framed::new(stream, BytesCodec::new());
            if send_json(&mut framed, &json!({"t": "SyncConfig", "c": null}))
                .await
                .is_ok()
            {
                if let Ok(Some(Ok(bytes))) =
                    tokio::time::timeout(Duration::from_secs(2), framed.next()).await
                {
                    if let Ok(val) = serde_json::from_slice::<Value>(&bytes) {
                        if val.get("t").and_then(Value::as_str) == Some("SyncConfig") {
                            if let Some(c) = val.get("c") {
                                if let Ok((root_cfg, mut root_cfg2)) =
                                    serde_json::from_value::<(Config, Config2)>(c.clone())
                                {
                                    if LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
                                        log::info!("[root-sync] local config mutated during root pull; refusing blind overwrite");
                                        break;
                                    }
                                    scrub_auto_unlock_secret_options(&mut root_cfg2.options);
                                    if !root_cfg.is_empty() {
                                        let prev_id = Config::get_id();
                                        let prev_pk = Config::get_key_pair().1;
                                        let rc_apply = root_cfg.clone();
                                        let rc2_apply = root_cfg2.clone();
                                        let _ = tokio::task::spawn_blocking(move || {
                                            if let Err(err) =
                                                crate::trusted_devices_store::sync_config_locked(
                                                    rc_apply, rc2_apply,
                                                )
                                            {
                                                log::warn!(
                                                    "[root-sync] initial sync_config_locked failed: {err}"
                                                );
                                            }
                                        })
                                        .await;
                                        refresh_cached_stop_service();
                                        MediaSupervisor::global().notify_config_reload();
                                        if prev_id != Config::get_id()
                                            || prev_pk != Config::get_key_pair().1
                                        {
                                            RendezvousMediator::restart();
                                        }
                                        last_synced_pair = Some((root_cfg, root_cfg2));
                                        is_root_config_empty = false;
                                        log::info!("[root-sync] synced initial config from root daemon");
                                    } else {
                                        is_root_config_empty = true;
                                        log::info!("[root-sync] root config empty; will initialize from user config");
                                    }
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
        if attempt >= 10 {
            if let Some(tx) = sync_done_tx.take() {
                let _ = tx.send(());
            }
            if !Config::get().is_empty() || LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
                log::warn!(
                    "[root-sync] root daemon unavailable during startup while local user config exists; advancing to user -> root sync without overwriting user state"
                );
                break;
            }
            if attempt == 10 {
                log::warn!(
                    "[root-sync] root daemon unavailable and user config empty; continuing background retry every 30s"
                );
            }
        }
        let delay = if attempt < 10 {
            Duration::from_millis((attempt * 300).min(3_000))
        } else {
            Duration::from_secs(30)
        };
        tokio::time::sleep(delay).await;
    }

    // Strictly initialize trusted-device storage AFTER Phase 1 root -> user
    // reconciliation finishes so we never race against incoming rotated grants.
    if !crate::disk_log::is_disk_shedding() {
        let _ = tokio::task::spawn_blocking(|| {
            if let Err(err) = crate::trusted_devices_store::initialize() {
                log::warn!("[root-sync] post-sync trusted_devices initialize failed: {err}");
            }
        })
        .await;
    }

    if let Some(tx) = sync_done_tx.take() {
        let _ = tx.send(());
    }

    // Phase 2: steady-state user -> root push loop.
    // Avoid reading `RustDesk2.toml` from disk every 30s on idle ticks, while
    // ALWAYS refreshing authoritative disk `trusted_devices_v2` under
    // `GRANTS_LOCK` right before any actual push so `--media-worker` enrollments
    // are never clobbered by a cached snapshot.
    let mut last_disk_sync = Instant::now();
    let mut woken_by_notify = true;
    loop {
        let cfg = Config::get();
        let need_disk_refresh = woken_by_notify
            || is_root_config_empty
            || (!crate::disk_log::is_disk_shedding()
                && last_disk_sync.elapsed() >= Duration::from_secs(300));
        let cfg2 = if need_disk_refresh {
            last_disk_sync = Instant::now();
            tokio::task::spawn_blocking(|| {
                crate::trusted_devices_store::snapshot_config2_for_sync(true)
            })
            .await
            .unwrap_or_else(|_| crate::trusted_devices_store::snapshot_config2_for_sync(false))
        } else {
            crate::trusted_devices_store::snapshot_config2_for_sync(false)
        };
        let mut current_pair = (cfg, cfg2);
        let should_push = last_synced_pair.as_ref() != Some(&current_pair)
            || (is_root_config_empty && !current_pair.0.is_empty());

        if should_push {
            if !need_disk_refresh {
                last_disk_sync = Instant::now();
                let fresh_cfg2 = tokio::task::spawn_blocking(|| {
                    crate::trusted_devices_store::snapshot_config2_for_sync(true)
                })
                .await
                .unwrap_or_else(|_| current_pair.1.clone());
                current_pair.1 = fresh_cfg2;
            }
            if let Some(stream) = connect_root_daemon_verified().await {
                let mut framed = Framed::new(stream, BytesCodec::new());
                let payload = json!({"t": "SyncConfig", "c": [&current_pair.0, &current_pair.1]});
                if send_json(&mut framed, &payload).await.is_ok() {
                    if let Ok(Some(Ok(resp_bytes))) =
                        tokio::time::timeout(Duration::from_secs(2), framed.next()).await
                    {
                        if let Ok(val) = serde_json::from_slice::<Value>(&resp_bytes) {
                            if val.get("t").and_then(Value::as_str) == Some("SyncConfig")
                                && val.get("c").map_or(true, Value::is_null)
                            {
                                last_synced_pair = Some(current_pair);
                                is_root_config_empty = false;
                            }
                        }
                    }
                }
            }
        }
        let sleep_dur = if is_root_config_empty {
            Duration::from_secs(2)
        } else {
            Duration::from_secs(60)
        };
        woken_by_notify = tokio::select! {
            _ = ROOT_SYNC_NOTIFY.notified() => true,
            _ = tokio::time::sleep(sleep_dur) => false,
        };
    }
}

/// Opens `dir` with `O_RDONLY | O_DIRECTORY | O_NOFOLLOW`, verifies ownership by
/// `self_uid`, tightens permissions via `fchmod(dirfd, mode)`, and returns the
/// owned directory file descriptor so subsequent unlink/pid writes are immune
/// to symlink/TOCTOU races (even when running as `root`).
fn open_secure_ipc_dir_fd(dir: &Path, mode: u32) -> std::io::Result<OwnedFd> {
    use std::os::unix::ffi::OsStrExt;

    let c_dir = CString::new(dir.as_os_str().as_bytes())
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid dir path"))?;

    let open_existing = || -> std::io::Result<OwnedFd> {
        let fd = unsafe {
            libc::open(
                c_dir.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            )
        };
        if fd < 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(unsafe { OwnedFd::from_raw_fd(fd) })
    };

    let dir_fd = match open_existing() {
        Ok(fd) => fd,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            if unsafe { libc::mkdir(c_dir.as_ptr(), mode as libc::mode_t) } != 0 {
                let mk_err = std::io::Error::last_os_error();
                if mk_err.kind() != std::io::ErrorKind::AlreadyExists {
                    return Err(mk_err);
                }
            }
            open_existing()?
        }
        Err(err) => return Err(err),
    };

    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    if unsafe { libc::fstat(dir_fd.as_raw_fd(), &mut st) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let self_uid = unsafe { libc::geteuid() };
    if (st.st_mode & libc::S_IFMT) != libc::S_IFDIR || st.st_uid != self_uid {
        return Err(std::io::Error::new(
            std::io::ErrorKind::PermissionDenied,
            format!(
                "ipc parent '{}' owned by uid {} (expected {})",
                dir.display(),
                st.st_uid,
                self_uid
            ),
        ));
    }
    if unsafe { libc::fchmod(dir_fd.as_raw_fd(), mode as libc::mode_t) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(dir_fd)
}

/// Writes `pid` to `pid_name` inside `dir_fd` using `openat(..., O_NOFOLLOW)`
/// so `kapidesk-daemon` (root) never follows a symlink in `/tmp`.
fn write_pid_file_nofollow(dir_fd: &OwnedFd, pid_name: &str, pid: u32) -> std::io::Result<()> {
    let c_name = CString::new(pid_name)
        .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid pid name"))?;
    let _ = unsafe { libc::unlinkat(dir_fd.as_raw_fd(), c_name.as_ptr(), 0) };
    let fd = unsafe {
        libc::openat(
            dir_fd.as_raw_fd(),
            c_name.as_ptr(),
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
            0o600 as libc::c_uint,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut file = unsafe { std::fs::File::from_raw_fd(fd) };
    write!(file, "{pid}")
}

/// Starts legacy `/tmp/RustDesk-<uid>/ipc` (or `_service`) listener for backward
/// compatibility. Hardened with `O_NOFOLLOW` dirfd verification, live-listener
/// preservation (never unlinks a live server's socket), same-bundle peer exe
/// check via `LOCAL_PEERPID`, and non-fatal ENOSPC backoff.
pub async fn run_legacy_unix_ipc_loop(postfix: String, daemon_sync_only: bool) {
    run_verified_unix_ipc_listener(postfix, daemon_sync_only, serve_ipc_stream).await;
}

pub async fn run_verified_unix_ipc_listener<F, Fut>(
    postfix: String,
    daemon_sync_only: bool,
    serve_user: F,
) where
    F: Fn(TokioUnixStream) -> Fut,
    Fut: std::future::Future<Output = ()> + Send + 'static,
{
    let mut backoff_secs: u64 = 2;
    let mut logged_failures: u32 = 0;
    loop {
        let path = Config::ipc_path(&postfix);
        let path_obj = Path::new(&path);
        let (Some(dir), Some(sock_name)) = (
            path_obj.parent(),
            path_obj.file_name().and_then(|s| s.to_str()),
        ) else {
            tokio::time::sleep(Duration::from_secs(30)).await;
            continue;
        };

        let dir_owned = dir.to_path_buf();
        let sock_name_owned = sock_name.to_owned();
        let path_owned = path.clone();
        let dir_mode = if daemon_sync_only { 0o711 } else { 0o700 };

        // Offload all synchronous `/tmp` directory / socket probing & unlinking
        // off the async worker pool so a stalled APFS volume can never stall IPC.
        let prep_res = tokio::task::spawn_blocking(move || -> Result<Option<OwnedFd>, String> {
            let dir_fd = open_secure_ipc_dir_fd(&dir_owned, dir_mode)
                .map_err(|err| format!("parent dir '{}' unavailable: {}", dir_owned.display(), err))?;
            // Never unlink a live rival listener's socket.
            match StdUnixStream::connect(&path_owned) {
                Ok(_) => return Ok(None),
                Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Some(dir_fd)),
                Err(err) if err.kind() == std::io::ErrorKind::ConnectionRefused => {}
                Err(err) => return Err(format!("cannot verify existing IPC listener: {err}")),
            }
            if let Ok(c_sock) = CString::new(sock_name_owned.as_str()) {
                let _ = unsafe { libc::unlinkat(dir_fd.as_raw_fd(), c_sock.as_ptr(), 0) };
            }
            Ok(Some(dir_fd))
        })
        .await;

        let dir_fd = match prep_res {
            Ok(Ok(Some(fd))) => fd,
            Ok(Ok(None)) => {
                logged_failures = logged_failures.saturating_add(1);
                if logged_failures <= 3 || backoff_secs >= 60 {
                    log::warn!(
                        "[legacy-ipc] socket '{}' is already owned by a live listener (retry in {}s)",
                        path,
                        backoff_secs
                    );
                }
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(60);
                continue;
            }
            Ok(Err(err_msg)) => {
                logged_failures = logged_failures.saturating_add(1);
                if logged_failures <= 3 || backoff_secs >= 60 {
                    log::warn!(
                        "[legacy-ipc] {} (XPC MachService still active; retry in {}s)",
                        err_msg,
                        backoff_secs
                    );
                }
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(60);
                continue;
            }
            Err(_) => {
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(60);
                continue;
            }
        };

        // Tighten umask around bind so even for the microsecond before chmod,
        // non-daemon sockets are never world-readable/writable.
        let prev_umask = if daemon_sync_only {
            None
        } else {
            Some(unsafe { libc::umask(0o077) })
        };
        let bind_res = tokio::net::UnixListener::bind(&path);
        if let Some(u) = prev_umask {
            unsafe {
                libc::umask(u);
            }
        }

        match bind_res {
            Ok(listener) => {
                backoff_secs = 2;
                logged_failures = 0;
                let path_chmod = path.clone();
                let pid_name = format!("{sock_name}.pid");
                let _ = tokio::task::spawn_blocking(move || {
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let sock_mode = if daemon_sync_only { 0o666 } else { 0o600 };
                        let _ = std::fs::set_permissions(
                            &path_chmod,
                            std::fs::Permissions::from_mode(sock_mode),
                        );
                    }
                    let _ = write_pid_file_nofollow(&dir_fd, &pid_name, std::process::id());
                })
                .await;
                log::info!("[legacy-ipc] listening on {}", path);
                let self_uid = unsafe { libc::geteuid() };
                loop {
                    match listener.accept().await {
                        Ok((stream, _)) => {
                            let peer_uid = stream.peer_cred().ok().map(|c| c.uid());
                            let peer_pid = crate::power::unix_peer_pid(stream.as_raw_fd());
                            let uid_ok = if daemon_sync_only {
                                match peer_uid {
                                    Some(0) => true,
                                    Some(uid) => crate::power::console_user()
                                        .map(|u| u.uid == uid)
                                        .unwrap_or(false),
                                    None => false,
                                }
                            } else {
                                matches!(peer_uid, Some(uid) if uid == self_uid || uid == 0)
                            };
                            let exe_ok = peer_pid.is_some_and(|pid| {
                                crate::power::is_peer_same_bundle_executable(
                                    pid,
                                    ALLOWED_BUNDLE_EXECUTABLES,
                                )
                            });
                            if !uid_ok || !exe_ok {
                                log::warn!(
                                    "[legacy-ipc] rejected peer uid={:?} pid={:?} on '{}'",
                                    peer_uid,
                                    peer_pid,
                                    path
                                );
                                continue;
                            }
                            if daemon_sync_only {
                                tokio::spawn(async move {
                                    serve_daemon_sync_only_ipc_stream(stream).await;
                                });
                            } else {
                                tokio::spawn(serve_user(stream));
                            }
                        }
                        Err(err) => {
                            log::warn!("[legacy-ipc] accept error on '{}': {}", path, err);
                            break;
                        }
                    }
                }
            }
            Err(err) => {
                logged_failures = logged_failures.saturating_add(1);
                if logged_failures <= 3 || backoff_secs >= 60 {
                    log::warn!(
                        "[legacy-ipc] bind '{}' degraded (XPC MachService still active; retry in {}s): {}",
                        path,
                        backoff_secs,
                        err
                    );
                }
                tokio::time::sleep(Duration::from_secs(backoff_secs)).await;
                backoff_secs = (backoff_secs * 2).min(60);
            }
        }
    }
}

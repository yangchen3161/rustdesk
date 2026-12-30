//! On-demand macOS `--media-worker` supervisor & in-kernel XPC fd handoff bridge.
//!
//! Security & Reliability properties:
//! 1. **Zero exposed loopback listening port**: `kapidesk-agent` binds `127.0.0.1:0`,
//!    immediately connects to itself in < 0.1ms (verifying `server.peer_addr() == client.local_addr()`),
//!    drops the listener BEFORE handing off, and transfers `client_tcp`'s fd directly
//!    into `--media-worker` over authenticated macOS XPC (`xpc_dictionary_set_fd`).
//!    No local process of any UID can ever slowloris or hijack a listening port.
//! 2. **Strict PID binding**: `pull_session_for_worker` requires `caller_pid == spawned_worker_pid`,
//!    preventing arbitrary same-UID processes from popping handoff descriptors or
//!    temporary passwords.
//! 3. **Fresh config sync**: Every `SessionHandoffDescriptor` carries the latest
//!    authoritative `(Config, Config2)` snapshot + `TEMPORARY_PASSWORD` so `--media-worker`
//!    never authenticates against stale rotated passwords/salts/2FA/options.
//! 4. **Idle-exit respawn & stale descriptor cleanup**: While waiting for the worker
//!    to claim a queued session, if the worker exits mid-teardown, `MediaSupervisor`
//!    immediately respawns a fresh worker. Expired or unclaimed descriptors are purged.
//! 5. Independent read and write pumps for TCP, KCP, WebSocket and WebRTC handoffs.

use std::{
    collections::{HashMap, VecDeque},
    io,
    net::SocketAddr,
    os::unix::io::{FromRawFd, IntoRawFd, OwnedFd},
    path::PathBuf,
    pin::Pin,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicI64, AtomicU64, AtomicUsize, Ordering},
        Arc, Condvar, Mutex, RwLock,
    },
    task::{Context as TaskContext, Poll},
    time::{Duration, Instant},
};

use bytes::Bytes;
use hbb_common::{
    anyhow::{bail, Context},
    base64::{engine::general_purpose::STANDARD as BASE64, Engine as _},
    bytes_codec::BytesCodec,
    config::{allow_insecure_tls_fallback, Config, Config2, CONNECT_TIMEOUT, RELAY_PORT},
    futures::{sink, stream, Sink, SinkExt, StreamExt},
    log, password_security,
    protobuf::Message as _,
    rendezvous_proto::{ControlPermissions, ControlledContext, RendezvousMessage, RequestRelay},
    socket_client,
    tcp::{new_listener, DynTcpStream, FramedStream},
    timeout,
    tls::{self, TlsType},
    tokio::{
        self,
        io::{AsyncRead, AsyncWrite, ReadBuf},
        net::{TcpListener, TcpStream},
        sync::{mpsc, Notify},
        task::JoinSet,
    },
    tokio_util::codec::{FramedRead, FramedWrite},
    websocket::{check_ws, is_ws_endpoint},
    ResultType, Stream,
};
use kapidesk_xpc::{SessionHandoffDescriptor, WorkerConfigReload};
use tokio_tungstenite::{
    client_async_tls_with_config,
    tungstenite::{Error as WsError, Message as WsMessage},
    Connector, WebSocketStream,
};
use uuid::Uuid;

pub const ENV_MEDIA_WORKER_BIN: &str = "KAPIDESK_MEDIA_WORKER_BIN";

#[derive(Clone, Default)]
pub struct ConnectionMeta {
    pub control_permissions: Option<ControlPermissions>,
    pub controlled_context: Option<ControlledContext>,
    pub is_kcp: bool,
}

pub struct Server {
    _unused: (),
}

impl Server {
    pub fn close_connections(&mut self) {
        MediaSupervisor::global().terminate_worker_if_running();
    }
}

pub type ServerPtr = Arc<RwLock<Server>>;

pub fn new() -> ServerPtr {
    Arc::new(RwLock::new(Server { _unused: () }))
}

#[cfg(test)]
pub fn new_for_test() -> ServerPtr {
    new()
}

pub fn check_zombie() {}

struct PendingSession {
    desc: SessionHandoffDescriptor,
    client_fd: OwnedFd,
    expires_at: Instant,
    claimed: Arc<Notify>,
}

const SWITCH_SIDES_UUID_TTL: Duration = Duration::from_secs(10);

pub enum WorkerPullOutcome {
    Session(SessionHandoffDescriptor, OwnedFd),
    ConfigReload(WorkerConfigReload),
    Empty,
}

pub struct MediaSupervisor {
    pending: Mutex<VecDeque<PendingSession>>,
    pending_cv: Condvar,
    worker: Mutex<Option<Child>>,
    active_sessions: AtomicUsize,
    /// Authoritative remote-desktop video session count reported by `--media-worker`.
    remote_video_sessions: AtomicUsize,
    /// Latest remote input timestamps & control-permissions flag synced from `--media-worker`.
    worker_mouse_move_time: AtomicI64,
    worker_click_time: AtomicI64,
    worker_remote_modify_perm: Mutex<Option<bool>>,
    /// Monotonic generation bumped when GUI updates options / config / trusted devices /
    /// voice-call-input / temporary-password so a live `--media-worker` reloads in <5ms.
    config_gen: AtomicU64,
    /// Monotonic temporary-password generation so concurrent session handoffs
    /// never roll back a rotated one-time password.
    temp_password_gen: AtomicU64,
    /// Direction 1 outbound Switch-Sides grants keyed by peer_id -> (created_at, uuid), 10s TTL.
    outbound_switch_sides: Mutex<HashMap<String, (Instant, Uuid)>>,
    /// Direction 2 inbound pending Switch-Sides grants keyed by peer_id -> (created_at, uuid, claimed),
    /// 10s TTL with claimed-tombstone retention to prevent replay.
    pending_switch_sides: Mutex<HashMap<String, (Instant, Uuid, bool)>>,
    /// Only enabled by integration tests to allow an in-process simulated worker
    /// running under the test process's own PID to pull sessions.
    allow_self_pid_as_worker: AtomicBool,
}

lazy_static::lazy_static! {
    static ref GLOBAL_SUPERVISOR: Arc<MediaSupervisor> = Arc::new(MediaSupervisor::new());
}

impl MediaSupervisor {
    fn new() -> Self {
        Self {
            pending: Mutex::new(VecDeque::new()),
            pending_cv: Condvar::new(),
            worker: Mutex::new(None),
            active_sessions: AtomicUsize::new(0),
            remote_video_sessions: AtomicUsize::new(0),
            worker_mouse_move_time: AtomicI64::new(0),
            worker_click_time: AtomicI64::new(0),
            worker_remote_modify_perm: Mutex::new(None),
            config_gen: AtomicU64::new(1),
            temp_password_gen: AtomicU64::new(1),
            outbound_switch_sides: Mutex::new(HashMap::new()),
            pending_switch_sides: Mutex::new(HashMap::new()),
            allow_self_pid_as_worker: AtomicBool::new(false),
        }
    }

    pub fn global() -> &'static Arc<MediaSupervisor> {
        &GLOBAL_SUPERVISOR
    }

    pub fn set_allow_self_pid_for_test(&self, allow: bool) {
        self.allow_self_pid_as_worker.store(allow, Ordering::Release);
    }

    pub fn active_sessions(&self) -> usize {
        self.active_sessions.load(Ordering::Acquire)
    }

    pub fn remote_video_sessions(&self) -> usize {
        if !self.allow_self_pid_as_worker.load(Ordering::Acquire)
            && self.media_worker_pid().is_none()
        {
            return 0;
        }
        self.remote_video_sessions.load(Ordering::Acquire)
    }

    pub fn set_remote_video_sessions(&self, count: usize) {
        self.remote_video_sessions.store(count, Ordering::Release);
    }

    pub fn update_worker_runtime_state(
        &self,
        mouse_move_time: i64,
        click_time: i64,
        remote_modify_perm: Option<bool>,
        remote_video_sessions: usize,
    ) {
        self.worker_mouse_move_time
            .store(mouse_move_time, Ordering::Release);
        self.worker_click_time.store(click_time, Ordering::Release);
        *self.worker_remote_modify_perm.lock().unwrap() = remote_modify_perm;
        self.remote_video_sessions
            .store(remote_video_sessions, Ordering::Release);
    }

    fn reset_worker_runtime_state(&self) {
        self.remote_video_sessions.store(0, Ordering::Release);
        self.worker_mouse_move_time.store(0, Ordering::Release);
        self.worker_click_time.store(0, Ordering::Release);
        *self.worker_remote_modify_perm.lock().unwrap() = None;
    }

    pub fn worker_mouse_move_time(&self) -> i64 {
        if !self.allow_self_pid_as_worker.load(Ordering::Acquire)
            && self.media_worker_pid().is_none()
        {
            return 0;
        }
        self.worker_mouse_move_time.load(Ordering::Acquire)
    }

    pub fn worker_click_time(&self) -> i64 {
        if !self.allow_self_pid_as_worker.load(Ordering::Acquire)
            && self.media_worker_pid().is_none()
        {
            return 0;
        }
        self.worker_click_time.load(Ordering::Acquire)
    }

    pub fn worker_remote_modify_perm(&self) -> Option<bool> {
        if !self.allow_self_pid_as_worker.load(Ordering::Acquire)
            && self.media_worker_pid().is_none()
        {
            return None;
        }
        *self.worker_remote_modify_perm.lock().unwrap()
    }

    pub fn config_gen(&self) -> u64 {
        self.config_gen.load(Ordering::Acquire)
    }

    pub fn temp_password_gen(&self) -> u64 {
        self.temp_password_gen.load(Ordering::Acquire)
    }

    pub fn bump_temp_password_gen(&self) -> u64 {
        self.temp_password_gen.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn notify_config_reload(&self) {
        let _guard = self.pending.lock().unwrap();
        self.config_gen.fetch_add(1, Ordering::AcqRel);
        self.pending_cv.notify_all();
    }

    /// Direction 1: Mac A GUI calls `Data::SwitchSidesRequest(peer_id)`.
    pub fn insert_outbound_switch_sides_uuid(&self, id: String, uuid: Uuid) {
        let mut map = self.outbound_switch_sides.lock().unwrap();
        map.retain(|_, (ts, _)| ts.elapsed() < SWITCH_SIDES_UUID_TTL);
        map.insert(id, (Instant::now(), uuid));
    }

    /// Direction 1: Mac A `--media-worker` claims the outbound grant when Mac B connects back.
    pub fn claim_outbound_switch_sides_uuid(&self, id: &str, uuid: &Uuid) -> bool {
        let mut map = self.outbound_switch_sides.lock().unwrap();
        map.retain(|_, (ts, _)| ts.elapsed() < SWITCH_SIDES_UUID_TTL);
        if map
            .get(id)
            .map(|(_, stored)| stored == uuid)
            .unwrap_or(false)
        {
            map.remove(id);
            true
        } else {
            false
        }
    }

    /// Direction 2: Mac B `--media-worker` inserts an inbound grant before spawning GUI.
    /// Rejects duplicates/replays while the same `(id, uuid)` is still within 10s TTL.
    pub fn insert_pending_switch_sides_uuid(&self, id: String, uuid: Uuid) -> bool {
        let mut map = self.pending_switch_sides.lock().unwrap();
        map.retain(|_, (ts, _, _)| ts.elapsed() < SWITCH_SIDES_UUID_TTL);
        if let Some((_, existing_uuid, _)) = map.get(&id) {
            if *existing_uuid == uuid {
                return false;
            }
        }
        map.insert(id, (Instant::now(), uuid, false));
        true
    }

    /// Direction 2: Mac B GUI checks `Data::SwitchSidesUuid(..., Check)` on `kapidesk-agent`.
    pub fn has_pending_switch_sides_uuid(&self, id: &str, uuid: &Uuid) -> bool {
        let mut map = self.pending_switch_sides.lock().unwrap();
        map.retain(|_, (ts, _, _)| ts.elapsed() < SWITCH_SIDES_UUID_TTL);
        map.get(id)
            .map(|(_, stored_uuid, claimed)| stored_uuid == uuid && !*claimed)
            == Some(true)
    }

    /// Direction 2: Mac B GUI consumes `Data::SwitchSidesUuid(..., Consume)` on `kapidesk-agent`,
    /// retaining a claimed tombstone until 10s TTL expires so replays cannot re-spawn connections.
    pub fn claim_pending_switch_sides_uuid(&self, id: &str, uuid: &Uuid) -> bool {
        let mut map = self.pending_switch_sides.lock().unwrap();
        map.retain(|_, (ts, _, _)| ts.elapsed() < SWITCH_SIDES_UUID_TTL);
        if let Some((_, stored_uuid, claimed)) = map.get_mut(id) {
            if stored_uuid == uuid && !*claimed {
                *claimed = true;
                return true;
            }
        }
        false
    }

    pub fn media_worker_pid(&self) -> Option<u32> {
        let mut guard = self.worker.lock().unwrap();
        if let Some(child) = guard.as_mut() {
            match child.try_wait() {
                Ok(None) => return Some(child.id()),
                Ok(Some(status)) => {
                    log::info!(
                        "[media-supervisor] worker pid={} exited: {}",
                        child.id(),
                        status
                    );
                    *guard = None;
                    self.reset_worker_runtime_state();
                }
                Err(_) => {
                    *guard = None;
                    self.reset_worker_runtime_state();
                }
            }
        }
        None
    }

    /// Strict authorization for `Worker*` XPC RPCs: only the exact `Child::id()`
    /// spawned by `MediaSupervisor` (or self PID in unit/integration tests) may
    /// pull session descriptors, fds, or temporary passwords.
    pub fn is_authorized_worker_pid(&self, caller_pid: i32) -> bool {
        if caller_pid <= 0 {
            return false;
        }
        if self.allow_self_pid_as_worker.load(Ordering::Acquire)
            && caller_pid == std::process::id() as i32
        {
            return true;
        }
        self.media_worker_pid()
            .is_some_and(|pid| pid as i32 == caller_pid)
    }

    pub fn terminate_worker_if_running(&self) {
        let mut guard = self.worker.lock().unwrap();
        if let Some(mut child) = guard.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
        let mut queue = self.pending.lock().unwrap();
        queue.clear();
        self.reset_worker_runtime_state();
    }

    fn resolve_media_worker_binary() -> PathBuf {
        #[cfg(any(test, debug_assertions))]
        if let Ok(override_path) = std::env::var(ENV_MEDIA_WORKER_BIN) {
            if !override_path.trim().is_empty() {
                return PathBuf::from(override_path);
            }
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                let sibling = dir.join("RustDesk");
                if sibling.is_file() {
                    return sibling;
                }
            }
        }
        let bundle = crate::plists::active_app_bundle();
        bundle.join("Contents/MacOS/RustDesk")
    }

    pub fn ensure_media_worker_running(&self) -> ResultType<u32> {
        let mut guard = self.worker.lock().unwrap();
        if let Some(child) = guard.as_mut() {
            match child.try_wait() {
                Ok(None) => return Ok(child.id()),
                Ok(Some(status)) => {
                    log::info!(
                        "[media-supervisor] previous media worker pid={} exited ({status}); respawning",
                        child.id()
                    );
                    *guard = None;
                }
                Err(err) => {
                    log::warn!("[media-supervisor] worker try_wait error: {err}");
                    *guard = None;
                }
            }
        }
        let bin = Self::resolve_media_worker_binary();
        if !bin.is_file() {
            bail!("media worker binary not found: {}", bin.display());
        }
        let mut cmd = Command::new(&bin);
        cmd.arg("--media-worker")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        if let Ok(svc) = std::env::var(kapidesk_xpc::ENV_AGENT_MACH_SERVICE) {
            if !svc.trim().is_empty() {
                cmd.env(kapidesk_xpc::ENV_AGENT_MACH_SERVICE, svc);
            }
        }
        let child = cmd
            .spawn()
            .with_context(|| format!("failed to spawn media worker: {}", bin.display()))?;
        let pid = child.id();
        log::info!(
            "[media-supervisor] spawned on-demand media worker pid={} ({})",
            pid,
            bin.display()
        );
        *guard = Some(child);
        Ok(pid)
    }

    fn enqueue_pending(&self, item: PendingSession) {
        let mut queue = self.pending.lock().unwrap();
        let now = Instant::now();
        queue.retain(|p| p.expires_at > now);
        if queue.len() >= 64 {
            queue.pop_front();
        }
        queue.push_back(item);
        self.pending_cv.notify_one();
    }

    fn cancel_pending(&self, session_id: &str) {
        let mut queue = self.pending.lock().unwrap();
        queue.retain(|p| p.desc.session_id != session_id);
    }

    fn snapshot_config_pair_nonblocking() -> (Config, Config2) {
        let cfg = Config::get();
        let cfg2 = crate::trusted_devices_store::snapshot_config2_for_sync(true);
        (cfg, cfg2)
    }

    /// Refreshes authoritative `(Config, Config2)`, `TEMPORARY_PASSWORD`,
    /// `config_gen`, and `temp_password_gen` at dequeue time so concurrent
    /// queued sessions NEVER roll back rotated passwords or revoked trusted devices.
    fn hydrate_handoff_descriptor(&self, mut desc: SessionHandoffDescriptor) -> SessionHandoffDescriptor {
        desc.config_gen = self.config_gen.load(Ordering::Acquire);
        desc.temp_password_gen = self.temp_password_gen.load(Ordering::Acquire);
        let pair = Self::snapshot_config_pair_nonblocking();
        desc.sync_config_json = serde_json::to_string(&pair).ok();
        desc.temporary_password = Some(password_security::temporary_password());
        desc
    }

    fn build_config_reload(&self, cur_gen: u64) -> WorkerConfigReload {
        let pair = Self::snapshot_config_pair_nonblocking();
        WorkerConfigReload {
            config_gen: cur_gen,
            temp_password_gen: self.temp_password_gen.load(Ordering::Acquire),
            sync_config_json: serde_json::to_string(&pair).ok(),
            voice_call_input: Config::get_option("voice-call-input"),
            temporary_password: Some(password_security::temporary_password()),
        }
    }

    /// Blocks up to `wait_ms` (clamped to `[50, 2_000]` to keep GCD threads free)
    /// and returns either a queued session handoff OR a live `ConfigReload` when
    /// GUI updated options/config/trusted-devices/voice-call-input/temporary-password
    /// while the worker is running.
    pub fn pull_session_or_reload_for_worker(
        &self,
        caller_pid: i32,
        wait_ms: u64,
        last_config_gen: u64,
    ) -> Result<WorkerPullOutcome, String> {
        if !self.is_authorized_worker_pid(caller_pid) {
            return Err(format!(
                "unauthorized worker pid={} (expected {:?})",
                caller_pid,
                self.media_worker_pid()
            ));
        }
        let timeout_dur = Duration::from_millis(wait_ms.clamp(50, 2_000));
        let deadline = Instant::now() + timeout_dur;
        let mut queue = self.pending.lock().unwrap();
        loop {
            let now = Instant::now();
            while let Some(front) = queue.front() {
                if front.expires_at <= now {
                    queue.pop_front();
                } else {
                    break;
                }
            }
            if let Some(item) = queue.pop_front() {
                item.claimed.notify_one();
                drop(queue);
                let fresh_desc = self.hydrate_handoff_descriptor(item.desc);
                return Ok(WorkerPullOutcome::Session(fresh_desc, item.client_fd));
            }
            let cur_gen = self.config_gen.load(Ordering::Acquire);
            if cur_gen > last_config_gen {
                drop(queue);
                return Ok(WorkerPullOutcome::ConfigReload(
                    self.build_config_reload(cur_gen),
                ));
            }
            if now >= deadline {
                return Ok(WorkerPullOutcome::Empty);
            }
            let (next_q, wait_res) = self
                .pending_cv
                .wait_timeout(queue, deadline.saturating_duration_since(now))
                .unwrap();
            queue = next_q;
            if wait_res.timed_out() {
                let now2 = Instant::now();
                while let Some(front) = queue.front() {
                    if front.expires_at <= now2 {
                        queue.pop_front();
                    } else {
                        break;
                    }
                }
                if let Some(item) = queue.pop_front() {
                    item.claimed.notify_one();
                    drop(queue);
                    let fresh_desc = self.hydrate_handoff_descriptor(item.desc);
                    return Ok(WorkerPullOutcome::Session(fresh_desc, item.client_fd));
                }
                let cur_gen2 = self.config_gen.load(Ordering::Acquire);
                if cur_gen2 > last_config_gen {
                    drop(queue);
                    return Ok(WorkerPullOutcome::ConfigReload(
                        self.build_config_reload(cur_gen2),
                    ));
                }
                return Ok(WorkerPullOutcome::Empty);
            }
        }
    }

    pub fn pull_session_for_worker(
        &self,
        caller_pid: i32,
        wait_ms: u64,
    ) -> Result<Option<(SessionHandoffDescriptor, OwnedFd)>, String> {
        let cur_gen = self.config_gen.load(Ordering::Acquire);
        match self.pull_session_or_reload_for_worker(caller_pid, wait_ms, cur_gen)? {
            WorkerPullOutcome::Session(desc, fd) => Ok(Some((desc, fd))),
            _ => Ok(None),
        }
    }
}

/// Creates a pre-connected loopback TCP pair entirely inside `kapidesk-agent`,
/// verifies exact 4-tuple peer match, and IMMEDIATELY closes the ephemeral
/// listener before returning `(server_tcp, client_owned_fd)`.
async fn create_preconnected_loopback_tcp_pair() -> ResultType<(TcpStream, OwnedFd)> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .await
        .context("failed to bind internal loopback pair")?;
    let bound_addr = listener.local_addr()?;

    let connect_fut = TcpStream::connect(bound_addr);
    let accept_fut = listener.accept();

    let (client_tcp, (mut server_tcp, mut server_peer)) =
        timeout(2_000, async { tokio::try_join!(connect_fut, accept_fut) })
            .await
            .context("timed out establishing internal loopback pair")?
            .context("failed establishing internal loopback pair")?;
    let client_local = client_tcp.local_addr()?;
    // If an unrelated connection somehow raced in the sub-millisecond window,
    // discard it and accept our own exact client_local peer.
    let mut attempts = 0;
    while server_peer != client_local && attempts < 8 {
        attempts += 1;
        let (s, peer) = timeout(1_000, listener.accept()).await??;
        server_tcp = s;
        server_peer = peer;
    }
    drop(listener);
    if server_peer != client_local {
        bail!("internal loopback pair peer mismatch");
    }

    let _ = server_tcp.set_nodelay(true);
    let _ = client_tcp.set_nodelay(true);
    let std_client = client_tcp.into_std()?;
    std_client.set_nonblocking(true)?;
    let raw_fd = std_client.into_raw_fd();
    let owned_fd = unsafe { OwnedFd::from_raw_fd(raw_fd) };
    Ok((server_tcp, owned_fd))
}

struct ActiveSessionGuard<'a>(&'a AtomicUsize);

impl<'a> ActiveSessionGuard<'a> {
    fn enter(counter: &'a AtomicUsize) -> Self {
        counter.fetch_add(1, Ordering::AcqRel);
        Self(counter)
    }
}

impl Drop for ActiveSessionGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

pub async fn create_tcp_connection(
    _server: ServerPtr,
    mut remote: Stream,
    peer_addr: SocketAddr,
    secure: bool,
    meta: ConnectionMeta,
) -> ResultType<()> {
    let supervisor = MediaSupervisor::global();

    let webrtc_dtls_fingerprint = if remote.is_webrtc() {
        let fp = remote.dtls_fingerprint(true).await.unwrap_or_default();
        if fp.is_empty() {
            remote.close_webrtc();
            bail!("WebRTC local DTLS fingerprint unavailable");
        }
        Some(fp)
    } else {
        None
    };

    let (server_tcp, client_fd) = match create_preconnected_loopback_tcp_pair().await {
        Ok(pair) => pair,
        Err(err) => {
            remote.close_webrtc();
            return Err(err);
        }
    };

    let control_permissions_b64 = meta
        .control_permissions
        .as_ref()
        .and_then(|cp| cp.write_to_bytes().ok())
        .map(|b| BASE64.encode(b));
    let controlled_context_b64 = meta
        .controlled_context
        .as_ref()
        .and_then(|cc| cc.write_to_bytes().ok())
        .map(|b| BASE64.encode(b));

    let session_id = Uuid::new_v4().to_string();
    // `temporary_password`, `sync_config_json`, `config_gen`, and `temp_password_gen`
    // are hydrated fresh at dequeue time in `hydrate_handoff_descriptor` so concurrent
    // sessions never deliver stale or rolled-back credentials.
    let desc = SessionHandoffDescriptor {
        session_id: session_id.clone(),
        peer_addr: peer_addr.to_string(),
        secure,
        is_kcp: meta.is_kcp,
        webrtc_dtls_fingerprint,
        control_permissions_b64,
        controlled_context_b64,
        temporary_password: None,
        sync_config_json: None,
        config_gen: 0,
        temp_password_gen: 0,
    };

    let sup_spawn = supervisor.clone();
    tokio::task::spawn_blocking(move || sup_spawn.ensure_media_worker_running()).await??;

    let claimed = Arc::new(Notify::new());
    const WORKER_HANDOFF_TIMEOUT: Duration = Duration::from_secs(30);
    let expires_at = Instant::now() + WORKER_HANDOFF_TIMEOUT;
    supervisor.enqueue_pending(PendingSession {
        desc,
        client_fd,
        expires_at,
        claimed: claimed.clone(),
    });

    // notify_one retains a permit if the XPC worker claimed before the
    // waiter started. Only worker health checks need a periodic wakeup.
    let watch_worker = async {
        loop {
            tokio::time::sleep(Duration::from_secs(1)).await;
            let worker = supervisor.clone();
            let result = tokio::task::spawn_blocking(move || {
                if worker.media_worker_pid().is_none() {
                    worker.ensure_media_worker_running()?;
                }
                Ok::<_, hbb_common::anyhow::Error>(())
            })
            .await;
            if !matches!(result, Ok(Ok(()))) {
                log::trace!("[media-supervisor] worker restart failed: {result:?}");
            }
        }
    };
    let deadline = tokio::time::Instant::from_std(expires_at);
    let claimed_in_time = tokio::select! {
        result = tokio::time::timeout_at(deadline, claimed.notified()) => result.is_ok(),
        _ = watch_worker, if !supervisor.allow_self_pid_as_worker.load(Ordering::Acquire) => false,
    };
    if !claimed_in_time {
        supervisor.cancel_pending(&session_id);
        bail!(
            "media worker did not claim handoff session {} within {}s",
            session_id,
            WORKER_HANDOFF_TIMEOUT.as_secs()
        );
    }

    let _guard = ActiveSessionGuard::enter(&supervisor.active_sessions);
    if let Err(err) = bridge_frames(&mut remote, server_tcp.into_split()).await {
        log::trace!("[media-supervisor] session {session_id} closed: {err}");
    }
    Ok(())
}

async fn forward_frames(
    source: impl stream::Stream<Item = std::io::Result<bytes::BytesMut>>,
    target: impl Sink<Bytes, Error = impl Into<hbb_common::anyhow::Error>>,
) -> ResultType<()> {
    tokio::pin!(source, target);
    while let Some(frame) = source.next().await {
        timeout(15_000, target.send(frame?.freeze()))
            .await?
            .map_err(Into::into)?;
    }
    Ok(())
}

async fn bridge_frames(
    remote: &mut Stream,
    (read, write): (
        impl tokio::io::AsyncRead + Unpin,
        impl tokio::io::AsyncWrite + Unpin + Send + 'static,
    ),
) -> ResultType<()> {
    let local_read = FramedRead::new(read, BytesCodec::new());
    let local_write = FramedWrite::new(write, BytesCodec::new());
    remote.set_send_timeout(15_000);
    match remote {
        Stream::Tcp(tcp) => {
            // Split the existing Framed so buffered data and KCP framing survive.
            let (tx, rx) = (&mut tcp.0).split();
            let rx = rx.map(|frame| {
                let mut data = frame?;
                if let Some(key) = tcp.2.as_mut() {
                    key.dec(&mut data)?;
                }
                Ok(data)
            });
            tokio::select! {
                result = forward_frames(rx, local_write) => result,
                result = forward_frames(local_read, tx) => result,
            }
        }
        Stream::WebRTC(rtc) => {
            let tx = sink::unfold(rtc.clone(), |mut writer, frame| async move {
                writer.send_bytes(frame).await?;
                Ok::<_, hbb_common::anyhow::Error>(writer)
            });
            let rx = stream::unfold(rtc, |reader| async move {
                reader.next().await.map(|frame| (frame, reader))
            });
            tokio::select! {
                result = forward_frames(rx, local_write) => result,
                result = forward_frames(local_read, tx) => result,
            }
        }
        Stream::WebSocket(ws) => {
            // Compatibility for an already-open hbb_common socket. Relay dials
            // split the socket before it becomes opaque and use the TCP arm.
            let (tx, mut rx) = mpsc::channel::<Bytes>(16);
            let mut writer = JoinSet::new();
            writer.spawn(async move {
                let mut local_write = local_write;
                while let Some(frame) = rx.recv().await {
                    timeout(15_000, local_write.send(frame)).await??;
                }
                Ok::<_, hbb_common::anyhow::Error>(())
            });
            let mut local_read = local_read;
            loop {
                tokio::select! {
                    Some(result) = writer.join_next() => return result?,
                    // Backpressure must still allow the worker's outbound frames through.
                    incoming = async {
                        let slot = tx.reserve().await?;
                        Ok::<_, hbb_common::anyhow::Error>((slot, ws.next().await))
                    } => {
                        let (slot, frame) = incoming?;
                        let Some(frame) = frame else { break };
                        slot.send(frame?.freeze());
                    }
                    outgoing = local_read.next() => {
                        let Some(frame) = outgoing else { return Ok(()) };
                        ws.send_bytes(frame?.freeze()).await?;
                    }
                }
            }
            drop(tx);
            if let Some(result) = timeout(15_000, writer.join_next()).await? {
                result??;
            }
            Ok(())
        }
    }
}

async fn accept_connection_(
    server: ServerPtr,
    socket: Stream,
    secure: bool,
    meta: ConnectionMeta,
    slot: crate::rendezvous_mediator::PunchSlot,
) -> ResultType<()> {
    let local_addr = socket.local_addr();
    drop(socket);
    let listener = new_listener(local_addr, true).await?;
    log::info!("Headless server listening on: {}", &listener.local_addr()?);
    if let Ok((stream, addr)) = timeout(CONNECT_TIMEOUT, listener.accept()).await? {
        drop(slot);
        stream.set_nodelay(true).ok();
        let stream_addr = stream.local_addr()?;
        create_tcp_connection(
            server,
            Stream::from(stream, stream_addr),
            addr,
            secure,
            meta,
        )
        .await?;
    }
    Ok(())
}

pub(crate) async fn accept_connection(
    server: ServerPtr,
    socket: Stream,
    peer_addr: SocketAddr,
    secure: bool,
    meta: ConnectionMeta,
    slot: crate::rendezvous_mediator::PunchSlot,
) {
    if let Err(err) = accept_connection_(server, socket, secure, meta, slot).await {
        log::warn!("Failed to accept connection from {}: {}", peer_addr, err);
    }
}

pub async fn create_relay_connection(
    server: ServerPtr,
    relay_server: String,
    uuid: String,
    peer_addr: SocketAddr,
    secure: bool,
    ipv4: bool,
    meta: ConnectionMeta,
) {
    if let Err(err) = create_relay_connection_(
        server,
        relay_server,
        uuid.clone(),
        peer_addr,
        secure,
        ipv4,
        meta,
    )
    .await
    {
        log::error!(
            "Failed to create relay connection for {} with uuid {}: {}",
            peer_addr,
            uuid,
            err
        );
    }
}

fn wrap_split_websocket_stream<S>(ws: WebSocketStream<S>, local_addr: SocketAddr) -> Stream
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let (mut ws_sink, mut ws_rx) = ws.split();
    let (peer, adapter) = tokio::io::duplex(64 * 1024);
    let (read, write) = tokio::io::split(adapter);
    let mut pumps = JoinSet::new();
    pumps.spawn(async move {
        let mut inbound = FramedWrite::new(write, BytesCodec::new());
        while let Some(message) = ws_rx.next().await {
            let message = message?;
            match message {
                WsMessage::Close(_) => break,
                WsMessage::Binary(_) | WsMessage::Text(_) => {
                    timeout(15_000, inbound.send(message.into_data())).await??;
                }
                _ => continue,
            }
        }
        Ok::<_, hbb_common::anyhow::Error>(())
    });
    pumps.spawn(async move {
        let mut outbound = FramedRead::new(read, BytesCodec::new());
        while let Some(frame) = outbound.next().await {
            timeout(15_000, ws_sink.send(WsMessage::Binary(frame?.freeze()))).await??;
        }
        Ok::<_, hbb_common::anyhow::Error>(())
    });
    tokio::spawn(async move {
        // Dropping the JoinSet cancels the other half even if a video write
        // is stalled. Both duplex halves must drop for the worker to see EOF.
        if let Some(result) = pumps.join_next().await {
            if !matches!(result, Ok(Ok(()))) {
                log::trace!("[media-supervisor] WebSocket relay closed: {result:?}");
            }
        }
    });
    Stream::Tcp(FramedStream::from(peer, local_addr))
}

// Apple Native TLS can start reading before its HTTP tunnel has flushed the handshake.
struct FlushBeforeRead<S>(S);

impl<S: AsyncRead + AsyncWrite + Unpin> AsyncRead for FlushBeforeRead<S> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        // A pending flush must still allow inbound frames to make progress.
        if let Poll::Ready(Err(err)) = Pin::new(&mut self.0).poll_flush(cx) {
            return Poll::Ready(Err(err));
        }
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl<S: AsyncWrite + Unpin> AsyncWrite for FlushBeforeRead<S> {
    fn poll_write(
        mut self: Pin<&mut Self>,
        cx: &mut TaskContext<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, buf)
    }

    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }

    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut TaskContext<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

async fn connect_websocket_relay(endpoint: &str, request: RendezvousMessage) -> ResultType<Stream> {
    let url = url::Url::parse(endpoint)?;
    let host = url.host_str().context("missing WebSocket relay host")?;
    let port = url
        .port_or_known_default()
        .context("missing WebSocket relay port")?;
    let target = format!("{host}:{port}");
    let proxy = Config::get_socks();
    let cached = tls::get_cached_tls_type(endpoint);
    let accept = tls::get_cached_tls_accept_invalid_cert(endpoint);
    let mut mode = cached.unwrap_or(TlsType::Rustls);
    let mut insecure = accept == Some(true);
    if insecure {
        mode = TlsType::Rustls;
    }
    loop {
        let connector = match mode {
            TlsType::Plain => Some(Connector::Plain),
            // With the locked native-tls feature, None uses the system verifier.
            TlsType::NativeTls => None,
            TlsType::Rustls => Some(Connector::Rustls(Arc::new(
                hbb_common::verifier::client_config(insecure)?,
            ))),
        };
        let tcp = match proxy.as_ref() {
            Some(proxy) => {
                FramedStream::connect(target.as_str(), None, proxy, CONNECT_TIMEOUT).await?
            }
            None => FramedStream::new(target.as_str(), None, CONNECT_TIMEOUT).await?,
        };
        let local_addr = tcp.local_addr();
        let mut socket = tcp.0.into_inner();
        if cfg!(any(target_os = "macos", target_os = "ios"))
            && url.scheme() == "wss"
            && matches!(mode, TlsType::NativeTls)
            && proxy.as_ref().is_some_and(|conf| {
                url::Url::parse(&conf.proxy)
                    .is_ok_and(|url| matches!(url.scheme(), "http" | "https"))
            })
        {
            socket = DynTcpStream(Box::new(FlushBeforeRead(socket)));
        }
        match client_async_tls_with_config(endpoint, socket, None, connector).await {
            Ok((mut ws, _)) => {
                tls::upsert_tls_cache(endpoint, mode, insecure);
                ws.send(WsMessage::Binary(request.write_to_bytes()?.into()))
                    .await?;
                return Ok(wrap_split_websocket_stream(ws, local_addr));
            }
            Err(err @ (WsError::Tls(_) | WsError::Io(_))) => {
                if cached.is_none() && matches!(mode, TlsType::Rustls) && !insecure {
                    mode = TlsType::NativeTls;
                } else if accept.is_none() && !insecure && allow_insecure_tls_fallback() {
                    mode = TlsType::Rustls;
                    insecure = true;
                } else {
                    return Err(err.into());
                }
            }
            Err(err) => return Err(err.into()),
        }
    }
}

pub async fn connect_relay_stream(
    relay_server: String,
    uuid: String,
    ipv4: bool,
) -> ResultType<Stream> {
    let relay_server = crate::check_port(relay_server, RELAY_PORT);
    let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));
    let target = socket_client::ipv4_to_ipv6(relay_server, ipv4 || use_ws_proxy);
    let mut msg_out = RendezvousMessage::new();
    let licence_key = crate::get_key(true).await;
    msg_out.set_request_relay(RequestRelay {
        licence_key,
        uuid,
        ..Default::default()
    });
    let mut stream = if hbb_common::webrtc::is_webrtc_endpoint(&target) {
        socket_client::connect_tcp(target, CONNECT_TIMEOUT).await?
    } else {
        let endpoint = check_ws(&target);
        if is_ws_endpoint(&endpoint) {
            return timeout(CONNECT_TIMEOUT, connect_websocket_relay(&endpoint, msg_out)).await?;
        }
        socket_client::connect_tcp_local(target, None, CONNECT_TIMEOUT).await?
    };
    stream.send(&msg_out).await?;
    Ok(stream)
}

async fn create_relay_connection_(
    server: ServerPtr,
    relay_server: String,
    uuid: String,
    peer_addr: SocketAddr,
    secure: bool,
    ipv4: bool,
    meta: ConnectionMeta,
) -> ResultType<()> {
    let stream = connect_relay_stream(relay_server, uuid, ipv4).await?;
    create_tcp_connection(server, stream, peer_addr, secure, meta).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn proxy_read_flushes_buffered_writes_even_when_the_reply_is_ready() {
        use hbb_common::tokio::io::{duplex, AsyncReadExt, AsyncWriteExt, BufWriter};

        let (socket, mut proxy) = duplex(1);
        let mut tunnel = FlushBeforeRead(BufWriter::new(socket));
        tunnel.write_all(b"a").await.unwrap();
        proxy.write_all(b"1").await.unwrap();
        assert_eq!(
            timeout(1000, tunnel.read_u8()).await.unwrap().unwrap(),
            b'1'
        );
        assert_eq!(timeout(1000, proxy.read_u8()).await.unwrap().unwrap(), b'a');

        // Two bytes cannot flush into a one-byte tunnel until the proxy reads again.
        tunnel.write_all(b"bc").await.unwrap();
        proxy.write_all(b"2").await.unwrap();
        assert_eq!(
            timeout(1000, tunnel.read_u8()).await.unwrap().unwrap(),
            b'2'
        );
        assert_eq!(timeout(1000, proxy.read_u8()).await.unwrap().unwrap(), b'b');
    }

    #[tokio::test]
    async fn websocket_backpressure_does_not_delay_input_or_eof() {
        use hbb_common::{tokio::net::TcpSocket, tokio_util::codec::Framed};

        let socket = TcpSocket::new_v4().unwrap();
        socket.set_recv_buffer_size(4096).unwrap();
        socket.bind("127.0.0.1:0".parse().unwrap()).unwrap();
        let listener = socket.listen(1).unwrap();
        let endpoint = format!("ws://{}/ws/relay", listener.local_addr().unwrap());
        let (mut remote, mut relay) = timeout(5_000, async {
            let accept = async {
                let (tcp, _) = listener.accept().await.unwrap();
                tokio_tungstenite::accept_async(tcp).await.unwrap()
            };
            let (remote, relay) = tokio::join!(
                connect_relay_stream(endpoint, "pair-17".into(), true),
                accept,
            );
            (remote.unwrap(), relay)
        })
        .await
        .unwrap();
        assert!(matches!(remote, Stream::Tcp(_)));
        let request = relay.next().await.unwrap().unwrap().into_data();
        assert_eq!(
            RendezvousMessage::parse_from_bytes(&request)
                .unwrap()
                .request_relay()
                .uuid,
            "pair-17"
        );

        let (local, worker) = tokio::io::duplex(8192);
        let (mut video, mut input) = Framed::new(worker, BytesCodec::new()).split();
        let bridge =
            tokio::spawn(async move { bridge_frames(&mut remote, tokio::io::split(local)).await });
        let mut sending = tokio::spawn(async move {
            let frame = Bytes::from(vec![1; 1024 * 1024]);
            for _ in 0..16 {
                video.send(frame.clone()).await?;
            }
            Ok::<_, std::io::Error>(())
        });
        // Peek without draining the small receive window, then prove the worker is blocked.
        let mut first = [0];
        assert_eq!(
            timeout(2_000, relay.get_mut().peek(&mut first))
                .await
                .unwrap()
                .unwrap(),
            1
        );
        assert!(timeout(150, &mut sending).await.is_err());
        relay
            .send(WsMessage::Binary(Bytes::from_static(b"input")))
            .await
            .unwrap();
        let frame = timeout(2_000, input.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&frame[..], b"input");
        assert!(!sending.is_finished());
        relay.close(None).await.unwrap();
        assert!(timeout(2_000, input.next()).await.unwrap().is_none());
        assert!(timeout(2_000, sending).await.unwrap().unwrap().is_err());
        let _ = timeout(2_000, bridge).await.unwrap().unwrap();
    }

    #[tokio::test]
    async fn worker_receives_input_while_remote_video_write_is_blocked() {
        use hbb_common::{tcp::FramedStream, tokio::io::duplex, tokio_util::codec::Framed};
        let (local, worker) = duplex(8192);
        let mut worker = Framed::new(worker, BytesCodec::new());
        let (remote, peer) = duplex(16);
        let mut remote = Stream::Tcp(FramedStream::from(remote, "127.0.0.1:0".parse().unwrap()));
        let mut peer = Framed::new(peer, BytesCodec::new());
        let bridge =
            tokio::spawn(async move { bridge_frames(&mut remote, tokio::io::split(local)).await });
        worker.send(Bytes::from(vec![1; 4096])).await.unwrap();
        // Consume just one byte to prove the oversized write is in progress.
        let mut first = [0];
        timeout(
            2_000,
            tokio::io::AsyncReadExt::read_exact(peer.get_mut(), &mut first),
        )
        .await
        .unwrap()
        .unwrap();
        peer.send(Bytes::from_static(b"input")).await.unwrap();
        let input = timeout(2_000, worker.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(&input[..], b"input");
        bridge.abort();
    }

    #[tokio::test]
    async fn preconnected_loopback_pair_transfers_data_with_listener_closed() {
        let (mut srv, client_fd) = create_preconnected_loopback_tcp_pair().await.unwrap();
        let std_client = unsafe { std::net::TcpStream::from_raw_fd(client_fd.into_raw_fd()) };
        let mut cli = TcpStream::from_std(std_client).unwrap();
        use hbb_common::tokio::io::{AsyncReadExt, AsyncWriteExt};
        cli.write_all(b"ping").await.unwrap();
        let mut buf = [0u8; 4];
        srv.read_exact(&mut buf).await.unwrap();
        assert_eq!(&buf, b"ping");
    }
}

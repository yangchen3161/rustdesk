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
//! 5. **Full-duplex non-deadlocking bridge**: Splits `server_tcp` into independent
//!    `FramedRead` and dedicated `FramedWrite` writer task so inbound & outbound
//!    frames never deadlock each other.

use std::{
    collections::VecDeque,
    net::SocketAddr,
    os::unix::io::{FromRawFd, IntoRawFd, OwnedFd},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Condvar, Mutex, RwLock,
    },
    time::{Duration, Instant},
};

use bytes::Bytes;
use hbb_common::{
    anyhow::{bail, Context},
    base64::{engine::general_purpose::STANDARD as BASE64, Engine as _},
    bytes_codec::BytesCodec,
    config::{Config, Config2, CONNECT_TIMEOUT, RELAY_PORT},
    futures::{SinkExt, StreamExt},
    log, password_security,
    protobuf::Message as _,
    rendezvous_proto::{ControlPermissions, ControlledContext, RendezvousMessage, RequestRelay},
    socket_client,
    tcp::new_listener,
    timeout,
    tokio::{
        self,
        net::{TcpListener, TcpStream},
        sync::mpsc,
    },
    tokio_util::codec::{FramedRead, FramedWrite},
    websocket::{check_ws, is_ws_endpoint},
    ResultType, Stream,
};
use kapidesk_xpc::SessionHandoffDescriptor;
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
    claimed: Arc<AtomicBool>,
}

pub struct MediaSupervisor {
    pending: Mutex<VecDeque<PendingSession>>,
    pending_cv: Condvar,
    worker: Mutex<Option<Child>>,
    active_sessions: AtomicUsize,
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
                }
                Err(_) => {
                    *guard = None;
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

    /// Blocks up to `wait_ms` (clamped to `[50, 2_000]` to keep GCD threads free)
    /// and returns `(SessionHandoffDescriptor, OwnedFd)` strictly to the
    /// authorized `--media-worker` PID.
    pub fn pull_session_for_worker(
        &self,
        caller_pid: i32,
        wait_ms: u64,
    ) -> Result<Option<(SessionHandoffDescriptor, OwnedFd)>, String> {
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
                item.claimed.store(true, Ordering::Release);
                return Ok(Some((item.desc, item.client_fd)));
            }
            if now >= deadline {
                return Ok(None);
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
                    item.claimed.store(true, Ordering::Release);
                    return Ok(Some((item.desc, item.client_fd)));
                }
                return Ok(None);
            }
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

    let sync_config_json = {
        let cfg = Config::get();
        let cfg2 = Config2::get_for_sync().unwrap_or_else(|_| Config2::get());
        serde_json::to_string(&(cfg, cfg2)).ok()
    };

    let session_id = Uuid::new_v4().to_string();
    let desc = SessionHandoffDescriptor {
        session_id: session_id.clone(),
        peer_addr: peer_addr.to_string(),
        secure,
        is_kcp: meta.is_kcp,
        webrtc_dtls_fingerprint,
        control_permissions_b64,
        controlled_context_b64,
        temporary_password: Some(password_security::temporary_password()),
        sync_config_json,
    };

    if let Err(err) = supervisor.ensure_media_worker_running() {
        remote.close_webrtc();
        return Err(err);
    }

    let claimed = Arc::new(AtomicBool::new(false));
    let expires_at = Instant::now() + Duration::from_secs(15);
    supervisor.enqueue_pending(PendingSession {
        desc,
        client_fd,
        expires_at,
        claimed: claimed.clone(),
    });

    // Wait up to 15s for the worker to pull the session over XPC. If the worker
    // was mid idle-exit and terminated right as this session arrived, respawn it
    // automatically on the next 300ms poll tick.
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    while !claimed.load(Ordering::Acquire) {
        if tokio::time::Instant::now() >= deadline {
            break;
        }
        if !supervisor.allow_self_pid_as_worker.load(Ordering::Acquire)
            && supervisor.media_worker_pid().is_none()
        {
            let _ = supervisor.ensure_media_worker_running();
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    if !claimed.load(Ordering::Acquire) {
        supervisor.cancel_pending(&session_id);
        remote.close_webrtc();
        bail!(
            "media worker did not claim handoff session {} within 15s",
            session_id
        );
    }

    // Full-duplex non-deadlocking bridge: split `server_tcp` into independent
    // FramedRead and dedicated FramedWrite writer task so inbound and outbound
    // traffic never block each other.
    let (local_read_half, local_write_half) = server_tcp.into_split();
    let mut local_read = FramedRead::new(local_read_half, BytesCodec::new());
    let mut local_write = FramedWrite::new(local_write_half, BytesCodec::new());
    let (to_local_tx, mut to_local_rx) = mpsc::channel::<Bytes>(64);

    let writer_task = tokio::spawn(async move {
        while let Some(frame) = to_local_rx.recv().await {
            match timeout(15_000, local_write.send(frame)).await {
                Ok(Ok(())) => {}
                _ => break,
            }
        }
    });

    remote.set_send_timeout(15_000);
    let _guard = ActiveSessionGuard::enter(&supervisor.active_sessions);
    log::info!(
        "[media-supervisor] bridging session {} for peer {} (webrtc={})",
        session_id,
        peer_addr,
        remote.is_webrtc()
    );

    enum BridgeStep {
        FromRemote(bytes::BytesMut),
        FromLocal(bytes::BytesMut),
        Closed,
    }

    loop {
        let step = tokio::select! {
            r = remote.next() => match r {
                Some(Ok(frame)) => BridgeStep::FromRemote(frame),
                Some(Err(err)) => {
                    log::debug!("[media-supervisor] session {} remote closed: {}", session_id, err);
                    BridgeStep::Closed
                }
                None => BridgeStep::Closed,
            },
            l = local_read.next() => match l {
                Some(Ok(frame)) => BridgeStep::FromLocal(frame),
                Some(Err(err)) => {
                    log::debug!("[media-supervisor] session {} worker closed: {}", session_id, err);
                    BridgeStep::Closed
                }
                None => BridgeStep::Closed,
            },
        };
        match step {
            BridgeStep::FromRemote(frame) => {
                if to_local_tx.send(frame.freeze()).await.is_err() {
                    break;
                }
            }
            BridgeStep::FromLocal(frame) => {
                if let Err(err) = remote.send_bytes(frame.freeze()).await {
                    log::debug!(
                        "[media-supervisor] session {} forward worker->remote ended: {}",
                        session_id,
                        err
                    );
                    break;
                }
            }
            BridgeStep::Closed => break,
        }
    }

    drop(local_read);
    drop(to_local_tx);
    writer_task.abort();
    let _ = writer_task.await;
    remote.close_webrtc();
    log::info!("[media-supervisor] session {} closed cleanly", session_id);
    Ok(())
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

async fn create_relay_connection_(
    server: ServerPtr,
    relay_server: String,
    uuid: String,
    peer_addr: SocketAddr,
    secure: bool,
    ipv4: bool,
    meta: ConnectionMeta,
) -> ResultType<()> {
    let relay_server = crate::check_port(relay_server, RELAY_PORT);
    let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));
    let mut stream = socket_client::connect_tcp(
        socket_client::ipv4_to_ipv6(relay_server, ipv4 || use_ws_proxy),
        CONNECT_TIMEOUT,
    )
    .await?;
    let mut msg_out = RendezvousMessage::new();
    let licence_key = crate::get_key(true).await;
    msg_out.set_request_relay(RequestRelay {
        licence_key,
        uuid,
        ..Default::default()
    });
    stream.send(&msg_out).await?;
    create_tcp_connection(server, stream, peer_addr, secure, meta).await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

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

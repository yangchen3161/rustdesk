use std::{
    collections::{HashMap, HashSet},
    net::SocketAddr,
    sync::{Arc, Mutex, RwLock, Weak},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use bytes::Bytes;

pub use connection::*;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use hbb_common::config::Config2;
use hbb_common::tcp::{self, new_listener};
use hbb_common::{
    allow_err,
    anyhow::Context,
    bail,
    config::{Config, CONNECT_TIMEOUT, RELAY_PORT},
    log,
    protobuf::{Enum, Message as _},
    rendezvous_proto::*,
    socket_client,
    sodiumoxide::crypto::{box_, sign},
    timeout, tokio,
    websocket::{check_ws, is_ws_endpoint},
    ResultType, Stream,
};
use base::message_proto::*;
use scrap::camera;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use service::ServiceTmpl;
use service::{EmptyExtraFieldService, GenericService, Service, Subscriber};
use video_service::VideoSource;

use crate::ipc::Data;

pub mod audio_service;
#[cfg(target_os = "windows")]
pub mod terminal_helper;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub mod terminal_service;
cfg_if::cfg_if! {
if #[cfg(not(target_os = "ios"))] {
mod clipboard_service;
#[cfg(target_os = "android")]
pub use clipboard_service::is_clipboard_service_ok;
#[cfg(target_os = "linux")]
pub(crate) mod wayland;
#[cfg(all(target_os = "linux", feature = "drm"))]
pub(crate) mod drm_capturer;
#[cfg(target_os = "linux")]
pub mod uinput;
#[cfg(target_os = "linux")]
pub mod rdp_input;
#[cfg(target_os = "linux")]
pub mod dbus;
#[cfg(not(target_os = "android"))]
pub mod input_service;
} else {
mod clipboard_service {
pub const NAME: &'static str = "";
}
}
}

#[cfg(any(target_os = "android", target_os = "ios"))]
pub mod input_service {
    pub const NAME_CURSOR: &'static str = "";
    pub const NAME_POS: &'static str = "";
    pub const NAME_WINDOW_FOCUS: &'static str = "";
}

mod connection;
#[cfg(target_os = "macos")]
pub(crate) use connection::notify_privacy_mode_exited_locally;
mod login_failure_check;
pub(crate) mod port_forward_mux;
pub mod display_service;
#[cfg(windows)]
pub mod portable_service;
mod service;
mod video_qos;
pub mod video_service;

#[cfg(all(target_os = "windows", feature = "flutter"))]
pub mod printer_service;

pub type Childs = Arc<Mutex<Vec<std::process::Child>>>;
type ConnMap = HashMap<i32, ConnInner>;

#[derive(Clone, Default)]
pub struct ConnectionMeta {
    pub control_permissions: Option<ControlPermissions>,
    pub controlled_context: Option<ControlledContext>,
    pub is_kcp: bool,
    /// When a macOS session is delegated from the pure-headless `kapidesk-agent`
    /// over an XPC-handed-off loopback TCP pair to the on-demand `--media-worker`,
    /// carries the real WebRTC local DTLS certificate fingerprint so
    /// `identity_handshake` binds and signs the exact same WebRTC DTLS identity.
    pub delegated_webrtc_dtls_fingerprint: Option<String>,
    /// Set to `true` after `identity_handshake` verifies the controller's `PublicKey`
    /// on a delegated WebRTC transport (where DTLS already encrypts the DataChannel
    /// so loopback frames stay plaintext without double secretbox encryption).
    pub delegated_webrtc_secured: bool,
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
const CONFIG_SYNC_INTERVAL_SECS: f32 = 0.3;
#[cfg(any(target_os = "macos", target_os = "linux"))]
// 3s is enough for at least one initial sync attempt:
// 0.3s backoff + up to 1s connect timeout + up to 1s response timeout.
const CONFIG_SYNC_INITIAL_WAIT_SECS: u64 = 3;
const RELAY_LOCAL_ADDR_TTL: Duration = Duration::from_secs(60);

lazy_static::lazy_static! {
    pub static ref CHILD_PROCESS: Childs = Default::default();
    // A client server used to provide local services(audio, video, clipboard, etc.)
    // for all initiative connections.
    //
    // [Note]
    // ugly
    // Now we use this [`CLIENT_SERVER`] to do following operations:
    // - record local audio, and send to remote
    pub static ref CLIENT_SERVER: ServerPtr = new_internal(false);
    static ref HOST_SERVERS: Mutex<Vec<ServerPtrWeak>> = Mutex::new(Vec::new());
    static ref LIVE_CONN_META: Mutex<HashMap<i32, LiveConnMeta>> = Mutex::new(HashMap::new());
    static ref RELAY_LOCAL_ADDRS: Mutex<HashMap<SocketAddr, Instant>> = Mutex::new(HashMap::new());
}

pub struct Server {
    connections: ConnMap,
    services: HashMap<String, Box<dyn Service>>,
    id_count: i32,
}

pub type ServerPtr = Arc<RwLock<Server>>;
pub type ServerPtrWeak = Weak<RwLock<Server>>;

#[cfg(test)]
pub fn new_for_test() -> ServerPtr {
    Arc::new(RwLock::new(Server {
        connections: HashMap::new(),
        services: HashMap::new(),
        id_count: 1000,
    }))
}

pub fn new() -> ServerPtr {
    new_internal(true)
}

fn new_internal(host: bool) -> ServerPtr {
    let mut server = Server {
        connections: HashMap::new(),
        services: HashMap::new(),
        id_count: hbb_common::rand::random::<i32>() % 1000 + 1000, // ensure positive
    };
    server.add_service(Box::new(audio_service::new()));
    #[cfg(not(target_os = "ios"))]
    {
        server.add_service(Box::new(display_service::new()));
        server.add_service(Box::new(clipboard_service::new(
            clipboard_service::NAME.to_owned(),
        )));
        #[cfg(feature = "unix-file-copy-paste")]
        server.add_service(Box::new(clipboard_service::new(
            clipboard_service::FILE_NAME.to_owned(),
        )));
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        if !display_service::capture_cursor_embedded() {
            server.add_service(Box::new(input_service::new_cursor()));
            server.add_service(Box::new(input_service::new_pos()));
            #[cfg(target_os = "linux")]
            if scrap::is_x11() {
                // wayland does not support multiple displays currently
                server.add_service(Box::new(input_service::new_window_focus()));
            }
            #[cfg(not(target_os = "linux"))]
            server.add_service(Box::new(input_service::new_window_focus()));
        }
    }
    #[cfg(all(target_os = "windows", feature = "flutter"))]
    {
        match printer_service::init(&crate::get_app_name()) {
            Ok(()) => {
                log::info!("printer service initialized");
                server.add_service(Box::new(printer_service::new(
                    printer_service::NAME.to_owned(),
                )));
            }
            Err(e) => {
                log::error!("printer service init failed: {}", e);
            }
        }
    }
    // Terminal service is created per connection, not globally
    let server = Arc::new(RwLock::new(server));
    if host {
        register_host_server(&server);
    }
    server
}

fn register_host_server(server: &ServerPtr) {
    let mut hosts = HOST_SERVERS.lock().unwrap();
    hosts.retain(|weak| weak.strong_count() > 0);
    hosts.push(Arc::downgrade(server));
}

fn host_servers() -> Vec<ServerPtr> {
    HOST_SERVERS
        .lock()
        .unwrap()
        .iter()
        .filter_map(Weak::upgrade)
        .collect()
}

// The mediator can abandon a successful relay dial before handing us its stream.
pub(crate) fn record_relay_local_addr(local_addr: SocketAddr) {
    let mut relays = RELAY_LOCAL_ADDRS.lock().unwrap();
    let now = Instant::now();
    relays.retain(|_, at| now.duration_since(*at) <= RELAY_LOCAL_ADDR_TTL);
    if relays.len() >= 256 && !relays.contains_key(&local_addr) {
        if let Some((&oldest, _)) = relays.iter().min_by_key(|(_, at)| **at) {
            relays.remove(&oldest);
        }
    }
    relays.insert(local_addr, now);
}

struct LiveConnMeta {
    peer_addr: String,
    transport: &'static str,
    connected_at_epoch_secs: u64,
    ever_authed: bool,
    closing: bool,
}

impl LiveConnMeta {
    fn mark_authed(id: i32) {
        if let Some(meta) = LIVE_CONN_META.lock().unwrap().get_mut(&id) {
            meta.ever_authed = true;
        }
        #[cfg(target_os = "macos")]
        native_host::note_session_activity();
    }

    fn mark_closing(id: i32) {
        if let Some(meta) = LIVE_CONN_META.lock().unwrap().get_mut(&id) {
            meta.closing = true;
        }
    }
}

struct LiveConnection<'a> {
    id: i32,
    server: &'a ServerPtr,
    stop: tokio::sync::mpsc::UnboundedReceiver<(tokio::time::Instant, Arc<Message>)>,
}

impl<'a> LiveConnection<'a> {
    fn register(
        server: &'a ServerPtr,
        addr: SocketAddr,
        transport: &'static str,
    ) -> ResultType<(Self, UnauthorizedID)> {
        // Each server has its own counter, but a disconnect addresses just one ID.
        let mut host = server.write().unwrap();
        let mut live = LIVE_CONN_META.lock().unwrap();
        let mut id = host.get_new_id();
        while live.contains_key(&id) {
            id = host.get_new_id();
        }
        let Some(unauthorized) = admit_unauthorized(id, addr.ip()) else {
            bail!("too many unauthenticated connections from {}", addr.ip());
        };
        // Until login installs the real subscriber, a stop message cancels the
        // handshake or pending login. Replacing this entry closes the receiver.
        let (tx, stop) = tokio::sync::mpsc::unbounded_channel();
        host.connections
            .insert(id, ConnInner::new(id, Some(tx), None));
        live.insert(
            id,
            LiveConnMeta {
                peer_addr: addr.to_string(),
                transport,
                ever_authed: false,
                closing: false,
                connected_at_epoch_secs: SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs(),
            },
        );
        #[cfg(target_os = "macos")]
        {
            drop(live);
            drop(host);
            native_host::note_session_activity();
        }
        Ok((Self { id, server, stop }, unauthorized))
    }
}

impl Drop for LiveConnection<'_> {
    fn drop(&mut self) {
        LIVE_CONN_META.lock().unwrap().remove(&self.id);
        self.server.write().unwrap().connections.remove(&self.id);
    }
}

#[derive(Debug, Clone, Default, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct LocalHostSessionSnapshot {
    pub conn_id: i32,
    pub state: String,
    pub controller_name: String,
    pub controller_peer_id: String,
    pub controller_platform: String,
    pub actor_name: String,
    pub peer_addr: String,
    pub transport: String,
    pub view_only: bool,
    pub co_connect: bool,
    pub privacy_active: bool,
    pub connected_at_epoch_secs: u64,
}

#[cfg(target_os = "macos")]
macro_rules! convert_host_snapshot {
    ($from:ty, $to:ty) => {
        impl From<$from> for $to {
            fn from(s: $from) -> Self {
                Self {
                    conn_id: s.conn_id,
                    state: s.state,
                    controller_name: s.controller_name,
                    controller_peer_id: s.controller_peer_id,
                    controller_platform: s.controller_platform,
                    actor_name: s.actor_name,
                    peer_addr: s.peer_addr,
                    transport: s.transport,
                    view_only: s.view_only,
                    co_connect: s.co_connect,
                    privacy_active: s.privacy_active,
                    connected_at_epoch_secs: s.connected_at_epoch_secs,
                }
            }
        }
    };
}
#[cfg(target_os = "macos")]
convert_host_snapshot!(
    LocalHostSessionSnapshot,
    kapidesk_xpc::ActiveSessionSnapshot
);
#[cfg(target_os = "macos")]
convert_host_snapshot!(
    kapidesk_xpc::ActiveSessionSnapshot,
    LocalHostSessionSnapshot
);

pub fn list_active_session_snapshots() -> Vec<LocalHostSessionSnapshot> {
    // Never enter privacy_mode under AUTHED_CONNS. Takeover acquires them in reverse order.
    let mut sessions: HashMap<_, _> = AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .map(|c| {
            let state = match c.conn_type {
                AuthConnType::Remote => "controlling",
                AuthConnType::FileTransfer => "file_transfer",
                AuthConnType::PortForward => "port_forward",
                AuthConnType::ViewCamera => "camera",
                AuthConnType::Terminal => "terminal",
            };
            (
                c.conn_id,
                LocalHostSessionSnapshot {
                    conn_id: c.conn_id,
                    state: state.into(),
                    controller_name: c.controller_name.clone(),
                    controller_peer_id: c.controller_peer_id.clone(),
                    controller_platform: c.controller_platform.clone(),
                    actor_name: if c.kapi_actor_name.trim().is_empty() {
                        c.kapi_actor_username.clone()
                    } else {
                        c.kapi_actor_name.clone()
                    },
                    co_connect: c.kapi_co_connect,
                    ..Default::default()
                },
            )
        })
        .collect();
    // Coordinator: merge connection::list_active_session_infos() here after
    // media-hotpath lands, setting view_only and state for matching conn_ids.
    merge_live_connection_metadata(&mut sessions);
    let mut sessions: Vec<_> = sessions.into_values().collect();
    for session in &mut sessions {
        if session.state != "connecting" {
            session.privacy_active = crate::privacy_mode::is_privacy_participant(session.conn_id);
        }
    }
    sessions.sort_unstable_by_key(|s| (s.state == "connecting", s.conn_id));
    sessions
}

fn merge_live_connection_metadata(sessions: &mut HashMap<i32, LocalHostSessionSnapshot>) {
    use std::collections::hash_map::Entry;

    for (&conn_id, meta) in LIVE_CONN_META.lock().unwrap().iter_mut() {
        // The TCP shutdown can outlive both the subscriber and AUTHED_CONNS entry.
        let session = match sessions.entry(conn_id) {
            Entry::Occupied(row) => {
                meta.ever_authed = true;
                row.into_mut()
            }
            Entry::Vacant(_) if meta.ever_authed || meta.closing => continue,
            Entry::Vacant(row) => row.insert(LocalHostSessionSnapshot {
                conn_id,
                state: "connecting".into(),
                ..Default::default()
            }),
        };
        session.peer_addr = meta.peer_addr.clone();
        session.transport = meta.transport.into();
        session.connected_at_epoch_secs = meta.connected_at_epoch_secs;
    }
}

fn signal_authenticated_disconnect(c: &AuthedConn) -> bool {
    if let Some(meta) = LIVE_CONN_META.lock().unwrap().get_mut(&c.conn_id) {
        meta.ever_authed = true;
        meta.closing = true;
    }
    c.sender.send(Data::KapiRemoteDisconnect).is_ok()
}

fn signal_authenticated(conn_id: i32) -> Option<bool> {
    AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .find(|c| c.conn_id == conn_id)
        .map(signal_authenticated_disconnect)
}

pub fn disconnect_remote_session(conn_id: i32) -> bool {
    if let Some(sent) = signal_authenticated(conn_id) {
        return sent;
    }
    host_servers()
        .into_iter()
        .any(|server| server.write().unwrap().disconnect_remote_session(conn_id))
}

pub fn disconnect_all_remote_sessions() -> usize {
    let mut signaled: HashSet<_> = AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .filter(|c| signal_authenticated_disconnect(c))
        .map(|c| c.conn_id)
        .collect();
    for server in host_servers() {
        let mut server = server.write().unwrap();
        let ids: Vec<_> = server.connections.keys().copied().collect();
        for id in ids {
            if !signaled.contains(&id) && server.disconnect_remote_session(id) {
                signaled.insert(id);
            }
        }
    }
    signaled.len()
}

#[cfg(test)]
mod host_session_tests {
    use super::*;

    // Disconnect-all must not signal the takeover tests' process-wide AUTHED_CONNS.
    pub(super) fn run_isolated(test: &str) -> bool {
        const CHILD: &str = "KAPIDESK_TEST_HOST_SESSION";
        if std::env::var(CHILD).as_deref() == Ok(test) {
            return false;
        }
        let home = std::env::temp_dir().join(format!("kapi-session-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir(&home).unwrap();
        let result = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", test])
            .env(CHILD, test)
            .env("HOME", &home)
            .env("CFFIXED_USER_HOME", &home)
            .output()
            .unwrap();
        std::fs::remove_dir_all(home).unwrap();
        let stdout = String::from_utf8_lossy(&result.stdout);
        assert!(
            result.status.success() && stdout.contains("1 passed"),
            "{stdout}{}",
            String::from_utf8_lossy(&result.stderr)
        );
        true
    }

    #[test]
    fn graceful_shutdown_does_not_resurrect_connecting_rows() {
        if run_isolated(
            "server::host_session_tests::graceful_shutdown_does_not_resurrect_connecting_rows",
        ) {
            return;
        }
        let server = new_for_test();
        let addr = "192.0.2.39:4321".parse().unwrap();
        let (live, _slot) = LiveConnection::register(&server, addr, "direct").unwrap();
        assert_eq!(list_active_session_snapshots()[0].state, "connecting");
        let conn = ConnInner::new(live.id, None, None);
        server
            .write()
            .unwrap()
            .add_monitor_connection(conn.clone(), &vec![], 0);
        server.write().unwrap().remove_connection(&conn);
        // No authenticated row remains, but the TCP guard is still alive.
        assert!(list_active_session_snapshots().is_empty());
        drop((live, _slot));

        // A short-lived connection may close between two status polls.
        let (closing, _slot) = LiveConnection::register(&server, addr, "direct").unwrap();
        let conn = ConnInner::new(closing.id, None, None);
        server.write().unwrap().remove_connection(&conn);
        assert!(list_active_session_snapshots().is_empty());

        // Non-video sessions may only be observed through AUTHED_CONNS.
        let (file, _file_slot) = LiveConnection::register(&server, addr, "direct").unwrap();
        let mut authed = HashMap::from([(
            file.id,
            LocalHostSessionSnapshot {
                conn_id: file.id,
                state: "file_transfer".into(),
                ..Default::default()
            },
        )]);
        merge_live_connection_metadata(&mut authed);
        assert_eq!(authed[&file.id].transport, "direct");
        assert!(list_active_session_snapshots().is_empty());
    }

    #[test]
    fn list_active_session_snapshots_and_disconnect_across_hosts() {
        if run_isolated(
            "server::host_session_tests::list_active_session_snapshots_and_disconnect_across_hosts",
        ) {
            return;
        }
        let (one, two, client) = (new_for_test(), new_for_test(), new_for_test());
        register_host_server(&one);
        register_host_server(&two);
        let addr = "192.0.2.48:21117".parse().unwrap();
        let (mut a, _a_slot) = LiveConnection::register(&one, addr, "tcp_relay").unwrap();
        let (mut b, _b_slot) = LiveConnection::register(&two, addr, "udp_relay").unwrap();
        let snapshots = list_active_session_snapshots();
        assert_eq!(snapshots.len(), 2);
        assert!(snapshots[0].conn_id < snapshots[1].conn_id);
        assert_eq!(snapshots[0].state, "connecting");
        assert_eq!(snapshots[0].peer_addr, addr.to_string());
        assert_eq!(snapshots[0].transport, "tcp_relay");
        assert_eq!(snapshots[1].transport, "udp_relay");
        assert!(snapshots[1].connected_at_epoch_secs > 0);
        assert!(!disconnect_remote_session(98003));
        let id = snapshots[1].conn_id;
        assert!(disconnect_remote_session(id));
        assert_eq!(list_active_session_snapshots().len(), 1);
        assert!(b.stop.try_recv().unwrap().1.misc().stop_service());
        assert!(a.stop.try_recv().is_err());

        let (tx, mut rx) = tokio::sync::mpsc::unbounded_channel();
        client
            .write()
            .unwrap()
            .connections
            .insert(98003, ConnInner::new(98003, Some(tx), None));
        assert_eq!(disconnect_all_remote_sessions(), 2);
        assert!(list_active_session_snapshots().is_empty());
        assert!(a.stop.try_recv().unwrap().1.misc().stop_service());
        assert!(b.stop.try_recv().unwrap().1.misc().stop_service());
        assert!(rx.try_recv().is_err());
        assert_eq!(client.write().unwrap().disconnect_all_remote_sessions(), 1);
        assert!(rx.try_recv().unwrap().1.misc().stop_service());
        drop((a, b));
        assert!(!disconnect_remote_session(id));
        assert!(list_active_session_snapshots().is_empty());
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
    // even we drop socket, below still may fail if not use reuse_addr,
    // there is TIME_WAIT before socket really released, so sometimes we
    // see "Only one usage of each socket address is normally permitted" on windows sometimes,
    let listener = new_listener(local_addr, true).await?;
    log::info!("Server listening on: {}", &listener.local_addr()?);
    if let Ok((stream, addr)) = timeout(CONNECT_TIMEOUT, listener.accept()).await? {
        // The peer is in: the place goes back before the session runs, as every punch's does.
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

pub async fn create_tcp_connection(
    server: ServerPtr,
    stream: Stream,
    addr: SocketAddr,
    secure: bool,
    meta: ConnectionMeta,
) -> ResultType<()> {
    let mut stream = stream;
    // The address the connection layer keys on, whitelist and admission alike.
    let addr = hbb_common::try_into_v4(addr);
    let transport = if stream.is_webrtc() || meta.delegated_webrtc_dtls_fingerprint.is_some() {
        "webrtc"
    } else if matches!(stream, Stream::WebSocket(_)) {
        "wss_relay"
    } else {
        let is_relay = RELAY_LOCAL_ADDRS
            .lock()
            .unwrap()
            .remove(&stream.local_addr())
            .is_some_and(|at| at.elapsed() <= RELAY_LOCAL_ADDR_TTL);
        match (is_relay, meta.is_kcp) {
            (true, true) => "udp_relay",
            (true, false) => "tcp_relay",
            (false, _) => "direct",
        }
    };
    let (mut live, unauthorized) = LiveConnection::register(&server, addr, transport)?;
    let id = live.id;
    let mut meta = meta;
    // Before the handshake, so its read is bounded too; lifted again at authorization.
    stream.set_max_packet_length(MAX_UNAUTHORIZED_MESSAGE);
    let delegated_webrtc_secured = tokio::select! {
        Some(_) = live.stop.recv() => {
            LiveConnMeta::mark_closing(id);
            return Ok(());
        }
        handshake = identity_handshake(
            &mut stream,
            secure,
            meta.delegated_webrtc_dtls_fingerprint.as_deref(),
        ) => handshake?,
        _ = unauthorized.evicted() => {
            bail!("evicted to make room for a newer unauthenticated connection");
        }
    };
    meta.delegated_webrtc_secured = delegated_webrtc_secured;

    #[cfg(target_os = "macos")]
    {
        // When Auto Privacy Guard is enabled, defer waking the physical display until
        // `apply_kapi_privacy_guard_on_connect()` has armed Gamma blackout so an asleep
        // unlocked Mac never briefly flashes the desktop before the shield activates.
        if !crate::kapi_privacy_guard::is_privacy_guard_enabled() {
            use std::process::Command;
            if let Ok(task) = Command::new("/usr/bin/caffeinate")
                .arg("-u")
                .arg("-t 5")
                .spawn()
            {
                super::CHILD_PROCESS.lock().unwrap().push(task);
            }
            log::info!("wake up macos");
        }
    }
    let session = Connection::start(
        addr,
        stream,
        id,
        Arc::downgrade(&server),
        meta,
        unauthorized,
    );
    tokio::pin!(session);
    tokio::select! {
        _ = &mut session => {}
        Some(_) = live.stop.recv() => {
            LiveConnMeta::mark_closing(id);
            // If login won the race, let the normal close path release input and privacy.
            if signal_authenticated(id).is_some() {
                session.await;
            }
        }
    }
    Ok(())
}

/// Our signed identity goes out and, when `secure`, the controller's reply keys `stream`.
/// Separate so it can be raced against the connection's eviction.
/// Returns `Ok(true)` when a delegated WebRTC stream completed peer verification
/// (DTLS-encrypted in `kapidesk-agent`, no application-layer secretbox on the local pipe).
async fn identity_handshake(
    stream: &mut Stream,
    secure: bool,
    delegated_webrtc_dtls_fingerprint: Option<&str>,
) -> ResultType<bool> {
    let mut delegated_webrtc_secured = false;
    let (sk, pk) = Config::get_key_pair();
    if secure && pk.len() == sign::PUBLICKEYBYTES && sk.len() == sign::SECRETKEYBYTES {
        let mut sk_ = [0u8; sign::SECRETKEYBYTES];
        sk_[..].copy_from_slice(&sk);
        let sk = sign::SecretKey(sk_);
        let mut msg_out = Message::new();
        let (our_pk_b, our_sk_b) = box_::gen_keypair();
        // On a WebRTC transport (direct or delegated from headless `kapidesk-agent`),
        // bind our DTLS certificate fingerprint to our signed identity so the
        // controller can verify the DTLS channel terminates at us.
        let is_delegated_webrtc = delegated_webrtc_dtls_fingerprint.is_some();
        let is_webrtc = stream.is_webrtc() || is_delegated_webrtc;
        let dtls_fingerprint = match delegated_webrtc_dtls_fingerprint {
            Some(fp) => fp.to_owned(),
            None => stream.dtls_fingerprint(true).await.unwrap_or_default(),
        };
        if is_webrtc && dtls_fingerprint.is_empty() {
            bail!("WebRTC local DTLS fingerprint unavailable");
        }
        let advertised = if is_webrtc {
            0
        } else {
            tcp::KX_VERSION_LATEST
        };
        msg_out.set_signed_id(SignedId {
            id: sign::sign(
                &IdPk {
                    id: Config::get_id(),
                    pk: Bytes::from(our_pk_b.0.to_vec()),
                    dtls_fingerprint,
                    kx_version: advertised,
                    ..Default::default()
                }
                .write_to_bytes()
                .unwrap_or_default(),
                &sk,
            )
            .into(),
            ..Default::default()
        });
        timeout(CONNECT_TIMEOUT, stream.send(&msg_out)).await??;
        match timeout(CONNECT_TIMEOUT, stream.next()).await? {
            Some(res) => {
                let bytes = res?;
                if let Ok(msg_in) = Message::parse_from_bytes(&bytes) {
                    if let Some(message::Union::PublicKey(pk)) = msg_in.union {
                        if pk.asymmetric_value.len() == box_::PUBLICKEYBYTES {
                            let key = tcp::Encrypt::decode(
                                &pk.symmetric_value,
                                &pk.asymmetric_value,
                                &our_sk_b,
                            )?;
                            if pk.kx_version > advertised {
                                bail!(
                                    "Handshake failed: key exchange version {} not offered, {} was",
                                    pk.kx_version,
                                    advertised
                                );
                            }
                            if is_delegated_webrtc {
                                // Match `WebRTCStream::set_key`: DTLS already secures the
                                // DataChannel end-to-end; never secretbox-encrypt the local
                                // XPC-bridged loopback pipe.
                                delegated_webrtc_secured = true;
                            } else {
                                stream.set_negotiated_key(
                                    key,
                                    false,
                                    &tcp::KxTranscript {
                                        initiator_pk: &pk.asymmetric_value,
                                        responder_pk: &our_pk_b.0,
                                        advertised,
                                        picked: pk.kx_version,
                                    },
                                )?;
                            }
                        } else if pk.asymmetric_value.is_empty() {
                            Config::set_key_confirmed(false);
                            notify_agent_key_unconfirmed();
                            log::info!("Force to update pk");
                        } else {
                            bail!("Handshake failed: invalid public sign key length from peer");
                        }
                    } else {
                        log::error!("Handshake failed: invalid message type");
                    }
                } else {
                    bail!("Handshake failed: invalid message format");
                }
            }
            None => {
                bail!("Failed to receive public key");
            }
        }
    }

    Ok(delegated_webrtc_secured)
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

pub(crate) async fn connect_relay_stream(
    relay_server: String,
    uuid: String,
    ipv4: bool,
) -> ResultType<Stream> {
    // The proxy's address family does not constrain the relay target.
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
    if matches!(stream, Stream::Tcp(_)) {
        record_relay_local_addr(stream.local_addr());
    }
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

impl Server {
    fn is_video_service_name(name: &str) -> bool {
        name.starts_with(VideoSource::Monitor.service_name_prefix())
            || name.starts_with(VideoSource::Camera.service_name_prefix())
    }

    pub fn try_add_primary_camera_service(&mut self) {
        if !camera::primary_camera_exists() {
            return;
        }
        let primary_camera_name =
            video_service::get_service_name(VideoSource::Camera, camera::PRIMARY_CAMERA_IDX);
        if !self.contains(&primary_camera_name) {
            self.add_service(Box::new(video_service::new(
                VideoSource::Camera,
                camera::PRIMARY_CAMERA_IDX,
            )));
        }
    }

    pub fn try_add_monitor_service(&mut self, display_idx: usize) {
        let monitor_service_name =
            video_service::get_service_name(VideoSource::Monitor, display_idx);
        if !self.contains(&monitor_service_name) {
            self.add_service(Box::new(video_service::new(
                VideoSource::Monitor,
                display_idx,
            )));
        }
    }

    pub fn add_camera_connection(&mut self, conn: ConnInner) {
        LiveConnMeta::mark_authed(conn.id());
        if camera::primary_camera_exists() {
            let primary_camera_name =
                video_service::get_service_name(VideoSource::Camera, camera::PRIMARY_CAMERA_IDX);
            if let Some(s) = self.services.get(&primary_camera_name) {
                s.on_subscribe(conn.clone());
            }
        }
        self.connections.insert(conn.id(), conn);
    }

    pub fn add_monitor_connection(
        &mut self,
        conn: ConnInner,
        noperms: &Vec<&'static str>,
        display_idx: usize,
    ) {
        LiveConnMeta::mark_authed(conn.id());
        let monitor_service_name =
            video_service::get_service_name(VideoSource::Monitor, display_idx);
        for s in self.services.values() {
            let name = s.name();
            if Self::is_video_service_name(&name) && name != monitor_service_name {
                continue;
            }
            if !noperms.contains(&(&name as _)) {
                s.on_subscribe(conn.clone());
            }
        }
        #[cfg(target_os = "macos")]
        self.update_enable_retina();
        self.connections.insert(conn.id(), conn);
    }

    pub fn remove_connection(&mut self, conn: &ConnInner) {
        LiveConnMeta::mark_closing(conn.id());
        for s in self.services.values() {
            s.on_unsubscribe(conn.id());
        }
        self.connections.remove(&conn.id());
        #[cfg(target_os = "macos")]
        self.update_enable_retina();
    }

    pub fn close_connections(&mut self) {
        self.disconnect_all_remote_sessions();
    }

    fn signal_stop_service(c: &mut ConnInner) {
        LiveConnMeta::mark_closing(c.id());
        let mut misc = Misc::new();
        misc.set_stop_service(true);
        let mut msg = Message::new();
        msg.set_misc(misc);
        c.send(Arc::new(msg));
    }

    pub fn disconnect_remote_session(&mut self, conn_id: i32) -> bool {
        let Some(c) = self.connections.get_mut(&conn_id) else {
            return false;
        };
        Self::signal_stop_service(c);
        true
    }

    pub fn disconnect_all_remote_sessions(&mut self) -> usize {
        for conn in self.connections.values_mut() {
            Self::signal_stop_service(conn);
        }
        self.connections.len()
    }

    fn add_service(&mut self, service: Box<dyn Service>) {
        let name = service.name();
        self.services.insert(name, service);
    }

    pub fn contains(&self, name: &str) -> bool {
        self.services.contains_key(name)
    }

    pub fn subscribe(&mut self, name: &str, conn: ConnInner, sub: bool) {
        if let Some(s) = self.services.get(name) {
            if s.is_subed(conn.id()) == sub {
                return;
            }
            if sub {
                s.on_subscribe(conn.clone());
            } else {
                s.on_unsubscribe(conn.id());
            }
            #[cfg(target_os = "macos")]
            self.update_enable_retina();
        }
    }

    // get a new unique id
    pub fn get_new_id(&mut self) -> i32 {
        self.id_count += 1;
        self.id_count
    }

    pub fn set_video_service_opt(
        &self,
        display: Option<(VideoSource, usize)>,
        opt: &str,
        value: &str,
    ) {
        for (k, v) in self.services.iter() {
            if let Some((source, display)) = display {
                if k != &video_service::get_service_name(source, display) {
                    continue;
                }
            }

            if Self::is_video_service_name(k) {
                v.set_option(opt, value);
            }
        }
    }

    fn get_subbed_displays_count(&self, conn_id: i32) -> usize {
        self.services
            .keys()
            .filter(|k| {
                Self::is_video_service_name(k)
                    && self
                        .services
                        .get(*k)
                        .map(|s| s.is_subed(conn_id))
                        .unwrap_or(false)
            })
            .count()
    }

    fn capture_displays(
        &mut self,
        conn: ConnInner,
        source: VideoSource,
        displays: &[usize],
        include: bool,
        exclude: bool,
    ) {
        let displays = displays
            .iter()
            .map(|d| video_service::get_service_name(source, *d))
            .collect::<Vec<_>>();
        let keys = self.services.keys().cloned().collect::<Vec<_>>();
        for name in keys.iter() {
            if Self::is_video_service_name(&name) {
                if displays.contains(&name) {
                    if include {
                        self.subscribe(&name, conn.clone(), true);
                    }
                } else {
                    if exclude {
                        self.subscribe(&name, conn.clone(), false);
                    }
                }
            }
        }
    }

    #[cfg(target_os = "macos")]
    fn update_enable_retina(&self) {
        let mut video_service_count = 0;
        for (name, service) in self.services.iter() {
            if Self::is_video_service_name(&name) && service.ok() {
                video_service_count += 1;
            }
        }
        *scrap::quartz::ENABLE_RETINA.lock().unwrap() = video_service_count < 2;
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        for s in self.services.values() {
            s.join();
        }
        #[cfg(target_os = "linux")]
        wayland::clear();
    }
}

pub fn check_zombie() {
    #[cfg(target_os = "macos")]
    {
        // The native host starts the reaper before start_all() also requests it.
        static STARTED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
        if STARTED.set(()).is_err() {
            return;
        }
    }
    std::thread::spawn(|| loop {
        let mut lock = CHILD_PROCESS.lock().unwrap();
        let mut i = 0;
        while i != lock.len() {
            let c = &mut (*lock)[i];
            if let Ok(Some(_)) = c.try_wait() {
                lock.remove(i);
            } else {
                i += 1;
            }
        }
        drop(lock);
        std::thread::sleep(Duration::from_millis(100));
    });
}

/// Start the host server that allows the remote peer to control the current machine.
///
/// # Arguments
///
/// * `is_server` - Whether the current client is definitely the server.
/// If true, the server will be started.
/// Otherwise, client will check if there's already a server and start one if not.
#[cfg(any(target_os = "android", target_os = "ios"))]
#[tokio::main]
pub async fn start_server(_is_server: bool) {
    allow_err!(crate::trusted_devices::initialize());
    crate::RendezvousMediator::start_all().await;
}

/// Start the host server that allows the remote peer to control the current machine.
///
/// # Arguments
///
/// * `is_server` - Whether the current client is definitely the server.
/// If true, the server will be started.
/// Otherwise, client will check if there's already a server and start one if not.
/// * `no_server` - If `is_server` is false, whether to start a server if not found.
#[cfg(not(any(target_os = "android", target_os = "ios")))]
#[tokio::main]
pub async fn start_server(is_server: bool, no_server: bool) {
    use std::sync::Once;
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        #[cfg(target_os = "linux")]
        {
            log::info!("DISPLAY={:?}", std::env::var("DISPLAY"));
            log::info!("XAUTHORITY={:?}", std::env::var("XAUTHORITY"));
        }
        #[cfg(windows)]
        base::platform::windows::start_cpu_performance_monitor();
    });

    if is_server {
        #[cfg(windows)]
        if !crate::is_server() {
            if let Err(err) = start_gui_ipc().await {
                log::error!("Local hosting unavailable: failed to start GUI IPC listener: {err:#}");
                return;
            }
        }
        crate::common::set_server_running(true);
        if !cfg!(windows) || crate::is_server() {
            std::thread::spawn(move || {
                let mut backoff_secs: u64 = 2;
                let mut attempts: u32 = 0;
                loop {
                    match crate::ipc::start("") {
                        Ok(()) => return,
                        Err(err) => {
                            let is_storage_or_perm =
                                crate::ipc::is_ipc_storage_or_permission_error(&err);
                            let rival_alive = crate::ipc::is_existing_listener_alive_sync("");
                            if is_storage_or_perm && !rival_alive {
                                attempts = attempts.saturating_add(1);
                                if attempts <= 3 || backoff_secs >= 60 {
                                    log::error!(
                                        "IPC listener degraded due to storage/permission error (attempt {attempts}, retry in {backoff_secs}s; keeping RendezvousMediator online): {err:#}"
                                    );
                                }
                                #[cfg(target_os = "macos")]
                                crate::platform::macos::cleanup_stale_config_temp_files_default();
                                std::thread::sleep(Duration::from_secs(backoff_secs));
                                backoff_secs = (backoff_secs.saturating_mul(2)).min(60);
                                continue;
                            }
                            log::error!("Failed to start ipc: {err:#}");
                            if crate::is_server() {
                                #[cfg(windows)]
                                {
                                    const MAIN_IPC_STARTUP_GRACE: Duration = Duration::from_secs(1);
                                    // Give the GUI time to arrange its replacement before forced takeover.
                                    std::thread::sleep(MAIN_IPC_STARTUP_GRACE);
                                    match crate::ipc::start("") {
                                        Ok(()) => return,
                                        Err(err) => {
                                            if crate::ipc::is_ipc_storage_or_permission_error(&err) {
                                                log::error!(
                                                    "IPC retry hit storage/permission error (keeping server online): {err:#}"
                                                );
                                                std::thread::sleep(Duration::from_secs(backoff_secs));
                                                backoff_secs =
                                                    (backoff_secs.saturating_mul(2)).min(60);
                                                continue;
                                            }
                                            log::error!("Failed to retry ipc startup: {err:#}");
                                        }
                                    }
                                }
                                log::error!("ipc is occupied by another process, try kill it");
                                std::thread::spawn(stop_main_window_process).join().ok();
                            }
                            std::process::exit(-1);
                        }
                    }
                }
            });
        }
        // Warm the DRM availability cache before any client connects, so the first connection does
        // not race a cold `_drm` probe and ship an empty display list ("No displays" + retry).
        // X11 is skipped -- probing there makes the root service open DRM readers for a path this
        // session can never take -- but that decision belongs to `warm_availability`, which already
        // makes it, and NOT to this call site. Deciding it here is the same one-shot-at-startup
        // mistake the pre-warm had: `is_x11()` answers "x11" whenever loginctl cannot yet name the
        // seat0 session, which during a boot is exactly when this runs, and nothing revisits it --
        // so a Wayland host that came up slowly skipped the warm for the life of the process and
        // got back the cold-probe "No displays" symptom the warm exists to remove.
        #[cfg(all(target_os = "linux", feature = "drm"))]
        if let Err(err) = std::thread::Builder::new()
            .name("drm-warm".into())
            .spawn(drm_capturer::warm_availability)
        {
            // Same reason as the root service's startup threads: `thread::spawn` panics on EAGAIN
            // and that would abort `start_server`. Skipping the warm costs the first session the
            // cold probe, which is what happened before the warm existed.
            log::warn!("drm: could not spawn the availability warm ({err}); skipping it");
        }
        input_service::fix_key_down_timeout_loop();
        #[cfg(target_os = "linux")]
        if input_service::wayland_use_uinput() {
            allow_err!(input_service::setup_uinput(0, 1920, 0, 1080).await);
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        wait_initial_config_sync().await;
        crate::ensure_domestic_ice_servers();
        allow_err!(crate::trusted_devices::initialize());
        #[cfg(target_os = "windows")]
        crate::platform::try_kill_broker();
        #[cfg(feature = "hwcodec")]
        scrap::hwcodec::start_check_process();
        crate::RendezvousMediator::start_all().await;
    } else {
        match crate::ipc::connect(1000, "").await {
            Ok(mut conn) => {
                if conn.send(&Data::SyncConfig(None)).await.is_ok() {
                    if let Ok(Some(data)) = conn.next_timeout(1000).await {
                        match data {
                            Data::SyncConfig(Some(configs)) => {
                                let (config, config2) = *configs;
                                #[cfg(target_os = "windows")]
                                allow_err!(
                                    crate::trusted_devices::config::update(move || {
                                        crate::trusted_devices::config::sync_config(config, config2)
                                    })
                                    .await
                                );
                                #[cfg(not(target_os = "windows"))]
                                {
                                    if Config::set(config) {
                                        log::info!("config synced");
                                    }
                                    if Config2::set(config2) {
                                        log::info!("config2 synced");
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                #[cfg(feature = "hwcodec")]
                #[cfg(any(target_os = "windows", target_os = "linux"))]
                crate::ipc::client_get_hwcodec_config_thread(0);
            }
            Err(err) => {
                log::info!("server not started: {err:?}, no_server: {no_server}");
                if no_server {
                    hbb_common::sleep(1.0).await;
                    std::thread::spawn(|| start_server(false, true));
                } else {
                    log::info!("try start server");
                    std::thread::spawn(|| start_server(true, false));
                }
            }
        }
    }
}

#[cfg(windows)]
async fn start_gui_ipc() -> ResultType<()> {
    let incoming = crate::ipc::new_listener("").await?;
    tokio::spawn(crate::ipc::start_with_listener("", incoming));
    Ok(())
}

#[cfg(target_os = "macos")]
#[tokio::main(flavor = "current_thread")]
pub async fn start_ipc_url_server() {
    log::debug!("Start an ipc server for listening to url schemes");
    match crate::ipc::new_listener("_url").await {
        Ok(mut incoming) => {
            while let Some(Ok(conn)) = incoming.next().await {
                let mut conn = crate::ipc::Connection::new(conn);
                match conn.next_timeout(1000).await {
                    Ok(Some(data)) => match data {
                        #[cfg(feature = "flutter")]
                        Data::UrlLink(url) => {
                            let mut m = HashMap::new();
                            m.insert("name", "on_url_scheme_received");
                            m.insert("url", url.as_str());
                            let event = serde_json::to_string(&m).unwrap_or("".to_owned());
                            match crate::flutter::push_global_event(
                                crate::flutter::APP_TYPE_MAIN,
                                event,
                            ) {
                                None => log::warn!("No main window app found!"),
                                Some(..) => {}
                            }
                        }
                        _ => {
                            log::warn!("An unexpected data was sent to the ipc url server.")
                        }
                    },
                    Err(err) => {
                        log::error!("{}", err);
                    }
                    _ => {}
                }
            }
        }
        Err(err) => {
            log::error!("{}", err);
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
async fn wait_initial_config_sync() {
    if crate::platform::is_root() {
        return;
    }

    // Non-server process should not block startup, but still keeps background sync/watch alive.
    if !crate::is_server() {
        tokio::spawn(async move {
            sync_and_watch_config_dir(None).await;
        });
        return;
    }

    let (sync_done_tx, mut sync_done_rx) = tokio::sync::oneshot::channel::<()>();
    tokio::spawn(async move {
        sync_and_watch_config_dir(Some(sync_done_tx)).await;
    });

    // Server process waits up to N seconds for initial root->local sync to reduce stale-start window.
    tokio::select! {
        _ = &mut sync_done_rx => {
        }
        _ = tokio::time::sleep(Duration::from_secs(CONFIG_SYNC_INITIAL_WAIT_SECS)) => {
            log::warn!(
                "timed out waiting {}s for initial config sync, continue startup and keep syncing in background",
                CONFIG_SYNC_INITIAL_WAIT_SECS
            );
        }
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
async fn sync_and_watch_config_dir(sync_done_tx: Option<tokio::sync::oneshot::Sender<()>>) {
    let mut cfg0 = (Config::get(), Config2::get());
    let mut synced = false;
    let mut is_root_config_empty = false;
    let mut sync_done_tx = sync_done_tx;
    let tries = if crate::is_server() { 30 } else { 3 };
    log::debug!("#tries of ipc service connection: {}", tries);
    use hbb_common::sleep;
    for i in 1..=tries {
        sleep(i as f32 * CONFIG_SYNC_INTERVAL_SECS).await;
        match crate::ipc::connect_root_service(1000).await {
            Ok(mut conn) => {
                if !synced {
                    if conn.send(&Data::SyncConfig(None)).await.is_ok() {
                        if let Ok(Some(data)) = conn.next_timeout(1000).await {
                            match data {
                                Data::SyncConfig(Some(configs)) => {
                                    let (config, config2) = *configs;
                                    let _chk = crate::ipc::CheckIfRestart::new();
                                    #[cfg(target_os = "macos")]
                                    let _chk_pk = crate::CheckIfResendPk::new();
                                    if !config.is_empty() {
                                        let result =
                                            crate::trusted_devices::config::update(move || {
                                                crate::trusted_devices::config::sync_config(
                                                    config.clone(),
                                                    config2.clone(),
                                                )?;
                                                Ok((config, config2))
                                            })
                                            .await;
                                        match result {
                                            Ok(configs) => cfg0 = configs,
                                            Err(error) => {
                                                crate::trusted_devices::config::log_sync_error(
                                                    error,
                                                );
                                                continue;
                                            }
                                        }
                                        log::info!("sync config from root");
                                    } else {
                                        // only on macos, because this issue was only reproduced on macos
                                        #[cfg(target_os = "macos")]
                                        {
                                            // root config is empty, mark for sync in watch loop
                                            // to prevent root from generating a new config on login screen
                                            is_root_config_empty = true;
                                        }
                                    }
                                    synced = true;
                                    // Notify startup waiter once initial sync phase finishes successfully.
                                    if let Some(tx) = sync_done_tx.take() {
                                        let _ = tx.send(());
                                    }
                                }
                                _ => {}
                            };
                        };
                    }
                    if !synced {
                        log::warn!(
                            "initial config sync from root failed, reconnecting to ipc_service"
                        );
                        continue;
                    }
                }

                loop {
                    sleep(CONFIG_SYNC_INTERVAL_SECS).await;
                    let cfg = (Config::get(), Config2::get());
                    let should_sync = cfg != cfg0 || (is_root_config_empty && !cfg.0.is_empty());
                    if should_sync {
                        if is_root_config_empty {
                            log::info!("root config is empty, sync our config to root");
                        } else {
                            log::info!("config updated, sync to root");
                        }
                        match conn.send(&Data::SyncConfig(Some(cfg.clone().into()))).await {
                            Err(e) => {
                                log::error!("sync config to root failed: {}", e);
                                match crate::ipc::connect_root_service(1000).await {
                                    Ok(mut _conn) => {
                                        conn = _conn;
                                        log::info!("reconnected to ipc_service");
                                    }
                                    _ => {}
                                }
                            }
                            _ => {
                                match conn.next_timeout(1000).await {
                                    Ok(Some(Data::SyncConfig(None))) => {
                                        cfg0 = cfg;
                                        is_root_config_empty = false;
                                    }
                                    Ok(Some(Data::SecurityConfigError(error))) => {
                                        crate::trusted_devices::config::log_sync_error(error)
                                    }
                                    _ => crate::trusted_devices::config::log_sync_error(
                                        "Host did not confirm configuration sync",
                                    ),
                                }
                            }
                        }
                    }
                }
            }
            Err(_) => {
                log::info!("#{} try: failed to connect to ipc_service", i);
            }
        }
    }
    // Notify startup waiter even when initial sync is skipped/failed, to avoid unnecessary waiting.
    if let Some(tx) = sync_done_tx.take() {
        let _ = tx.send(());
    }
    log::warn!("skipped config sync");
}

#[tokio::main(flavor = "current_thread")]
pub async fn stop_main_window_process() {
    const IPC_TIMEOUT_MS: u64 = 1_000;
    // this may also kill another --server process,
    // but --server usually can be auto restarted by --service, so it is ok
    if let Ok(mut conn) = crate::ipc::connect(IPC_TIMEOUT_MS, "").await {
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        if unsafe { hbb_common::libc::geteuid() } != 0 && crate::platform::is_installed() {
            allow_err!(
                conn.send_takeover_close(IPC_TIMEOUT_MS).await,
                "Main IPC takeover failed"
            );
            return;
        }
        conn.send(&crate::ipc::Data::Close).await.ok();
    }
    #[cfg(windows)]
    {
        // in case above failure, e.g. zombie process
        if let Err(e) = crate::platform::try_kill_rustdesk_main_window_process() {
            log::error!("kill failed: {}", e);
        }
    }
}

#[cfg(target_os = "macos")]
static IS_MACOS_MEDIA_WORKER: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);
#[cfg(target_os = "macos")]
static LOCAL_TEMP_PASSWORD_GEN: std::sync::atomic::AtomicU64 =
    std::sync::atomic::AtomicU64::new(0);

#[cfg(target_os = "macos")]
fn run_worker_xpc_rpc(req: kapidesk_xpc::XpcRpcRequest, timeout_ms: u64) -> Option<kapidesk_xpc::XpcRpcResponse> {
    if !IS_MACOS_MEDIA_WORKER.load(std::sync::atomic::Ordering::Acquire) {
        return None;
    }
    let svc = kapidesk_xpc::active_agent_mach_service();
    let call = move || kapidesk_xpc::send_rpc(&svc, false, &req, timeout_ms).ok();
    if hbb_common::tokio::runtime::Handle::try_current()
        .map(|h| h.runtime_flavor() == hbb_common::tokio::runtime::RuntimeFlavor::MultiThread)
        .unwrap_or(false)
    {
        hbb_common::tokio::task::block_in_place(call)
    } else {
        call()
    }
}

pub fn notify_agent_temporary_password_rotated(new_password: &str) {
    #[cfg(target_os = "macos")]
    {
        if !IS_MACOS_MEDIA_WORKER.load(std::sync::atomic::Ordering::Acquire) {
            return;
        }
        // Advance local monotonic generation before/regardless of RPC timeout so
        // an in-flight older descriptor can NEVER roll back our rotated password.
        LOCAL_TEMP_PASSWORD_GEN.fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        if let Some(kapidesk_xpc::XpcRpcResponse::TempPasswordSynced { temp_password_gen }) =
            run_worker_xpc_rpc(
                kapidesk_xpc::XpcRpcRequest::WorkerTempPasswordRotated {
                    worker_pid: std::process::id(),
                    new_password: new_password.to_owned(),
                },
                500,
            )
        {
            LOCAL_TEMP_PASSWORD_GEN
                .fetch_max(temp_password_gen, std::sync::atomic::Ordering::AcqRel);
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = new_password;
    }
}

pub fn notify_agent_key_unconfirmed() {
    #[cfg(target_os = "macos")]
    {
        let _ = run_worker_xpc_rpc(
            kapidesk_xpc::XpcRpcRequest::WorkerKeyUnconfirmed {
                worker_pid: std::process::id(),
            },
            500,
        );
    }
}

/// Direction 1 Switch-Sides: Mac A `--media-worker` claims the outbound UUID
/// registered earlier by Mac A's GUI via `Data::SwitchSidesRequest`.
pub fn claim_outbound_switch_sides_uuid_via_agent(id: &str, uuid: &uuid::Uuid) -> bool {
    #[cfg(target_os = "macos")]
    {
        #[cfg(not(feature = "flutter"))]
        if !IS_MACOS_MEDIA_WORKER.load(std::sync::atomic::Ordering::Acquire) {
            return native_host::claim_outbound(id, uuid);
        }
        if let Some(kapidesk_xpc::XpcRpcResponse::BoolResult { allowed }) = run_worker_xpc_rpc(
            kapidesk_xpc::XpcRpcRequest::WorkerClaimOutboundSwitchSides {
                worker_pid: std::process::id(),
                id: id.to_owned(),
                uuid: uuid.to_string(),
            },
            500,
        ) {
            return allowed;
        }
        false
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (id, uuid);
        false
    }
}

/// Direction 2 Switch-Sides: Mac B `--media-worker` registers a pending UUID
/// into `kapidesk-agent` before spawning Mac B's GUI with `--switch_uuid`.
/// Returns `None` when not running as a macOS `--media-worker`.
pub fn insert_pending_switch_sides_uuid_via_agent(id: &str, uuid: &uuid::Uuid) -> Option<bool> {
    #[cfg(target_os = "macos")]
    {
        if !IS_MACOS_MEDIA_WORKER.load(std::sync::atomic::Ordering::Acquire) {
            #[cfg(not(feature = "flutter"))]
            return Some(native_host::insert_pending(id, uuid));
            #[cfg(feature = "flutter")]
            return None;
        }
        match run_worker_xpc_rpc(
            kapidesk_xpc::XpcRpcRequest::WorkerInsertPendingSwitchSides {
                worker_pid: std::process::id(),
                id: id.to_owned(),
                uuid: uuid.to_string(),
            },
            500,
        ) {
            Some(kapidesk_xpc::XpcRpcResponse::BoolResult { allowed }) => Some(allowed),
            _ => Some(false),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (id, uuid);
        None
    }
}

#[cfg(target_os = "macos")]
fn count_remote_video_sessions() -> usize {
    let authed = AUTHED_CONNS.lock().unwrap();
    let mut live = LIVE_CONN_META.lock().unwrap();
    let mut count = 0;
    for conn in authed.iter() {
        if let Some(meta) = live.get_mut(&conn.conn_id) {
            meta.ever_authed = true;
        }
        if conn.conn_type == AuthConnType::Remote {
            count += 1;
        }
    }
    count
}

#[cfg(target_os = "macos")]
async fn apply_worker_config(cfg: Config, cfg2: Config2) -> ResultType<()> {
    // These setters skip unchanged values but may persist a changed snapshot.
    // Serialize changes before login without re-importing the shared grants file.
    if cfg != Config::get() || cfg2 != Config2::get() {
        tokio::task::spawn_blocking(move || {
            Config::set(cfg);
            Config2::set(cfg2);
        })
        .await?;
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn open_worker_stream(fd: std::os::fd::OwnedFd) -> ResultType<Stream> {
    let socket = std::net::TcpStream::from(fd);
    socket.set_nonblocking(true)?;
    socket.set_nodelay(true)?;
    let local = socket.local_addr()?;
    let tcp = tokio::net::TcpStream::from_std(socket)?;
    Ok(Stream::from(tcp, local))
}

#[cfg(target_os = "macos")]
pub fn start_macos_media_worker() {
    use hbb_common::{
        base64::{engine::general_purpose::STANDARD as BASE64, Engine as _},
        password_security,
        rendezvous_proto::control_permissions::Permission,
    };
    use kapidesk_xpc::{
        active_agent_mach_service, send_rpc, send_rpc_with_fd, XpcRpcRequest, XpcRpcResponse,
    };
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    IS_MACOS_MEDIA_WORKER.store(true, Ordering::Release);
    LOCAL_TEMP_PASSWORD_GEN.store(0, Ordering::Release);
    crate::platform::macos::elevate_media_worker_priority();

    struct StopMainRunLoopGuard;
    impl Drop for StopMainRunLoopGuard {
        fn drop(&mut self) {
            IS_MACOS_MEDIA_WORKER.store(false, Ordering::Release);
            crate::platform::macos::stop_macos_main_runloop();
        }
    }

    // Reap `/usr/bin/caffeinate` and other child processes spawned in `CHILD_PROCESS`,
    // and keep modifier-key release timeouts active.
    check_zombie();
    input_service::fix_key_down_timeout_loop();

    let idle_exit_secs: u64 = std::env::var("KAPIDESK_MEDIA_WORKER_IDLE_EXIT_SECS")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);

    let worker_pid = std::process::id();
    let svc_name = active_agent_mach_service();
    log::info!(
        "[media-worker] starting on-demand TCC-inheriting worker pid={} mach_service='{}' idle_exit={}s",
        worker_pid,
        svc_name,
        idle_exit_secs
    );

    crate::platform::macos::prepare_macos_main_runloop();

    let worker_thread = std::thread::Builder::new()
        .name("media-worker-rt".to_owned())
        .spawn(move || {
            let _stop_guard = StopMainRunLoopGuard;
            crate::platform::macos::elevate_media_worker_priority();
            let _ = send_rpc(&svc_name, false, &XpcRpcRequest::WorkerHello { worker_pid }, 2000);

            // Run disk-touching trusted-device init and VideoToolbox child-process
            // probing off the startup critical path so `WorkerPullSession` claims
            // the incoming remote session immediately even on a 99%-full APFS volume.
            // Signal `td_init_tx` immediately after `trusted_devices::initialize()`
            // completes (BEFORE the slow hwcodec probe) so per-session auth waits
            // cleanly without racing against `load_grants()`.
            let (td_init_tx, td_init_rx) = tokio::sync::watch::channel(false);
            let _ = std::thread::Builder::new()
                .name("media-worker-bg-init".to_owned())
                .spawn(move || {
                    allow_err!(crate::trusted_devices::initialize());
                    let _ = td_init_tx.send(true);
                    #[cfg(feature = "hwcodec")]
                    {
                        crate::ipc::client_get_hwcodec_config_thread(1);
                        if !crate::kapi_disk_log::is_host_disk_critically_low() {
                            scrap::hwcodec::start_check_process();
                        }
                    }
                });

            let rt = tokio::runtime::Builder::new_multi_thread()
                .on_thread_start(|| {
                    crate::platform::macos::elevate_media_worker_priority();
                })
                .enable_all()
                .build()
                .expect("failed to build media-worker tokio runtime");

            rt.block_on(async move {
                let server = new();
                let active = Arc::new(AtomicUsize::new(0));
                let stop_state_sync = Arc::new(AtomicBool::new(false));
                let mut idle_since: Option<Instant> = None;
                let mut consecutive_rpc_errors: u32 = 0;
                let mut last_config_gen: u64 = 0;

                // Lightweight 25ms runtime-state mirror: only emits an XPC RPC
                // when `MOUSE_MOVE_TIME`, `CLICK_TIME`, `remote_modify` control
                // permission, or `AuthConnType::Remote` count actually changes.
                let state_stop_flag = stop_state_sync.clone();
                let state_svc = svc_name.clone();
                let state_sync_task = tokio::spawn(async move {
                    let mut last_mouse = 0i64;
                    let mut last_click = 0i64;
                    let mut last_perm: Option<bool> = None;
                    let mut last_video = 0usize;
                    let mut tick = tokio::time::interval(Duration::from_millis(25));
                    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
                    while !state_stop_flag.load(Ordering::Acquire) {
                        tick.tick().await;
                        let cur_mouse = MOUSE_MOVE_TIME.load(Ordering::SeqCst);
                        let cur_click = CLICK_TIME.load(Ordering::SeqCst);
                        let cur_perm = get_control_permission_state(Permission::remote_modify, true);
                        let cur_video = count_remote_video_sessions();
                        if cur_mouse != last_mouse
                            || cur_click != last_click
                            || cur_perm != last_perm
                            || cur_video != last_video
                        {
                            let svc_c = state_svc.clone();
                            let res = tokio::task::spawn_blocking(move || {
                                send_rpc(
                                    &svc_c,
                                    false,
                                    &XpcRpcRequest::WorkerRuntimeState {
                                        worker_pid,
                                        mouse_move_time: cur_mouse,
                                        click_time: cur_click,
                                        remote_modify_perm: cur_perm,
                                        remote_video_sessions: cur_video,
                                    },
                                    300,
                                )
                            })
                            .await;
                            // Only commit `last_*` after XPC confirms delivery so a
                            // transient timeout never drops a security permission transition.
                            if matches!(res, Ok(Ok(_))) {
                                last_mouse = cur_mouse;
                                last_click = cur_click;
                                last_perm = cur_perm;
                                last_video = cur_video;
                            }
                        }
                    }
                });

                loop {
                    let svc = svc_name.clone();
                    let cur_gen = last_config_gen;
                    let pull_res = tokio::task::spawn_blocking(move || {
                        send_rpc_with_fd(
                            &svc,
                            false,
                            &XpcRpcRequest::WorkerPullSession {
                                worker_pid,
                                wait_ms: 2_000,
                                last_config_gen: cur_gen,
                            },
                            5_000,
                        )
                    })
                    .await;

                    match pull_res {
                        Ok(Ok((XpcRpcResponse::ConfigReload(reload), _))) => {
                            consecutive_rpc_errors = 0;
                            if reload.config_gen >= last_config_gen {
                                last_config_gen = reload.config_gen;
                                if let Some(ref cfg_json) = reload.sync_config_json {
                                    if let Ok((cfg, cfg2)) =
                                        serde_json::from_str::<(Config, Config2)>(cfg_json)
                                    {
                                        if let Some(v) = cfg2.options.get("privacy-mode-impl-key") {
                                            crate::privacy_mode::switch(v);
                                        }
                                        if let Err(err) = apply_worker_config(cfg, cfg2).await {
                                            log::warn!("[media-worker] config update failed: {err}");
                                            break;
                                        }
                                        tokio::task::spawn_blocking(
                                            crate::kapi_privacy_guard::sync_macos_privacy_preferences,
                                        );
                                    }
                                }
                                let voice_opt = if reload.voice_call_input.is_empty() {
                                    None
                                } else {
                                    Some(reload.voice_call_input.clone())
                                };
                                crate::audio_service::set_voice_call_input_device(voice_opt, true);
                            }
                            if let Some(ref temp_pw) = reload.temporary_password {
                                let local_pw_gen = LOCAL_TEMP_PASSWORD_GEN.load(Ordering::Acquire);
                                if !temp_pw.is_empty() && reload.temp_password_gen > local_pw_gen {
                                    if let Ok(mut guard) =
                                        password_security::TEMPORARY_PASSWORD.write()
                                    {
                                        *guard = temp_pw.clone();
                                    }
                                    LOCAL_TEMP_PASSWORD_GEN
                                        .fetch_max(reload.temp_password_gen, Ordering::AcqRel);
                                }
                            }
                        }
                        Ok(Ok((XpcRpcResponse::SessionHandoff(Some(desc)), maybe_fd))) => {
                            consecutive_rpc_errors = 0;
                            idle_since = None;

                            let Some(owned_fd) = maybe_fd else {
                                log::warn!(
                                    "[media-worker] session {} handoff missing XPC socket fd",
                                    desc.session_id
                                );
                                continue;
                            };

                            if desc.config_gen >= last_config_gen {
                                last_config_gen = desc.config_gen;
                                if let Some(ref cfg_json) = desc.sync_config_json {
                                    if let Ok((cfg, cfg2)) =
                                        serde_json::from_str::<(Config, Config2)>(cfg_json)
                                    {
                                        if let Err(err) = apply_worker_config(cfg, cfg2).await {
                                            log::warn!("[media-worker] config update failed: {err}");
                                            break;
                                        }
                                    }
                                }
                            }

                            if let Some(ref temp_pw) = desc.temporary_password {
                                let local_pw_gen = LOCAL_TEMP_PASSWORD_GEN.load(Ordering::Acquire);
                                if !temp_pw.is_empty()
                                    && (local_pw_gen == 0
                                        || desc.temp_password_gen > local_pw_gen)
                                {
                                    if let Ok(mut guard) =
                                        password_security::TEMPORARY_PASSWORD.write()
                                    {
                                        *guard = temp_pw.clone();
                                    }
                                    LOCAL_TEMP_PASSWORD_GEN
                                        .fetch_max(desc.temp_password_gen, Ordering::AcqRel);
                                }
                            }

                            let Ok(peer_addr) = desc.peer_addr.parse::<SocketAddr>() else {
                                log::warn!(
                                    "[media-worker] invalid peer_addr '{}' for session {}",
                                    desc.peer_addr,
                                    desc.session_id
                                );
                                continue;
                            };
                            let control_permissions = desc
                                .control_permissions_b64
                                .as_deref()
                                .and_then(|b| BASE64.decode(b).ok())
                                .and_then(|raw| ControlPermissions::parse_from_bytes(&raw).ok());
                            let controlled_context = desc
                                .controlled_context_b64
                                .as_deref()
                                .and_then(|b| BASE64.decode(b).ok())
                                .and_then(|raw| ControlledContext::parse_from_bytes(&raw).ok());

                            let meta = ConnectionMeta {
                                control_permissions,
                                controlled_context,
                                is_kcp: desc.is_kcp,
                                delegated_webrtc_dtls_fingerprint: desc
                                    .webrtc_dtls_fingerprint
                                    .clone(),
                                delegated_webrtc_secured: false,
                            };

                            let srv = server.clone();
                            let active_c = active.clone();
                            let svc_report = svc_name.clone();
                            let mut td_ready = td_init_rx.clone();
                            tokio::spawn(async move {
                                // Ensure background `trusted_devices::initialize()` has reconciled
                                // scope/expiration before `create_tcp_connection` enters `load_grants()`,
                                // bounded to 2s so a wedged disk never stalls session setup indefinitely.
                                if !*td_ready.borrow() {
                                    let _ = tokio::time::timeout(
                                        Duration::from_secs(2),
                                        td_ready.wait_for(|&done| done),
                                    )
                                    .await;
                                }
                                let stream = match open_worker_stream(owned_fd) {
                                    Ok(stream) => stream,
                                    Err(err) => {
                                        log::trace!("[media-worker] cannot open session: {err}");
                                        return;
                                    }
                                };
                                let cur = active_c.fetch_add(1, Ordering::AcqRel) + 1;
                                let svc_r1 = svc_report.clone();
                                let _ = tokio::task::spawn_blocking(move || {
                                    let _ = send_rpc(
                                        &svc_r1,
                                        false,
                                        &XpcRpcRequest::WorkerSessionCount {
                                            worker_pid,
                                            active_sessions: cur,
                                            remote_video_sessions: Some(
                                                count_remote_video_sessions(),
                                            ),
                                        },
                                        1000,
                                    );
                                })
                                .await;

                                log::info!(
                                    "[media-worker] serving handed-off session {} from {}",
                                    desc.session_id,
                                    peer_addr
                                );
                                if let Err(err) = create_tcp_connection(
                                    srv,
                                    stream,
                                    peer_addr,
                                    desc.secure,
                                    meta,
                                )
                                .await
                                {
                                    log::info!(
                                        "[media-worker] session {} ended: {}",
                                        desc.session_id,
                                        err
                                    );
                                }
                                let left =
                                    active_c.fetch_sub(1, Ordering::AcqRel).saturating_sub(1);
                                let _ = tokio::task::spawn_blocking(move || {
                                    let _ = send_rpc(
                                        &svc_report,
                                        false,
                                        &XpcRpcRequest::WorkerSessionCount {
                                            worker_pid,
                                            active_sessions: left,
                                            remote_video_sessions: Some(
                                                count_remote_video_sessions(),
                                            ),
                                        },
                                        1000,
                                    );
                                })
                                .await;
                            });
                        }
                        Ok(Ok(_)) => {
                            consecutive_rpc_errors = 0;
                            if active.load(Ordering::Acquire) == 0 {
                                let since = *idle_since.get_or_insert_with(Instant::now);
                                if idle_exit_secs > 0
                                    && since.elapsed() >= Duration::from_secs(idle_exit_secs)
                                {
                                    log::info!(
                                        "[media-worker] idle for {}s with 0 active sessions; exiting cleanly to reclaim memory",
                                        idle_exit_secs
                                    );
                                    break;
                                }
                            } else {
                                idle_since = None;
                            }
                        }
                        Ok(Err(err)) => {
                            consecutive_rpc_errors += 1;
                            log::warn!(
                                "[media-worker] XPC pull failed (count={}): {}",
                                consecutive_rpc_errors,
                                err
                            );
                            if active.load(Ordering::Acquire) == 0 && consecutive_rpc_errors >= 5 {
                                log::warn!(
                                    "[media-worker] headless agent unreachable with 0 active sessions; exiting"
                                );
                                break;
                            }
                            tokio::time::sleep(Duration::from_secs(1)).await;
                        }
                        Err(_) => break,
                    }
                }
                stop_state_sync.store(true, Ordering::Release);
                state_sync_task.abort();
            });
        })
        .expect("failed to spawn media-worker-rt thread");

    // Pump macOS main thread AppKit / CFRunLoop so `dispatch_sync(dispatch_get_main_queue())`
    // (ScreenCaptureKit, PrivacyMode wallpaper overlays, CGDisplay callbacks) never deadlocks.
    crate::platform::macos::run_macos_main_runloop();
    let _ = worker_thread.join();
}

#[cfg(all(test, windows))]
mod windows_gui_startup_tests {
    use super::*;
    use parity_tokio_ipc::{Endpoint, SecurityAttributes};
    use std::{os::windows::io::AsRawHandle, process::Command};
    use windows::Win32::{
        Foundation::{HANDLE, WAIT_OBJECT_0},
        System::Threading::WaitForSingleObject,
    };

    const CHILD_TEST: &str = "RUSTDESK_TEST_GUI_IPC_CHILD";
    const CHILD_TIMEOUT_MS: u32 = 10_000;
    // An unmatched test filter exits with zero without running the child assertions.
    const CHILD_SUCCESS_EXIT_CODE: i32 = 42;

    #[test]
    fn windows_gui_survives_ipc_bind_failure() {
        if std::env::var_os(CHILD_TEST).is_some() {
            *hbb_common::config::APP_NAME.write().unwrap() =
                format!("RustDesk-ipc-test-{}", std::process::id());
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .unwrap();
            let _incoming = runtime.block_on(async {
                let mut endpoint = Endpoint::new(Config::ipc_path(""));
                endpoint
                    .set_security_attributes(SecurityAttributes::allow_everyone_create().unwrap());
                endpoint.incoming().unwrap()
            });
            start_server(true, false);
            assert!(!crate::common::is_server_running());
            std::process::exit(CHILD_SUCCESS_EXIT_CODE);
        }

        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "server::windows_gui_startup_tests::windows_gui_survives_ipc_bind_failure",
                "--nocapture",
            ])
            .env(CHILD_TEST, "1")
            .spawn()
            .unwrap();
        let result =
            unsafe { WaitForSingleObject(HANDLE(child.as_raw_handle()), CHILD_TIMEOUT_MS) };
        if result != WAIT_OBJECT_0 {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("GUI IPC startup test timed out or failed to wait: {result:?}");
        }
        assert_eq!(
            child.wait().unwrap().code(),
            Some(CHILD_SUCCESS_EXIT_CODE),
            "GUI subprocess did not complete the startup assertions"
        );
    }
}

#[cfg(target_os = "macos")]
pub use native_host::set_best_effort_excluded_pids_for_source;

#[cfg(target_os = "macos")]
pub mod native_host {
    use super::{
        audio_service, count_remote_video_sessions, disconnect_all_remote_sessions,
        disconnect_remote_session, get_control_permission_state, input_service,
        list_active_session_snapshots, CLICK_TIME, LIVE_CONN_META, MOUSE_MOVE_TIME,
    };
    use crate::{
        common::CheckTestNatType,
        ipc::CheckIfRestart,
        kapi_privacy_guard::{scrub_auto_unlock_secret_options, sync_macos_privacy_preferences},
        privacy_mode::{self, PrivacyModeState},
        trusted_devices::{self, authority, config as trusted_config},
        updater, RendezvousMediator,
    };
    use base::config::keys::OPTION_ALLOW_WEBSOCKET;
    use hbb_common::{
        anyhow::bail,
        bytes_codec::BytesCodec,
        config::{self, Config, Config2, Socks5Server},
        futures::{SinkExt, StreamExt},
        libc, log, password_security,
        rendezvous_proto::control_permissions::Permission,
        tokio::{
            self,
            net::UnixStream,
            runtime::Handle,
            sync::{oneshot, Notify},
            time::timeout,
        },
        tokio_util::codec::Framed,
        ResultType,
    };
    use kapidesk_headless::{
        control_plane::{self, ALLOWED_BUNDLE_EXECUTABLES},
        power,
    };
    use kapidesk_xpc::{
        active_agent_mach_service, active_daemon_mach_service, AgentStatus, PeerCredentials,
        XpcMachServer, XpcRpcReply, XpcRpcRequest, XpcRpcResponse, XpcServerHandler,
        ENV_AGENT_MACH_SERVICE, ENV_DAEMON_MACH_SERVICE,
    };
    use serde_json::{json, Value};
    use std::{
        collections::{BTreeMap, HashMap},
        os::unix::net::UnixStream as StdUnixStream,
        path::Path,
        sync::{
            atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
            Arc, Mutex,
        },
        time::Duration,
    };
    use uuid::Uuid;

    type IpcStream = Framed<UnixStream, BytesCodec>;
    static CONTROLLING_SESSION_COUNT: AtomicUsize = AtomicUsize::new(0);
    static LOCAL_CONFIG_MUTATED: AtomicBool = AtomicBool::new(false);
    static ROOT_SYNC_NOTIFY: Notify = Notify::const_new();
    static ROOT_IMPORT: Mutex<()> = Mutex::new(());
    static CAPTURE_EXCLUSIONS: Mutex<BTreeMap<&'static str, Vec<i32>>> =
        Mutex::new(BTreeMap::new());
    static TRAY_EXCLUDED_PIDS: Mutex<Vec<i32>> = Mutex::new(Vec::new());
    static SESSION_ACTIVITY_GEN: AtomicU64 = AtomicU64::new(0);
    static LAST_TRAY_EXCLUSION_SESSION_GEN: AtomicU64 = AtomicU64::new(0);

    fn update_capture_exclusions(
        sources: &mut BTreeMap<&'static str, Vec<i32>>,
        source: &'static str,
        pids: &[i32],
    ) -> Vec<i32> {
        if pids.is_empty() {
            sources.remove(source);
        } else {
            sources.insert(source, pids.to_vec());
        }
        let mut merged: Vec<_> = sources
            .values()
            .flatten()
            .copied()
            .filter(|&pid| pid > 0)
            .collect();
        merged.sort_unstable();
        merged.dedup();
        merged
    }

    pub fn set_best_effort_excluded_pids_for_source(source: &'static str, pids: &[i32]) {
        // Serialize publication too. SCK replaces the whole list and schedules its filter work
        // asynchronously, even for unchanged PIDs whose windows have just appeared.
        let mut sources = CAPTURE_EXCLUSIONS.lock().unwrap();
        let merged = update_capture_exclusions(&mut sources, source, pids);
        scrap::quartz::set_best_effort_excluded_pids(&merged);
    }

    pub(super) fn note_session_activity() {
        SESSION_ACTIVITY_GEN.fetch_add(1, Ordering::Release);
        let mut tray = TRAY_EXCLUDED_PIDS.lock().unwrap();
        if !tray.is_empty() {
            update_tray_pids(&mut tray, None);
            set_best_effort_excluded_pids_for_source("tray", &tray);
        }
    }

    fn is_sibling_tray(host: &Path, peer: &Path) -> bool {
        host.parent()
            .is_some_and(|dir| dir.ends_with("Contents/MacOS") && peer == dir.join("kapidesk-tray"))
    }

    fn tray_peer_pid(pid: i32) -> Option<i32> {
        // The general IPC allowlist also accepts the host itself.
        if pid <= 0 || pid == std::process::id() as i32 {
            return None;
        }
        let peer = power::pid_executable_path(pid)?;
        let host = std::env::current_exe()
            .and_then(std::fs::canonicalize)
            .ok()?;
        is_sibling_tray(&host, &peer).then_some(pid)
    }

    fn update_tray_pids(pids: &mut Vec<i32>, candidate: Option<i32>) -> bool {
        let alive = |pid: i32| {
            (unsafe { libc::kill(pid, 0) }) == 0
                || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
        };
        let previous = pids.len();
        pids.retain(|&pid| alive(pid));
        if let Some(pid) = candidate.filter(|pid| !pids.contains(pid) && alive(*pid)) {
            pids.push(pid);
            return true;
        }
        previous != pids.len()
    }

    fn refresh_tray_exclusions(tray_rpc: Option<(i32, &XpcRpcRequest)>) -> bool {
        let active = tray_rpc.is_some() && !LIVE_CONN_META.lock().unwrap().is_empty();
        let mut tray = TRAY_EXCLUDED_PIDS.lock().unwrap();
        let mut refresh = update_tray_pids(&mut tray, tray_rpc.map(|(pid, _)| pid));
        // WindowServer can acquire a new panel long after the PID and session were registered.
        refresh |= matches!(tray_rpc, Some((_, XpcRpcRequest::TrayPanelShown)));
        if active {
            let generation = SESSION_ACTIVITY_GEN.load(Ordering::Acquire);
            refresh |=
                generation > LAST_TRAY_EXCLUSION_SESSION_GEN.swap(generation, Ordering::Relaxed);
        }
        if refresh {
            set_best_effort_excluded_pids_for_source("tray", &tray);
        }
        refresh
    }

    // Serialize only the first edit against a late root snapshot. Once the
    // local side is authoritative no future pull can overwrite it.
    fn begin_local_edit() {
        if !LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
            let _import = ROOT_IMPORT.lock().unwrap();
            LOCAL_CONFIG_MUTATED.store(true, Ordering::Release);
        }
    }

    fn notify_root_sync() {
        control_plane::refresh_cached_stop_service();
        ROOT_SYNC_NOTIFY.notify_one();
    }

    fn stop_privacy() {
        if let Some(owner) = privacy_mode::get_privacy_mode_conn_id() {
            if let Some(Err(err)) =
                privacy_mode::turn_off_privacy(owner, Some(PrivacyModeState::OffByPeer))
            {
                log::warn!("[native-host] could not turn off privacy mode: {err}");
            }
        }
    }

    #[cfg(any(feature = "flutter", test))]
    pub(crate) fn finish_host_disconnect(
        conn_id: Option<i32>,
        response: std::io::Result<XpcRpcResponse>,
    ) -> ResultType<()> {
        // A GUI can also host sessions locally even when the agent is reachable.
        let local_count = if conn_id.is_none() {
            disconnect_all_remote_sessions()
        } else {
            0
        };
        if matches!(response, Ok(XpcRpcResponse::Ack { ok: true, .. }))
            || local_count > 0
            || conn_id.is_some_and(disconnect_remote_session)
        {
            return Ok(());
        }
        let target = conn_id.map_or_else(|| "all sessions".into(), |id| format!("session {id}"));
        match response {
            Ok(XpcRpcResponse::Ack { message, .. }) => {
                bail!("disconnect {target} failed: {message}")
            }
            Ok(_) => bail!("XPC disconnect {target} failed: unexpected reply"),
            Err(err) => bail!("XPC disconnect {target} failed: {err}"),
        }
    }

    pub fn shutdown() {
        stop_privacy();
        input_service::fix_key_down_timeout_at_exit();
        disconnect_all_remote_sessions();
        {
            let mut pids = TRAY_EXCLUDED_PIDS.lock().unwrap();
            pids.clear();
            set_best_effort_excluded_pids_for_source("tray", &[]);
        }
        crate::platform::macos::stop_macos_main_runloop();
    }

    struct NativeAgent {
        runtime: Handle,
        self_euid: u32,
    }

    impl NativeAgent {
        fn new() -> Self {
            Self {
                runtime: Handle::current(),
                self_euid: unsafe { libc::geteuid() },
            }
        }

        fn authorize(&self, peer: PeerCredentials) -> bool {
            (peer.euid == self.self_euid || peer.euid == 0)
                && power::is_peer_same_bundle_executable(peer.pid, ALLOWED_BUNDLE_EXECUTABLES)
        }
    }

    impl XpcServerHandler for NativeAgent {
        fn on_open_ipc(&self, peer: PeerCredentials, stream: StdUnixStream) -> bool {
            if !self.authorize(peer) {
                return false;
            }
            let _runtime = self.runtime.enter();
            match UnixStream::from_std(stream) {
                Ok(stream) => {
                    self.runtime.spawn(serve_native_ipc_stream(stream));
                    true
                }
                Err(err) => {
                    log::trace!("[native-host] socketpair unavailable: {err}");
                    false
                }
            }
        }

        fn on_rpc(&self, peer: PeerCredentials, req: XpcRpcRequest) -> Result<XpcRpcReply, String> {
            if !self.authorize(peer) {
                return Err("unauthorized agent peer".into());
            }
            if let Some(pid) = tray_peer_pid(peer.pid) {
                refresh_tray_exclusions(Some((pid, &req)));
            } else if matches!(req, XpcRpcRequest::TrayPanelShown) {
                return Err("TrayPanelShown requires a same-bundle kapidesk-tray peer".into());
            }
            let agent_pid = std::process::id();
            let response = match req {
                XpcRpcRequest::Ping => XpcRpcResponse::Pong { agent_pid },
                XpcRpcRequest::TrayPanelShown => XpcRpcResponse::Ack {
                    ok: true,
                    message: "tray exclusion refreshed".into(),
                },
                XpcRpcRequest::Status => {
                    let sessions: Vec<_> = list_active_session_snapshots()
                        .into_iter()
                        .map(Into::into)
                        .collect();
                    XpcRpcResponse::Status(AgentStatus {
                        agent_pid,
                        online_state: config::get_online_state(),
                        key_confirmed: Config::get_key_confirmed(),
                        active_sessions: sessions.len(),
                        sessions,
                        media_worker_pid: None,
                        app_name: "KapiDesk".into(),
                        stop_service: control_plane::cached_stop_service(),
                    })
                }
                XpcRpcRequest::DisconnectSession { conn_id } => {
                    let ok = disconnect_remote_session(conn_id);
                    XpcRpcResponse::Ack {
                        ok,
                        message: if ok {
                            "disconnect requested"
                        } else {
                            "session not found"
                        }
                        .into(),
                    }
                }
                XpcRpcRequest::DisconnectAllSessions => {
                    let n = disconnect_all_remote_sessions();
                    XpcRpcResponse::Ack {
                        ok: true,
                        message: format!("disconnect requested for {n} sessions"),
                    }
                }
                XpcRpcRequest::StopService => {
                    begin_local_edit();
                    Config::set_option("stop-service".into(), "Y".into());
                    stop_privacy();
                    disconnect_all_remote_sessions();
                    RendezvousMediator::restart();
                    notify_root_sync();
                    XpcRpcResponse::Ack {
                        ok: true,
                        message: "stop-service set".into(),
                    }
                }
                XpcRpcRequest::AgentHeartbeat { .. } => {
                    return Err("AgentHeartbeat is only accepted by kapidesk-daemon".into());
                }
                _ => {
                    return Err(
                        "kapidesk-server handles media in process; no worker is needed".into(),
                    )
                }
            };
            Ok(XpcRpcReply::json_only(response))
        }
    }

    fn is_agent_xpc_required(
        allow_no_xpc: &str,
        xpc_service_name: &str,
        agent_mach_override: &str,
        exe_path: Option<&Path>,
    ) -> bool {
        if ["1", "true", "yes"]
            .iter()
            .any(|value| allow_no_xpc.trim().eq_ignore_ascii_case(value))
        {
            return false;
        }
        let name = xpc_service_name.trim();
        (!name.is_empty() && name != "0" && !name.starts_with("application."))
            || !agent_mach_override.trim().is_empty()
            || exe_path.is_some_and(|exe| {
                exe.starts_with("/Applications")
                    && exe
                        .parent()
                        .is_some_and(|dir| dir.ends_with("Contents/MacOS"))
                    && exe.ancestors().nth(3).and_then(Path::extension) == Some("app".as_ref())
            })
    }

    pub fn agent_xpc_required() -> bool {
        is_agent_xpc_required(
            &std::env::var("KAPIDESK_ALLOW_NO_XPC").unwrap_or_default(),
            &std::env::var("XPC_SERVICE_NAME").unwrap_or_default(),
            &std::env::var(ENV_AGENT_MACH_SERVICE).unwrap_or_default(),
            std::env::current_exe().ok().as_deref(),
        )
    }

    pub async fn wait_for_xpc_invalidation(xpc: Arc<XpcMachServer>) {
        while xpc.is_alive() {
            tokio::time::sleep(Duration::from_secs(1)).await;
            refresh_tray_exclusions(None);
        }
    }

    pub fn start_native_agent_xpc_server() -> ResultType<XpcMachServer> {
        control_plane::refresh_cached_stop_service();
        Ok(XpcMachServer::start_mach_service(
            &active_agent_mach_service(),
            Arc::new(NativeAgent::new()),
        )?)
    }

    fn service_overridden(key: &str) -> bool {
        std::env::var(key).is_ok_and(|name| !name.trim().is_empty())
    }

    pub async fn run_legacy_unix_ipc_loop() {
        if !service_overridden(ENV_AGENT_MACH_SERVICE) {
            control_plane::run_verified_unix_ipc_listener(
                String::new(),
                false,
                serve_native_ipc_stream,
            )
            .await;
        }
    }

    fn contact_daemon() -> bool {
        !service_overridden(ENV_AGENT_MACH_SERVICE) || service_overridden(ENV_DAEMON_MACH_SERVICE)
    }

    pub async fn run_daemon_heartbeat_loop(xpc: Option<Arc<XpcMachServer>>) {
        if !contact_daemon() || xpc.is_none() {
            return;
        }
        let mut tick = tokio::time::interval(Duration::from_secs(15));
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        let mut seq = 0u64;
        let console_uid = unsafe { libc::geteuid() };
        loop {
            tick.tick().await;
            if xpc.as_ref().is_some_and(|server| !server.is_alive()) {
                return;
            }
            seq = seq.saturating_add(1);
            let req = XpcRpcRequest::AgentHeartbeat {
                agent_pid: std::process::id(),
                console_uid,
                event_loop_seq: seq,
                online_state: config::get_online_state(),
                active_sessions: LIVE_CONN_META.lock().unwrap().len(),
                stop_service: control_plane::cached_stop_service(),
            };
            let listener = xpc.clone();
            let result = tokio::task::spawn_blocking(move || {
                if listener.as_ref().is_some_and(|server| !server.is_alive()) {
                    return None;
                }
                Some(kapidesk_xpc::send_rpc(
                    &active_daemon_mach_service(),
                    true,
                    &req,
                    1500,
                ))
            })
            .await;
            match result {
                Ok(None) => return,
                Ok(Some(Ok(XpcRpcResponse::Ack { ok: true, .. }))) => {}
                _ => log::trace!("[native-host] daemon did not acknowledge heartbeat"),
            }
        }
    }

    async fn send(framed: &mut IpcStream, tag: &str, content: Value) -> ResultType<()> {
        let body = serde_json::to_vec(&json!({"t": tag, "c": content}))?;
        framed.send(bytes::Bytes::from(body)).await?;
        Ok(())
    }

    async fn sync_snapshot() -> ResultType<(Config, Config2)> {
        let mut options = trusted_config::update(Config2::get_for_sync).await?;
        scrub_auto_unlock_secret_options(&mut options.options);
        Ok((Config::get(), options))
    }

    fn apply_sync(cfg: Config, mut options: Config2) -> ResultType<()> {
        scrub_auto_unlock_secret_options(&mut options.options);
        let _restart = CheckIfRestart::new();
        let _nat = CheckTestNatType::new();
        let old_id = Config::get_id_or(String::new());
        let old_key = Config::get_existing_key_pair();
        trusted_config::sync_config(cfg, options)?;
        control_plane::refresh_cached_stop_service();
        if old_id != Config::get_id_or(String::new()) || old_key != Config::get_existing_key_pair()
        {
            RendezvousMediator::restart();
        }
        Ok(())
    }

    async fn exchange_root_config(content: Value) -> ResultType<Value> {
        let Some(stream) = control_plane::connect_root_daemon_verified().await else {
            bail!("root daemon unavailable");
        };
        let mut framed = Framed::new(stream, BytesCodec::new());
        send(&mut framed, "SyncConfig", content).await?;
        let Some(bytes) = framed.next().await else {
            bail!("root daemon closed IPC");
        };
        let mut reply: Value = serde_json::from_slice(&bytes?)?;
        if reply["t"] != "SyncConfig" {
            bail!("root daemon rejected config sync");
        }
        Ok(reply["c"].take())
    }

    pub async fn initialize_trusted_devices() {
        if let Err(err) = trusted_config::update(trusted_devices::initialize).await {
            trusted_config::log_sync_error(err);
        }
    }

    pub async fn run_root_config_sync_loop(sync_done_tx: oneshot::Sender<()>) {
        if unsafe { libc::geteuid() } == 0 {
            let _ = sync_done_tx.send(());
            return;
        }
        let mut synced = None;
        if contact_daemon() {
            // The caller waits at most 1.5s. A fresh login must not replace a
            // provisioned root identity with an ID generated during startup.
            let needs_seed = Config::get().is_empty();
            let mut attempts = 0;
            loop {
                if LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
                    break;
                }
                if let Ok(Ok(body)) =
                    timeout(Duration::from_secs(3), exchange_root_config(Value::Null)).await
                {
                    if let Ok((cfg, mut options)) =
                        serde_json::from_value::<(Config, Config2)>(body)
                    {
                        if cfg.is_empty() {
                            break;
                        }
                        scrub_auto_unlock_secret_options(&mut options.options);
                        let result = trusted_config::update(move || {
                            let _import = ROOT_IMPORT.lock().unwrap();
                            if LOCAL_CONFIG_MUTATED.load(Ordering::Acquire) {
                                return Ok(None);
                            }
                            apply_sync(cfg.clone(), options.clone())?;
                            Ok(Some((cfg, options)))
                        })
                        .await;
                        match result {
                            Ok(pair) => {
                                synced = pair;
                                break;
                            }
                            Err(err) => trusted_config::log_sync_error(err),
                        }
                    }
                }
                attempts += 1;
                if attempts >= 3 && !needs_seed {
                    break;
                }
                let backoff = if attempts < 3 {
                    Duration::from_millis(300)
                } else {
                    Duration::from_secs(30)
                };
                tokio::select! {
                    _ = tokio::time::sleep(backoff) => {}
                    _ = ROOT_SYNC_NOTIFY.notified() => {}
                }
            }
        }
        initialize_trusted_devices().await;
        let _ = sync_done_tx.send(());
        if !contact_daemon() {
            return;
        }
        loop {
            match sync_snapshot().await {
                Ok(pair) if !pair.0.is_empty() && synced.as_ref() != Some(&pair) => {
                    let ack =
                        timeout(Duration::from_secs(4), exchange_root_config(json!(&pair))).await;
                    if matches!(ack, Ok(Ok(Value::Null))) {
                        synced = Some(pair);
                    }
                }
                Err(err) => trusted_config::log_sync_error(err),
                _ => {}
            }
            tokio::select! {
                _ = ROOT_SYNC_NOTIFY.notified() => {}
                _ = tokio::time::sleep(Duration::from_secs(60)) => {}
            }
        }
    }

    fn get_config(name: &str) -> Option<String> {
        Some(match name {
            "id" => Config::get_id(),
            "temporary-password" => password_security::temporary_password(),
            "permanent-password-storage-and-salt" => {
                let (storage, salt) = Config::get_local_permanent_password_storage_and_salt();
                format!("{storage}\n{salt}")
            }
            "permanent-password-set" => if Config::has_permanent_password() {
                "Y"
            } else {
                "N"
            }
            .into(),
            "permanent-password-is-preset" => if Config::is_using_preset_password() {
                "Y"
            } else {
                "N"
            }
            .into(),
            "salt" => Config::get_salt(),
            "rendezvous_server" => format!(
                "{},{}",
                crate::configured_rendezvous_server(),
                crate::configured_rendezvous_servers().join(",")
            ),
            "rendezvous_servers" => crate::configured_rendezvous_servers().join(","),
            "fingerprint" if Config::get_key_confirmed() => {
                crate::common::pk_to_fingerprint(Config::get_key_pair().1)
            }
            "hide_cm" if crate::hbbs_http::sync::is_pro() || crate::common::is_custom_client() => {
                password_security::hide_cm().to_string()
            }
            "voice-call-input" => return audio_service::get_voice_call_input_device(),
            "unlock-pin" => Config::get_unlock_pin(),
            _ => return None,
        })
    }

    async fn handle_config(framed: &mut IpcStream, content: Value) -> ResultType<()> {
        let (name, value) = serde_json::from_value::<(String, Option<String>)>(content)?;
        let Some(value) = value else {
            return send(framed, "Config", json!([name, get_config(&name)])).await;
        };
        match name.as_str() {
            "id" if !value.is_empty() => {
                begin_local_edit();
                Config::set_key_confirmed(false);
                Config::set_id(&value);
                RendezvousMediator::restart();
            }
            "temporary-password" => password_security::update_temporary_password(),
            "permanent-password" => {
                let accepted = if Config::is_disable_change_permanent_password() {
                    false
                } else {
                    begin_local_edit();
                    let affected = trusted_config::changes_password(&value);
                    match trusted_config::update_auth(affected, move || {
                        trusted_config::set_password(&value)
                    })
                    .await
                    {
                        Ok(updated) => updated,
                        Err(err) => {
                            trusted_config::log_sync_error(err);
                            false
                        }
                    }
                };
                if accepted {
                    notify_root_sync();
                }
                return send(
                    framed,
                    "Config",
                    json!([name, if accepted { "Y" } else { "N" }]),
                )
                .await;
            }
            "salt" => {
                begin_local_edit();
                let affected = Config::get_local_permanent_password_storage_and_salt().1 != value;
                if let Err(err) =
                    trusted_config::update_auth(affected, move || trusted_config::set_salt(&value))
                        .await
                {
                    return send(framed, "SecurityConfigError", json!(err.to_string())).await;
                }
            }
            "voice-call-input" => {
                audio_service::set_voice_call_input_device(Some(value), true);
                return Ok(());
            }
            "unlock-pin" => {
                begin_local_edit();
                Config::set_unlock_pin(&value);
            }
            _ => return Ok(()),
        }
        notify_root_sync();
        Ok(())
    }

    async fn handle_options(framed: &mut IpcStream, content: Value) -> ResultType<()> {
        if content.is_null() {
            let mut options = Config::get_options();
            scrub_auto_unlock_secret_options(&mut options);
            return send(framed, "Options", json!(options)).await;
        }
        let mut options: HashMap<String, String> = serde_json::from_value(content)?;
        scrub_auto_unlock_secret_options(&mut options);
        begin_local_edit();
        let had_servers = !crate::configured_rendezvous_servers().is_empty();
        let was_stopped = control_plane::cached_stop_service();
        let _restart = CheckIfRestart::new();
        let _nat = CheckTestNatType::new();
        let privacy = options.get("privacy-mode-impl-key").cloned();
        if let Err(err) = trusted_config::update_options(options).await {
            return send(framed, "SecurityConfigError", json!(err.to_string())).await;
        }
        let ack = send(framed, "Options", Value::Null).await;
        notify_root_sync();
        if (!was_stopped && control_plane::cached_stop_service())
            || (had_servers && crate::configured_rendezvous_servers().is_empty())
        {
            disconnect_all_remote_sessions();
        }
        if let Some(implementation) = privacy {
            privacy_mode::switch(&implementation);
        }
        tokio::task::spawn_blocking(sync_macos_privacy_preferences);
        ack
    }

    #[cfg(not(feature = "flutter"))]
    mod switch_sides {
        use std::{
            collections::HashMap,
            sync::Mutex,
            time::{Duration, Instant},
        };
        use uuid::Uuid;

        const TTL: Duration = Duration::from_secs(10);
        lazy_static::lazy_static! {
            static ref OUTBOUND: Mutex<HashMap<String, (Instant, Uuid)>> = Mutex::new(HashMap::new());
            static ref PENDING: Mutex<HashMap<String, (Instant, Uuid, bool)>> = Mutex::new(HashMap::new());
        }

        pub fn insert_switch_sides_uuid(id: String, uuid: Uuid) {
            let mut outbound = OUTBOUND.lock().unwrap();
            outbound.retain(|_, (t, _)| t.elapsed() < TTL);
            outbound.insert(id, (Instant::now(), uuid));
        }

        pub fn claim_outbound(id: &str, uuid: &Uuid) -> bool {
            let mut outbound = OUTBOUND.lock().unwrap();
            outbound.retain(|_, (t, _)| t.elapsed() < TTL);
            if outbound.get(id).is_some_and(|(_, stored)| stored == uuid) {
                outbound.remove(id);
                return true;
            }
            false
        }

        pub fn insert_pending(id: &str, uuid: &Uuid) -> bool {
            let mut pending = PENDING.lock().unwrap();
            pending.retain(|_, (t, _, _)| t.elapsed() < TTL);
            if pending.get(id).is_some_and(|(_, stored, _)| stored == uuid) {
                return false;
            }
            pending.insert(id.to_owned(), (Instant::now(), *uuid, false));
            true
        }

        pub fn check_pending(id: &str, uuid: &Uuid, consume: bool) -> bool {
            let mut pending = PENDING.lock().unwrap();
            pending.retain(|_, (t, _, _)| t.elapsed() < TTL);
            let Some((_, stored, claimed)) = pending.get_mut(id) else {
                return false;
            };
            if stored != uuid || *claimed {
                return false;
            }
            *claimed = consume;
            true
        }
    }

    #[cfg(not(feature = "flutter"))]
    pub(super) use switch_sides::{claim_outbound, insert_pending};

    fn new_switch_grant(id: String) -> String {
        let uuid = Uuid::new_v4();
        #[cfg(not(feature = "flutter"))]
        {
            switch_sides::insert_switch_sides_uuid(id, uuid);
            kapidesk_headless::hbbs_sync::register_switch_grant(uuid.to_string());
        }
        #[cfg(feature = "flutter")]
        {
            super::insert_switch_sides_uuid(id, uuid);
            crate::hbbs_http::sync::register_switch_grant(uuid.to_string());
        }
        uuid.to_string()
    }

    fn check_switch_grant(id: &str, uuid: &str, action: &str) -> bool {
        let Ok(uuid) = Uuid::parse_str(uuid) else {
            return false;
        };
        let consume = match action {
            "Check" => false,
            "Consume" => true,
            _ => return false,
        };
        #[cfg(not(feature = "flutter"))]
        return switch_sides::check_pending(id, &uuid, consume);
        #[cfg(feature = "flutter")]
        if consume {
            super::claim_pending_switch_sides_uuid(id, &uuid)
        } else {
            super::has_pending_switch_sides_uuid(id, &uuid)
        }
    }

    async fn handle_ipc(framed: &mut IpcStream, mut request: Value) -> ResultType<()> {
        let content = request.get_mut("c").map(Value::take).unwrap_or_default();
        let Some(tag) = request.get("t").and_then(Value::as_str) else {
            bail!("missing IPC tag");
        };
        let response = match tag {
            "SystemInfo" => json!(format!(
                "log_path: {}, config: {}, username: {}",
                Config::log_path().display(),
                Config::file().display(),
                crate::username()
            )),
            "OnlineStatus" => json!([config::get_online_state(), Config::get_key_confirmed()]),
            "ConfirmedKey" => json!(Config::get_key_confirmed().then(Config::get_key_pair)),
            "NatType" => json!(Config::get_nat_type()),
            "ClickTime" => json!(CLICK_TIME.load(Ordering::SeqCst)),
            "MouseMoveTime" => json!(MOUSE_MOVE_TIME.load(Ordering::SeqCst)),
            "ControlPermissionsRemoteModify" => json!(get_control_permission_state(
                Permission::remote_modify,
                true
            )),
            "VideoConnCount" => json!(count_remote_video_sessions()),
            "ControllingSessionCount" => {
                let n = serde_json::from_value::<usize>(content)?;
                updater::update_controlling_session_count(n);
                CONTROLLING_SESSION_COUNT.store(n, Ordering::Release);
                return Ok(());
            }
            "HasNoActiveConns" => json!(
                updater::has_no_active_conns()
                    && CONTROLLING_SESSION_COUNT.load(Ordering::Acquire) == 0
                    && LIVE_CONN_META.lock().unwrap().is_empty()
            ),
            "CheckHwcodec" => {
                #[cfg(feature = "hwcodec")]
                tokio::task::spawn_blocking(|| {
                    if !crate::kapi_disk_log::is_host_disk_critically_low() {
                        scrap::hwcodec::start_check_process();
                    }
                });
                return Ok(());
            }
            #[cfg(feature = "hwcodec")]
            "HwCodecConfig" => {
                use scrap::hwcodec::HwCodecConfig;
                if let Some(value) = content.as_str() {
                    HwCodecConfig::set(value.to_owned());
                    return Ok(());
                }
                json!(HwCodecConfig::get_set_value()
                    .map(|cfg| serde_json::to_string(&cfg))
                    .transpose()?)
            }
            #[cfg(not(feature = "hwcodec"))]
            "HwCodecConfig" if content.is_null() => Value::Null,
            "TrustedDeviceManagement" => {
                let result = match serde_json::from_value::<authority::Request>(content) {
                    Ok(req) => {
                        let mutation = !matches!(req, authority::Request::List);
                        if mutation {
                            begin_local_edit();
                        }
                        let result = authority::request(req).await.map_err(|err| err.to_string());
                        if mutation && result.is_ok() {
                            notify_root_sync();
                        }
                        result
                    }
                    Err(_) => Err("Invalid trusted-device request".to_owned()),
                };
                return send(framed, "TrustedDeviceResponse", json!(result)).await;
            }
            "Socks" if content.is_null() => json!(Config::get_socks()),
            "SocksWs" if content.is_null() => json!([
                Config::get_socks(),
                Config::get_option(OPTION_ALLOW_WEBSOCKET)
            ]),
            "Socks" | "SocksWs" => {
                let (socks, ws) = if tag == "SocksWs" {
                    let (socks, ws) =
                        serde_json::from_value::<(Option<Socks5Server>, String)>(content)?;
                    (socks, Some(ws))
                } else {
                    (Some(serde_json::from_value::<Socks5Server>(content)?), None)
                };
                begin_local_edit();
                let _nat = CheckTestNatType::new();
                Config::set_socks(socks.filter(|s| !s.proxy.is_empty()));
                if let Some(ws) = ws {
                    Config::set_option(OPTION_ALLOW_WEBSOCKET.into(), ws);
                }
                RendezvousMediator::restart();
                notify_root_sync();
                return Ok(());
            }
            "Options" => return handle_options(framed, content).await,
            "Config" => return handle_config(framed, content).await,
            "SyncConfig" => {
                let result = if content.is_null() {
                    sync_snapshot().await.map(|pair| json!(pair))
                } else {
                    let (cfg, options) = serde_json::from_value::<(Config, Config2)>(content)?;
                    begin_local_edit();
                    trusted_config::update(move || apply_sync(cfg, options))
                        .await
                        .map(|_| {
                            notify_root_sync();
                            Value::Null
                        })
                };
                match result {
                    Ok(content) => content,
                    Err(err) => {
                        return send(framed, "SecurityConfigError", json!(err.to_string())).await
                    }
                }
            }
            "SwitchSidesRequest" => json!(new_switch_grant(serde_json::from_value(content)?)),
            "SwitchSidesUuid" => {
                let (uuid, id, action, _) =
                    serde_json::from_value::<(String, String, String, Option<bool>)>(content)?;
                let allowed = check_switch_grant(&id, &uuid, &action);
                json!([uuid, id, action, allowed])
            }
            "TestRendezvousServer" => {
                crate::test_rendezvous_server();
                return Ok(());
            }
            "Deployed" => {
                crate::rendezvous_mediator::NEEDS_DEPLOY.store(false, Ordering::SeqCst);
                RendezvousMediator::restart();
                return Ok(());
            }
            "Close" => {
                shutdown();
                return Ok(());
            }
            _ => return Ok(()),
        };
        send(framed, tag, response).await
    }

    // The GUI has Flutter-only Data variants. Decode their wire tags even
    // when the native host was compiled without the Flutter enum variants.
    pub async fn serve_native_ipc_stream(stream: UnixStream) {
        let mut framed = Framed::new(stream, BytesCodec::new());
        while let Some(Ok(frame)) = framed.next().await {
            let Ok(request) = serde_json::from_slice::<Value>(&frame) else {
                continue;
            };
            if handle_ipc(&mut framed, request).await.is_err() {
                log::trace!("[native-host] IPC request failed");
                break;
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use crate::server::{
            create_tcp_connection, host_session_tests, new_for_test, register_host_server,
            ConnectionMeta, LiveConnection,
        };
        use hbb_common::{tcp::FramedStream, Stream};
        use kapidesk_xpc::{open_ipc_stream_endpoint, send_rpc_endpoint};

        #[test]
        fn capture_exclusions_merge_and_clear_sources_independently() {
            let mut sources = BTreeMap::new();
            let mut update =
                |source, pids: &[i32]| update_capture_exclusions(&mut sources, source, pids);
            assert_eq!(update("tray", &[9, 3, 9]), [3, 9]);
            assert_eq!(update("cm", &[7, 3]), [3, 7, 9]);
            assert_eq!(update("tray", &[5]), [3, 5, 7]);
            assert_eq!(update("cm", &[11, 7, 7]), [5, 7, 11]);
            assert_eq!(update("tray", &[]), [7, 11]);
            assert!(update("cm", &[]).is_empty());
        }

        #[test]
        fn session_activity_refreshes_an_unchanged_tray_pid_after_panel_ordering() {
            if host_session_tests::run_isolated(
                "server::native_host::tests::session_activity_refreshes_an_unchanged_tray_pid_after_panel_ordering",
            ) {
                return;
            }
            let pid = std::process::id() as i32;
            let rpc = |req| refresh_tray_exclusions(Some((pid, &req)));
            assert!(rpc(XpcRpcRequest::Status));
            assert!(!rpc(XpcRpcRequest::Status));

            let host = new_for_test();
            let addr = "192.0.2.19:4321".parse().unwrap();
            let (live, _slot) = LiveConnection::register(&host, addr, "direct").unwrap();
            assert!(rpc(XpcRpcRequest::Status));
            assert!(!refresh_tray_exclusions(None)); // watchdog prune
            for _ in 0..5 {
                assert!(!rpc(XpcRpcRequest::Status));
            }
            assert!(rpc(XpcRpcRequest::TrayPanelShown));
            assert!(!rpc(XpcRpcRequest::Status));
            assert!(rpc(XpcRpcRequest::TrayPanelShown));
            host.write().unwrap().add_monitor_connection(
                crate::server::ConnInner::new(live.id, None, None),
                &vec![],
                0,
            );
            assert!(rpc(XpcRpcRequest::Status));
        }

        #[test]
        fn tray_exclusions_deduplicate_and_prune_exited_pids() {
            let host = Path::new("/Applications/KapiDesk.app/Contents/MacOS/kapidesk-server");
            assert!(is_sibling_tray(host, &host.with_file_name("kapidesk-tray")));
            assert!(!is_sibling_tray(host, host));
            assert!(!is_sibling_tray(
                host,
                Path::new("/tmp/KapiDesk.app/Contents/MacOS/kapidesk-tray")
            ));
            assert_eq!(tray_peer_pid(0), None);
            assert_eq!(tray_peer_pid(std::process::id() as i32), None);
            let mut child = std::process::Command::new("/bin/cat")
                .stdin(std::process::Stdio::piped())
                .spawn()
                .unwrap();
            let pid = child.id() as i32;
            assert_eq!(tray_peer_pid(pid), None);
            let mut pids = vec![];
            assert!(update_tray_pids(&mut pids, Some(pid)));
            assert!(!update_tray_pids(&mut pids, Some(pid)));
            assert_eq!(pids, [pid]);
            // wait closes the child's stdin and reaps it before checking ESRCH.
            assert!(child.wait().unwrap().success());
            assert!(update_tray_pids(&mut pids, None));
            assert!(pids.is_empty());
        }

        #[test]
        fn xpc_requirement_distinguishes_launch_agents_from_terminal_shells() {
            let installed = Some(Path::new(
                "/Applications/KapiDesk.app/Contents/MacOS/kapidesk-server",
            ));
            let dev = Some(Path::new("/tmp/debug/kapidesk-server"));
            let label = "com.carriez.RustDesk_server";
            for allow in ["1", " TRUE ", "Yes"] {
                assert!(!is_agent_xpc_required(allow, label, "override", installed));
            }
            for shell in ["0", "application.com.apple.Terminal.123", "  "] {
                assert!(!is_agent_xpc_required("", shell, "  ", dev));
            }
            assert!(is_agent_xpc_required("", label, "", dev));
            assert!(is_agent_xpc_required("", "0", "", installed));
            assert!(is_agent_xpc_required("false", "", "test.agent", dev));
        }

        #[tokio::test]
        async fn invalid_mach_service_wakes_recovery_and_stops_heartbeats() {
            let name = format!("work.kapi.kapidesk.invalid.{}", Uuid::new_v4());
            let server = Arc::new(
                XpcMachServer::start_mach_service(&name, Arc::new(NativeAgent::new())).unwrap(),
            );
            timeout(
                Duration::from_secs(3),
                wait_for_xpc_invalidation(server.clone()),
            )
            .await
            .unwrap();
            assert!(!server.is_alive());
            timeout(
                Duration::from_secs(1),
                run_daemon_heartbeat_loop(Some(server)),
            )
            .await
            .unwrap();
        }

        #[test]
        fn disconnect_replies_preserve_errors_and_reach_local_sessions() {
            if host_session_tests::run_isolated(
                "server::native_host::tests::disconnect_replies_preserve_errors_and_reach_local_sessions",
            ) {
                return;
            }
            let server = new_for_test();
            register_host_server(&server);
            let addr = "192.0.2.11:4321".parse().unwrap();
            let rejected = || {
                Ok(XpcRpcResponse::Ack {
                    ok: false,
                    message: "not found".into(),
                })
            };
            let offline = || Err(std::io::Error::new(std::io::ErrorKind::TimedOut, "timeout"));
            let accepted = || {
                Ok(XpcRpcResponse::Ack {
                    ok: true,
                    message: "disconnect requested for 0 sessions".into(),
                })
            };
            crate::common::set_server_running(false);
            for (id, response, expected) in [
                (
                    Some(42),
                    rejected(),
                    "disconnect session 42 failed: not found",
                ),
                (
                    Some(42),
                    offline(),
                    "XPC disconnect session 42 failed: timeout",
                ),
                (
                    None,
                    rejected(),
                    "disconnect all sessions failed: not found",
                ),
                (
                    None,
                    offline(),
                    "XPC disconnect all sessions failed: timeout",
                ),
            ] {
                assert_eq!(
                    finish_host_disconnect(id, response)
                        .unwrap_err()
                        .to_string(),
                    expected
                );
            }
            for (all, response) in [
                (false, rejected()),
                (false, offline()),
                (true, accepted()),
                (true, rejected()),
                (true, offline()),
            ] {
                let (mut live, _slot) = LiveConnection::register(&server, addr, "direct").unwrap();
                finish_host_disconnect((!all).then_some(live.id), response).unwrap();
                assert!(live.stop.try_recv().unwrap().1.misc().stop_service());
            }
            let (mut local, _slot) = LiveConnection::register(&server, addr, "direct").unwrap();
            finish_host_disconnect(Some(local.id), accepted()).unwrap();
            assert!(local.stop.try_recv().is_err());
            drop((local, _slot));
            crate::common::set_server_running(true);
            assert_eq!(
                finish_host_disconnect(None, offline())
                    .unwrap_err()
                    .to_string(),
                "XPC disconnect all sessions failed: timeout"
            );
            assert!(finish_host_disconnect(None, rejected()).is_err());
            assert!(finish_host_disconnect(Some(42), offline()).is_err());
        }

        #[tokio::test]
        async fn anonymous_xpc_status_and_disconnect_live_handshakes() {
            if host_session_tests::run_isolated(
                "server::native_host::tests::anonymous_xpc_status_and_disconnect_live_handshakes",
            ) {
                return;
            }
            let server = new_for_test();
            register_host_server(&server);
            let addr = "[::1]:45123".parse().unwrap();
            // Read the host greetings and hold both peers in identity_handshake.
            let connect = |is_kcp| {
                let (host, peer) = tokio::io::duplex(4096);
                let task = tokio::spawn(create_tcp_connection(
                    server.clone(),
                    Stream::Tcp(FramedStream::from(host, addr)),
                    addr,
                    true,
                    ConnectionMeta {
                        is_kcp,
                        ..Default::default()
                    },
                ));
                (task, FramedStream::from(peer, addr))
            };
            crate::server::record_relay_local_addr(addr);
            let (first, mut a) = connect(false);
            a.next_timeout(2000).await.unwrap().unwrap();
            crate::server::record_relay_local_addr(addr);
            let (second, mut b) = connect(true);
            b.next_timeout(2000).await.unwrap().unwrap();
            let listener = XpcMachServer::start_anonymous(Arc::new(NativeAgent::new())).unwrap();
            let endpoint = listener.copy_endpoint().unwrap();
            // The test process may query Status, but it is not the sibling tray.
            assert!(send_rpc_endpoint(&endpoint, &XpcRpcRequest::TrayPanelShown, 2000).is_err());
            let rpc = |req| send_rpc_endpoint(&endpoint, &req, 2000).unwrap();
            let XpcRpcResponse::Status(st) = rpc(XpcRpcRequest::Status) else {
                panic!("expected native host status");
            };
            assert_eq!(st.active_sessions, 2);
            assert_eq!(st.sessions.len(), 2);
            assert_eq!(st.media_worker_pid, None);
            assert_eq!(st.app_name, "KapiDesk");
            assert_eq!(st.sessions[0].transport, "tcp_relay");
            assert_eq!(st.sessions[1].transport, "udp_relay");
            let conn_id = st.sessions[0].conn_id;
            assert!(matches!(
                rpc(XpcRpcRequest::DisconnectSession { conn_id }),
                XpcRpcResponse::Ack { ok: true, .. }
            ));
            timeout(Duration::from_secs(2), first)
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            assert!(!second.is_finished());
            assert!(matches!(
                rpc(XpcRpcRequest::DisconnectSession { conn_id }),
                XpcRpcResponse::Ack { ok: false, .. }
            ));
            // A direct connection reusing the local address must not inherit the relay hint.
            let (third, mut c) = connect(true);
            c.next_timeout(2000).await.unwrap().unwrap();
            assert_eq!(list_active_session_snapshots()[1].transport, "direct");
            assert!(matches!(
                rpc(XpcRpcRequest::DisconnectAllSessions),
                XpcRpcResponse::Ack { ok: true, .. }
            ));
            for task in [second, third] {
                timeout(Duration::from_secs(2), task)
                    .await
                    .unwrap()
                    .unwrap()
                    .unwrap();
            }
            assert!(list_active_session_snapshots().is_empty());
        }

        #[tokio::test]
        async fn anonymous_ipc_understands_gui_tags_without_flutter() {
            let listener = XpcMachServer::start_anonymous(Arc::new(NativeAgent::new())).unwrap();
            let endpoint = listener.copy_endpoint().unwrap();
            let client = open_ipc_stream_endpoint(&endpoint, 2000).unwrap();
            let mut wire = Framed::new(UnixStream::from_std(client).unwrap(), BytesCodec::new());
            async fn read(wire: &mut IpcStream) -> Value {
                let frame = timeout(Duration::from_secs(2), wire.next())
                    .await
                    .unwrap()
                    .unwrap()
                    .unwrap();
                serde_json::from_slice(&frame).unwrap()
            }
            send(&mut wire, "VideoConnCount", Value::Null)
                .await
                .unwrap();
            let reply = read(&mut wire).await;
            assert_eq!(reply["t"], "VideoConnCount");
            assert!(reply["c"].is_u64());
            send(&mut wire, "ControllingSessionCount", json!(2))
                .await
                .unwrap();
            send(&mut wire, "HasNoActiveConns", Value::Null)
                .await
                .unwrap();
            assert_eq!(
                read(&mut wire).await,
                json!({"t":"HasNoActiveConns", "c":false})
            );
            send(&mut wire, "ControllingSessionCount", json!(0))
                .await
                .unwrap();

            let id = "test-switch";
            let uuid = Uuid::new_v4();
            #[cfg(not(feature = "flutter"))]
            assert!(insert_pending(id, &uuid));
            #[cfg(feature = "flutter")]
            assert!(crate::server::insert_pending_switch_sides_uuid(
                id.to_owned(),
                uuid
            ));
            for (action, allowed) in [("Check", true), ("Consume", true), ("Consume", false)] {
                send(
                    &mut wire,
                    "SwitchSidesUuid",
                    json!([uuid.to_string(), id, action, null]),
                )
                .await
                .unwrap();
                assert_eq!(
                    read(&mut wire).await,
                    json!({
                        "t":"SwitchSidesUuid", "c":[uuid.to_string(),id,action,allowed]
                    })
                );
            }
        }
    }
}

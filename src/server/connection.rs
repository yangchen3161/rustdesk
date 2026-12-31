#[cfg(target_os = "windows")]
use super::login_failure_check::try_acquire_os_credential_login_gate;
use super::login_failure_check::{
    evaluate_os_credential_policy, record_os_credential_failure, FailureScope,
};
use super::{input_service::*, *};
#[cfg(feature = "unix-file-copy-paste")]
use crate::clipboard::try_empty_clipboard_files;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use crate::clipboard::{update_clipboard, ClipboardSide};
#[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
use crate::clipboard_file::*;
#[cfg(target_os = "android")]
use crate::keyboard::client::map_key_to_control_key;
#[cfg(any(target_os = "windows", target_os = "linux"))]
use crate::platform::WallPaperRemover;
#[cfg(windows)]
use crate::portable_service::client as portable_client;
use crate::{
    client::{
        new_voice_call_request, new_voice_call_response, start_audio_thread, MediaData, MediaSender,
    },
    display_service, ipc, privacy_mode, video_service, VERSION,
};
#[cfg(any(target_os = "android", target_os = "ios"))]
use crate::{common::DEVICE_NAME, flutter::connection_manager::start_channel};
use cidr_utils::cidr::IpCidr;
#[cfg(target_os = "android")]
use hbb_common::protobuf::EnumOrUnknown;
use hbb_common::{
    config::{
        self, decode_permanent_password_h1_from_storage, decode_preset_password_h1_from_storage,
        local_permanent_password_storage_is_usable_for_auth,
        preset_permanent_password_storage_is_usable_for_auth, Config,
    },
    futures::{SinkExt, StreamExt},
    get_time, get_version_number,
    password_security::{self as password, ApproveMode},
    sha2::{Digest, Sha256},
    sleep, timeout,
    tokio::{
        net::TcpStream,
        sync::{mpsc, Notify},
        time::{self, Duration, Instant},
    },
    tokio_util::codec::{BytesCodec, Framed},
};
use base::{
    config::keys,
    fs::{self, can_enable_overwrite_detection, JobType},
    message_proto::{option_message::BoolOption, permission_info::Permission},
};
#[cfg(any(target_os = "android", target_os = "ios"))]
use scrap::android::{call_main_service_key_event, call_main_service_pointer_input};
use scrap::camera;
use serde_derive::Serialize;
use serde_json::{json, value::Value};
use std::{
    collections::{HashSet, VecDeque},
    net::{IpAddr, Ipv6Addr},
    num::NonZeroI64,
    path::PathBuf,
    str::FromStr,
    sync::{
        atomic::{AtomicBool, AtomicI64, AtomicU64, Ordering},
        mpsc as std_mpsc,
    },
};
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use system_shutdown;
#[cfg(target_os = "windows")]
use windows::Win32::Foundation::{CloseHandle, HANDLE};

#[cfg(windows)]
use crate::virtual_display_manager;
pub type Sender = mpsc::UnboundedSender<(Instant, Arc<Message>)>;

mod trusted_devices;

const FAILURE_IDX_ID_WHITELIST: usize = 2;
// How long a rejection counts, so also how long a blocked address stays blocked. Longer
// throttles enumeration harder; shorter limits collateral on whitelisted neighbours.
const ID_WHITELIST_FAILURE_DECAY_MINUTES: i32 = 10;

/// A connection not authorized within this long of starting is closed, however alive it
/// keeps itself: a wrong password, a pending 2FA, an accept prompt or an admin-terminal
/// credential prompt still unanswered. The controller reconnects on its own and the prompt
/// comes back. A connection that says nothing at all goes at the 30 s idle timeout already.
const LOGIN_GRACE: Duration = Duration::from_secs(180);
/// Connections between accept and authorization, across every transport: the resource bound.
/// At this many a further arrival is refused and the oldest is told to go, one at a time.
const MAX_UNAUTHORIZED_CONNS: usize = 64;
/// Of those, how many one address may hold at once: a quarter of the room. A fairness cap
/// against the cheapest flood, one host with one address, not a security boundary: any pool
/// of addresses passes it, and the bound above is what holds. Meaningful only while the
/// address is the controller's own, which punch and relay messages carry today.
const MAX_UNAUTHORIZED_CONNS_PER_ADDR: usize = 16;
/// The largest message a connection may send before it authorizes. Until then a peer sends only
/// a public key, a login request, a test delay and a close reason, none of which carries an
/// unbounded field - a server hands the login request's avatar out as a URL, and only a custom
/// client that inlines an image into the avatar option instead reaches this. Sized to the read
/// buffer tungstenite allocates per WebSocket connection regardless, so there the cap costs
/// nothing beyond a floor already paid; with MAX_UNAUTHORIZED_CONNS it holds them to 8 MiB in
/// all, against the 1 GiB a single one could make us hold before.
pub const MAX_UNAUTHORIZED_MESSAGE: usize = 128 * 1024;

/// A place among the unauthorized connections, taken before the identity handshake and given
/// back on drop: at authorization, or when the connection ends first. The count of live
/// guards is the bound; an evicted one is told to go and keeps its place until it has.
pub struct UnauthorizedID {
    id: i32,
    shared: Arc<UnauthorizedShared>,
}

struct UnauthorizedShared {
    evicted: AtomicBool,
    notify: hbb_common::tokio::sync::Notify,
}

/// Admit a connection from `ip` among the unauthorized ones. `None` when that address already
/// holds its share, or when the global limit is reached: then the oldest connection is told to
/// go, unless one is on its way out already, and this one is refused rather than let in on a
/// place that is still occupied. At most one connection is ever on its way out, so a burst of
/// refused arrivals clears no more room than a single one. The controller retries on its own.
pub fn admit_unauthorized(id: i32, ip: IpAddr) -> Option<UnauthorizedID> {
    let mut conns = UNAUTHORIZED_CONNS.lock().unwrap();
    if conns.iter().filter(|(_, held, _)| *held == ip).count() >= MAX_UNAUTHORIZED_CONNS_PER_ADDR {
        return None;
    }
    if conns.len() >= MAX_UNAUTHORIZED_CONNS {
        if let Some((_, _, oldest)) = conns.first() {
            if !oldest.evicted.swap(true, Ordering::AcqRel) {
                oldest.notify.notify_one();
            }
        }
        return None;
    }
    let shared = Arc::new(UnauthorizedShared {
        evicted: AtomicBool::new(false),
        notify: hbb_common::tokio::sync::Notify::new(),
    });
    conns.push((id, ip, shared.clone()));
    Some(UnauthorizedID { id, shared })
}

impl UnauthorizedID {
    /// Whether this connection was told to go to make room for a newer one.
    pub fn is_evicted(&self) -> bool {
        self.shared.evicted.load(Ordering::Acquire)
    }

    /// Resolves once this connection is told to go; at once if it already was.
    pub async fn evicted(&self) {
        if self.is_evicted() {
            return;
        }
        self.shared.notify.notified().await;
    }
}

impl Drop for UnauthorizedID {
    fn drop(&mut self) {
        UNAUTHORIZED_CONNS
            .lock()
            .unwrap()
            .retain(|(id, _, _)| *id != self.id);
    }
}

/// Resolves when the connection holding `unauthorized` is evicted; never once it has
/// authorized and given its place back.
async fn unauthorized_evicted(unauthorized: &Option<UnauthorizedID>) {
    match unauthorized {
        Some(u) => u.evicted().await,
        None => std::future::pending().await,
    }
}

/// Resolves at the login deadline of a connection started at `started`; never once it has
/// authorized.
async fn login_deadline(authorized: bool, started: Instant) {
    if authorized {
        return std::future::pending().await;
    }
    time::sleep_until(started + LOGIN_GRACE).await
}

lazy_static::lazy_static! {
    // Connections between accept and authorization, oldest first; see admit_unauthorized.
    static ref UNAUTHORIZED_CONNS: Mutex<Vec<(i32, IpAddr, Arc<UnauthorizedShared>)>> = Default::default();
    // [0] password, [1] 2FA, [2] ID whitelist.
    // Bucket 2 is separate so its rejections do not touch the password / 2FA budgets. It is
    // decayed in `check_id_whitelist` and cleared on auth, never on a bare id match.
    static ref LOGIN_FAILURES: [Arc::<Mutex<HashMap<String, (i32, i32, i32)>>>; 3] = Default::default();
    static ref SESSIONS: Arc::<Mutex<HashMap<SessionKey, Session>>> = Default::default();
    static ref ALIVE_CONNS: Arc::<Mutex<Vec<i32>>> = Default::default();
    static ref CONNECTING_CONNS: Mutex<HashMap<i32, ConnectingConn>> = Default::default();
    pub static ref AUTHED_CONNS: Arc::<Mutex<AuthedConnections>> = Default::default();
    pub static ref CONTROL_PERMISSIONS_ARRAY: Arc::<Mutex<Vec<(i32, ControlPermissions)>>> = Default::default();
    static ref WAKELOCK_SENDER: Arc::<Mutex<std::sync::mpsc::Sender<(usize, usize)>>> = Arc::new(Mutex::new(start_wakelock_thread()));
    static ref WAKELOCK_KEEP_AWAKE_OPTION: Arc::<Mutex<Option<bool>>> = Default::default();
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
const SWITCH_SIDES_UUID_TTL: Duration = Duration::from_secs(10);

#[cfg(not(any(target_os = "android", target_os = "ios")))]
lazy_static::lazy_static! {
    static ref SWITCH_SIDES_UUID: Arc::<Mutex<HashMap<String, (Instant, uuid::Uuid)>>> = Default::default();
    static ref PENDING_SWITCH_SIDES_UUID: Arc::<Mutex<HashMap<String, (Instant, uuid::Uuid, bool)>>> = Default::default();
}

#[cfg(target_os = "windows")]
const TERMINAL_OS_LOGIN_FAILED_MSG: &str = "Incorrect username or password.";

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    // Avoid data-dependent early exits.
    let mut x: u8 = 0;
    for i in 0..a.len() {
        x |= a[i] ^ b[i];
    }
    x == 0
}

fn peer_close_timeout(
    stream: &Stream,
    is_kcp: bool,
    manual_disconnect: bool,
    authorized: bool,
) -> Option<Duration> {
    // KCP uses a loopback TCP stream and can wait until the timeout when its endpoint stops.
    if is_kcp || stream.is_webrtc() {
        return Some(Duration::from_secs(1));
    }
    if manual_disconnect && matches!(stream, Stream::Tcp(_) | Stream::WebSocket(_)) {
        return Some(Duration::from_secs(if authorized { 10 } else { 1 }));
    }
    None
}

async fn wait_for_peer_close(stream: &mut Stream, timeout: Duration) {
    let _ = time::timeout(timeout, async {
        while let Some(Ok(_)) = stream.next().await {}
    })
    .await;
}

fn contains_os_error_code(lower: &str, code: &str) -> bool {
    let needle = format!("os error {code}");
    let mut start = 0;
    while let Some(pos) = lower[start..].find(&needle) {
        let end = start + pos + needle.len();
        let next_is_digit = lower
            .as_bytes()
            .get(end)
            .map_or(false, |b| b.is_ascii_digit());
        if !next_is_digit {
            return true;
        }
        start = end;
    }
    false
}

fn is_disk_pressure_cm_err(err: &str) -> bool {
    let lower = err.to_ascii_lowercase();
    lower.contains("no space left")
        || lower.contains("disk full")
        || lower.contains("not enough space")
        || lower.contains("read-only file system")
        || contains_os_error_code(&lower, "28")
        || contains_os_error_code(&lower, "30")
        || contains_os_error_code(&lower, "39")
        || contains_os_error_code(&lower, "112")
        || lower.contains("enospc")
        || lower.contains("error_disk_full")
}

fn should_ignore_cm_err(authorized: bool, err: &str, host_disk_critically_low: bool) -> bool {
    if err == "expected" {
        return true;
    }
    // Never bypass click-to-accept for unauthorized sessions.
    // Once a session is already authorized (e.g. unattended password or SSO ticket),
    // a connection-manager crash caused by a full disk must not kick the remote
    // administrator who is connecting to free disk space.
    authorized && (host_disk_critically_low || is_disk_pressure_cm_err(err))
}

async fn should_ignore_cm_err_async(authorized: bool, err: &str) -> bool {
    if err == "expected" {
        return true;
    }
    if !authorized {
        return false;
    }
    if is_disk_pressure_cm_err(err) {
        return true;
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let disk_low = tokio::time::timeout(
        Duration::from_secs(2),
        tokio::task::spawn_blocking(crate::kapi_disk_log::is_host_disk_critically_low),
    )
    .await
    .ok()
    .and_then(Result::ok)
    .unwrap_or(false);
    #[cfg(any(target_os = "android", target_os = "ios"))]
    let disk_low = false;
    should_ignore_cm_err(authorized, err, disk_low)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn should_use_terminal_os_login_scope(is_terminal: bool, os_login_username: &str) -> bool {
    cfg!(target_os = "windows") && is_terminal && !os_login_username.trim().is_empty()
}

#[cfg(any(target_os = "macos", test))]
fn should_spawn_macos_cm_ipc(
    authorized: bool,
    hide_cm: bool,
    interactive_approval_required: bool,
) -> bool {
    !authorized && !hide_cm && interactive_approval_required
}

#[cfg(any(target_os = "windows", target_os = "linux"))]
lazy_static::lazy_static! {
    static ref WALLPAPER_REMOVER: Arc<Mutex<Option<WallPaperRemover>>> = Default::default();
}
pub static CLICK_TIME: AtomicI64 = AtomicI64::new(0);
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub static MOUSE_MOVE_TIME: AtomicI64 = AtomicI64::new(0);

#[derive(Clone, Default)]
pub struct ConnInner {
    id: i32,
    tx: Option<Sender>,
    tx_video: Option<Sender>,
    video_queue: Option<VideoOutboundSender>,
}

const MAX_PENDING_VIDEO_FRAMES_PER_DISPLAY: usize = 4;

#[derive(Default)]
struct VideoQueueState {
    pending: VecDeque<(Instant, Arc<Message>, u64)>,
    awaiting_keyframe: HashSet<usize>,
    // Keep the legacy control Sender payload intact. PeerInfo stamps follow its FIFO.
    #[cfg(any(target_os = "macos", test))]
    peer_info_seqs: VecDeque<u64>,
}

#[derive(Default)]
struct OutboundVideoQueue {
    geometry_seq: AtomicU64,
    state: Mutex<VideoQueueState>,
    ready: Notify,
}

#[derive(Clone)]
struct VideoOutboundSender {
    queue: Arc<OutboundVideoQueue>,
    source: VideoSource,
}
struct VideoOutboundReceiver(Arc<OutboundVideoQueue>);

#[derive(Debug, PartialEq, Eq)]
enum VideoEnqueue {
    Queued,
    DroppedOverflow,
    DroppedWaitingKeyframe,
}

impl OutboundVideoQueue {
    fn channel() -> (VideoOutboundSender, VideoOutboundReceiver) {
        let queue = Arc::new(Self::default());
        (
            VideoOutboundSender {
                queue: queue.clone(),
                source: VideoSource::Monitor,
            },
            VideoOutboundReceiver(queue),
        )
    }
}

fn video_display(msg: &Message) -> Option<usize> {
    match msg.union.as_ref()? {
        message::Union::VideoFrame(frame) => Some(frame.display as usize),
        _ => None, // SwitchDisplay is a barrier, separate from the frame budget.
    }
}

fn is_video_keyframe(msg: &Message) -> bool {
    use video_frame::Union::*;
    match msg.video_frame().union.as_ref() {
        Some(Vp8s(frames) | Vp9s(frames) | Av1s(frames) | H264s(frames) | H265s(frames)) => {
            frames.frames.iter().any(|f| f.key)
        }
        _ => false,
    }
}

impl VideoOutboundSender {
    fn next_geometry_seq(&self) -> u64 {
        self.queue.geometry_seq.fetch_add(1, Ordering::Relaxed) + 1
    }

    #[cfg(target_os = "macos")]
    fn stamp_direct_geometry(&self, msg: &Message) -> u64 {
        match &msg.union {
            Some(message::Union::LoginResponse(res)) if res.has_peer_info() => {
                self.next_geometry_seq()
            }
            Some(message::Union::Misc(m)) if m.has_switch_display() => self.next_geometry_seq(),
            _ => 0,
        }
    }

    #[cfg(any(target_os = "macos", test))]
    fn send_peer_info(&self, tx: &Sender, msg: Arc<Message>) {
        // Serialize stamps and the non-blocking send across cloned subscribers.
        let mut state = self.queue.state.lock().unwrap();
        let seq = self.next_geometry_seq();
        if tx.send((Instant::now(), msg)).is_ok() {
            state.peer_info_seqs.push_back(seq);
        }
    }

    #[cfg(any(target_os = "macos", test))]
    fn take_peer_info_seq(&self) -> u64 {
        self.queue
            .state
            .lock()
            .unwrap()
            .peer_info_seqs
            .pop_front()
            .unwrap_or_default()
    }

    #[cfg(any(target_os = "macos", test))]
    fn flush_stale_frames(&self, changed: &[usize], peer_info_seq: u64) {
        let mut state = self.queue.state.lock().unwrap();
        state.awaiting_keyframe.extend(changed.iter().copied());
        state.pending.retain(|(_, msg, seq)| match video_display(msg) {
            Some(display) => !changed.contains(&display),
            None => *seq == 0 || *seq >= peer_info_seq,
        });
    }

    #[cfg(target_os = "macos")]
    fn drop_older_switch_display(&self, display: usize, seq: u64) {
        let mut state = self.queue.state.lock().unwrap();
        state.pending.retain(|(_, msg, queued_seq)| {
            *queued_seq >= seq
                || !matches!(
                    &msg.misc().union,
                    Some(misc::Union::SwitchDisplay(sd)) if sd.display as usize == display
                )
        });
    }

    fn push(&self, conn_id: i32, msg: Arc<Message>) -> VideoEnqueue {
        let now = Instant::now();
        let mut state = self.queue.state.lock().unwrap();
        if let Some(display) = video_display(&msg) {
            if is_video_keyframe(&msg) {
                // The newest IDR supersedes the entire queued chain, including earlier IDRs.
                // Only drops of the current submission may release a frame controller wait.
                state
                    .pending
                    .retain(|(_, old, _)| video_display(old) != Some(display));
                state.awaiting_keyframe.remove(&display);
            } else if state.awaiting_keyframe.contains(&display) {
                drop(state);
                video_service::notify_video_frame_fetched_for_source(
                    self.source,
                    display,
                    conn_id,
                    Some(Instant::now().into()),
                );
                return VideoEnqueue::DroppedWaitingKeyframe;
            } else if state
                .pending
                .iter()
                .filter(|(_, queued, _)| video_display(queued) == Some(display))
                .count()
                >= MAX_PENDING_VIDEO_FRAMES_PER_DISPLAY
            {
                state.awaiting_keyframe.insert(display);
                drop(state);
                video_service::request_keyframe(
                    self.source,
                    display,
                    conn_id,
                    Instant::now().into(),
                );
                return VideoEnqueue::DroppedOverflow;
            }
        }
        let seq = if matches!(&msg.misc().union, Some(misc::Union::SwitchDisplay(_))) {
            self.next_geometry_seq()
        } else {
            0
        };
        state.pending.push_back((now, msg, seq));
        drop(state);
        self.queue.ready.notify_one();
        VideoEnqueue::Queued
    }
}

impl VideoOutboundReceiver {
    async fn ready(&self) {
        while self.0.state.lock().unwrap().pending.is_empty() {
            self.0.ready.notified().await;
        }
    }

    fn try_recv(&mut self) -> Option<(Instant, Arc<Message>, u64)> {
        self.0.state.lock().unwrap().pending.pop_front()
    }
}

struct InputMouse {
    msg: MouseEvent,
    conn_id: i32,
    username: String,
    argb: u32,
    simulate: bool,
    show_cursor: bool,
}

enum MessageInput {
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    Mouse(InputMouse),
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    Key((KeyEvent, bool)),
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    Pointer((PointerDeviceEvent, i32)),
    BlockOn,
    BlockOff,
}

#[derive(Clone, Debug, Hash, Eq, PartialEq)]
pub struct SessionKey {
    peer_id: String,
    name: String,
    session_id: u64,
}

#[derive(Clone, Debug)]
struct Session {
    last_recv_time: Arc<Mutex<Instant>>,
    random_password: String,
    tfa: bool,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
type CmIpcSlot = Arc<Mutex<CmIpcState>>;

#[cfg(not(any(target_os = "android", target_os = "ios")))]
struct CmIpcState {
    rx_to_cm: Option<mpsc::UnboundedReceiver<ipc::Data>>,
    tx_from_cm: mpsc::UnboundedSender<ipc::Data>,
    latest_login: Option<ipc::Data>,
    login_update_pending: bool,
    retry_ui: VecDeque<ipc::Data>,
    active: bool,
    connected: bool,
    closed: bool,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl CmIpcState {
    fn new(
        rx_to_cm: mpsc::UnboundedReceiver<ipc::Data>,
        tx_from_cm: mpsc::UnboundedSender<ipc::Data>,
    ) -> Self {
        Self {
            rx_to_cm: Some(rx_to_cm),
            tx_from_cm,
            latest_login: None,
            login_update_pending: false,
            retry_ui: VecDeque::new(),
            active: false,
            connected: false,
            closed: false,
        }
    }

    fn queue_login(&mut self, tx: &mpsc::UnboundedSender<ipc::Data>, login: ipc::Data) {
        if self.closed {
            return;
        }
        if self.active {
            self.login_update_pending = tx.send(login.clone()).is_ok();
        }
        self.latest_login = Some(login);
    }

    // A live update queued during connect may already be in the initial snapshot.
    // Never replay an older registration over the latest authorization.
    fn login_to_send(&mut self, initial: bool) -> Option<ipc::Data> {
        if self.closed || (!initial && !self.login_update_pending) {
            return None;
        }
        self.login_update_pending = false;
        self.latest_login.clone()
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
struct StartCmIpcPara {
    slot: CmIpcSlot,
    rx_to_cm: Option<mpsc::UnboundedReceiver<ipc::Data>>,
    tx_from_cm: mpsc::UnboundedSender<ipc::Data>,
    buffered_ui: VecDeque<ipc::Data>,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl StartCmIpcPara {
    fn take(slot: &CmIpcSlot) -> Option<Self> {
        let mut state = slot.lock().unwrap();
        if state.active || state.closed {
            return None;
        }
        let rx_to_cm = state.rx_to_cm.take()?;
        state.active = true;
        Some(Self {
            slot: slot.clone(),
            rx_to_cm: Some(rx_to_cm),
            tx_from_cm: state.tx_from_cm.clone(),
            buffered_ui: std::mem::take(&mut state.retry_ui),
        })
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl Drop for StartCmIpcPara {
    fn drop(&mut self) {
        let mut state = self.slot.lock().unwrap();
        state.active = false;
        state.connected = false;
        if !state.closed {
            state.rx_to_cm = self.rx_to_cm.take();
            self.buffered_ui.append(&mut state.retry_ui);
            state.retry_ui = std::mem::take(&mut self.buffered_ui);
        }
    }
}

#[cfg(target_os = "macos")]
fn should_use_unattended_fs(worker_started: bool, state: &CmIpcState) -> bool {
    worker_started || !(state.active && state.connected && !state.closed)
}

#[cfg(target_os = "macos")]
mod unattended_fs {
    use super::*;
    use ipc::FS;

    type Replies = mpsc::UnboundedSender<ipc::Data>;
    type Queue = Arc<(Mutex<QueueState>, Notify)>;
    const MAX_QUEUED_FS_COMMANDS: usize = 8;

    #[derive(Default)]
    struct QueueState {
        pending: VecDeque<FS>,
        active_writes: HashSet<i32>,
        closed: bool,
    }

    impl QueueState {
        fn purge_write(&mut self, id: i32) {
            self.pending.retain(|cmd| write_job_id(cmd) != Some(id));
        }

        fn ensure_cancel_write(&mut self, id: i32) {
            // A purged replacement may share its ID with a still-active partial download.
            self.purge_write(id);
            if self.active_writes.contains(&id)
                && !self
                    .pending
                    .iter()
                    .any(|cmd| matches!(cmd, FS::CancelWrite { id: active } if *active == id))
            {
                self.pending.push_back(FS::CancelWrite { id });
            }
        }
    }

    pub(super) struct Worker {
        queue: Queue,
        replies: Replies,
    }

    impl Drop for Worker {
        fn drop(&mut self) {
            self.queue.0.lock().unwrap().closed = true;
            self.queue.1.notify_one();
        }
    }

    impl Worker {
        pub(super) fn start(replies: Replies) -> Self {
            let queue = Queue::default();
            tokio::spawn(run(queue.clone(), replies.clone()));
            Self { queue, replies }
        }

        pub(super) fn send_fs(&self, command: FS) {
            let mut state = self.queue.0.lock().unwrap();
            if state.closed {
                drop(state);
                let (id, file_num) = job_number(&command);
                send_reply(
                    &self.replies,
                    fs::new_error(id, "File transfer worker closed", file_num),
                );
                return;
            }
            if let FS::CancelWrite { id } = command {
                // Keep the cancellation ahead of retries, even when all data slots are full.
                state.ensure_cancel_write(id);
            } else if state
                .pending
                .iter()
                .filter(|cmd| !matches!(cmd, FS::CancelWrite { .. }))
                .count()
                >= MAX_QUEUED_FS_COMMANDS
            {
                if let Some(id) = write_job_id(&command) {
                    state.ensure_cancel_write(id);
                }
                drop(state);
                let (id, file_num) = job_number(&command);
                send_reply(
                    &self.replies,
                    fs::new_error(id, "File transfer queue is full", file_num),
                );
                self.queue.1.notify_one();
                return;
            } else {
                state.pending.push_back(command);
            }
            drop(state);
            self.queue.1.notify_one();
        }
    }

    fn write_job_id(command: &FS) -> Option<i32> {
        match command {
            FS::NewWrite { id, .. }
            | FS::WriteBlock { id, .. }
            | FS::WriteDone { id, .. }
            | FS::WriteError { id, .. }
            | FS::CheckDigest { id, .. } => Some(*id),
            FS::SendConfirm(bytes) => FileTransferSendConfirmRequest::parse_from_bytes(bytes)
                .ok()
                .map(|request| request.id),
            _ => None,
        }
    }

    fn job_number(command: &FS) -> (i32, i32) {
        match command {
            FS::NewWrite { id, file_num, .. }
            | FS::WriteBlock { id, file_num, .. }
            | FS::WriteDone { id, file_num }
            | FS::WriteError { id, file_num, .. }
            | FS::CheckDigest { id, file_num, .. }
            | FS::RemoveFile { id, file_num, .. }
            | FS::ReadFile { id, file_num, .. }
            | FS::SendConfirmForRead { id, file_num, .. }
            | FS::WriteOffset { id, file_num, .. } => (*id, *file_num),
            FS::CreateDir { id, .. }
            | FS::RemoveDir { id, .. }
            | FS::Rename { id, .. }
            | FS::CancelRead { id, .. }
            | FS::ReadAllFiles { id, .. }
            | FS::CancelWrite { id } => (*id, 0),
            FS::SendConfirm(bytes) => FileTransferSendConfirmRequest::parse_from_bytes(bytes)
                .map(|req| (req.id, req.file_num))
                .unwrap_or((0, -1)),
            FS::ReadDir { .. } | FS::ReadEmptyDirs { .. } => (0, -1),
        }
    }

    fn send_reply(replies: &Replies, reply: Message) -> bool {
        match reply.write_to_bytes() {
            Ok(bytes) => replies.send(ipc::Data::RawMessage(bytes)).is_ok(),
            Err(err) => {
                log::trace!("Cannot serialize file transfer response: {err}");
                false
            }
        }
    }

    async fn next_command(queue: &Queue) -> Option<FS> {
        loop {
            let notified = queue.1.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            {
                let mut state = queue.0.lock().unwrap();
                if state.closed {
                    return None;
                }
                if let Some(command) = state.pending.pop_front() {
                    // Claim or retire the ID at dequeue. The sole worker removes a terminal
                    // job synchronously before its first await, and cannot start a retry yet.
                    match &command {
                        FS::NewWrite { id, .. } => {
                            state.active_writes.insert(*id);
                        }
                        FS::WriteDone { id, .. }
                        | FS::WriteError { id, .. }
                        | FS::CancelWrite { id } => {
                            state.active_writes.remove(id);
                        }
                        _ => {}
                    }
                    return Some(command);
                }
            }
            notified.await;
        }
    }

    async fn cancel_write(id: i32, writes: &mut Vec<fs::TransferJob>) -> ResultType<()> {
        if let Some(job) = fs::remove_job(id, writes) {
            tokio::task::spawn_blocking(move || job.remove_download_file()).await?;
        }
        Ok(())
    }

    async fn run(queue: Queue, replies: Replies) {
        let mut writes = Vec::new();
        loop {
            let command = tokio::select! {
                biased;
                _ = replies.closed() => break,
                command = next_command(&queue) => match command {
                    Some(command) => command,
                    None => break,
                },
            };
            let (id, file_num) = job_number(&command);
            let starting_write = matches!(command, FS::NewWrite { .. });
            let reply = match execute(command, &mut writes).await {
                Ok(msg) => msg,
                Err(err) => {
                    if starting_write {
                        let mut state = queue.0.lock().unwrap();
                        state.active_writes.remove(&id);
                        // A cancellation queued during failed setup no longer has a job.
                        state.pending.retain(
                            |cmd| !matches!(cmd, FS::CancelWrite { id: pending } if *pending == id),
                        );
                    }
                    Some(fs::new_error(id, err, file_num))
                }
            };
            if let Some(reply) = reply {
                if !send_reply(&replies, reply) {
                    break;
                }
            }
        }
        // Only explicit cancellations discard partial downloads. Other jobs remain resumable.
        let pending = {
            let mut state = queue.0.lock().unwrap();
            state.closed = true;
            state.active_writes.clear();
            std::mem::take(&mut state.pending)
        };
        for command in pending {
            if let FS::CancelWrite { id } = command {
                if let Err(err) = cancel_write(id, &mut writes).await {
                    log::trace!("File transfer cancellation failed: {err}");
                }
            }
        }
    }

    async fn blocking<T: Send + 'static>(
        work: impl FnOnce() -> ResultType<T> + Send + 'static,
    ) -> ResultType<T> {
        tokio::task::spawn_blocking(work).await?
    }

    async fn execute(
        command: FS,
        writes: &mut Vec<fs::TransferJob>,
    ) -> ResultType<Option<Message>> {
        let mut response = FileResponse::new();
        match command {
            FS::ReadDir {
                dir,
                include_hidden,
            } => {
                response.set_dir(
                    blocking(move || {
                        let path = if dir.is_empty() {
                            Config::get_home()
                        } else {
                            fs::get_path(&dir)
                        };
                        fs::read_dir(&path, include_hidden)
                    })
                    .await?,
                );
            }
            FS::ReadEmptyDirs {
                dir,
                include_hidden,
            } => {
                response.set_empty_dirs(
                    blocking(move || {
                        Ok(ReadEmptyDirsResponse {
                            empty_dirs: fs::get_empty_dirs_recursive(&dir, include_hidden)?,
                            path: dir,
                            ..Default::default()
                        })
                    })
                    .await?,
                );
            }
            FS::RemoveDir {
                path,
                id,
                recursive,
            } => {
                blocking(move || {
                    let path = fs::get_path(&path);
                    if recursive {
                        fs::remove_all_empty_dir(&path)
                    } else {
                        Ok(std::fs::remove_dir(path)?)
                    }
                })
                .await?;
                return Ok(Some(fs::new_done(id, 0)));
            }
            FS::CreateDir { path, id } => {
                blocking(move || fs::create_dir(&path)).await?;
                return Ok(Some(fs::new_done(id, 0)));
            }
            FS::RemoveFile { path, id, file_num } => {
                blocking(move || fs::remove_file(&path)).await?;
                return Ok(Some(fs::new_done(id, file_num)));
            }
            FS::Rename { path, new_name, id } => {
                blocking(move || fs::rename_file(&path, &new_name)).await?;
                return Ok(Some(fs::new_done(id, 0)));
            }
            FS::NewWrite {
                id,
                path,
                file_num,
                files,
                overwrite_detection,
                total_size,
                conn_id,
            } => {
                cancel_write(id, writes).await?;
                let job = blocking(move || {
                    let mut job = fs::TransferJob::new_write(
                        id,
                        JobType::Generic,
                        String::new(),
                        fs::DataSource::FilePath(path.into()),
                        file_num,
                        false,
                        false,
                        overwrite_detection,
                    );
                    job.set_files(
                        files
                            .into_iter()
                            .map(|(name, modified_time)| FileEntry {
                                name,
                                modified_time,
                                ..Default::default()
                            })
                            .collect(),
                    )?;
                    job.total_size = total_size;
                    job.conn_id = conn_id;
                    Ok(job)
                })
                .await?;
                writes.push(job);
                return Ok(None);
            }
            FS::WriteBlock {
                id,
                file_num,
                data,
                compressed,
            } => {
                let job = fs::get_job(id, writes).context("Missing write job")?;
                job.write(FileTransferBlock {
                    id,
                    file_num,
                    data,
                    compressed,
                    ..Default::default()
                })
                .await?;
                return Ok(None);
            }
            FS::WriteDone { id, file_num } => {
                let job = fs::remove_job(id, writes).context("Missing write job")?;
                tokio::task::spawn_blocking(move || job.modify_time()).await?;
                return Ok(Some(fs::new_done(id, file_num)));
            }
            FS::WriteError { id, file_num, err } => {
                return Ok(fs::remove_job(id, writes).map(|_| fs::new_error(id, err, file_num)));
            }
            FS::CancelWrite { id } => {
                cancel_write(id, writes).await?;
                return Ok(None);
            }
            FS::CheckDigest {
                id,
                file_num,
                file_size,
                last_modified,
                is_upload,
                is_resume,
            } => {
                let job = fs::get_job(id, writes).context("Missing write job")?;
                let file = job
                    .files()
                    .get(file_num as usize)
                    .context("Invalid file number")?;
                let fs::DataSource::FilePath(base) = &job.data_source else {
                    bail!("Missing write path");
                };
                let path = fs::get_string(&fs::TransferJob::join(base, &file.name));
                let digest = FileTransferDigest {
                    id,
                    file_num,
                    file_size,
                    last_modified,
                    ..Default::default()
                };
                let check =
                    blocking(move || fs::is_write_need_confirmation(is_resume, &path, &digest))
                        .await?;
                job.set_digest(file_size, last_modified);
                if let fs::DigestCheckResult::NeedConfirm(mut digest) = check {
                    digest.is_upload = is_upload;
                    response.set_digest(digest);
                } else {
                    let mut req = FileTransferSendConfirmRequest {
                        id,
                        file_num,
                        ..Default::default()
                    };
                    if matches!(check, fs::DigestCheckResult::IsSame) {
                        req.set_skip(true);
                    } else {
                        req.set_offset_blk(0);
                    }
                    return Ok(Some(fs::new_send_confirm(req)));
                }
            }
            FS::SendConfirm(bytes) => {
                let req = FileTransferSendConfirmRequest::parse_from_bytes(&bytes)?;
                if let Some(job) = fs::get_job(req.id, writes) {
                    job.confirm(&req).await;
                }
                return Ok(None);
            }
            _ => return Ok(None),
        }
        let mut msg = Message::new();
        msg.set_file_response(response);
        Ok(Some(msg))
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn full_worker_queue_replies_immediately_and_remembers_cancellation() {
            let (replies, mut rx) = mpsc::unbounded_channel();
            let worker = Worker {
                queue: Queue::default(),
                replies,
            };
            worker.queue.0.lock().unwrap().active_writes.extend([7, 17]);
            for id in 0..8 {
                worker.send_fs(FS::WriteDone { id, file_num: 1 });
            }
            worker.send_fs(FS::WriteBlock {
                id: 17,
                file_num: 4,
                data: Bytes::from_static(b"blocked"),
                compressed: false,
            });
            let ipc::Data::RawMessage(bytes) = rx.try_recv().unwrap() else {
                panic!("missing overflow error");
            };
            let reply = Message::parse_from_bytes(&bytes).unwrap();
            let error = reply.file_response().error();
            assert_eq!((error.id, error.file_num), (17, 4));
            assert_eq!(error.error, "File transfer queue is full");
            worker.send_fs(FS::CancelWrite { id: 7 });
            let state = worker.queue.0.lock().unwrap();
            assert!(matches!(
                state.pending.back(),
                Some(FS::CancelWrite { id: 7 })
            ));
            assert!(state
                .pending
                .iter()
                .any(|cmd| matches!(cmd, FS::CancelWrite { id: 17 })));
            assert!(rx.try_recv().is_err());
        }

        #[tokio::test]
        async fn overflow_queues_only_one_cancel_per_active_write() {
            let (replies, _rx) = mpsc::unbounded_channel();
            let worker = Worker {
                queue: Queue::default(),
                replies,
            };
            worker.send_fs(FS::NewWrite {
                id: 7,
                path: String::new(),
                file_num: 0,
                files: vec![],
                total_size: 1,
                conn_id: 42,
                overwrite_detection: false,
            });
            // The worker has taken the job but has not finished installing it yet.
            assert!(matches!(
                next_command(&worker.queue).await,
                Some(FS::NewWrite { id: 7, .. })
            ));
            for id in 0..MAX_QUEUED_FS_COMMANDS as i32 {
                worker.send_fs(FS::CancelRead { id, conn_id: 42 });
            }
            for id in [7, 99] {
                for _ in 0..50 {
                    worker.send_fs(FS::WriteBlock {
                        id,
                        file_num: 0,
                        data: Bytes::from_static(b"x"),
                        compressed: false,
                    });
                }
                worker.send_fs(FS::CancelWrite { id });
            }
            let state = worker.queue.0.lock().unwrap();
            let cancellations: Vec<_> = state
                .pending
                .iter()
                .filter_map(|cmd| match cmd {
                    FS::CancelWrite { id } => Some(*id),
                    _ => None,
                })
                .collect();
            assert_eq!(cancellations, [7]);
            assert_eq!(state.pending.len(), MAX_QUEUED_FS_COMMANDS + 1);
        }

        #[tokio::test]
        async fn disconnect_still_cleans_a_cancel_queued_behind_a_write() {
            let dir =
                std::env::temp_dir().join(format!("kapidesk-cancel-{}", uuid::Uuid::new_v4()));
            let (replies, mut rx) = mpsc::unbounded_channel();
            let worker = Worker {
                queue: Queue::default(),
                replies,
            };
            let task = tokio::spawn(run(worker.queue.clone(), worker.replies.clone()));
            let block = || FS::WriteBlock {
                id: 23,
                file_num: 0,
                data: Bytes::from_static(b"block"),
                compressed: false,
            };
            worker.send_fs(FS::NewWrite {
                id: 23,
                path: fs::get_string(&dir),
                file_num: 0,
                files: vec![("file".into(), 1)],
                total_size: 10,
                conn_id: 42,
                overwrite_detection: false,
            });
            worker.send_fs(block());
            worker.send_fs(FS::ReadDir {
                dir: fs::get_string(&dir),
                include_hidden: true,
            });
            time::timeout(Duration::from_secs(3), rx.recv())
                .await
                .unwrap()
                .unwrap();
            assert!(dir.join("file.download").is_file() && dir.join("file.digest").is_file());
            // The current-thread worker cannot consume the queued cancellation before this drop.
            worker.send_fs(block());
            worker.send_fs(FS::CancelWrite { id: 23 });
            drop(rx);
            time::timeout(Duration::from_secs(3), task)
                .await
                .unwrap()
                .unwrap();
            assert!(!dir.join("file.download").exists() && !dir.join("file.digest").exists());
            assert!(!dir.join("file").exists());
            std::fs::remove_dir(dir).unwrap();
        }
    }
}

#[cfg(any(target_os = "macos", test))]
fn requires_macos_interactive_ui(msg: &Message) -> bool {
    match &msg.union {
        Some(message::Union::Misc(m)) => matches!(&m.union, Some(misc::Union::ChatMessage(_))),
        Some(message::Union::VoiceCallRequest(req)) => req.is_connect,
        _ => false,
    }
}

#[cfg(target_os = "macos")]
fn still_owns_initial_epoch(conn_id: i32, epoch: u64) -> bool {
    epoch != 0
        && privacy_mode::is_in_privacy_mode()
        && privacy_mode::get_privacy_mode_conn_id() == Some(conn_id)
        && crate::kapi_privacy_guard::current_privacy_mode_epoch() == epoch
}

#[cfg(any(target_os = "macos", test))]
fn mark_disconnected(disconnected: &AtomicBool) {
    disconnected.store(true, Ordering::Release);
}

// Privacy ownership may move to another connection while the native unlock is in flight.
#[cfg(target_os = "macos")]
static AUTO_UNLOCK_LIFECYCLE_LOCK: Mutex<()> = Mutex::new(());

// The same shield may be visited again by a successor's or the original session's cleanup.
#[cfg(target_os = "macos")]
static UNCONFIRMED_RELOCK_EPOCH: AtomicU64 = AtomicU64::new(0);

// Always take this before the native auto-unlock execution lock. The native helper
// releases that lock between submitting the password and deciding whether to relock.
#[cfg(any(target_os = "macos", test))]
fn lock_auto_unlock_lifecycle(lock: &Mutex<()>) -> std::sync::MutexGuard<'_, ()> {
    lock.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(any(target_os = "macos", test))]
fn auto_unlock_connection_live(
    conn_id: i32,
    tx: &Sender,
    tasks: &tokio::sync::Semaphore,
    disconnected: &AtomicBool,
) -> bool {
    !disconnected.load(Ordering::Acquire)
        && !tasks.is_closed()
        && !tx.is_closed()
        && raii::AuthedConnID::is_conn_live_remote(conn_id)
}

#[cfg(any(target_os = "macos", test))]
fn submitted_unlock_requires_relock(
    conn_id: i32,
    transferred: bool,
    disconnected: &AtomicBool,
) -> bool {
    // Close can be waiting on the native execution lock while the authenticated entry is still live.
    !transferred
        && (disconnected.load(Ordering::Acquire)
            || !raii::AuthedConnID::is_conn_live_remote(conn_id))
}

#[cfg(any(target_os = "macos", test))]
fn finalize_relock_shield(locked_confirmed: bool, release: impl FnOnce()) -> bool {
    if locked_confirmed {
        release();
    }
    !locked_confirmed
}

fn other_live_privacy_owner(conn_id: i32) -> bool {
    privacy_mode::get_privacy_mode_conn_id().is_some_and(|id| {
        id != privacy_mode::INVALID_PRIVACY_MODE_CONN_ID
            && id != conn_id
            && (!cfg!(target_os = "macos") || raii::AuthedConnID::is_conn_live_remote(id))
    })
}

#[cfg(target_os = "macos")]
struct PendingAutoUnlock {
    conn_id: i32,
    disconnected: Arc<AtomicBool>,
    initial_epoch: u64,
    already_auto_unlocked: bool,
    session_key: SessionKey,
    actor_id: Option<String>,
    actor_scope: Option<String>,
}

#[cfg(target_os = "macos")]
impl Drop for PendingAutoUnlock {
    fn drop(&mut self) {
        use crate::kapi_privacy_guard as guard;
        // Balance even a task cancelled before the blocking pool starts it.
        if self.initial_epoch != 0 {
            guard::abort_epoch_auto_unlock(self.initial_epoch);
            if !self.already_auto_unlocked
                && !guard::epoch_has_submitted_auto_unlock(self.initial_epoch)
            {
                guard::clear_session_auto_unlocked(self.conn_id);
            }
        }
    }
}

#[cfg(target_os = "macos")]
impl PendingAutoUnlock {
    fn run(mut self, live: impl Fn() -> bool) -> Option<&'static str> {
        use crate::kapi_privacy_guard::{self as guard, AutoUnlockOutcome::*};
        let id = self.conn_id;
        let epoch = self.initial_epoch;
        let _lifecycle_guard = lock_auto_unlock_lifecycle(&AUTO_UNLOCK_LIFECYCLE_LOCK);
        if !live() || !still_owns_initial_epoch(id, epoch) {
            return None;
        }
        let has_password = guard::has_auto_unlock_password();
        if !live()
            || !guard::should_attempt_auto_unlock(
                guard::is_privacy_guard_enabled(),
                guard::is_auto_unlock_enabled(),
                self.actor_scope.as_deref(),
                still_owns_initial_epoch(id, epoch),
                guard::is_screen_locked_fast(),
                crate::platform::is_prelogin(),
                has_password,
            )
        {
            return None;
        }
        let delay =
            guard::compute_auto_unlock_pre_key_delay_ms(guard::recent_lock_on_close_elapsed());
        // The Keychain operation takes this same non-reentrant lock internally.
        if !guard::run_serialized_with_auto_unlock(|| live() && still_owns_initial_epoch(id, epoch))
        {
            return None;
        }
        let outcome =
            std::panic::catch_unwind(|| guard::perform_auto_unlock_from_keychain(epoch, delay))
                .unwrap_or(AbortedAfterSubmit);
        match outcome {
            SkippedNotLocked | AbortedBeforeSubmit => return None,
            CooldownActive => return Some(guard::KAPI_AUTO_UNLOCK_COOLDOWN_DETAILS),
            Unlocked | AbortedAfterSubmit | FailedWrongOrBlocked => {
                // Even a timeout can authenticate later. Never clear the pre-submit latch or
                // reinsert an old ID after a concurrent close has already consumed it.
                guard::commit_epoch_auto_unlock(epoch);
                self.initial_epoch = 0;
                let actor = self.actor_id.as_deref();
                let scope = self.actor_scope.as_deref();
                let transferred = privacy_mode::get_privacy_mode_conn_id() != Some(id)
                    && (raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                        id,
                        &self.session_key,
                        true,
                    )
                    .is_some()
                        || raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                            id, actor, scope, None, true,
                        )
                        .is_some());
                if submitted_unlock_requires_relock(id, transferred, &self.disconnected)
                    && Connection::macos_close_privacy_serialized(
                        id,
                        &self.session_key,
                        actor,
                        scope,
                        true,
                        true,
                        true,
                    )
                {
                    tokio::spawn(lock_screen());
                }
            }
        }
        (outcome == FailedWrongOrBlocked).then_some(guard::KAPI_AUTO_UNLOCK_FAILED_DETAILS)
    }
}

#[derive(Debug, Copy, Clone, Eq, PartialEq)]
pub enum AuthConnType {
    Remote,
    FileTransfer,
    PortForward,
    ViewCamera,
    Terminal,
}

impl AuthConnType {
    fn as_str(self) -> &'static str {
        match self {
            AuthConnType::Remote => "remote",
            AuthConnType::FileTransfer => "file_transfer",
            AuthConnType::PortForward => "port_forward",
            AuthConnType::ViewCamera => "view_camera",
            AuthConnType::Terminal => "terminal",
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
enum ConnAuditPrimaryAuth {
    None = 0,
    Click = 1,
    TemporaryPassword = 2,
    PermanentPassword = 3,
    SwitchSides = 4,
}

impl ConnAuditPrimaryAuth {
    fn as_i64(self) -> i64 {
        self as i64
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i64)]
enum ConnAuditTwoFactor {
    None = 0,
    Totp = 1,
    TrustedDevice = 2,
}

impl ConnAuditTwoFactor {
    fn as_i64(self) -> i64 {
        self as i64
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
#[derive(Clone, Debug)]
enum TerminalUserToken {
    SelfUser,
    #[cfg(target_os = "windows")]
    CurrentLogonUser(crate::terminal_service::UserToken),
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl TerminalUserToken {
    fn to_terminal_service_token(&self) -> Option<crate::terminal_service::UserToken> {
        match self {
            TerminalUserToken::SelfUser => None,
            #[cfg(target_os = "windows")]
            TerminalUserToken::CurrentLogonUser(token) => Some(*token),
        }
    }
}
pub struct Connection<'a> {
    inner: ConnInner,
    display_idx: usize,
    stream: &'a mut Stream,
    delegated_webrtc: bool,
    delegated_webrtc_secured: bool,
    server: super::ServerPtrWeak,
    hash: Hash,
    read_jobs: Vec<fs::TransferJob>,
    timer: crate::RustDeskInterval,
    file_timer: crate::RustDeskInterval,
    file_transfer: Option<(String, bool)>,
    view_camera: bool,
    terminal: bool,
    port_forward_socket: Option<Framed<TcpStream, BytesCodec>>,
    port_forward_mux: Option<super::port_forward_mux::PortForwardMux>,
    port_forward_address: String,
    tx_to_cm: mpsc::UnboundedSender<ipc::Data>,
    authorized: bool,
    // The place among the unauthorized connections; given back at authorization.
    unauthorized_id: Option<UnauthorizedID>,
    require_2fa: Option<totp_rs::TOTP>,
    awaiting_2fa: bool,
    trusted_device: Option<crate::trusted_devices::host::Attempt>,
    keyboard: bool,
    clipboard: bool,
    audio: bool,
    file: bool,
    restart: bool,
    recording: bool,
    block_input: bool,
    privacy_mode: bool,
    control_permissions: Option<ControlPermissions>,
    last_test_delay: Option<Instant>,
    network_delay: u32,
    lock_after_session_end: bool,
    kapi_ticket_scope: Option<String>,
    kapi_actor_user_id: Option<String>,
    kapi_actor_username: String,
    kapi_actor_name: String,
    kapi_force_takeover: bool,
    kapi_join_mode: crate::kapi_takeover::JoinMode,
    kapi_host_authorized: bool,
    kapi_takeover_occurred: bool,
    kapi_superseded_by_takeover: bool,
    cm_login_sent_authorized: bool,
    kapi_active_session_tx: Option<mpsc::UnboundedSender<ActiveSessionCmd>>,
    kapi_privacy_guard_active: bool,
    #[cfg(target_os = "macos")]
    pending_auto_unlock: Option<PendingAutoUnlock>,
    #[cfg(target_os = "macos")]
    auto_unlock_tasks: Arc<tokio::sync::Semaphore>,
    #[cfg(any(target_os = "macos", test))]
    disconnected: Arc<AtomicBool>,
    show_remote_cursor: bool,
    // by peer
    ip: String,
    // by peer
    disable_keyboard: bool,
    // by peer
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    show_my_cursor: bool,
    // by peer
    disable_clipboard: bool,
    // by peer
    disable_audio: bool,
    // by peer
    #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
    enable_file_transfer: bool,
    // by peer
    audio_sender: Option<MediaSender>,
    // audio by the remote peer/client
    tx_input: std_mpsc::Sender<MessageInput>,
    // handle input messages
    video_ack_required: bool,
    server_audit_conn: String,
    server_audit_file: String,
    controlled_context: Option<ControlledContext>,
    lr: LoginRequest,
    // Authentication retries may update credentials, but not the requested session scope.
    // A digest, so no peer-controlled strings are retained.
    login_scope: Option<[u8; 32]>,
    peer_argb: u32,
    session_last_recv_time: Option<Arc<Mutex<Instant>>>,
    chat_unanswered: bool,
    file_transferred: bool,
    #[cfg(windows)]
    portable: PortableState,
    from_switch: bool,
    voice_call_request_timestamp: Option<NonZeroI64>,
    voice_calling: bool,
    options_in_login: Option<OptionMessage>,
    #[cfg(not(any(target_os = "ios")))]
    pressed_modifiers: HashSet<rdev::Key>,
    closed: bool,
    sent_final_message: bool,
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    start_cm_ipc_para: CmIpcSlot,
    #[cfg(target_os = "macos")]
    cm_ui_requested: bool,
    #[cfg(target_os = "macos")]
    unattended_fs: Option<unattended_fs::Worker>,
    auto_disconnect_timer: Option<(Instant, u64)>,
    authed_conn_id: Option<self::raii::AuthedConnID>,
    file_remove_log_control: FileRemoveLogControl,
    last_supported_encoding: Option<SupportedEncoding>,
    services_subed: bool,
    delayed_read_dir: Option<(String, bool)>,
    #[cfg(target_os = "macos")]
    retina: Retina,
    follow_remote_cursor: bool,
    follow_remote_window: bool,
    multi_ui_session: bool,
    tx_from_authed: mpsc::UnboundedSender<ipc::Data>,
    printer_data: Vec<(Instant, String, Vec<u8>)>,
    // For post requests that need to be sent sequentially.
    // eg. post_conn_audit
    tx_post_seq: mpsc::UnboundedSender<(String, Value)>,
    conn_audit_primary_auth: ConnAuditPrimaryAuth,
    conn_audit_two_factor: ConnAuditTwoFactor,
    // Tracks read job IDs delegated to CM process.
    // When a read job is delegated to CM (via FS::ReadFile), the job id is added here.
    // Used to filter stale responses (FileBlockFromCM, FileReadDone, etc.) for
    // cancelled or unknown jobs.
    cm_read_job_ids: HashSet<i32>,
    terminal_service_id: String,
    terminal_persistent: bool,
    // Used to avoid too many repeated scope violation warnings.
    scope_violation_messages: HashSet<&'static str>,
    // The user token must be set when terminal is enabled.
    // 0 indicates SYSTEM user
    // other values indicate current user
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    terminal_user_token: Option<TerminalUserToken>,
    terminal_generic_service: Option<Box<GenericService>>,
}

enum ActiveSessionCmd {
    Open(crate::kapi_takeover::ActiveSessionTelemetry),
    Heartbeat(crate::kapi_takeover::ActiveSessionTelemetry),
    PollCommands,
    Close(crate::kapi_takeover::ActiveSessionTelemetry),
}

impl ConnInner {
    pub fn new(id: i32, tx: Option<Sender>, tx_video: Option<Sender>) -> Self {
        Self {
            id,
            tx,
            tx_video,
            video_queue: None,
        }
    }

    fn with_video_queue(id: i32, tx: Option<Sender>, video_queue: VideoOutboundSender) -> Self {
        Self {
            video_queue: Some(video_queue),
            ..Self::new(id, tx, None)
        }
    }
}

impl Subscriber for ConnInner {
    #[inline]
    fn id(&self) -> i32 {
        self.id
    }

    #[inline]
    fn send(&mut self, msg: Arc<Message>) {
        // Send SwitchDisplay on the same channel as VideoFrame to avoid send order problems.
        let tx_by_video = match &msg.union {
            Some(message::Union::VideoFrame(_)) => true,
            Some(message::Union::Misc(misc)) => match &misc.union {
                Some(misc::Union::SwitchDisplay(_)) => true,
                _ => false,
            },
            _ => false,
        };
        #[cfg(any(target_os = "macos", test))]
        if matches!(&msg.union, Some(message::Union::PeerInfo(_))) {
            if let (Some(queue), Some(tx)) = (&self.video_queue, &self.tx) {
                queue.send_peer_info(tx, msg);
                return;
            }
        }
        let tx = if tx_by_video {
            if let Some(queue) = &self.video_queue {
                queue.push(self.id, msg);
                return;
            }
            self.tx_video.as_mut()
        } else {
            self.tx.as_mut()
        };
        tx.map(|tx| {
            allow_err!(tx.send((Instant::now(), msg)));
        });
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn desktop_access_preset(mode: &str) -> Option<bool> {
    match mode {
        "full" => Some(true),
        "view" => Some(false),
        _ => None,
    }
}

const TEST_DELAY_TIMEOUT: Duration = Duration::from_secs(1);
const SEC30: Duration = Duration::from_secs(30);
const H1: Duration = Duration::from_secs(3600);
const MILLI1: Duration = Duration::from_millis(1);
const SEND_TIMEOUT_VIDEO: u64 = 12_000;
const SEND_TIMEOUT_OTHER: u64 = SEND_TIMEOUT_VIDEO * 10;
const SESSION_TIMEOUT: Duration = Duration::from_secs(30);

/// Whether the DRM backend can serve a Wayland login screen here.
///
/// A cold cache probes off-thread; admission still requires a definitive `Available` verdict.
#[cfg(all(target_os = "linux", feature = "drm"))]
fn drm_can_serve_login_screen() -> bool {
    super::drm_capturer::availability_cached() == super::drm_capturer::Availability::Available
}

/// Without the feature nothing can capture a Wayland greeter, so the refusal stands.
#[cfg(all(target_os = "linux", not(feature = "drm")))]
fn drm_can_serve_login_screen() -> bool {
    false
}

impl Connection<'_> {
    pub async fn start(
        addr: SocketAddr,
        mut stream: super::Stream,
        id: i32,
        server: super::ServerPtrWeak,
        meta: super::ConnectionMeta,
        unauthorized: UnauthorizedID,
    ) {
        // The admission place stays held while the transport drains, unless a newer
        // connection needs it.
        let (close_timeout, unauthorized) =
            Self::_start(addr, &mut stream, id, server, meta, unauthorized).await;
        if let Some(timeout) = close_timeout {
            // Only the transport is needed here. Session cleanup must not wait for the peer.
            tokio::select! {
                _ = wait_for_peer_close(&mut stream, timeout) => {}
                _ = unauthorized_evicted(&unauthorized) => {}
            }
        }
    }

    async fn _start(
        addr: SocketAddr,
        stream: &mut Stream,
        id: i32,
        server: super::ServerPtrWeak,
        meta: super::ConnectionMeta,
        unauthorized: UnauthorizedID,
    ) -> (Option<Duration>, Option<UnauthorizedID>) {
        let super::ConnectionMeta {
            control_permissions,
            controlled_context,
            is_kcp,
            delegated_webrtc_dtls_fingerprint,
            delegated_webrtc_secured,
        } = meta;
        let delegated_webrtc = delegated_webrtc_dtls_fingerprint.is_some();
        // Android is not supported yet, so we always set control_permissions to None.
        #[cfg(target_os = "android")]
        let control_permissions = None;
        let _raii_id = raii::ConnectionID::new(id);
        let _raii_control_permissions_id =
            raii::ControlPermissionsID::new(id, &control_permissions);
        let salt = Config::get_effective_permanent_password_salt();
        let ticket_supported = crate::kapi_account_trust::host_supports_account_ticket();
        let hash = Hash {
            salt,
            challenge: Config::get_auto_password(6),
            kapi_account_ticket_supported: ticket_supported,
            kapi_ticket_nonce: if ticket_supported {
                crate::kapi_account_trust::generate_ticket_nonce()
            } else {
                String::new()
            },
            ..Default::default()
        };
        let (tx_from_cm_holder, mut rx_from_cm) = mpsc::unbounded_channel::<ipc::Data>();
        // holding tx_from_cm_holder to avoid cpu burning of rx_from_cm.recv when all sender closed
        let tx_from_cm = tx_from_cm_holder.clone();
        let (tx_to_cm, rx_to_cm) = mpsc::unbounded_channel::<ipc::Data>();
        let (tx, mut rx) = mpsc::unbounded_channel::<(Instant, Arc<Message>)>();
        let (tx_video, mut rx_video) = OutboundVideoQueue::channel();
        let (tx_input, _rx_input) = std_mpsc::channel();
        let (tx_from_authed, mut rx_from_authed) = mpsc::unbounded_channel::<ipc::Data>();
        let direct_port = Config::get_option("direct-access-port")
            .parse::<u16>()
            .ok()
            .filter(|p| *p != 0)
            .unwrap_or((config::RENDEZVOUS_PORT + 2) as u16);
        let transport = infer_transport(
            delegated_webrtc || stream.is_webrtc(),
            matches!(stream, Stream::WebSocket(_)),
            is_kcp,
            is_kcp && matches_configured_relay(addr, &Config::get_option("relay-server")),
            stream.local_addr().port() == direct_port,
            addr.ip(),
        );
        ConnectingConn::register(id, addr, transport, tx_from_authed.clone(), &unauthorized);
        let mut hbbs_rx = crate::hbbs_http::sync::signal_receiver();
        let (tx_post_seq, rx_post_seq) = mpsc::unbounded_channel();
        tokio::spawn(async move {
            Self::post_seq_loop(rx_post_seq).await;
        });

        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let tx_cloned = tx.clone();
        let mut conn = Connection {
            inner: ConnInner::with_video_queue(id, Some(tx), tx_video),
            require_2fa: crate::auth_2fa::get_2fa(None),
            awaiting_2fa: false,
            trusted_device: None,
            // Defer display enumeration until login succeeds. Monitor login replaces this
            // with the primary index returned with the refreshed display snapshot.
            display_idx: 0,
            stream,
            delegated_webrtc,
            delegated_webrtc_secured,
            server,
            hash,
            read_jobs: Vec::new(),
            timer: crate::rustdesk_interval(time::interval(SEC30)),
            file_timer: crate::rustdesk_interval(time::interval(SEC30)),
            file_transfer: None,
            view_camera: false,
            terminal: false,
            port_forward_socket: None,
            port_forward_mux: None,
            port_forward_address: "".to_owned(),
            tx_to_cm,
            authorized: false,
            unauthorized_id: Some(unauthorized),
            keyboard: Self::permission(keys::OPTION_ENABLE_KEYBOARD, &control_permissions),
            clipboard: Self::permission(keys::OPTION_ENABLE_CLIPBOARD, &control_permissions),
            audio: Self::permission(keys::OPTION_ENABLE_AUDIO, &control_permissions),
            // to-do: make sure is the option correct here
            file: Self::permission(keys::OPTION_ENABLE_FILE_TRANSFER, &control_permissions),
            restart: Self::permission(keys::OPTION_ENABLE_REMOTE_RESTART, &control_permissions),
            recording: Self::permission(keys::OPTION_ENABLE_RECORD_SESSION, &control_permissions),
            block_input: Self::permission(keys::OPTION_ENABLE_BLOCK_INPUT, &control_permissions),
            privacy_mode: Self::permission(keys::OPTION_ENABLE_PRIVACY_MODE, &control_permissions),
            control_permissions,
            last_test_delay: None,
            network_delay: 0,
            lock_after_session_end: false,
            kapi_ticket_scope: None,
            kapi_actor_user_id: None,
            kapi_actor_username: String::new(),
            kapi_actor_name: String::new(),
            kapi_force_takeover: false,
            kapi_join_mode: crate::kapi_takeover::JoinMode::Takeover,
            kapi_host_authorized: false,
            kapi_takeover_occurred: false,
            kapi_superseded_by_takeover: false,
            cm_login_sent_authorized: false,
            kapi_active_session_tx: None,
            kapi_privacy_guard_active: false,
            #[cfg(target_os = "macos")]
            pending_auto_unlock: None,
            #[cfg(target_os = "macos")]
            auto_unlock_tasks: Arc::new(tokio::sync::Semaphore::new(1)),
            #[cfg(any(target_os = "macos", test))]
            disconnected: Arc::new(AtomicBool::new(false)),
            show_remote_cursor: false,
            follow_remote_cursor: false,
            follow_remote_window: false,
            multi_ui_session: false,
            ip: "".to_owned(),
            disable_audio: false,
            #[cfg(any(target_os = "windows", target_os = "linux", target_os = "macos"))]
            enable_file_transfer: false,
            disable_clipboard: false,
            disable_keyboard: false,
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            show_my_cursor: false,
            tx_input,
            video_ack_required: false,
            server_audit_conn: "".to_owned(),
            server_audit_file: "".to_owned(),
            controlled_context,
            lr: Default::default(),
            login_scope: None,
            peer_argb: 0u32,
            session_last_recv_time: None,
            chat_unanswered: false,
            file_transferred: false,
            #[cfg(windows)]
            portable: Default::default(),
            from_switch: false,
            audio_sender: None,
            voice_call_request_timestamp: None,
            voice_calling: false,
            options_in_login: None,
            #[cfg(not(any(target_os = "ios")))]
            pressed_modifiers: Default::default(),
            closed: false,
            sent_final_message: false,
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            start_cm_ipc_para: Arc::new(Mutex::new(CmIpcState::new(rx_to_cm, tx_from_cm))),
            #[cfg(target_os = "macos")]
            cm_ui_requested: false,
            #[cfg(target_os = "macos")]
            unattended_fs: None,
            auto_disconnect_timer: None,
            authed_conn_id: None,
            file_remove_log_control: FileRemoveLogControl::new(id),
            last_supported_encoding: None,
            services_subed: false,
            delayed_read_dir: None,
            #[cfg(target_os = "macos")]
            retina: Retina::default(),
            tx_from_authed,
            printer_data: Vec::new(),
            tx_post_seq,
            cm_read_job_ids: HashSet::new(),
            terminal_service_id: "".to_owned(),
            terminal_persistent: false,
            scope_violation_messages: HashSet::new(),
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            terminal_user_token: None,
            terminal_generic_service: None,
            conn_audit_primary_auth: ConnAuditPrimaryAuth::None,
            conn_audit_two_factor: ConnAuditTwoFactor::None,
        };
        let addr = hbb_common::try_into_v4(addr);
        if !conn.on_open(addr).await {
            conn.closed = true;
            // sleep to ensure msg got received.
            sleep(1.).await;
            return (None, None);
        }
        #[cfg(target_os = "android")]
        start_channel(rx_to_cm, tx_from_cm);
        #[cfg(target_os = "android")]
        conn.send_permission(Permission::Keyboard, conn.keyboard)
            .await;
        #[cfg(not(target_os = "android"))]
        if !conn.keyboard {
            conn.send_permission(Permission::Keyboard, false).await;
        }
        if !conn.clipboard {
            conn.send_permission(Permission::Clipboard, false).await;
        }
        if !conn.audio {
            conn.send_permission(Permission::Audio, false).await;
        }
        if !conn.file {
            conn.send_permission(Permission::File, false).await;
        }
        if !conn.restart {
            conn.send_permission(Permission::Restart, false).await;
        }
        if !conn.recording {
            conn.send_permission(Permission::Recording, false).await;
        }
        if !conn.block_input {
            conn.send_permission(Permission::BlockInput, false).await;
        }
        if !conn.privacy_mode {
            conn.send_permission(Permission::PrivacyMode, false).await;
        }
        let mut test_delay_timer =
            crate::rustdesk_interval(time::interval_at(Instant::now(), TEST_DELAY_TIMEOUT));
        let mut last_recv_time = Instant::now();
        let started = Instant::now();

        // The connection type is not known until the login request arrives;
        // `on_message` picks the type-specific timeout then.
        conn.stream.set_send_timeout(SEND_TIMEOUT_VIDEO);

        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        std::thread::spawn(move || Self::handle_input(_rx_input, tx_cloned));
        let mut second_timer = crate::rustdesk_interval(time::interval(Duration::from_secs(1)));
        let active_session_hb =
            Duration::from_secs(crate::kapi_takeover::ACTIVE_SESSION_HEARTBEAT_SECS);
        let mut active_session_timer = crate::rustdesk_interval(time::interval_at(
            Instant::now() + active_session_hb,
            active_session_hb,
        ));
        let active_session_poll =
            Duration::from_secs(crate::kapi_takeover::ACTIVE_SESSION_POLL_SECS);
        let mut active_session_poll_timer = crate::rustdesk_interval(time::interval_at(
            Instant::now() + active_session_poll,
            active_session_poll,
        ));

        #[cfg(feature = "unix-file-copy-paste")]
        let rx_clip_holder;
        let mut rx_clip;
        let _tx_clip: mpsc::UnboundedSender<i32>;
        #[cfg(feature = "unix-file-copy-paste")]
        {
            rx_clip_holder = (
                clipboard::get_rx_cliprdr_server(id),
                crate::SimpleCallOnReturn {
                    b: true,
                    f: Box::new(move || {
                        clipboard::remove_channel_by_conn_id(id);
                    }),
                },
            );
            rx_clip = rx_clip_holder.0.lock().await;
        }
        #[cfg(not(feature = "unix-file-copy-paste"))]
        {
            (_tx_clip, rx_clip) = mpsc::unbounded_channel::<i32>();
        }

        let mut manual_disconnect = false;
        'connection: loop {
            tokio::select! {
                biased;

                // A manual disconnect also evicts a pending login. Deliver its no-retry
                // close reason before the generic eviction path can report a timeout.
                Some(data) = rx_from_authed.recv() => {
                    match data {
                        ipc::Data::Close => {
                            if privacy_mode::is_privacy_participant(conn.inner.id()) {
                                log::debug!(
                                    "#{} ignoring stale privacy Close while participating in active privacy mode",
                                    conn.inner.id()
                                );
                            } else {
                                #[cfg(target_os = "macos")]
                                mark_disconnected(&conn.disconnected);
                                conn.kapi_privacy_guard_active = false;
                                conn.send_before_close(crate::common::make_privacy_mode_msg(
                                    back_notification::PrivacyModeState::PrvOnByOther,
                                    String::new(),
                                ))
                                .await;
                                conn.on_close("privacy mode", false).await;
                                break;
                            }
                        }
                        ipc::Data::KapiRemoteDisconnect => {
                            #[cfg(target_os = "macos")]
                            mark_disconnected(&conn.disconnected);
                            manual_disconnect = true;
                            #[cfg(not(any(target_os = "android", target_os = "ios")))]
                            conn.release_pressed_modifiers();
                            conn.send_close_reason_no_retry("当前远程会话已被设备主人断开")
                                .await;
                            conn.on_close("kapi remote disconnect", true).await;
                            break;
                        }
                        ipc::Data::KapiTakeoverClose {
                            by_conn_id,
                            by_name,
                            by_platform,
                            by_owner,
                            same_account,
                        } => {
                            #[cfg(target_os = "macos")]
                            mark_disconnected(&conn.disconnected);
                            // Never ignore a verified KapiTakeoverClose even if this connection
                            // finished arming Privacy Mode after `admit_and_commit`: atomically
                            // transfer Privacy Mode & AUTO_UNLOCKED_CONN_IDS to the taking-over
                            // connection first, then exit cleanly without locking the host screen.
                            let _ = privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                                conn.inner.id(),
                                conn.kapi_actor_user_id.as_deref(),
                                conn.kapi_ticket_scope.as_deref(),
                                Some(by_conn_id),
                                false,
                            );
                            let _ = raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                                conn.inner.id(),
                                conn.kapi_actor_user_id.as_deref(),
                                conn.kapi_ticket_scope.as_deref(),
                                Some(by_conn_id),
                                false,
                            );
                            conn.kapi_privacy_guard_active = false;
                            conn.lock_after_session_end = false;
                            conn.kapi_superseded_by_takeover = true;
                            #[cfg(not(any(target_os = "android", target_os = "ios")))]
                            conn.release_pressed_modifiers();
                            let reason =
                                crate::kapi_takeover::format_taken_over_close_reason_with_scope(
                                    &by_name,
                                    &by_platform,
                                    by_owner,
                                    same_account,
                                );
                            conn.send_close_reason_no_retry(&reason).await;
                            conn.on_close("kapi takeover", true).await;
                            break;
                        }
                        ipc::Data::KapiPeerJoined {
                            by_conn_id,
                            by_name,
                            by_platform,
                            by_actor_name,
                            by_owner,
                            same_account,
                            view_only,
                            active_count,
                        } => {
                            if by_conn_id != conn.inner.id() && conn.authorized {
                                let details = crate::kapi_takeover::format_peer_joined_details(
                                    &by_name,
                                    &by_platform,
                                    &by_actor_name,
                                    by_owner,
                                    same_account,
                                    view_only,
                                    active_count,
                                );
                                conn.send(crate::common::make_privacy_mode_msg_with_details(
                                    back_notification::PrivacyModeState::PrvStateUnknown,
                                    details,
                                    String::new(),
                                ))
                                .await;
                            }
                        }
                        ipc::Data::PrivacyModeState((_, state, impl_key)) => {
                            if privacy_mode::is_privacy_participant(conn.inner.id()) {
                                log::debug!(
                                    "#{} ignoring stale PrivacyModeState while owning active privacy mode",
                                    conn.inner.id()
                                );
                            } else {
                                conn.kapi_privacy_guard_active = false;
                                let msg_out = match state {
                                    crate::privacy_mode::PrivacyModeState::OffByPeer => {
                                        crate::common::make_privacy_mode_msg_with_details(
                                            back_notification::PrivacyModeState::PrvOffSucceeded,
                                            crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS
                                                .to_owned(),
                                            impl_key,
                                        )
                                    }
                                    crate::privacy_mode::PrivacyModeState::OffUnknown => {
                                        crate::common::make_privacy_mode_msg(
                                            back_notification::PrivacyModeState::PrvOffUnknown,
                                            impl_key,
                                        )
                                    }
                                    crate::privacy_mode::PrivacyModeState::OffSucceeded => {
                                        crate::common::make_privacy_mode_msg_with_details(
                                            back_notification::PrivacyModeState::PrvOffSucceeded,
                                            crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS
                                                .to_owned(),
                                            impl_key,
                                        )
                                    }
                                };
                                conn.send(msg_out).await;
                            }
                        }
                        #[cfg(all(target_os = "windows", feature = "flutter"))]
                        ipc::Data::PrinterData(data) => {
                            if Self::permission(keys::OPTION_ENABLE_REMOTE_PRINTER, &conn.control_permissions) {
                                conn.send_printer_request(data).await;
                            } else {
                                conn.send_remote_printing_disallowed().await;
                            }
                        }
                        _ => {}
                    }
                }
                _ = unauthorized_evicted(&conn.unauthorized_id) => {
                    conn.on_close("Timeout", true).await;
                    break;
                }
                _ = login_deadline(conn.authorized, started) => {
                    conn.on_close("Timeout", true).await;
                    break;
                }
                Some(data) = rx_from_cm.recv() => {
                    match data {
                        ipc::Data::Authorize => {
                            conn.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::Click);
                            conn.trusted_device = None;
                            conn.kapi_ticket_scope = None;
                            conn.kapi_actor_user_id = None;
                            conn.kapi_actor_username.clear();
                            conn.kapi_actor_name.clear();
                            conn.kapi_force_takeover = false;
                            conn.kapi_host_authorized = true;
                            // Explicit local host Accept joins alongside any live non-privacy
                            // session (preserving ViewOnly if the peer requested view-only) and
                            // notifies live controllers instead of rejecting or kicking them.
                            if !conn.kapi_join_mode.is_view_only() {
                                conn.kapi_join_mode = crate::kapi_takeover::JoinMode::CoConnect;
                            }
                            conn.sync_connecting_conn_metadata();
                            conn.require_2fa.take();
                            if conn.is_remote() && !conn.check_privacy_mode_on().await {
                                break;
                            }
                            if !conn.send_logon_response_and_keep_alive().await {
                                break;
                            }
                            if conn.port_forward_socket.is_some() {
                                break;
                            }
                        }
                        ipc::Data::Close => {
                            #[cfg(target_os = "macos")]
                            mark_disconnected(&conn.disconnected);
                            conn.chat_unanswered = false; // seen
                            conn.file_transferred = false; //seen
                            manual_disconnect = true;
                            conn.send_close_reason_no_retry("").await;
                            conn.on_close("connection manager", true).await;
                            break;
                        }
                        // The connection manager's window went away rather than a person
                        // disconnecting this peer. End the session exactly as above, but do not
                        // send the manual close reason: it is the one thing that stops the peer
                        // from retrying, and on a logout the retry is the whole point - it is
                        // what puts the peer back on the login screen a moment later.
                        #[cfg(target_os = "linux")]
                        ipc::Data::CmWindowClosed => {
                            conn.chat_unanswered = false; // seen
                            conn.file_transferred = false; //seen
                            conn.on_close("connection manager window closed", true).await;
                            break;
                        }
                        ipc::Data::CmErr(e) => {
                            if should_ignore_cm_err_async(conn.authorized, &e).await {
                                if e != "expected" {
                                    log::warn!(
                                        "Ignoring connection manager error for already-authorized session under disk pressure: {}",
                                        e
                                    );
                                }
                            } else {
                                // cm closed before connection
                                conn.on_close(&format!("connection manager error: {}", e), false).await;
                                break;
                            }
                        }
                        ipc::Data::ChatMessage{text} => {
                            let mut misc = Misc::new();
                            misc.set_chat_message(ChatMessage {
                                text,
                                ..Default::default()
                            });
                            let mut msg_out = Message::new();
                            msg_out.set_misc(misc);
                            conn.send(msg_out).await;
                            conn.chat_unanswered = false;
                        }
                        ipc::Data::SwitchPermission{name, enabled} => {
                            log::info!("Change permission {} -> {}", name, enabled);
                            // Android broadcasts these to every connection; only remote sessions use them.
                            if (&name == "keyboard" || &name == "clipboard") && !conn.is_remote() {
                                continue;
                            }
                            let vo = conn.kapi_join_mode.is_view_only();
                            if &name == "keyboard" {
                                conn.keyboard = enabled;
                                let eff = enabled && !vo;
                                conn.send_permission(Permission::Keyboard, eff).await;
                                // Until authorized, only record the value; try_sub_monitor_services subscribes from it.
                                if let Some(s) = conn.server.upgrade().filter(|_| conn.authorized) {
                                    s.write().unwrap().subscribe(
                                        super::clipboard_service::NAME,
                                        conn.inner.clone(), conn.can_sub_clipboard_service());
                                    #[cfg(feature = "unix-file-copy-paste")]
                                    s.write().unwrap().subscribe(
                                        super::clipboard_service::FILE_NAME,
                                        conn.inner.clone(),
                                        conn.can_sub_file_clipboard_service(),
                                    );
                                    s.write().unwrap().subscribe(
                                        NAME_CURSOR,
                                        conn.inner.clone(), eff || conn.show_remote_cursor);
                                }
                            } else if &name == "clipboard" {
                                conn.clipboard = enabled;
                                conn.send_permission(Permission::Clipboard, enabled && !vo).await;
                                if let Some(s) = conn.server.upgrade().filter(|_| conn.authorized) {
                                    s.write().unwrap().subscribe(
                                        super::clipboard_service::NAME,
                                        conn.inner.clone(), conn.can_sub_clipboard_service());
                                }
                            } else if &name == "audio" {
                                conn.audio = enabled;
                                conn.send_permission(Permission::Audio, enabled).await;
                                if conn.authorized {
                                    if let Some(s) = conn.server.upgrade() {
                                        if conn.is_authed_view_camera_conn() {
                                            if conn.voice_calling || !conn.audio_enabled() {
                                                s.write().unwrap().subscribe(
                                                    super::audio_service::NAME,
                                                    conn.inner.clone(), conn.audio_enabled());
                                            }
                                        } else {
                                            s.write().unwrap().subscribe(
                                                super::audio_service::NAME,
                                                conn.inner.clone(), conn.audio_enabled());
                                        }
                                    }
                                }
                            } else if &name == "file" {
                                conn.file = enabled;
                                let eff = enabled && !vo;
                                conn.send_permission(Permission::File, eff).await;
                                #[cfg(feature = "unix-file-copy-paste")]
                                if !eff {
                                    conn.try_empty_file_clipboard();
                                }
                                #[cfg(feature = "unix-file-copy-paste")]
                                if let Some(s) = conn.server.upgrade().filter(|_| conn.authorized) {
                                    s.write().unwrap().subscribe(
                                        super::clipboard_service::FILE_NAME,
                                        conn.inner.clone(),
                                        conn.can_sub_file_clipboard_service(),
                                    );
                                }
                            } else if &name == "restart" {
                                conn.restart = enabled;
                                conn.send_permission(Permission::Restart, enabled && !vo).await;
                            } else if &name == "recording" {
                                conn.recording = enabled;
                                conn.send_permission(Permission::Recording, enabled).await;
                            } else if &name == "block_input" {
                                conn.block_input = enabled;
                                conn.send_permission(Permission::BlockInput, enabled && !vo).await;
                            } else if &name == "privacy_mode" {
                                // Keep permission state and runtime state consistent:
                                // when revoking the permission, try to leave client-initiated
                                // privacy mode first — but never drop host-enforced Privacy Guard
                                // simply because the remote client's toggle permission was revoked.
                                if !enabled
                                    && privacy_mode::is_in_privacy_mode()
                                    && !conn.is_effective_privacy_guard_active()
                                {
                                    if let Some(conn_id) = privacy_mode::get_privacy_mode_conn_id() {
                                        if conn_id == conn.inner.id() {
                                            let impl_key =
                                                privacy_mode::get_cur_impl_key().unwrap_or_default();
                                            let turn_off_res =
                                                privacy_mode::turn_off_privacy(conn_id, None);
                                            match turn_off_res {
                                                Some(Ok(_)) => {
                                                    let msg_out = crate::common::make_privacy_mode_msg(
                                                        back_notification::PrivacyModeState::PrvOffByPeer,
                                                        impl_key.clone(),
                                                    );
                                                    conn.send(msg_out).await;
                                                }
                                                _ => {
                                                    let msg_out = Self::turn_off_privacy_result_to_msg(
                                                        turn_off_res,
                                                        impl_key,
                                                    );
                                                    conn.send(msg_out).await;
                                                    // Turn-off failed, so revert CM's optimistic toggle
                                                    // and keep the previous permission value.
                                                    conn.send_to_cm(ipc::Data::SwitchPermission {
                                                        name: "privacy_mode".to_owned(),
                                                        enabled: conn.privacy_mode && !vo,
                                                    });
                                                    continue;
                                                }
                                            }
                                        }
                                    }
                                }
                                conn.privacy_mode = enabled;
                                conn.send_permission(Permission::PrivacyMode, enabled && !vo).await;
                            }
                        }
                        ipc::Data::RawMessage(bytes) => {
                            allow_err!(conn.stream.send_raw(bytes).await);
                        }
                        #[cfg(target_os = "windows")]
                        ipc::Data::ClipboardFile(clip) => {
                            if !conn.is_remote()
                                || conn.kapi_join_mode.is_view_only()
                                || !conn.file_transfer_enabled()
                            {
                                continue;
                            }
                            // The CM can send MonitorReady before this connection is authorized.
                            if !conn.authorized {
                                log::debug!("Discarding file clipboard message before authorization");
                                continue;
                            }
                            match clip {
                                clipboard::ClipboardFile::Files { files } => {
                                    let files = files.into_iter().map(|(f, s)| {
                                        (f, s as i64)
                                    }).collect::<Vec<_>>();
                                    conn.post_file_audit(
                                        FileAuditType::RemoteSend,
                                        "",
                                        files,
                                        json!({}),
                                    );
                                }
                                _ => {
                                    allow_err!(conn.stream.send(&clip_2_msg(clip)).await);
                                }
                            }
                        }
                        ipc::Data::PrivacyModeState((_, state, impl_key)) => {
                            if privacy_mode::is_privacy_participant(conn.inner.id()) {
                                log::debug!(
                                    "#{} ignoring stale cm PrivacyModeState while owning active privacy mode",
                                    conn.inner.id()
                                );
                            } else {
                                conn.kapi_privacy_guard_active = false;
                                let msg_out = match state {
                                    privacy_mode::PrivacyModeState::OffSucceeded => {
                                        crate::common::make_privacy_mode_msg(
                                            back_notification::PrivacyModeState::PrvOffSucceeded,
                                            impl_key,
                                        )
                                    }
                                    privacy_mode::PrivacyModeState::OffByPeer => {
                                        crate::common::make_privacy_mode_msg(
                                            back_notification::PrivacyModeState::PrvOffByPeer,
                                            impl_key,
                                        )
                                    }
                                    privacy_mode::PrivacyModeState::OffUnknown => {
                                        crate::common::make_privacy_mode_msg(
                                            back_notification::PrivacyModeState::PrvOffUnknown,
                                            impl_key,
                                        )
                                    }
                                };
                                conn.send(msg_out).await;
                            }
                        }
                        #[cfg(windows)]
                        ipc::Data::DataPortableService(ipc::DataPortableService::RequestStart) => {
                            if let Err(e) = portable_client::start_portable_service(portable_client::StartPara::Direct) {
                                log::error!("Failed to start portable service from cm: {:?}", e);
                            }
                        }
                        ipc::Data::VoiceCallResponse(accepted) => {
                            conn.handle_voice_call(accepted).await;
                        }
                        ipc::Data::CloseVoiceCall(_reason) => {
                            log::debug!("Close the voice call from the ipc.");
                            conn.close_voice_call().await;
                            // Notify the peer that we closed the voice call.
                            let msg = new_voice_call_request(false);
                            conn.send(msg).await;
                        }
                        ipc::Data::ReadJobInitResult { id, file_num, include_hidden, conn_id, result } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_read_job_init_result(id, file_num, include_hidden, result).await;
                            }
                        }
                        ipc::Data::FileBlockFromCM { id, file_num, data, compressed, conn_id } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_file_block_from_cm(id, file_num, data, compressed).await;
                            }
                        }
                        ipc::Data::FileReadDone { id, file_num, conn_id } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_file_read_done(id, file_num).await;
                            }
                        }
                        ipc::Data::FileReadError { id, file_num, err, conn_id } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_file_read_error(id, file_num, err).await;
                            }
                        }
                        ipc::Data::FileDigestFromCM { id, file_num, last_modified, file_size, is_resume, conn_id } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_file_digest_from_cm(id, file_num, last_modified, file_size, is_resume).await;
                            }
                        }
                        ipc::Data::AllFilesResult { id, conn_id, path, result } => {
                            if conn_id == conn.inner.id() {
                                conn.handle_all_files_result(id, path, result).await;
                            }
                        }
                        _ => {}
                    }
                },
                Ok(conns) = hbbs_rx.recv() => {
                    if conns.contains(&id) {
                        #[cfg(target_os = "macos")]
                        mark_disconnected(&conn.disconnected);
                        manual_disconnect = true;
                        conn.send_close_reason_no_retry("Closed manually by web console").await;
                        conn.on_close("web console", true).await;
                        break;
                    }
                }
                res = conn.stream.next() => {
                    if let Some(res) = res {
                        match res {
                            Err(err) => {
                                conn.on_close(&err.to_string(), true).await;
                                break;
                            },
                            Ok(bytes) => {
                                last_recv_time = Instant::now();
                                conn.session_last_recv_time.as_mut().map(|t| *t.lock().unwrap() = Instant::now());
                                if let Ok(msg_in) = Message::parse_from_bytes(&bytes) {
                                    if !conn.on_message(msg_in).await {
                                        break;
                                    }
                                    if conn.port_forward_socket.is_some() && conn.authorized {
                                        log::info!("Port forward, last_test_delay is none: {}", conn.last_test_delay.is_none());
                                        // Avoid TestDelay reply injection into rdp data stream
                                        if conn.last_test_delay.is_none() {
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        conn.on_close("Reset by the peer", true).await;
                        break;
                    }
                },
                _ = test_delay_timer.tick() => {
                    if last_recv_time.elapsed() >= SEC30 {
                        conn.on_close("Timeout", true).await;
                        break;
                    }
                    // The control end will jump out of the loop after receiving LoginResponse and will not reply to the TestDelay
                    if conn.last_test_delay.is_none() && !(conn.port_forward_socket.is_some() && conn.authorized) {
                        conn.last_test_delay = Some(Instant::now());
                        let mut msg_out = Message::new();
                        msg_out.set_test_delay(TestDelay{
                            last_delay: conn.network_delay,
                            target_bitrate: video_service::VIDEO_QOS.lock().unwrap().bitrate(),
                            ..Default::default()
                        });
                        conn.send(msg_out.into()).await;
                    }
                    if conn.is_authed_remote_conn() || conn.view_camera {
                        if let Some(last_test_delay) = conn.last_test_delay {
                            video_service::VIDEO_QOS.lock().unwrap().user_delay_response_elapsed(id, last_test_delay.elapsed().as_millis());
                        }
                    }
                }
                _ = second_timer.tick() => {
                    #[cfg(windows)]
                    conn.portable_check();
                    raii::AuthedConnID::check_wake_lock_on_setting_changed();
                    if let Some((instant, minute)) = conn.auto_disconnect_timer.as_ref() {
                        if instant.elapsed().as_secs() > minute * 60 {
                            #[cfg(target_os = "macos")]
                            mark_disconnected(&conn.disconnected);
                            conn.send_close_reason_no_retry("Connection failed due to inactivity").await;
                            conn.on_close("auto disconnect", true).await;
                            break;
                        }
                    }
                    conn.file_remove_log_control.on_timer().drain(..).map(|x| conn.send_to_cm(x)).count();
                    #[cfg(feature = "hwcodec")]
                    conn.update_supported_encoding();
                }
                _ = active_session_timer.tick() => {
                    conn.spawn_active_session_heartbeat();
                }
                _ = active_session_poll_timer.tick() => {
                    conn.spawn_active_session_command_poll();
                }
                Some(ctrl) = rx.recv() => {
                    if !conn.send_outbound_control(ctrl).await {
                        break;
                    }
                }
                _ = conn.file_timer.tick() => {
                    if !conn.read_jobs.is_empty() {
                        conn.send_to_cm(ipc::Data::FileTransferLog(("transfer".to_string(), fs::serialize_transfer_jobs(&conn.read_jobs))));
                        match fs::handle_read_jobs(&mut conn.read_jobs, conn.stream).await {
                            Ok(log) => {
                                if !log.is_empty() {
                                    conn.send_to_cm(ipc::Data::FileTransferLog(("transfer".to_string(), log)));
                                }
                            }
                            Err(err) =>  {
                                conn.on_close(&err.to_string(), false).await;
                                break;
                            }
                        }
                    } else {
                        conn.file_timer = crate::rustdesk_interval(time::interval_at(Instant::now() + SEC30, SEC30));
                    }
                }
                Some(_clip) = rx_clip.recv() => {
                    #[cfg(feature = "unix-file-copy-paste")]
                    if crate::is_support_file_copy_paste(&conn.lr.version) {
                        conn.handle_file_clip(_clip).await;
                    }
                }
                _ = rx_video.ready() => {
                    // A control message can become ready after select polled its branch.
                    while let Ok(ctrl) = rx.try_recv() {
                        if !conn.send_outbound_control(ctrl).await {
                            break 'connection;
                        }
                    }
                    // PeerInfo in the control drain can invalidate queued frames and switches.
                    let Some((instant, value, _seq)) = rx_video.try_recv() else { continue };
                    #[cfg(target_os = "macos")]
                    if let Some(misc::Union::SwitchDisplay(sd)) = &value.misc().union {
                        if conn.retina.is_stale_switch_display(sd.display as usize, _seq) {
                            continue;
                        }
                    }
                    if !conn.video_ack_required {
                        if let Some(message::Union::VideoFrame(vf)) = &value.union {
                            video_service::notify_video_frame_fetched_for_source(
                                conn.video_source(), vf.display as usize, id, Some(instant.into()),
                            );
                        }
                    }
                    if let Err(err) = conn.stream.send(&value as &Message).await {
                        conn.on_close(&err.to_string(), false).await;
                        break;
                    }
                    #[cfg(target_os = "macos")]
                    if let Some(misc::Union::SwitchDisplay(sd)) = &value.misc().union {
                        conn.retina.on_switch_display(sd, _seq);
                    }
                },
            }
        }

        #[cfg(feature = "unix-file-copy-paste")]
        {
            conn.try_empty_file_clipboard();
        }

        video_service::notify_video_frame_fetched_by_conn_id(id, None);
        if let Err(err) = conn
            .try_port_forward_loop(&mut rx_from_cm, &mut rx_from_authed)
            .await
        {
            conn.on_close(&err.to_string(), false).await;
            raii::AuthedConnID::check_remove_session(conn.inner.id(), conn.session_key());
        }

        #[cfg(target_os = "macos")]
        mark_disconnected(&conn.disconnected);
        conn.post_conn_audit(json!({
            "action": "close",
        }));
        conn.spawn_active_session_close();
        if let Some(s) = conn.server.upgrade() {
            let mut s = s.write().unwrap();
            s.remove_connection(&conn.inner);
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            try_stop_record_cursor_pos();
        }
        conn.on_close("End", true).await;
        // Remove `id` from `AUTHED_CONNS` BEFORE inspecting `PRIVACY_MODE` and
        // `AUTO_UNLOCKED_CONN_IDS` so atomic `PRIVACY_MODE -> AUTHED_CONNS ->
        // AUTO_UNLOCKED_CONN_IDS` push-handovers from older siblings are strictly
        // linearizable: either the handover beat this drop (and we observe it below)
        // or this drop beat the handover (so the older sibling cannot target `id`).
        conn.authed_conn_id = None;
        privacy_mode::remove_privacy_co_owner(id);
        if let Some(video_privacy_conn_id) = privacy_mode::get_privacy_mode_conn_id() {
            if video_privacy_conn_id == id {
                // First try atomically transferring ownership to a live newer same-session
                // connection when the shield should remain active.
                let mut transferred_on_exit = false;
                let keep_shield = crate::kapi_privacy_guard::is_privacy_guard_enabled()
                    || conn.kapi_privacy_guard_active
                    || crate::kapi_privacy_guard::is_session_auto_unlocked(id);
                if (keep_shield
                    && privacy_mode::transfer_privacy_to_latest_session_remote(
                        id,
                        &conn.session_key(),
                        false,
                    )
                    .is_some())
                    || privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                        id,
                        conn.kapi_actor_user_id.as_deref(),
                        conn.kapi_ticket_scope.as_deref(),
                        None,
                        false,
                    )
                    .is_some()
                {
                    transferred_on_exit = true;
                }
                if !transferred_on_exit {
                    #[cfg(target_os = "macos")]
                    {
                        let sk = conn.session_key();
                        let actor_id = conn.kapi_actor_user_id.clone();
                        let actor_scope = conn.kapi_ticket_scope.clone();
                        let guard_active = conn.authorized
                            && (conn.kapi_privacy_guard_active
                                || crate::kapi_privacy_guard::is_privacy_guard_enabled());
                        let need_fallback_lock = tokio::task::spawn_blocking(move || {
                            let _lifecycle_guard =
                                lock_auto_unlock_lifecycle(&AUTO_UNLOCK_LIFECYCLE_LOCK);
                            Self::macos_close_privacy_serialized(
                                id,
                                &sk,
                                actor_id.as_deref(),
                                actor_scope.as_deref(),
                                guard_active,
                                false,
                                false,
                            )
                        })
                        .await
                        .unwrap_or(false);
                        if need_fallback_lock {
                            lock_screen().await;
                        }
                    }
                    #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
                    {
                        let guard_active = conn.authorized
                            && (conn.kapi_privacy_guard_active
                                || crate::kapi_privacy_guard::is_privacy_guard_enabled());
                        let _ = Self::turn_off_privacy_to_msg(id, String::new());
                        if guard_active
                            && conn.authorized
                            && !raii::AuthedConnID::has_kapi_takeover_successor(
                                id,
                                conn.kapi_actor_user_id.as_deref(),
                                conn.kapi_ticket_scope.as_deref(),
                            )
                            && crate::kapi_privacy_guard::is_privacy_lock_on_exit_enabled()
                        {
                            lock_screen().await;
                        }
                    }
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    {
                        let _ = Self::turn_off_privacy_to_msg(id, String::new());
                    }
                }
            }
        }
        // Symmetric linearizable cleanup for `AUTO_UNLOCKED_CONN_IDS`: if an older sibling
        // handed off `auto_unlocked` to `id` right before `conn.authed_conn_id = None` (e.g.
        // after lifting privacy mode mid-session), either pass it to an even newer live sibling
        // or takeover successor, or enforce fail-closed screen lock before exiting.
        if crate::kapi_privacy_guard::is_session_auto_unlocked(id) {
            if raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                id,
                &conn.session_key(),
                true,
            )
            .is_none()
                && raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                    id,
                    conn.kapi_actor_user_id.as_deref(),
                    conn.kapi_ticket_scope.as_deref(),
                    None,
                    true,
                )
                .is_none()
            {
                #[cfg(target_os = "macos")]
                {
                    let sk = conn.session_key();
                    let actor_id = conn.kapi_actor_user_id.clone();
                    let actor_scope = conn.kapi_ticket_scope.clone();
                    let authorized = conn.authorized;
                    let need_fallback_lock = tokio::task::spawn_blocking(move || {
                        let _lifecycle_guard =
                            lock_auto_unlock_lifecycle(&AUTO_UNLOCK_LIFECYCLE_LOCK);
                        Self::macos_close_privacy_serialized(
                            id,
                            &sk,
                            actor_id.as_deref(),
                            actor_scope.as_deref(),
                            false,
                            authorized,
                            false,
                        )
                    })
                    .await
                    .unwrap_or(false);
                    if need_fallback_lock {
                        lock_screen().await;
                    }
                }
                #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
                {
                    crate::kapi_privacy_guard::clear_session_auto_unlocked(id);
                    if conn.authorized
                        && !raii::AuthedConnID::has_kapi_takeover_successor(
                            id,
                            conn.kapi_actor_user_id.as_deref(),
                            conn.kapi_ticket_scope.as_deref(),
                        )
                        && crate::kapi_privacy_guard::is_privacy_lock_on_exit_enabled()
                    {
                        lock_screen().await;
                    }
                }
                #[cfg(any(target_os = "android", target_os = "ios"))]
                {
                    crate::kapi_privacy_guard::clear_session_auto_unlocked(id);
                }
            }
        }
        log::info!("#{} connection loop exited", id);
        let close_timeout = if conn.sent_final_message {
            peer_close_timeout(
                conn.stream,
                is_kcp || conn.delegated_webrtc,
                manual_disconnect,
                conn.authorized,
            )
        } else {
            None
        };
        (close_timeout, conn.unauthorized_id.take())
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn handle_input(receiver: std_mpsc::Receiver<MessageInput>, tx: Sender) {
        let mut block_input_mode = false;
        #[cfg(any(target_os = "windows", target_os = "macos"))]
        {
            rdev::set_mouse_extra_info(enigo::ENIGO_INPUT_EXTRA_VALUE);
            rdev::set_keyboard_extra_info(enigo::ENIGO_INPUT_EXTRA_VALUE);
        }
        #[cfg(target_os = "macos")]
        reset_input_ondisconn();
        loop {
            match receiver.recv_timeout(std::time::Duration::from_millis(500)) {
                Ok(v) => match v {
                    MessageInput::Mouse(mouse_input) => {
                        handle_mouse(
                            &mouse_input.msg,
                            mouse_input.conn_id,
                            mouse_input.username,
                            mouse_input.argb,
                            mouse_input.simulate,
                            mouse_input.show_cursor,
                        );
                    }
                    MessageInput::Key((mut msg, press)) => {
                        // Set the press state to false, use `down` only in `handle_key()`.
                        msg.press = false;
                        if press {
                            msg.down = true;
                        }
                        handle_key(&msg);
                        if press {
                            msg.down = false;
                            handle_key(&msg);
                        }
                    }
                    MessageInput::Pointer((msg, id)) => {
                        handle_pointer(&msg, id);
                    }
                    MessageInput::BlockOn => {
                        let (ok, msg) = crate::platform::block_input(true);
                        if ok {
                            block_input_mode = true;
                        } else {
                            Self::send_block_input_error(
                                &tx,
                                back_notification::BlockInputState::BlkOnFailed,
                                msg,
                            );
                        }
                    }
                    MessageInput::BlockOff => {
                        let (ok, msg) = crate::platform::block_input(false);
                        if ok {
                            block_input_mode = false;
                        } else {
                            Self::send_block_input_error(
                                &tx,
                                back_notification::BlockInputState::BlkOffFailed,
                                msg,
                            );
                        }
                    }
                },
                Err(err) => {
                    if block_input_mode {
                        let _ = crate::platform::block_input(true);
                    }
                    if std_mpsc::RecvTimeoutError::Disconnected == err {
                        break;
                    }
                }
            }
        }
        #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]
        crate::input_service::reset_input_on_disconnect();
        #[cfg(target_os = "linux")]
        clear_remapped_keycode();
        log::debug!("Input thread exited");
    }

    async fn post_seq_loop(mut rx: mpsc::UnboundedReceiver<(String, Value)>) {
        while let Some((url, v)) = rx.recv().await {
            allow_err!(Self::post_audit_async(url, v).await);
        }
        log::debug!("post_seq_loop exited");
    }

    async fn try_port_forward_loop(
        &mut self,
        rx_from_cm: &mut mpsc::UnboundedReceiver<Data>,
        rx_from_authed: &mut mpsc::UnboundedReceiver<Data>,
    ) -> ResultType<()> {
        let mut last_recv_time = Instant::now();
        if let Some(mut forward) = self.port_forward_socket.take() {
            log::info!("Running port forwarding loop");
            self.stream.set_raw();
            let mut hbbs_rx = crate::hbbs_http::sync::signal_receiver();
            loop {
                tokio::select! {
                    Some(data) = rx_from_authed.recv() => match data {
                        ipc::Data::KapiRemoteDisconnect => bail!("KapiDesk remote disconnect"),
                        ipc::Data::Close => bail!("Close requested"),
                        _ => {}
                    },
                    Some(data) = rx_from_cm.recv() => {
                        match data {
                            ipc::Data::Close => {
                                bail!("Close requested from connection manager");
                            }
                            // Same end as above: a tunnel must not outlive the window either.
                            // Only the reason differs, and a port forward carries none - the
                            // peer sees the tunnel drop and decides for itself.
                            #[cfg(target_os = "linux")]
                            ipc::Data::CmWindowClosed => {
                                bail!("Connection manager window closed");
                            }
                            ipc::Data::CmErr(e) => {
                                if should_ignore_cm_err_async(self.authorized, &e).await {
                                    if e != "expected" {
                                        log::warn!(
                                            "Ignoring connection manager error for authorized port-forward session under disk pressure: {e}"
                                        );
                                    }
                                } else {
                                    log::error!("Connection manager error: {e}");
                                    bail!("{e}");
                                }
                            }
                            _ => {}
                        }
                    }
                    res = forward.next() => {
                        if let Some(res) = res {
                            last_recv_time = Instant::now();
                            self.stream.send_bytes(res?.into()).await?;
                        } else {
                            bail!("Forward reset by the peer");
                        }
                    },
                    res = self.stream.next() => {
                        if let Some(res) = res {
                            last_recv_time = Instant::now();
                            timeout(SEND_TIMEOUT_OTHER, forward.send(res?)).await??;
                        } else {
                            bail!("Stream reset by the peer");
                        }
                    },
                    _ = self.timer.tick() => {
                        if last_recv_time.elapsed() >= H1 {
                            bail!("Timeout");
                        }
                    }
                    Ok(conns) = hbbs_rx.recv() => {
                        if conns.contains(&self.inner.id) {
                            // todo: check reconnect
                            bail!("Closed manually by the web console");
                        }
                    }
                }
            }
        }
        Ok(())
    }

    #[cfg_attr(target_os = "ios", allow(unused_mut))]
    async fn send_outbound_control(&mut self, (instant, mut msg): (Instant, Arc<Message>)) -> bool {
        match &msg.union {
            Some(message::Union::AudioFrame(_)) if instant.elapsed().as_millis() > 1000 => {
                return true;
            }
            Some(message::Union::Misc(m)) => match &m.union {
                Some(misc::Union::StopService(_)) => {
                    self.send_close_reason_no_retry("").await;
                    self.on_close("stop service", false).await;
                    return false;
                }
                #[cfg(any(windows, target_os = "macos"))]
                Some(misc::Union::KapiAutoUnlockState(_)) if !self.can_send_auto_unlock_state() => {
                    return true;
                }
                _ => {}
            },
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            Some(message::Union::CursorPosition(pos)) => {
                if self.follow_remote_cursor {
                    self.handle_cursor_switch_display(pos.clone()).await;
                }
                #[cfg(target_os = "macos")]
                if let Some(mapped) = self.retina.on_cursor_pos(pos, self.display_idx) {
                    msg = Arc::new(mapped);
                }
            }
            #[cfg(not(target_os = "ios"))]
            Some(message::Union::MultiClipboards(clipboards)) => {
                if let Some(converted) = crate::clipboard::get_msg_if_not_support_multi_clip(
                    &self.lr.version,
                    &self.lr.my_platform,
                    clipboards,
                ) {
                    msg = Arc::new(converted);
                }
            }
            _ => {}
        }
        #[cfg(target_os = "macos")]
        let peer_info_seq = if msg.has_peer_info() {
            let seq = self
                .inner
                .video_queue
                .as_ref()
                .map_or(0, VideoOutboundSender::take_peer_info_seq);
            if !self.retina.prepare_peer_info(&mut msg, seq) {
                self.retina.advance_peer_info_barrier(seq);
                if let Some(queue) = &self.inner.video_queue {
                    queue.flush_stale_frames(&[], seq);
                }
                return true;
            }
            seq
        } else {
            0
        };
        if let Err(err) = self.stream.send(&*msg).await {
            self.on_close(&err.to_string(), false).await;
            return false;
        }
        if let Some(message::Union::PeerInfo(_pi)) = &msg.union {
            #[cfg(target_os = "macos")]
            {
                let changed = self
                    .retina
                    .set_displays_with_seq(&_pi.displays, peer_info_seq);
                if let Some(queue) = &self.inner.video_queue {
                    queue.flush_stale_frames(&changed, peer_info_seq);
                }
                for idx in changed {
                    self.force_refresh_video_display(Some(idx));
                }
            }
            #[cfg(not(target_os = "macos"))]
            self.force_refresh_video_display(None);
        }
        true
    }

    async fn send_permission(&mut self, permission: Permission, enabled: bool) {
        let mut misc = Misc::new();
        misc.set_permission_info(PermissionInfo {
            permission: permission.into(),
            enabled,
            ..Default::default()
        });
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        self.send(msg_out).await;
    }

    fn should_defer_privacy_check_for_kapi_ticket(&self, lr: &LoginRequest) -> bool {
        self.hash.kapi_account_ticket_supported
            && !self.hash.kapi_ticket_nonce.is_empty()
            && !lr.kapi_account_ticket.is_empty()
    }

    fn build_active_session_telemetry(&self) -> crate::kapi_takeover::ActiveSessionTelemetry {
        let privacy_active = privacy_mode::is_privacy_participant(self.inner.id());
        let (actor_user_id, actor_username, actor_name, actor_scope) =
            if let (Some(aid), Some(scope)) = (
                self.kapi_actor_user_id.as_ref(),
                self.kapi_ticket_scope.as_ref(),
            ) {
                (
                    aid.clone(),
                    self.kapi_actor_username.clone(),
                    self.kapi_actor_name.clone(),
                    scope.clone(),
                )
            } else {
                (String::new(), String::new(), String::new(), String::new())
            };
        crate::kapi_takeover::ActiveSessionTelemetry {
            conn_id: self.inner.id(),
            actor_user_id,
            actor_username,
            actor_name,
            actor_scope,
            controller_peer_id: self.lr.my_id.clone(),
            controller_name: self.lr.my_name.clone(),
            controller_platform: self.lr.my_platform.clone(),
            privacy_active,
            co_connect: self.kapi_join_mode.is_co_connect(),
            view_only: self.kapi_join_mode.is_view_only(),
        }
    }

    fn ensure_active_session_worker(&mut self) -> &mpsc::UnboundedSender<ActiveSessionCmd> {
        self.kapi_active_session_tx.get_or_insert_with(|| {
            let (tx, mut rx) = mpsc::unbounded_channel::<ActiveSessionCmd>();
            tokio::spawn(async move {
                let mut has_opened = false;
                let mut needs_reopen = false;
                while let Some(cmd) = rx.recv().await {
                    match cmd {
                        ActiveSessionCmd::Open(telemetry) => {
                            match crate::kapi_takeover::report_active_session("open", telemetry)
                                .await
                            {
                                crate::kapi_takeover::ActiveSessionReportOutcome::Ok {
                                    commands,
                                    ..
                                } => {
                                    has_opened = true;
                                    needs_reopen = false;
                                    if !commands.is_empty() {
                                        privacy_mode::close_remote_connections_by_host_command(
                                            commands.disconnect_all,
                                            &commands.disconnect_conn_ids,
                                        );
                                    }
                                }
                                crate::kapi_takeover::ActiveSessionReportOutcome::Failed => {
                                    needs_reopen = true;
                                }
                                crate::kapi_takeover::ActiveSessionReportOutcome::Skipped => {}
                            }
                        }
                        ActiveSessionCmd::Heartbeat(telemetry) => {
                            let conn_id = telemetry.conn_id;
                            let is_co_connect = telemetry.co_connect;
                            if needs_reopen || !has_opened {
                                let still_eligible = if is_co_connect {
                                    raii::AuthedConnID::is_conn_live_remote(conn_id)
                                } else {
                                    raii::AuthedConnID::is_conn_latest_live_remote(conn_id)
                                };
                                if !still_eligible {
                                    continue;
                                }
                                match crate::kapi_takeover::report_active_session(
                                    "open", telemetry,
                                )
                                .await
                                {
                                    crate::kapi_takeover::ActiveSessionReportOutcome::Ok {
                                        commands,
                                        ..
                                    } => {
                                        has_opened = true;
                                        needs_reopen = false;
                                        if !commands.is_empty() {
                                            privacy_mode::close_remote_connections_by_host_command(
                                                commands.disconnect_all,
                                                &commands.disconnect_conn_ids,
                                            );
                                        }
                                    }
                                    crate::kapi_takeover::ActiveSessionReportOutcome::Failed => {
                                        needs_reopen = true;
                                    }
                                    crate::kapi_takeover::ActiveSessionReportOutcome::Skipped => {}
                                }
                            } else {
                                match crate::kapi_takeover::report_active_session(
                                    "heartbeat",
                                    telemetry,
                                )
                                .await
                                {
                                    crate::kapi_takeover::ActiveSessionReportOutcome::Ok {
                                        updated,
                                        commands,
                                    } => {
                                        let self_ordered_disconnect = commands.disconnect_all
                                            || commands.disconnect_conn_ids.contains(&conn_id);
                                        if !commands.is_empty() {
                                            privacy_mode::close_remote_connections_by_host_command(
                                                commands.disconnect_all,
                                                &commands.disconnect_conn_ids,
                                            );
                                        }
                                        if updated == Some(false) && !self_ordered_disconnect {
                                            let still_eligible = if is_co_connect {
                                                raii::AuthedConnID::is_conn_live_remote(conn_id)
                                            } else {
                                                raii::AuthedConnID::is_conn_latest_live_remote(
                                                    conn_id,
                                                )
                                            };
                                            if still_eligible {
                                                needs_reopen = true;
                                            }
                                        }
                                    }
                                    _ => {}
                                }
                            }
                        }
                        ActiveSessionCmd::PollCommands => {
                            if let Some(commands) =
                                crate::kapi_takeover::poll_active_session_commands().await
                            {
                                if !commands.is_empty() {
                                    privacy_mode::close_remote_connections_by_host_command(
                                        commands.disconnect_all,
                                        &commands.disconnect_conn_ids,
                                    );
                                }
                            }
                        }
                        ActiveSessionCmd::Close(telemetry) => {
                            let _ =
                                crate::kapi_takeover::report_active_session("close", telemetry)
                                    .await;
                            break;
                        }
                    }
                }
            });
            tx
        })
    }

    fn spawn_active_session_command_poll(&mut self) {
        if !self.is_authed_remote_conn()
            || self.kapi_superseded_by_takeover
            || !raii::AuthedConnID::is_conn_latest_live_remote(self.inner.id())
        {
            return;
        }
        let tx = self.ensure_active_session_worker();
        let _ = tx.send(ActiveSessionCmd::PollCommands);
    }

    fn spawn_active_session_open(&mut self) {
        if !self.is_authed_remote_conn() || self.kapi_superseded_by_takeover {
            return;
        }
        let telemetry = self.build_active_session_telemetry();
        let tx = self.ensure_active_session_worker();
        let _ = tx.send(ActiveSessionCmd::Open(telemetry));
    }

    fn spawn_active_session_heartbeat(&mut self) {
        if !self.is_authed_remote_conn() || self.kapi_superseded_by_takeover {
            return;
        }
        let telemetry = self.build_active_session_telemetry();
        let tx = self.ensure_active_session_worker();
        let _ = tx.send(ActiveSessionCmd::Heartbeat(telemetry));
    }

    fn spawn_active_session_close(&mut self) {
        let Some(tx) = self.kapi_active_session_tx.take() else {
            return;
        };
        if self.kapi_superseded_by_takeover {
            return;
        }
        let telemetry = self.build_active_session_telemetry();
        let _ = tx.send(ActiveSessionCmd::Close(telemetry));
    }

    async fn check_privacy_mode_on(&mut self) -> bool {
        if privacy_mode::is_in_privacy_mode() {
            // Allow a same-session silent reconnect to proceed to authentication so
            // it can atomically take over Privacy Guard ownership after auth succeeds.
            if crate::kapi_privacy_guard::is_privacy_guard_enabled() {
                if let Some(owner_conn_id) = privacy_mode::get_privacy_mode_conn_id() {
                    if raii::AuthedConnID::conn_matches_session(owner_conn_id, &self.session_key())
                    {
                        return true;
                    }
                }
            }
            self.send_login_error_before_close("Someone turns on privacy mode, exit")
                .await;
            false
        } else {
            true
        }
    }

    async fn check_whitelist(&mut self, addr: &SocketAddr) -> bool {
        let whitelist = ip_whitelist_entries(&Config::get_option("whitelist"));
        if !whitelist.is_empty()
            && whitelist
                .iter()
                .filter(|x| x == &"0.0.0.0")
                .next()
                .is_none()
            && whitelist
                .iter()
                .filter(|x| IpCidr::from_str(x).map_or(false, |y| y.contains(addr.ip())))
                .next()
                .is_none()
        {
            self.send_login_error("Your ip is blocked by the peer")
                .await;
            self.post_alarm_audit(
                AlarmAuditType::IpWhitelist, //"ip whitelist",
                json!({ "ip":addr.ip() }),
            );
            return false;
        }
        true
    }

    async fn check_id_whitelist(&mut self) -> bool {
        let id_whitelist: Vec<String> = Config::get_option(keys::OPTION_ID_WHITELIST)
            .split(',')
            .map(|x| x.trim().to_owned())
            .filter(|x| !x.is_empty())
            .collect();
        if id_whitelist.is_empty() {
            return true;
        }
        // Limit before matching, or a match returning early would never touch the counter and
        // leave enumeration unthrottled. Not cleared here: `my_id` is self-reported, so that
        // would let anyone holding one allowed id reset the budget between probes.
        self.decay_id_whitelist_failures();
        let (failure, res) = self.check_failure(FAILURE_IDX_ID_WHITELIST).await;
        if !res {
            // check_failure sent the error; its other callers keep the connection open.
            self.sent_final_message = true;
            return false;
        }
        if id_whitelist_allows(&id_whitelist, &self.lr.my_id) {
            return true;
        }
        self.update_failure(failure, false, FAILURE_IDX_ID_WHITELIST);
        self.send_login_error_before_close("Your ID is blocked by the peer")
            .await;
        self.post_alarm_audit(
            AlarmAuditType::IdWhitelist,
            json!({ "id": self.lr.my_id.clone(), "ip": self.ip.clone(), "name": self.lr.my_name.clone() }),
        );
        false
    }

    // What `check_failure` consults: the source address, plus shared IPv6 prefixes.
    fn failure_keys(&self) -> Vec<String> {
        let mut keys = vec![self.ip.clone()];
        if let Some((p64, p56, p48)) = self.get_ipv6_prefixes() {
            keys.extend([p64, p56, p48]);
        }
        keys
    }

    // Only this connection's own keys, so it stays O(1) instead of scanning the map.
    fn decay_id_whitelist_failures(&self) {
        decay_stale_failures(
            &mut LOGIN_FAILURES[FAILURE_IDX_ID_WHITELIST].lock().unwrap(),
            &self.failure_keys(),
            (get_time() / 60_000) as i32,
            ID_WHITELIST_FAILURE_DECAY_MINUTES,
        );
    }

    // Not `update_failure(.., true, ..)`: it no-ops when the peer's own address has no entry,
    // normal on IPv6, leaving the shared prefixes that are what actually block it.
    fn clear_id_whitelist_failures(&self) {
        clear_failures(
            &mut LOGIN_FAILURES[FAILURE_IDX_ID_WHITELIST].lock().unwrap(),
            &self.failure_keys(),
        );
    }

    async fn on_open(&mut self, addr: SocketAddr) -> bool {
        log::debug!("#{} Connection opened from {}.", self.inner.id, addr);
        if !self.check_whitelist(&addr).await {
            return false;
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if crate::is_server() && Config::get_option("allow-only-conn-window-open") == "Y" {
            if !crate::check_process("", !crate::platform::is_root()) {
                self.send_login_error("The main window is not open").await;
                return false;
            }
        }
        self.ip = addr.ip().to_string();
        let mut msg_out = Message::new();
        msg_out.set_hash(self.hash.clone());
        self.send(msg_out).await;
        self.get_api_server();
        let mut audit = json!({
            "ip": addr.ip(),
            "action": "new",
        });
        if let Some(audit_ref) = self.conn_audit_ref() {
            audit["conn_audit_ref"] = json!(audit_ref);
        }
        self.post_conn_audit(audit);
        true
    }

    fn get_api_server(&mut self) {
        self.server_audit_conn = crate::get_audit_server(
            Config::get_option("api-server"),
            Config::get_option("custom-rendezvous-server"),
            "conn".to_owned(),
        );
        self.server_audit_file = crate::get_audit_server(
            Config::get_option("api-server"),
            Config::get_option("custom-rendezvous-server"),
            "file".to_owned(),
        );
    }

    fn conn_audit_ref(&self) -> Option<&str> {
        let audit_ref = self
            .controlled_context
            .as_ref()
            .map(|c| c.conn_audit_ref.as_str())?;
        if audit_ref.is_empty() {
            None
        } else {
            Some(audit_ref)
        }
    }

    fn post_conn_audit(&self, v: Value) {
        if self.server_audit_conn.is_empty() {
            return;
        }
        let url = self.server_audit_conn.clone();
        let mut v = v;
        v["id"] = json!(Config::get_id());
        v["uuid"] = json!(crate::encode64(hbb_common::get_uuid()));
        v["conn_id"] = json!(self.inner.id);
        v["session_id"] = json!(self.lr.session_id);
        // Unique per record; the api server dedups retried posts by it.
        v["nonce"] = json!(uuid::Uuid::new_v4().to_string());
        allow_err!(self.tx_post_seq.send((url, v)));
    }

    fn get_files_for_audit(job_type: fs::JobType, mut files: Vec<FileEntry>) -> Vec<(String, i64)> {
        files
            .drain(..)
            .map(|f| {
                (
                    if job_type == fs::JobType::Printer {
                        "Remote print".to_owned()
                    } else {
                        f.name
                    },
                    f.size as _,
                )
            })
            .collect()
    }

    fn post_file_audit(
        &self,
        r#type: FileAuditType,
        path: &str,
        files: Vec<(String, i64)>,
        info: Value,
    ) {
        if self.server_audit_file.is_empty() {
            return;
        }
        let url = self.server_audit_file.clone();
        let file_num = files.len();
        let mut files = files;
        files.sort_by(|a, b| b.1.cmp(&a.1));
        files.truncate(10);
        let is_file = files.len() == 1 && files[0].0.is_empty();
        let mut info = info;
        info["ip"] = json!(self.ip.clone());
        info["name"] = json!(self.lr.my_name.clone());
        info["num"] = json!(file_num);
        info["files"] = json!(files);
        let v = json!({
            "id":json!(Config::get_id()),
            "uuid":json!(crate::encode64(hbb_common::get_uuid())),
            "peer_id":json!(self.lr.my_id),
            "conn_id":json!(self.inner.id()),
            "type": r#type as i8,
            "path":path,
            "is_file":is_file,
            "info":json!(info).to_string(),
            "nonce": uuid::Uuid::new_v4().to_string(),
        });
        tokio::spawn(async move {
            allow_err!(Self::post_audit_async(url, v).await);
        });
    }

    fn post_alarm_audit(&self, typ: AlarmAuditType, info: Value) {
        let url = crate::get_audit_server(
            Config::get_option("api-server"),
            Config::get_option("custom-rendezvous-server"),
            "alarm".to_owned(),
        );
        if url.is_empty() {
            return;
        }
        let mut v = Value::default();
        v["id"] = json!(Config::get_id());
        v["uuid"] = json!(crate::encode64(hbb_common::get_uuid()));
        v["typ"] = json!(typ as i8);
        v["info"] = serde_json::Value::String(info.to_string());
        v["conn_id"] = json!(self.inner.id());
        v["nonce"] = json!(uuid::Uuid::new_v4().to_string());
        if typ == AlarmAuditType::IpWhitelist || typ == AlarmAuditType::IdWhitelist {
            if let Some(audit_ref) = self.conn_audit_ref() {
                v["conn_audit_ref"] = json!(audit_ref);
            }
        }
        tokio::spawn(async move {
            allow_err!(Self::post_audit_async(url, v).await);
        });
    }

    fn post_session_scope_violation_alarm(&self, message: &'static str) {
        let conn_type = self
            .authed_conn_type()
            .map(AuthConnType::as_str)
            .unwrap_or("unknown");
        self.post_alarm_audit(
            AlarmAuditType::SessionScopeViolation,
            json!({
                "id": self.lr.my_id.clone(),
                "name": self.lr.my_name.clone(),
                "ip": &self.ip,
                "conn_type": conn_type,
                "message": message,
            }),
        );
    }

    async fn post_audit_async(url: String, v: Value) -> ResultType<String> {
        // Audit records are compliance evidence; retry transport errors and
        // 5xx (e.g. a reverse proxy answering while the api server restarts)
        // so transient failures don't silently drop them. A 4xx is a
        // deterministic rejection and fails immediately.
        //
        // The delays, not the attempt count, are what cover the case this exists
        // for: a proxy answering 502 during a restart fails fast, so without them
        // every attempt lands within a few seconds and none outlives the restart.
        //
        // The window is bounded on the other side: the api server only remembers a
        // record's nonce for five minutes, so a retry arriving after that expired
        // would be stored a second time. Counting attempts cannot bound it - one
        // attempt is already up to 84s (post_request_ retries the TLS handshake up
        // to four times at 12s each, then the TCP-proxy fallback adds 36s), and a
        // suspend between attempts stretches the wall clock without limit. So stop
        // by elapsed time instead, early enough that the last attempt still lands
        // inside the server's window.
        const RETRY_DEADLINE: Duration = Duration::from_secs(120);
        // One delay per retry, so the attempt count follows from the table and the
        // two cannot drift apart.
        const RETRY_BACKOFF_SECS: [u64; 2] = [10, 30];
        const ATTEMPTS: usize = RETRY_BACKOFF_SECS.len() + 1;
        let body = v.to_string();
        let started = Instant::now();
        let mut attempt = 0usize;
        loop {
            attempt += 1;
            let (retryable, err) =
                match crate::post_request_with_status(url.clone(), body.clone(), "").await {
                    Ok((status, text)) => {
                        if (200..300).contains(&status) {
                            // Success is an empty body. hbbs reports handler
                            // failures (e.g. a db write error) as 200 with an
                            // {"error": ...} body - retryable: the server
                            // releases the record's nonce when its write fails,
                            // so trying again is what stores the record. Any
                            // other nonempty body did not come from the audit
                            // handler (a proxy interposing a 2xx maintenance
                            // page, a malformed error) and must not be mistaken
                            // for storage, so it is retried rather than dropped.
                            if text.trim().is_empty() {
                                return Ok(text);
                            }
                            let server_err = serde_json::from_str::<Value>(&text)
                                .ok()
                                .and_then(|v| v.get("error")?.as_str().map(|s| s.to_owned()))
                                .filter(|e| !e.is_empty());
                            let (label, detail) = match &server_err {
                                Some(e) => ("server error", e.as_str()),
                                None => ("unexpected response body", text.as_str()),
                            };
                            let brief: String = detail.chars().take(128).collect();
                            (true, format!("{}: {}", label, brief))
                        } else {
                            let brief: String = text.chars().take(128).collect();
                            // 408 and 429 are the transient 4xx: the request timed
                            // out upstream, or a proxy is shedding load. Every other
                            // 4xx is a deterministic rejection and retrying it would
                            // only delay the log line.
                            let transient = status >= 500 || status == 408 || status == 429;
                            (transient, format!("status {}: {}", status, brief))
                        }
                    }
                    Err(e) => (true, e.to_string()),
                };
            let elapsed = started.elapsed();
            if !retryable || attempt >= ATTEMPTS || elapsed >= RETRY_DEADLINE {
                log::error!(
                    "Audit post dropped (attempt {}/{}, {:?} elapsed): {}",
                    attempt,
                    ATTEMPTS,
                    elapsed,
                    err
                );
                bail!("{}", err);
            }
            log::warn!(
                "Audit post failed (attempt {}/{}): {}",
                attempt,
                ATTEMPTS,
                err
            );
            // In range by construction: the guard above returns at ATTEMPTS.
            time::sleep(Duration::from_secs(RETRY_BACKOFF_SECS[attempt - 1])).await;
            // Re-checked after the delay so no attempt starts past the deadline;
            // the check above alone would let one begin up to a backoff later.
            if started.elapsed() >= RETRY_DEADLINE {
                log::error!(
                    "Audit post dropped (attempt {}/{}, deadline passed during backoff): {}",
                    attempt,
                    ATTEMPTS,
                    err
                );
                bail!("{}", err);
            }
        }
    }

    fn set_conn_audit_primary_auth(&mut self, method: ConnAuditPrimaryAuth) {
        self.conn_audit_primary_auth = method;
    }

    fn set_conn_audit_two_factor(&mut self, two_factor: ConnAuditTwoFactor) {
        self.conn_audit_two_factor = two_factor;
    }

    fn normalize_conn_audit_auth_fields(&mut self) {
        if matches!(
            self.conn_audit_primary_auth,
            ConnAuditPrimaryAuth::Click | ConnAuditPrimaryAuth::SwitchSides
        ) {
            self.conn_audit_two_factor = ConnAuditTwoFactor::None;
        }
    }

    pub(super) fn normalize_port_forward_target(pf: &mut PortForward) -> (String, bool) {
        let mut is_rdp = false;
        if pf.host == "RDP" && pf.port == 0 {
            pf.host = "localhost".to_owned();
            pf.port = 3389;
            is_rdp = true;
        }
        if pf.host.is_empty() {
            pf.host = "localhost".to_owned();
        }
        (format!("{}:{}", pf.host, pf.port), is_rdp)
    }

    async fn connect_port_forward_if_needed(&mut self) -> bool {
        if self.is_port_forward() {
            return true;
        }
        let Some(login_request::Union::PortForward(pf)) = self.lr.union.as_ref() else {
            return true;
        };
        if pf.multiplex {
            crate::port_forward_mux::cap_packet_size(self.stream);
            // `inner.tx` is set for the connection's whole life; `None` here is
            // unreachable, and refusing the login is the only honest answer.
            self.port_forward_mux = self.inner.tx.clone().map(|tx| {
                super::port_forward_mux::PortForwardMux::new(tx, self.port_forward_address.clone())
            });
            return self.port_forward_mux.is_some();
        }
        let mut pf = pf.clone();
        let (mut addr, is_rdp) = Self::normalize_port_forward_target(&mut pf);
        self.port_forward_address = addr.clone();
        match timeout(3000, TcpStream::connect(&addr)).await {
            Ok(Ok(sock)) => {
                self.port_forward_socket = Some(Framed::new(sock, BytesCodec::new()));
                true
            }
            Ok(Err(e)) => {
                log::warn!("Port forward connect failed for {}: {}", addr, e);
                if is_rdp {
                    addr = "RDP".to_owned();
                }
                self.send_login_error_before_close(format!(
                    "Failed to access remote {}. Please make sure it is reachable/open.",
                    addr
                ))
                .await;
                false
            }
            Err(e) => {
                log::warn!("Port forward connect timed out for {}: {}", addr, e);
                if is_rdp {
                    addr = "RDP".to_owned();
                }
                self.send_login_error_before_close(format!(
                    "Failed to access remote {}. Please make sure it is reachable/open.",
                    addr
                ))
                .await;
                false
            }
        }
    }

    // Returns whether this connection should be kept alive.
    // `true` does not necessarily mean authorization succeeded (e.g. REQUIRE_2FA case).
    async fn send_logon_response_and_keep_alive(&mut self) -> bool {
        if self.authorized {
            return true;
        }
        if self.require_2fa.is_some() && !self.is_recent_session(true) && !self.from_switch {
            self.require_2fa.as_ref().map(|totp| {
                let bot = crate::auth_2fa::TelegramBot::get();
                let bot = match bot {
                    Ok(Some(bot)) => bot,
                    Err(err) => {
                        log::error!("Failed to get telegram bot: {}", err);
                        return;
                    }
                    _ => return,
                };
                let code = totp.generate_current();
                if let Ok(code) = code {
                    let text = format!(
                        "2FA code: {}\n\nA new connection has been established to your device with ID {}. The source IP address is {}.",
                        code,
                        Config::get_id(),
                        self.ip,
                    );
                    tokio::spawn(async move {
                        if let Err(err) =
                            crate::auth_2fa::send_2fa_code_to_telegram(&text, bot).await
                        {
                            log::error!("Failed to send 2fa code to telegram bot: {}", err);
                        }
                    });
                }
            });
            self.awaiting_2fa = true;
            self.send_login_error(crate::client::REQUIRE_2FA).await;
            // Keep the connection alive so the client can continue with 2FA.
            return true;
        }
        self.awaiting_2fa = false;
        // The later check also covers revocation while connection setup awaits.
        if !self.check_trusted_device().await {
            return false;
        }
        if let Some(keep_alive) = self.prepare_terminal_login_for_authorization().await {
            return keep_alive;
        }
        // Lifted here rather than below with the rest of authorization: a multiplexed tunnel
        // narrows it again for its own framing (`port_forward_mux::cap_packet_size`), so that
        // call has to come after this one, not before.
        self.stream.set_max_packet_length(usize::MAX);
        if !self.connect_port_forward_if_needed().await {
            return false;
        }
        if !self.check_trusted_device().await {
            return false;
        }
        self.lr.trusted_device_v2_token.clear();
        self.lr.kapi_account_ticket.clear();
        if self
            .unauthorized_id
            .as_ref()
            .is_some_and(UnauthorizedID::is_evicted)
        {
            // A disconnect can arrive while connecting the tunnel. Drop its socket
            // before leaving the login loop so it cannot enter raw forwarding.
            self.on_close("evicted before authorization", false).await;
            return false;
        }
        self.authorized = true;
        self.unauthorized_id = None;
        // Releases the budget `check_id_whitelist` charges against this address: only a peer
        // that got this far proved more than a self-reported id.
        self.clear_id_whitelist_failures();
        let (conn_type, auth_conn_type) = if self.file_transfer.is_some() {
            (1, AuthConnType::FileTransfer)
        } else if self.is_port_forward() {
            (2, AuthConnType::PortForward)
        } else if self.view_camera {
            (3, AuthConnType::ViewCamera)
        } else if self.terminal {
            (4, AuthConnType::Terminal)
        } else {
            (0, AuthConnType::Remote)
        };
        // Latch host-enforced Privacy Guard and atomically take over any active
        // same-session Privacy Mode BEFORE publishing this connection into
        // `AUTHED_CONNS` (zero `.await` points between transfer and registration).
        // Otherwise the previous connection could observe `session_reconnected == true`,
        // skip locking, and still tear down blackout while we are suspended in display
        // sync / enrollment / LoginResponse awaits — or leave the desktop unlocked if
        // this handshake aborts before `apply_kapi_privacy_guard_on_connect()`.
        // Register into `AUTHED_CONNS` first (zero `.await`s before pull-handover) so atomic
        // `PRIVACY_MODE -> AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS` handovers always observe
        // `self.inner.id()` live in `AUTHED_CONNS`.
        let mut takeover_privacy_transferred = false;
        if auth_conn_type == AuthConnType::Remote {
            if let (Some(actor_id), Some(scope)) = (
                self.kapi_actor_user_id.clone(),
                self.kapi_ticket_scope.clone(),
            ) {
                let candidate = self::raii::AuthedConnID::build_conn(
                    self.inner.id(),
                    auth_conn_type,
                    self.session_key(),
                    self.tx_from_authed.clone(),
                    #[cfg(any(target_os = "macos", test))]
                    self.disconnected.clone(),
                    self.lr.clone(),
                    self.kapi_join_mode,
                    Some(actor_id.clone()),
                    self.kapi_actor_username.clone(),
                    self.kapi_actor_name.clone(),
                    Some(scope.clone()),
                );
                let admission =
                    privacy_mode::admit_and_commit_kapi_remote_takeover_with_mode(
                        candidate,
                        &actor_id,
                        &scope,
                        self.kapi_force_takeover,
                        self.kapi_join_mode,
                    );
                match admission.decision {
                    crate::kapi_takeover::TakeoverDecision::AllowNormal => {
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                    }
                    crate::kapi_takeover::TakeoverDecision::AllowCoConnect {
                        share_privacy, ..
                    } => {
                        if !self.kapi_join_mode.is_view_only() {
                            self.kapi_join_mode = crate::kapi_takeover::JoinMode::CoConnect;
                        }
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                        takeover_privacy_transferred =
                            admission.privacy_transferred || share_privacy;
                        if (admission.privacy_transferred || share_privacy)
                            && crate::kapi_privacy_guard::is_privacy_guard_enabled()
                        {
                            self.kapi_privacy_guard_active = true;
                        }
                        if !admission.displaced_senders.is_empty() {
                            self.kapi_takeover_occurred = true;
                            self.try_start_cm(
                                self.lr.my_id.clone(),
                                self.kapi_cm_peer_name(),
                                true,
                            );
                            let by_conn_id = self.inner.id();
                            let by_name = self.lr.my_name.clone();
                            let by_platform = self.lr.my_platform.clone();
                            for (_old_id, _old_actor_id, sender) in admission.displaced_senders {
                                let _ = sender.send(ipc::Data::KapiTakeoverClose {
                                    by_conn_id,
                                    by_name: by_name.clone(),
                                    by_platform: by_platform.clone(),
                                    by_owner: false,
                                    same_account: true,
                                });
                            }
                        }
                        log::info!(
                            "#{} KapiDesk co-connect admitted (scope={}, mode={}, share_privacy={}, notifying={})",
                            self.inner.id(),
                            scope,
                            self.kapi_join_mode.as_str(),
                            share_privacy,
                            admission.co_connect_notify_senders.len()
                        );
                        let by_conn_id = self.inner.id();
                        let by_name = self.lr.my_name.clone();
                        let by_platform = self.lr.my_platform.clone();
                        let by_actor_name = if !self.kapi_actor_name.trim().is_empty() {
                            self.kapi_actor_name.clone()
                        } else {
                            self.kapi_actor_username.clone()
                        };
                        let incoming_is_owner =
                            scope == crate::kapi_account_trust::TICKET_SCOPE_OWNER;
                        let view_only = self.kapi_join_mode.is_view_only();
                        let active_count = admission.active_remote_count;
                        for (_old_id, old_actor_id, sender) in admission.co_connect_notify_senders {
                            let same_account =
                                old_actor_id.as_deref() == Some(actor_id.as_str());
                            let _ = sender.send(ipc::Data::KapiPeerJoined {
                                by_conn_id,
                                by_name: by_name.clone(),
                                by_platform: by_platform.clone(),
                                by_actor_name: by_actor_name.clone(),
                                by_owner: !same_account && incoming_is_owner,
                                same_account,
                                view_only,
                                active_count,
                            });
                        }
                    }
                    crate::kapi_takeover::TakeoverDecision::AllowTakeover {
                        displaced_conn_ids,
                        by_owner,
                    } => {
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                        self.kapi_takeover_occurred = true;
                        takeover_privacy_transferred = admission.privacy_transferred;
                        if admission.privacy_transferred
                            && crate::kapi_privacy_guard::is_privacy_guard_enabled()
                        {
                            self.kapi_privacy_guard_active = true;
                        }
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        input_service::reset_input_on_takeover();
                        log::info!(
                            "#{} KapiDesk takeover admitted (scope={}, by_owner={}, privacy_transferred={}, displaced={:?})",
                            self.inner.id(),
                            scope,
                            by_owner,
                            admission.privacy_transferred,
                            displaced_conn_ids
                        );
                        // Register the taking-over connection with CM BEFORE displacing the old
                        // session so `--cm` never observes an empty client list during handover
                        // and closes / sends manual close to this newly admitted controller.
                        self.try_start_cm(
                            self.lr.my_id.clone(),
                            self.kapi_cm_peer_name(),
                            true,
                        );
                        let by_conn_id = self.inner.id();
                        let by_name = self.lr.my_name.clone();
                        let by_platform = self.lr.my_platform.clone();
                        for (_old_id, old_actor_id, sender) in admission.displaced_senders {
                            let same_account =
                                old_actor_id.as_deref() == Some(actor_id.as_str());
                            let _ = sender.send(ipc::Data::KapiTakeoverClose {
                                by_conn_id,
                                by_name: by_name.clone(),
                                by_platform: by_platform.clone(),
                                by_owner: !same_account && by_owner,
                                same_account,
                            });
                        }
                    }
                    crate::kapi_takeover::TakeoverDecision::RequireOwnerConfirm {
                        occupant,
                        privacy_active,
                        same_account,
                        session_count,
                    } => {
                        self.authorized = false;
                        self.send_login_error_before_close(
                            crate::kapi_takeover::format_occupied_owner_confirm_with_context(
                                &occupant,
                                privacy_active,
                                same_account,
                                session_count,
                            ),
                        )
                        .await;
                        return false;
                    }
                    crate::kapi_takeover::TakeoverDecision::RejectOccupiedByOther {
                        occupant,
                        privacy_active,
                    } => {
                        self.authorized = false;
                        self.send_login_error_before_close(
                            crate::kapi_takeover::format_occupied_by_other(
                                &occupant,
                                privacy_active,
                            ),
                        )
                        .await;
                        return false;
                    }
                    crate::kapi_takeover::TakeoverDecision::SupersededByNewer => {
                        self.authorized = false;
                        return false;
                    }
                }
            }
        }
        if self.authed_conn_id.is_none() {
            if auth_conn_type == AuthConnType::Remote {
                let candidate = self::raii::AuthedConnID::build_conn(
                    self.inner.id(),
                    auth_conn_type,
                    self.session_key(),
                    self.tx_from_authed.clone(),
                    #[cfg(any(target_os = "macos", test))]
                    self.disconnected.clone(),
                    self.lr.clone(),
                    self.kapi_join_mode,
                    self.kapi_actor_user_id.clone(),
                    self.kapi_actor_username.clone(),
                    self.kapi_actor_name.clone(),
                    self.kapi_ticket_scope.clone(),
                );
                let admission = privacy_mode::admit_and_commit_password_remote(
                    candidate,
                    self.kapi_force_takeover,
                    self.kapi_join_mode,
                    self.from_switch || self.kapi_host_authorized,
                );
                match admission.decision {
                    crate::kapi_takeover::TakeoverDecision::AllowNormal => {
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                    }
                    crate::kapi_takeover::TakeoverDecision::AllowCoConnect {
                        share_privacy, ..
                    } => {
                        if !self.kapi_join_mode.is_view_only() {
                            self.kapi_join_mode = crate::kapi_takeover::JoinMode::CoConnect;
                        }
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                        if admission.privacy_transferred || share_privacy {
                            takeover_privacy_transferred = true;
                            if crate::kapi_privacy_guard::is_privacy_guard_enabled() {
                                self.kapi_privacy_guard_active = true;
                            }
                        }
                        if !admission.displaced_senders.is_empty() {
                            self.kapi_takeover_occurred = true;
                            self.try_start_cm(
                                self.lr.my_id.clone(),
                                self.kapi_cm_peer_name(),
                                true,
                            );
                            let by_conn_id = self.inner.id();
                            let by_name = self.lr.my_name.clone();
                            let by_platform = self.lr.my_platform.clone();
                            for (_old_id, _old_actor_id, sender) in admission.displaced_senders {
                                let _ = sender.send(ipc::Data::KapiTakeoverClose {
                                    by_conn_id,
                                    by_name: by_name.clone(),
                                    by_platform: by_platform.clone(),
                                    by_owner: false,
                                    same_account: false,
                                });
                            }
                        }
                        let by_conn_id = self.inner.id();
                        let by_name = self.lr.my_name.clone();
                        let by_platform = self.lr.my_platform.clone();
                        let view_only = self.kapi_join_mode.is_view_only();
                        let active_count = admission.active_remote_count;
                        for (_old_id, _old_actor_id, sender) in admission.co_connect_notify_senders
                        {
                            let _ = sender.send(ipc::Data::KapiPeerJoined {
                                by_conn_id,
                                by_name: by_name.clone(),
                                by_platform: by_platform.clone(),
                                by_actor_name: String::new(),
                                by_owner: false,
                                same_account: false,
                                view_only,
                                active_count,
                            });
                        }
                    }
                    crate::kapi_takeover::TakeoverDecision::AllowTakeover { .. } => {
                        self.authed_conn_id = Some(self::raii::AuthedConnID::finalize_admitted(
                            self.inner.id(),
                            auth_conn_type,
                        ));
                        if admission.privacy_transferred || admission.privacy_shared {
                            takeover_privacy_transferred = true;
                            if crate::kapi_privacy_guard::is_privacy_guard_enabled() {
                                self.kapi_privacy_guard_active = true;
                            }
                        }
                        if !admission.displaced_senders.is_empty() {
                            self.kapi_takeover_occurred = true;
                            #[cfg(not(any(target_os = "android", target_os = "ios")))]
                            input_service::reset_input_on_takeover();
                            // Register the taking-over connection with CM BEFORE displacing the old
                            // session so `--cm` never closes mid-takeover and kills this connection.
                            self.try_start_cm(
                                self.lr.my_id.clone(),
                                self.kapi_cm_peer_name(),
                                true,
                            );
                            let by_conn_id = self.inner.id();
                            let by_name = self.lr.my_name.clone();
                            let by_platform = self.lr.my_platform.clone();
                            for (_old_id, _old_actor_id, sender) in admission.displaced_senders {
                                let _ = sender.send(ipc::Data::KapiTakeoverClose {
                                    by_conn_id,
                                    by_name: by_name.clone(),
                                    by_platform: by_platform.clone(),
                                    by_owner: false,
                                    same_account: false,
                                });
                            }
                        }
                    }
                    crate::kapi_takeover::TakeoverDecision::RequireOwnerConfirm {
                        occupant,
                        privacy_active,
                        same_account,
                        session_count,
                    } => {
                        self.authorized = false;
                        self.send_login_error_before_close(
                            crate::kapi_takeover::format_occupied_owner_confirm_with_context(
                                &occupant,
                                privacy_active,
                                same_account,
                                session_count,
                            ),
                        )
                        .await;
                        return false;
                    }
                    crate::kapi_takeover::TakeoverDecision::RejectOccupiedByOther {
                        occupant,
                        privacy_active,
                    } => {
                        self.authorized = false;
                        self.send_login_error_before_close(
                            crate::kapi_takeover::format_occupied_by_other(
                                &occupant,
                                privacy_active,
                            ),
                        )
                        .await;
                        return false;
                    }
                    crate::kapi_takeover::TakeoverDecision::SupersededByNewer => {
                        self.authorized = false;
                        return false;
                    }
                }
            } else {
                self.authed_conn_id = Some(self::raii::AuthedConnID::new(
                    self.inner.id(),
                    auth_conn_type,
                    self.session_key(),
                    self.tx_from_authed.clone(),
                    #[cfg(any(target_os = "macos", test))]
                    self.disconnected.clone(),
                    self.lr.clone(),
                    self.kapi_join_mode,
                    self.kapi_actor_user_id.clone(),
                    self.kapi_actor_username.clone(),
                    self.kapi_actor_name.clone(),
                    self.kapi_ticket_scope.clone(),
                ));
            }
        }
        // One-time means gone once it has let a peer in (after takeover admission succeeded),
        // not when a connection was rejected by occupancy checks.
        password::update_temporary_password();
        crate::server::notify_agent_temporary_password_rotated(&password::temporary_password());
        if auth_conn_type == AuthConnType::Remote {
            // Copy auto-unlocked mark from strictly older same-session siblings without
            // stripping live older siblings (they drop their own mark on handover/exit).
            if !raii::AuthedConnID::session_reconnected(self.inner.id(), &self.session_key()) {
                for prev_conn_id in raii::AuthedConnID::existing_session_remote_conn_ids(
                    self.inner.id(),
                    &self.session_key(),
                ) {
                    if prev_conn_id < self.inner.id()
                        && crate::kapi_privacy_guard::is_session_auto_unlocked(prev_conn_id)
                    {
                        crate::kapi_privacy_guard::mark_session_auto_unlocked(self.inner.id());
                    }
                }
            }
            if !takeover_privacy_transferred
                && privacy_mode::is_privacy_mode_supported()
                && crate::kapi_privacy_guard::is_privacy_guard_enabled()
                && privacy_mode::transfer_privacy_from_older_session_remote(
                    self.inner.id(),
                    &self.session_key(),
                )
            {
                self.kapi_privacy_guard_active = true;
            }
        }
        self.session_last_recv_time = SESSIONS
            .lock()
            .unwrap()
            .get(&self.session_key())
            .map(|s| s.last_recv_time.clone());
        self.normalize_conn_audit_auth_fields();
        let mut audit = json!({"peer": ((&self.lr.my_id, &self.lr.my_name)), "type": conn_type});
        if self.conn_audit_primary_auth != ConnAuditPrimaryAuth::None {
            audit["primary_auth"] = json!(self.conn_audit_primary_auth.as_i64());
        }
        if self.conn_audit_two_factor != ConnAuditTwoFactor::None {
            audit["two_factor"] = json!(self.conn_audit_two_factor.as_i64());
        }
        self.post_conn_audit(audit);
        #[allow(unused_mut)]
        let mut username = crate::platform::get_active_username();
        let mut res = LoginResponse::new();
        let mut pi = PeerInfo {
            username: username.clone(),
            version: VERSION.to_owned(),
            ..Default::default()
        };

        #[cfg(not(target_os = "android"))]
        {
            pi.hostname = crate::whoami_hostname();
            pi.platform = hbb_common::whoami::platform().to_string();
        }
        #[cfg(target_os = "android")]
        {
            pi.hostname = DEVICE_NAME.lock().unwrap().clone();
            pi.platform = "Android".into();
        }
        #[cfg(all(target_os = "macos", not(feature = "unix-file-copy-paste")))]
        let mut platform_additions = serde_json::Map::new();
        #[cfg(any(
            target_os = "windows",
            target_os = "linux",
            all(target_os = "macos", feature = "unix-file-copy-paste")
        ))]
        let mut platform_additions = serde_json::Map::new();
        #[cfg(target_os = "linux")]
        {
            if crate::platform::current_is_wayland() {
                platform_additions.insert("is_wayland".into(), json!(true));
            }
        }
        #[cfg(target_os = "windows")]
        {
            platform_additions.insert(
                "is_installed".into(),
                json!(crate::platform::is_installed()),
            );
            if crate::platform::is_installed() {
                platform_additions.extend(virtual_display_manager::get_platform_additions());
            }
            platform_additions.insert(
                "supported_privacy_mode_impl".into(),
                json!(privacy_mode::get_supported_privacy_mode_impl()),
            );
        }
        #[cfg(target_os = "macos")]
        {
            platform_additions.insert(
                "supported_privacy_mode_impl".into(),
                json!(privacy_mode::get_supported_privacy_mode_impl()),
            );
        }

        #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
        {
            let is_both_windows = cfg!(target_os = "windows")
                && self.lr.my_platform == hbb_common::whoami::Platform::Windows.to_string();
            #[cfg(feature = "unix-file-copy-paste")]
            let is_unix_and_peer_supported = crate::is_support_file_copy_paste(&self.lr.version);
            #[cfg(not(feature = "unix-file-copy-paste"))]
            let is_unix_and_peer_supported = false;
            let is_both_macos = cfg!(target_os = "macos")
                && self.lr.my_platform == hbb_common::whoami::Platform::MacOS.to_string();
            let is_peer_support_paste_if_macos =
                crate::is_support_file_paste_if_macos(&self.lr.version);
            let has_file_clipboard = is_both_windows
                || (is_unix_and_peer_supported
                    && (!is_both_macos || is_peer_support_paste_if_macos));
            platform_additions.insert("has_file_clipboard".into(), json!(has_file_clipboard));
        }

        #[cfg(any(target_os = "windows", target_os = "linux"))]
        {
            platform_additions.insert("support_view_camera".into(), json!(true));
        }

        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if !platform_additions.is_empty() {
            pi.platform_additions = serde_json::to_string(&platform_additions).unwrap_or("".into());
        }

        if self.is_port_forward() {
            pi.features = Some(Features {
                port_forward_mux: self.port_forward_mux.is_some(),
                ..Default::default()
            })
            .into();
            let mut msg_out = Message::new();
            res.set_peer_info(pi);
            if !self.enroll_trusted_device(&mut res).await {
                return false;
            }
            msg_out.set_login_response(res);
            self.send(msg_out).await;
            return true;
        }
        #[cfg(target_os = "linux")]
        if self.is_remote() {
            let mut msg = "".to_string();
            #[cfg(feature = "drm")]
            if !crate::platform::linux::is_x11_for_drm() {
                super::drm_capturer::settle_unknown_availability().await;
            }
            // Refuse only while nothing can capture a Wayland greeter: the DRM path can.
            if crate::platform::linux::is_login_screen_wayland() && !drm_can_serve_login_screen() {
                msg = crate::client::LOGIN_SCREEN_WAYLAND.to_owned()
            } else {
                let dtype = crate::platform::linux::get_display_server();
                if dtype != crate::platform::linux::DISPLAY_SERVER_X11
                    && dtype != crate::platform::linux::DISPLAY_SERVER_WAYLAND
                {
                    msg = format!(
                        "Unsupported display server type \"{}\", x11 or wayland expected",
                        dtype
                    );
                }
            }
            if !msg.is_empty() {
                res.set_error(msg);
                let mut msg_out = Message::new();
                msg_out.set_login_response(res);
                self.send(msg_out).await;
                return true;
            }
        }
        #[allow(unused_mut)]
        let mut sas_enabled = false;
        #[cfg(windows)]
        if crate::platform::is_root() {
            sas_enabled = true;
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if self.file_transfer.is_some() {
            if crate::platform::is_prelogin() {
                // }|| self.tx_to_cm.send(ipc::Data::Test).is_err() {
                username = "".to_owned();
            }
        }
        // Terminal feature is supported on desktop only
        #[allow(unused_mut)]
        let mut terminal = cfg!(not(any(target_os = "android", target_os = "ios")));
        #[cfg(target_os = "windows")]
        {
            terminal = terminal && portable_pty::win::check_support().is_ok();
        }
        pi.username = username;
        pi.sas_enabled = sas_enabled;
        pi.features = Some(Features {
            privacy_mode: privacy_mode::is_privacy_mode_supported(),
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            terminal,
            ..Default::default()
        })
        .into();

        let mut sub_service = false;
        #[allow(unused_mut)]
        let mut wait_session_id_confirm = false;
        #[cfg(windows)]
        if !self.terminal {
            self.handle_windows_specific_session(&mut pi, &mut wait_session_id_confirm);
        }
        if self.file_transfer.is_some() || self.terminal {
            res.set_peer_info(pi);
        } else if self.view_camera {
            let supported_encoding = scrap::codec::Encoder::supported_encoding();
            self.last_supported_encoding = Some(supported_encoding.clone());
            log::info!("peer info supported_encoding: {:?}", supported_encoding);
            pi.encoding = Some(supported_encoding).into();

            pi.displays = camera::Cameras::all_info().unwrap_or(Vec::new());
            pi.current_display = camera::PRIMARY_CAMERA_IDX as _;
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            {
                pi.resolutions = Some(SupportedResolutions {
                    resolutions: camera::Cameras::get_camera_resolution(
                        pi.current_display as usize,
                    )
                    .ok()
                    .into_iter()
                    .collect(),
                    ..Default::default()
                })
                .into();
            }
            res.set_peer_info(pi);
            self.update_codec_on_login();
        } else {
            let supported_encoding = scrap::codec::Encoder::supported_encoding();
            self.last_supported_encoding = Some(supported_encoding.clone());
            log::info!("peer info supported_encoding: {:?}", supported_encoding);
            pi.encoding = Some(supported_encoding).into();
            if let Some(msg_out) = super::display_service::is_inited_msg() {
                self.send(msg_out).await;
            }

            try_activate_screen();

            #[cfg(target_os = "macos")]
            if self.is_authed_remote_conn() {
                // Apply the login quality before publishing the first display geometry.
                if let Some(o) = self.options_in_login.as_mut() {
                    if let Some(q) = Self::requested_image_quality(o) {
                        video_service::VIDEO_QOS
                            .lock()
                            .unwrap()
                            .user_image_quality(self.inner.id(), q);
                        o.image_quality = Default::default();
                        o.custom_image_quality = 0;
                    }
                }
                sync_macos_mobile_capture_scale();
            }

            #[allow(unused_mut)]
            let mut displays_res = super::display_service::update_get_sync_displays_on_login().await;
            #[cfg(target_os = "macos")]
            if displays_res
                .as_ref()
                .map_or(true, |(displays, _)| displays.is_empty())
                && self.is_authed_remote_conn()
                && privacy_mode::is_privacy_mode_supported()
                && crate::kapi_privacy_guard::is_privacy_guard_enabled()
                && !raii::AuthedConnID::session_reconnected(self.inner.id(), &self.session_key())
                && !raii::AuthedConnID::has_kapi_takeover_successor(
                    self.inner.id(),
                    self.kapi_actor_user_id.as_deref(),
                    self.kapi_ticket_scope.as_deref(),
                )
            {
                // Deep clamshell/external display sleep fallback: arm Privacy Guard before
                // waking whenever possible and immediately re-arm after wake so an asleep
                // unlocked desktop is never exposed during enroll_trusted_device / LoginResponse.
                let impl_key = privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone();
                if privacy_mode::get_privacy_mode_conn_id() != Some(self.inner.id()) {
                    let _ = privacy_mode::turn_on_privacy(&impl_key, self.inner.id()).await;
                }
                crate::kapi_privacy_guard::wake_display();
                tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                if privacy_mode::get_privacy_mode_conn_id() != Some(self.inner.id())
                    && !raii::AuthedConnID::session_reconnected(
                        self.inner.id(),
                        &self.session_key(),
                    )
                    && !raii::AuthedConnID::has_kapi_takeover_successor(
                        self.inner.id(),
                        self.kapi_actor_user_id.as_deref(),
                        self.kapi_ticket_scope.as_deref(),
                    )
                {
                    if let Some(Err(e)) =
                        privacy_mode::turn_on_privacy(&impl_key, self.inner.id()).await
                    {
                        log::error!(
                            "#{} Privacy Guard failed to arm after display wake: {}",
                            self.inner.id(),
                            e
                        );
                    }
                }
                let _ = privacy_mode::transfer_privacy_to_latest_session_remote(
                    self.inner.id(),
                    &self.session_key(),
                    false,
                );
                let _ = privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                    self.inner.id(),
                    self.kapi_actor_user_id.as_deref(),
                    self.kapi_ticket_scope.as_deref(),
                    None,
                    false,
                );
                self.kapi_privacy_guard_active = privacy_mode::is_in_privacy_mode()
                    && privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id());
                displays_res = super::display_service::update_get_sync_displays_on_login().await;
            }
            match displays_res {
                Err(err) => {
                    res.set_error(format!("{}", err));
                }
                Ok((displays, primary_display_idx)) => {
                    // A separate primary lookup here could race with display hot-plug.
                    self.display_idx = primary_display_idx;
                    pi.displays = displays;
                    pi.current_display = self.display_idx as _;
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    {
                        pi.resolutions = Some(SupportedResolutions {
                            resolutions: pi
                                .displays
                                .get(self.display_idx)
                                .map(|d| crate::platform::resolutions(&d.name))
                                .unwrap_or(vec![]),
                            ..Default::default()
                        })
                        .into();
                    }
                    res.set_peer_info(pi);
                    sub_service = true;

                    #[cfg(target_os = "linux")]
                    {
                        // use rdp_input when uinput is not available in wayland. Ex: flatpak
                        if input_service::wayland_use_rdp_input() {
                            let _ = setup_rdp_input().await;
                        }
                    }
                }
            }
            self.on_remote_authorized();
        }
        if !self.enroll_trusted_device(&mut res).await {
            return false;
        }
        let mut msg_out = Message::new();
        msg_out.set_login_response(res);
        self.send(msg_out).await;
        self.update_scoped_login_options().await;
        if let Some((dir, show_hidden)) = self.file_transfer.clone() {
            self.keyboard = false;
            let is_existing_dir = !dir.is_empty() && std::path::Path::new(&dir).is_dir();
            #[cfg(target_os = "android")]
            let is_existing_dir = is_existing_dir || fs::android::is_path(std::path::Path::new(&dir));
            #[cfg(target_os = "android")]
            let is_allowed_dir =
                is_existing_dir && crate::common::is_peer_path_allowed_async(&dir, false).await;
            #[cfg(not(target_os = "android"))]
            let is_allowed_dir =
                is_existing_dir && crate::common::is_peer_path_allowed(&dir, false);
            #[cfg(target_os = "android")]
            if is_existing_dir && !is_allowed_dir {
                log::warn!(
                    "Use the default file-transfer location because access to the initial directory was denied: {}",
                    dir
                );
            }
            let dir = if is_allowed_dir { &dir } else { "" };
            if !wait_session_id_confirm {
                self.read_dir(dir, show_hidden);
            } else {
                self.delayed_read_dir = Some((dir.to_owned(), show_hidden));
            }
        } else if self.terminal {
            self.keyboard = false;
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            self.init_terminal_service().await;
        } else if self.view_camera {
            if !wait_session_id_confirm {
                self.try_sub_camera_displays();
            }
            self.keyboard = false;
            self.send_permission(Permission::Keyboard, false).await;
        } else if sub_service {
            if self.kapi_join_mode.is_view_only() {
                self.send_permission(Permission::Keyboard, false).await;
                self.send_permission(Permission::Clipboard, false).await;
                self.send_permission(Permission::File, false).await;
                self.send_permission(Permission::Restart, false).await;
                self.send_permission(Permission::BlockInput, false).await;
                self.send_permission(Permission::PrivacyMode, false).await;
            }
            if !wait_session_id_confirm {
                // Apply host Privacy Guard BEFORE subscribing monitor services so privacy_mode_conn_id
                // and macOS ScreenCaptureKit hooks are latched before the first capturer starts
                // (preventing an immediate initial SWITCH storm and ensuring zero unshielded frame).
                if !self.apply_kapi_privacy_guard_on_connect().await {
                    return false;
                }
                if !privacy_mode::is_in_privacy_mode()
                    || privacy_mode::is_privacy_participant(self.inner.id())
                {
                    self.try_sub_monitor_services();
                    if self.kapi_takeover_occurred {
                        self.force_refresh_video_display(None);
                    }
                }
                self.spawn_kapi_auto_unlock(true);
                self.spawn_active_session_open();
            } else if auth_conn_type == AuthConnType::Remote {
                self.spawn_active_session_open();
            }
        } else if auth_conn_type == AuthConnType::Remote {
            self.spawn_active_session_open();
        }
        true
    }

    /// Checks whether a newer same-session sibling or KapiDesk takeover successor is live,
    /// atomically handing off `PRIVACY_MODE` and `AUTO_UNLOCKED_CONN_IDS` if so.
    fn is_superseded_by_newer_remote_or_handoff(&mut self) -> bool {
        let handed_off = privacy_mode::transfer_privacy_to_latest_session_remote(
            self.inner.id(),
            &self.session_key(),
            false,
        )
        .is_some()
            || privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                self.inner.id(),
                self.kapi_actor_user_id.as_deref(),
                self.kapi_ticket_scope.as_deref(),
                None,
                false,
            )
            .is_some()
            || raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                self.inner.id(),
                &self.session_key(),
                false,
            )
            .is_some()
            || raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                self.inner.id(),
                self.kapi_actor_user_id.as_deref(),
                self.kapi_ticket_scope.as_deref(),
                None,
                false,
            )
            .is_some()
            || self.kapi_superseded_by_takeover
            || raii::AuthedConnID::has_kapi_takeover_successor(
                self.inner.id(),
                self.kapi_actor_user_id.as_deref(),
                self.kapi_ticket_scope.as_deref(),
            );
        if handed_off {
            self.kapi_privacy_guard_active = false;
        }
        handed_off
    }

    // A superseded connection or an unconfirmed macOS shield must not subscribe to video.
    async fn apply_kapi_privacy_guard_on_connect(&mut self) -> bool {
        if !self.is_authed_remote_conn() {
            return true;
        }
        if !privacy_mode::is_privacy_mode_supported() {
            return !cfg!(target_os = "macos")
                || !crate::kapi_privacy_guard::is_privacy_guard_enabled();
        }
        if !crate::kapi_privacy_guard::is_privacy_guard_enabled() {
            // If manual Privacy Mode was inherited during a KapiDesk takeover or shared via
            // co-connect (with host Privacy Guard OFF), sync silent PrvOnSucceeded so the
            // client UI accurately reflects the active blackout and can toggle it off normally.
            if self.kapi_takeover_occurred {
                let _ = privacy_mode::transfer_privacy_from_displaced_kapi_takeover_remote(
                    self.inner.id(),
                    self.kapi_actor_user_id.as_deref(),
                    self.kapi_ticket_scope.as_deref(),
                );
            }
            if privacy_mode::is_privacy_participant(self.inner.id()) {
                let active_impl = privacy_mode::get_cur_impl_key()
                    .unwrap_or_else(|| privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone());
                self.send(crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvOnSucceeded,
                    crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                    active_impl,
                ))
                .await;
            }
            return true;
        }
        // Never allow an older superseded connection to steal Privacy Mode backwards from,
        // close, or stream alongside a newer live same-session sibling or takeover successor.
        if !self.kapi_join_mode.is_co_connect() && self.is_superseded_by_newer_remote_or_handoff()
        {
            return false;
        }

        // Host-enforced Privacy Guard ignores client-permission `self.privacy_mode`
        // (e.g. view-only or remote strategy `enable-privacy-mode=N`) and uses the
        // host's real platform implementation without popping a 3s client modal.
        // Enable Privacy Mode BEFORE waking the display whenever possible to avoid
        // any brief wake flash; if displays were asleep with 0 online outputs, wake
        // once and retry immediately.
        let transferred = privacy_mode::is_privacy_participant(self.inner.id())
            || privacy_mode::transfer_privacy_from_older_session_remote(
                self.inner.id(),
                &self.session_key(),
            )
            || (self.kapi_takeover_occurred
                && privacy_mode::transfer_privacy_from_displaced_kapi_takeover_remote(
                    self.inner.id(),
                    self.kapi_actor_user_id.as_deref(),
                    self.kapi_ticket_scope.as_deref(),
                ));
        #[cfg(target_os = "macos")]
        let mut preemptively_blacked_out = false;
        if !transferred {
            if self.is_superseded_by_newer_remote_or_handoff() {
                return false;
            }
            let impl_key = privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone();
            let first_res = privacy_mode::turn_on_privacy(&impl_key, self.inner.id()).await;
            if matches!(first_res, Some(Ok(true))) {
                crate::kapi_privacy_guard::wake_display();
            } else {
                crate::kapi_privacy_guard::wake_display();
                tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                if !self.is_superseded_by_newer_remote_or_handoff() {
                    if let Some(Err(e)) =
                        privacy_mode::turn_on_privacy(&impl_key, self.inner.id()).await
                    {
                        log::error!(
                            "#{} Privacy Guard failed to enable privacy mode: {}",
                            self.inner.id(),
                            e
                        );
                    }
                }
            }
            // If a newer connection arrived while `turn_on_privacy` was running,
            // atomically transfer ownership / auto-unlocked mark and abort this superseded conn.
            if self.is_superseded_by_newer_remote_or_handoff() {
                return false;
            }
        } else {
            #[cfg(target_os = "macos")]
            let mut need_post_wake_settle = false;
            #[cfg(target_os = "macos")]
            {
                let locked_now = crate::kapi_privacy_guard::is_screen_locked_fast();
                let within_lock_settle = crate::kapi_privacy_guard::recent_lock_on_close_elapsed()
                    .map_or(false, |e| e < crate::kapi_privacy_guard::LOCK_ON_CLOSE_SETTLE_WINDOW);
                if locked_now || within_lock_settle {
                    let cur_epoch = crate::kapi_privacy_guard::current_privacy_mode_epoch();
                    if cur_epoch != 0
                        && privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id())
                    {
                        // Do NOT schedule 250ms wallpaper recovery until Lock Screen is actually
                        // confirmed (`locked_now`), otherwise the poll could re-enable Wallpaper
                        // Mode and lift Gamma blackout before `SACLockScreenImmediate` finishes.
                        let schedule_upgrade = locked_now;
                        let ok = tokio::task::spawn_blocking(move || {
                            crate::kapi_privacy_guard::ensure_blackout_for_lock_screen(
                                cur_epoch,
                                schedule_upgrade,
                            )
                        })
                        .await
                        .unwrap_or(false);
                        if ok && !locked_now {
                            preemptively_blacked_out = true;
                        } else if !ok {
                            need_post_wake_settle = true;
                        }
                    }
                }
            }
            crate::kapi_privacy_guard::wake_display();
            #[cfg(target_os = "macos")]
            if need_post_wake_settle {
                tokio::time::sleep(std::time::Duration::from_millis(150)).await;
            }
        }
        let privacy_active_for_me = privacy_mode::is_privacy_participant(self.inner.id());
        self.kapi_privacy_guard_active = privacy_active_for_me;
        #[cfg(target_os = "macos")]
        let initial_epoch = if privacy_active_for_me {
            let ep = crate::kapi_privacy_guard::current_privacy_mode_epoch();
            if privacy_mode::is_privacy_participant(self.inner.id()) {
                ep
            } else {
                0
            }
        } else {
            0
        };
        if privacy_active_for_me {
            if !self.kapi_join_mode.is_co_connect()
                && self.is_superseded_by_newer_remote_or_handoff()
            {
                return false;
            }
            if privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id()) {
                privacy_mode::close_other_remote_connections_for_privacy(self.inner.id());
            }
            let active_impl = privacy_mode::get_cur_impl_key()
                .unwrap_or_else(|| privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone());
            self.send(crate::common::make_privacy_mode_msg_with_details(
                back_notification::PrivacyModeState::PrvOnSucceeded,
                crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                active_impl,
            ))
            .await;
        } else if !self.kapi_join_mode.is_co_connect()
            && self.is_superseded_by_newer_remote_or_handoff()
        {
            return false;
        }

        #[cfg(target_os = "macos")]
        {
            let conn_id = self.inner.id();
            if !privacy_active_for_me || initial_epoch == 0 {
                return false;
            }

            if still_owns_initial_epoch(conn_id, initial_epoch) {
                // If we just called `SACLockScreenImmediate` on a previous disconnect (<1.2s ago)
                // and macOS hasn't finished flipping `CGSSessionScreenIsLocked` to true yet, wait
                // briefly so a rapid reconnect neither skips auto-unlock nor leaves Wallpaper Mode
                // active without Gamma blackout when Lock Screen arrives.
                if !crate::kapi_privacy_guard::is_screen_locked_fast() {
                    if let Some(elapsed) = crate::kapi_privacy_guard::recent_lock_on_close_elapsed()
                    {
                        if elapsed < crate::kapi_privacy_guard::LOCK_ON_CLOSE_SETTLE_WINDOW {
                            if !preemptively_blacked_out {
                                let ep = initial_epoch;
                                let ok = tokio::task::spawn_blocking(move || {
                                    crate::kapi_privacy_guard::ensure_blackout_for_lock_screen(
                                        ep, false,
                                    )
                                })
                                .await
                                .unwrap_or(false);
                                if !ok {
                                    return false;
                                }
                                preemptively_blacked_out = true;
                            }
                            for _ in 0..12 {
                                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                                if !still_owns_initial_epoch(conn_id, initial_epoch)
                                    || crate::kapi_privacy_guard::is_screen_locked_fast()
                                {
                                    break;
                                }
                            }
                        }
                    }
                }

                // Re-enforce Gamma blackout whenever Lock Screen is active (even if auto-unlock
                // is disabled), because user-session wallpaper overlays cannot cover loginwindow.
                let mut lock_screen_blacked_out = false;
                if still_owns_initial_epoch(conn_id, initial_epoch) {
                    if crate::kapi_privacy_guard::is_screen_locked_fast() {
                        let ep = initial_epoch;
                        lock_screen_blacked_out = tokio::task::spawn_blocking(move || {
                            crate::kapi_privacy_guard::ensure_blackout_for_lock_screen(ep, true)
                        })
                        .await
                        .unwrap_or(false);
                        if !lock_screen_blacked_out {
                            log::error!(
                                "#{} Privacy Guard failed to ensure Gamma blackout on Lock Screen (epoch={}); refusing video",
                                conn_id,
                                initial_epoch
                            );
                            return false;
                        }
                    } else if preemptively_blacked_out {
                        let remaining_ms = crate::kapi_privacy_guard::recent_lock_on_close_elapsed()
                            .map(|e| {
                                crate::kapi_privacy_guard::LOCK_ON_CLOSE_SETTLE_WINDOW
                                    .saturating_sub(e)
                                    .as_millis()
                                    .min(1200) as u32
                            })
                            .unwrap_or(0)
                            .max(300);
                        crate::kapi_privacy_guard::resume_wallpaper_upgrade_if_unlocked(
                            initial_epoch,
                            remaining_ms,
                        );
                    }
                } else if preemptively_blacked_out
                    && !crate::kapi_privacy_guard::is_screen_locked_fast()
                    && crate::kapi_privacy_guard::current_privacy_mode_epoch() == initial_epoch
                {
                    let remaining_ms = crate::kapi_privacy_guard::recent_lock_on_close_elapsed()
                        .map(|e| {
                            crate::kapi_privacy_guard::LOCK_ON_CLOSE_SETTLE_WINDOW
                                .saturating_sub(e)
                                .as_millis()
                                .min(1200) as u32
                        })
                        .unwrap_or(0)
                        .max(300);
                    crate::kapi_privacy_guard::resume_wallpaper_upgrade_if_unlocked(
                        initial_epoch,
                        remaining_ms,
                    );
                }

                // Check the Keychain only on the worker. Arm both latches here so a close
                // or handover during the lookup already sees a pending lock obligation.
                if lock_screen_blacked_out
                    && still_owns_initial_epoch(conn_id, initial_epoch)
                    && self.kapi_ticket_scope.as_deref() == Some("owner")
                    && crate::kapi_privacy_guard::is_auto_unlock_enabled()
                    && !crate::platform::is_prelogin()
                {
                    let already_auto_unlocked =
                        crate::kapi_privacy_guard::is_session_auto_unlocked(conn_id);
                    crate::kapi_privacy_guard::mark_session_auto_unlocked(conn_id);
                    crate::kapi_privacy_guard::begin_epoch_auto_unlock(initial_epoch);
                    self.pending_auto_unlock = Some(PendingAutoUnlock {
                        conn_id,
                        disconnected: self.disconnected.clone(),
                        initial_epoch,
                        already_auto_unlocked,
                        session_key: self.session_key(),
                        actor_id: self.kapi_actor_user_id.clone(),
                        actor_scope: self.kapi_ticket_scope.clone(),
                    });
                }
            }
        }
        if self.is_superseded_by_newer_remote_or_handoff() {
            return false;
        }
        #[cfg(target_os = "macos")]
        if !privacy_mode::is_privacy_participant(self.inner.id())
            || crate::kapi_privacy_guard::current_privacy_mode_epoch() != initial_epoch
        {
            return false;
        }
        true
    }

    #[inline]
    pub(super) fn is_stream_secured(&self) -> bool {
        self.stream.is_secured() || self.delegated_webrtc_secured
    }

    #[cfg(not(any(windows, target_os = "macos")))]
    fn spawn_kapi_auto_unlock(&self, _allow_prompt: bool) {}

    #[cfg(any(windows, target_os = "macos"))]
    fn can_send_auto_unlock_state(&self) -> bool {
        self.is_stream_secured()
            && self.is_authed_remote_conn()
            && self.kapi_ticket_scope.as_deref() == Some("owner")
            && self.peer_keyboard_enabled()
    }

    #[cfg(any(windows, target_os = "macos"))]
    fn queue_auto_unlock_state(tx: &Sender, state: KapiRemoteAutoUnlockState) {
        let mut misc = Misc::new();
        misc.set_kapi_auto_unlock_state(state);
        let mut msg = Message::new();
        msg.set_misc(misc);
        if tx.send((Instant::now(), Arc::new(msg))).is_err() {
            log::trace!("Auto-unlock state receiver closed");
        }
    }

    #[cfg(windows)]
    fn spawn_kapi_auto_unlock(&self, _allow_prompt: bool) {
        let Some(tx) = self.inner.tx.as_ref() else {
            return;
        };
        if !tx.is_closed()
            && self.can_send_auto_unlock_state()
            && raii::AuthedConnID::is_conn_live_remote(self.inner.id())
        {
            // Windows has no unlock provider yet. Explicitly report supported=false.
            Self::queue_auto_unlock_state(tx, KapiRemoteAutoUnlockState::default());
        }
    }

    #[cfg(target_os = "macos")]
    fn spawn_kapi_auto_unlock(&mut self, allow_prompt: bool) {
        let pending = self.pending_auto_unlock.take();
        let send_state = self.can_send_auto_unlock_state();
        if pending.is_none() && !send_state {
            return;
        }
        let Some(tx) = self.inner.tx.clone() else {
            return;
        };
        // Coalesce repeat queries while a Keychain lookup is already in flight.
        let Ok(permit) = self.auto_unlock_tasks.clone().try_acquire_owned() else {
            return;
        };
        let conn_id = self.inner.id();
        let disconnected = self.disconnected.clone();
        tokio::task::spawn_blocking(move || {
            let live =
                || auto_unlock_connection_live(conn_id, &tx, permit.semaphore(), &disconnected);
            let epoch = pending.as_ref().map(|p| p.initial_epoch);
            let failure = pending.and_then(|p| p.run(live));
            let current =
                || live() && epoch.map_or(true, |ep| still_owns_initial_epoch(conn_id, ep));
            if !current() {
                return;
            }
            if let Some(details) = failure {
                let msg = crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvStateUnknown,
                    details.to_owned(),
                    String::new(),
                );
                if tx.send((Instant::now(), Arc::new(msg))).is_err() {
                    return;
                }
            }
            if !send_state {
                return;
            }
            let screen_locked = crate::kapi_privacy_guard::is_screen_locked_fast();
            let is_prelogin = crate::platform::is_prelogin();
            let auto_unlock_configured = crate::kapi_privacy_guard::is_auto_unlock_enabled()
                && crate::kapi_privacy_guard::has_auto_unlock_password();
            let os_username = crate::kapi_privacy_guard::current_console_username();
            let (prompt_recommended, prompt_reason) = if allow_prompt {
                crate::kapi_privacy_guard::compute_remote_auto_unlock_prompt(
                    true,
                    screen_locked,
                    is_prelogin,
                    auto_unlock_configured,
                    failure.is_some(),
                )
            } else {
                (false, "")
            };
            let state = KapiRemoteAutoUnlockState {
                supported: true,
                screen_locked,
                auto_unlock_configured,
                is_prelogin,
                os_username,
                prompt_recommended,
                prompt_reason: prompt_reason.to_owned(),
                ..Default::default()
            };
            if current() {
                Self::queue_auto_unlock_state(&tx, state);
            }
        });
    }

    async fn fetch_kapi_remote_auto_unlock_live_status() -> (bool, bool) {
        tokio::task::spawn_blocking(|| {
            let locked = crate::kapi_privacy_guard::is_screen_locked_fast();
            let configured = crate::kapi_privacy_guard::is_auto_unlock_enabled()
                && crate::kapi_privacy_guard::has_auto_unlock_password();
            (locked, configured)
        })
        .await
        .unwrap_or((false, false))
    }

    async fn send_kapi_remote_auto_unlock_enroll_response(
        &mut self,
        resp: KapiRemoteAutoUnlockEnrollResponse,
    ) {
        let mut misc = Misc::new();
        misc.set_kapi_auto_unlock_enroll_response(resp);
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.send(msg).await;
    }

    fn zeroize_kapi_unlock_secrets(msg: &mut Message) {
        if let Some(message::Union::Misc(misc)) = &mut msg.union {
            if let Some(misc::Union::KapiAutoUnlockEnrollRequest(req)) = &mut misc.union {
                crate::kapi_privacy_guard::zeroize_string_bytes(&mut req.password);
            }
        }
    }

    async fn handle_kapi_remote_auto_unlock_enroll(
        &mut self,
        req: &mut KapiRemoteAutoUnlockEnrollRequest,
    ) {
        let request_id =
            crate::kapi_privacy_guard::sanitize_remote_auto_unlock_request_id(&req.request_id);
        let requested_username = std::mem::take(&mut req.username);
        let password =
            crate::kapi_privacy_guard::ZeroizingPassword::new(std::mem::take(&mut req.password));
        let save_to_host = req.save_to_host;
        let unlock_now = req.unlock_now;

        // Check cheap in-memory platform / encryption / owner-scope gates FIRST before
        // spawning external OS subprocesses (`is_prelogin`).
        if let Err(err_code) = crate::kapi_privacy_guard::evaluate_remote_auto_unlock_access(
            crate::kapi_privacy_guard::is_remote_auto_unlock_supported_platform(),
            self.is_stream_secured(),
            self.is_authed_remote_conn(),
            self.kapi_ticket_scope.as_deref(),
            self.peer_keyboard_enabled(),
            false,
        ) {
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: err_code.to_owned(),
                has_live_state: false,
                ..Default::default()
            })
            .await;
            return;
        }

        let is_prelogin = tokio::task::spawn_blocking(crate::platform::is_prelogin)
            .await
            .unwrap_or(false);
        if let Err(err_code) = crate::kapi_privacy_guard::evaluate_remote_auto_unlock_access(
            true,
            true,
            true,
            Some("owner"),
            true,
            is_prelogin,
        ) {
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: err_code.to_owned(),
                has_live_state: false,
                ..Default::default()
            })
            .await;
            return;
        }

        if let Err(err_code) =
            crate::kapi_privacy_guard::validate_remote_auto_unlock_password(password.as_str())
        {
            let (screen_locked, auto_unlock_configured) =
                Self::fetch_kapi_remote_auto_unlock_live_status().await;
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: err_code.to_owned(),
                screen_locked,
                auto_unlock_configured,
                has_live_state: true,
                ..Default::default()
            })
            .await;
            return;
        }

        let host_username =
            tokio::task::spawn_blocking(crate::kapi_privacy_guard::current_console_username)
                .await
                .unwrap_or_default();
        if let Err(err_code) = crate::kapi_privacy_guard::validate_remote_auto_unlock_username(
            &requested_username,
            &host_username,
        ) {
            let (screen_locked, auto_unlock_configured) =
                Self::fetch_kapi_remote_auto_unlock_live_status().await;
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: err_code.to_owned(),
                screen_locked,
                auto_unlock_configured,
                has_live_state: true,
                ..Default::default()
            })
            .await;
            return;
        }

        if !save_to_host && (!unlock_now || !crate::kapi_privacy_guard::is_screen_locked_fast()) {
            let (screen_locked, auto_unlock_configured) =
                Self::fetch_kapi_remote_auto_unlock_live_status().await;
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_NOT_LOCKED.to_owned(),
                screen_locked,
                auto_unlock_configured,
                has_live_state: true,
                ..Default::default()
            })
            .await;
            return;
        }

        // Atomically serialize rate-limit check, Keychain snapshot, OpenDirectory verify/store,
        // and failure recording so concurrent requests cannot bypass brute-force throttling.
        let verify_pwd = crate::kapi_privacy_guard::ZeroizingPassword::new(
            password.as_str().to_owned(),
        );
        let (had_password_before, verify_res) = tokio::task::spawn_blocking(move || {
            let out = crate::kapi_privacy_guard::verify_remote_auto_unlock_credential_rate_limited(
                verify_pwd.as_str(),
                save_to_host,
            );
            drop(verify_pwd);
            out
        })
        .await
        .unwrap_or((
            false,
            Err(crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_OD_VERIFY_FAILED),
        ));

        if let Err(err_code) = verify_res {
            let (screen_locked, auto_unlock_configured) =
                Self::fetch_kapi_remote_auto_unlock_live_status().await;
            self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
                request_id,
                ok: false,
                error_code: err_code.to_owned(),
                screen_locked,
                auto_unlock_configured,
                has_live_state: true,
                ..Default::default()
            })
            .await;
            return;
        }

        let mut saved_to_host = false;
        if save_to_host {
            let cfg_res = tokio::task::spawn_blocking(move || {
                let res = crate::kapi_privacy_guard::persist_remote_auto_unlock_host_config();
                if res.is_err() && !had_password_before {
                    // Roll back newly enrolled Keychain item if host policy/persistence refused config sync.
                    let _ = crate::kapi_privacy_guard::clear_auto_unlock_password();
                }
                res
            })
            .await
            .unwrap_or_else(|e| {
                Err(hbb_common::anyhow::anyhow!(
                    "config persist join error: {}",
                    e
                ))
            });
            if let Err(e) = cfg_res {
                log::error!(
                    "#{} Failed to persist remote auto-unlock config on host: {}",
                    self.inner.id(),
                    e
                );
                let (screen_locked, auto_unlock_configured) =
                    Self::fetch_kapi_remote_auto_unlock_live_status().await;
                self.send_kapi_remote_auto_unlock_enroll_response(
                    KapiRemoteAutoUnlockEnrollResponse {
                        request_id,
                        ok: false,
                        error_code: crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_CONFIG_SYNC_FAILED
                            .to_owned(),
                        saved_to_host: false,
                        screen_locked,
                        auto_unlock_configured,
                        has_live_state: true,
                        ..Default::default()
                    },
                )
                .await;
                return;
            }
            saved_to_host = true;
        }

        #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
        let mut unlocked = false;
        #[cfg_attr(not(target_os = "macos"), allow(unused_mut))]
        let mut error_code = String::new();

        #[cfg(target_os = "macos")]
        if unlock_now && crate::kapi_privacy_guard::is_screen_locked_fast() {
            let conn_id = self.inner.id();
            let session_key = self.session_key();
            if self.is_superseded_by_newer_remote_or_handoff() {
                let (screen_locked, auto_unlock_configured) =
                    Self::fetch_kapi_remote_auto_unlock_live_status().await;
                self.send_kapi_remote_auto_unlock_enroll_response(
                    KapiRemoteAutoUnlockEnrollResponse {
                        request_id,
                        ok: false,
                        error_code: crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_SUPERSEDED_SESSION
                            .to_owned(),
                        saved_to_host,
                        unlocked: false,
                        screen_locked,
                        auto_unlock_configured,
                        has_live_state: true,
                        ..Default::default()
                    },
                )
                .await;
                return;
            }

            // Fail-closed: if save_to_host enabled Privacy Guard, or host Privacy Guard is ON,
            // OR this session already owns manual Privacy Mode, enforce physical blackout and
            // epoch-level auto-unlock latching before injecting keystrokes.
            let require_privacy_shield = save_to_host
                || crate::kapi_privacy_guard::is_privacy_guard_enabled()
                || privacy_mode::get_privacy_mode_conn_id() == Some(conn_id);
            let mut unlock_epoch = 0u64;
            let mut shield_ready = !require_privacy_shield;
            let mut superseded_during_shield = false;

            if require_privacy_shield {
                if privacy_mode::get_privacy_mode_conn_id() != Some(conn_id)
                    && privacy_mode::is_privacy_mode_supported()
                {
                    let impl_key = privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone();
                    let first_res = privacy_mode::turn_on_privacy(&impl_key, conn_id).await;
                    if !matches!(first_res, Some(Ok(true))) {
                        crate::kapi_privacy_guard::wake_display();
                        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                        if !self.is_superseded_by_newer_remote_or_handoff() {
                            let _ = privacy_mode::turn_on_privacy(&impl_key, conn_id).await;
                        }
                    }
                    // Handover guard: NEVER call close_other_remote_connections_for_privacy
                    // if a newer same-session reconnect or KapiDesk takeover arrived while turning on privacy mode.
                    if self.is_superseded_by_newer_remote_or_handoff() {
                        superseded_during_shield = true;
                    } else if privacy_mode::get_privacy_mode_conn_id() == Some(conn_id) {
                        self.kapi_privacy_guard_active = true;
                        privacy_mode::close_other_remote_connections_for_privacy(conn_id);
                        let active_impl = privacy_mode::get_cur_impl_key()
                            .unwrap_or_else(|| privacy_mode::DEFAULT_PRIVACY_MODE_IMPL.clone());
                        self.send(crate::common::make_privacy_mode_msg_with_details(
                            back_notification::PrivacyModeState::PrvOnSucceeded,
                            crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                            active_impl,
                        ))
                        .await;
                    }
                }
                if !superseded_during_shield
                    && privacy_mode::is_in_privacy_mode()
                    && privacy_mode::get_privacy_mode_conn_id() == Some(conn_id)
                {
                    let ep = crate::kapi_privacy_guard::current_privacy_mode_epoch();
                    if ep != 0 {
                        let mut blackout_ok = tokio::task::spawn_blocking(move || {
                            crate::kapi_privacy_guard::ensure_blackout_for_lock_screen(ep, true)
                        })
                        .await
                        .unwrap_or(false);
                        // Sleeping displays (0 online outputs) may need a wake + settle retry.
                        if !blackout_ok {
                            crate::kapi_privacy_guard::wake_display();
                            tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                            if privacy_mode::get_privacy_mode_conn_id() == Some(conn_id)
                                && crate::kapi_privacy_guard::current_privacy_mode_epoch() == ep
                            {
                                blackout_ok = tokio::task::spawn_blocking(move || {
                                    crate::kapi_privacy_guard::ensure_blackout_for_lock_screen(
                                        ep, true,
                                    )
                                })
                                .await
                                .unwrap_or(false);
                            }
                        }
                        if blackout_ok
                            && privacy_mode::get_privacy_mode_conn_id() == Some(conn_id)
                            && crate::kapi_privacy_guard::current_privacy_mode_epoch() == ep
                        {
                            unlock_epoch = ep;
                            shield_ready = true;
                        }
                    }
                }
            }

            if superseded_during_shield {
                error_code =
                    crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_SUPERSEDED_SESSION.to_owned();
            } else if !shield_ready {
                error_code =
                    crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_PRIVACY_SHIELD_FAILED.to_owned();
            } else {
                let pre_key_delay_ms =
                    crate::kapi_privacy_guard::compute_auto_unlock_pre_key_delay_ms(
                        crate::kapi_privacy_guard::recent_lock_on_close_elapsed(),
                    );
                let already_auto_unlocked =
                    crate::kapi_privacy_guard::is_session_auto_unlocked(conn_id);
                // Always latch session_auto_unlocked BEFORE posting Return so `kapi-privacy-lock-on-exit=Y`
                // and any subsequent Privacy Mode activation remain fail-closed even for one-shot unlocks.
                crate::kapi_privacy_guard::mark_session_auto_unlocked(conn_id);
                if require_privacy_shield {
                    crate::kapi_privacy_guard::begin_epoch_auto_unlock(unlock_epoch);
                }

                let still_valid = !require_privacy_shield
                    || (unlock_epoch != 0
                        && privacy_mode::is_in_privacy_mode()
                        && privacy_mode::get_privacy_mode_conn_id() == Some(conn_id)
                        && crate::kapi_privacy_guard::current_privacy_mode_epoch() == unlock_epoch);

                let outcome = if !still_valid {
                    crate::kapi_privacy_guard::AutoUnlockOutcome::AbortedBeforeSubmit
                } else if save_to_host {
                    let ep = unlock_epoch;
                    tokio::task::spawn_blocking(move || {
                        crate::kapi_privacy_guard::perform_auto_unlock_from_keychain(
                            ep,
                            pre_key_delay_ms,
                        )
                    })
                    .await
                    .unwrap_or(crate::kapi_privacy_guard::AutoUnlockOutcome::AbortedAfterSubmit)
                } else {
                    let ep = unlock_epoch;
                    let unlock_pwd = crate::kapi_privacy_guard::ZeroizingPassword::new(
                        password.as_str().to_owned(),
                    );
                    tokio::task::spawn_blocking(move || {
                        let out = crate::kapi_privacy_guard::perform_one_shot_unlock_with_password(
                            ep,
                            require_privacy_shield,
                            unlock_pwd.as_str(),
                            pre_key_delay_ms,
                        );
                        drop(unlock_pwd);
                        out
                    })
                    .await
                    .unwrap_or(crate::kapi_privacy_guard::AutoUnlockOutcome::AbortedAfterSubmit)
                };

                let actor_id_opt = self.kapi_actor_user_id.as_deref();
                let actor_scope_opt = self.kapi_ticket_scope.as_deref();
                let propagate_session_auto_unlocked = |orig_conn_id: i32, sk: &SessionKey| {
                    if require_privacy_shield {
                        crate::kapi_privacy_guard::commit_epoch_auto_unlock(unlock_epoch);
                    }
                    if (!require_privacy_shield
                        || privacy_mode::get_privacy_mode_conn_id() != Some(orig_conn_id))
                        && (raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                            orig_conn_id,
                            sk,
                            true,
                        )
                        .is_some()
                            || raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                                orig_conn_id,
                                actor_id_opt,
                                actor_scope_opt,
                                None,
                                true,
                            )
                            .is_some())
                    {
                        return;
                    }
                    crate::kapi_privacy_guard::mark_session_auto_unlocked(orig_conn_id);
                };

                match outcome {
                    crate::kapi_privacy_guard::AutoUnlockOutcome::Unlocked => {
                        propagate_session_auto_unlocked(conn_id, &session_key);
                        unlocked = true;
                    }
                    crate::kapi_privacy_guard::AutoUnlockOutcome::SkippedNotLocked => {
                        if require_privacy_shield {
                            crate::kapi_privacy_guard::abort_epoch_auto_unlock(unlock_epoch);
                        }
                        if !already_auto_unlocked
                            && (!require_privacy_shield
                                || !crate::kapi_privacy_guard::epoch_has_submitted_auto_unlock(
                                    unlock_epoch,
                                ))
                        {
                            crate::kapi_privacy_guard::clear_session_auto_unlocked(conn_id);
                        }
                        unlocked = true;
                    }
                    crate::kapi_privacy_guard::AutoUnlockOutcome::FailedWrongOrBlocked
                    | crate::kapi_privacy_guard::AutoUnlockOutcome::AbortedAfterSubmit => {
                        propagate_session_auto_unlocked(conn_id, &session_key);
                        error_code =
                            crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_UNLOCK_TIMEOUT.to_owned();
                    }
                    crate::kapi_privacy_guard::AutoUnlockOutcome::CooldownActive => {
                        if require_privacy_shield {
                            crate::kapi_privacy_guard::abort_epoch_auto_unlock(unlock_epoch);
                        }
                        if !already_auto_unlocked
                            && (!require_privacy_shield
                                || !crate::kapi_privacy_guard::epoch_has_submitted_auto_unlock(
                                    unlock_epoch,
                                ))
                        {
                            crate::kapi_privacy_guard::clear_session_auto_unlocked(conn_id);
                        }
                        error_code =
                            crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_COOLDOWN_ACTIVE.to_owned();
                    }
                    crate::kapi_privacy_guard::AutoUnlockOutcome::AbortedBeforeSubmit => {
                        if require_privacy_shield {
                            crate::kapi_privacy_guard::abort_epoch_auto_unlock(unlock_epoch);
                        }
                        if !already_auto_unlocked
                            && (!require_privacy_shield
                                || !crate::kapi_privacy_guard::epoch_has_submitted_auto_unlock(
                                    unlock_epoch,
                                ))
                        {
                            crate::kapi_privacy_guard::clear_session_auto_unlocked(conn_id);
                        }
                        error_code = if require_privacy_shield {
                            crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_PRIVACY_SHIELD_FAILED
                                .to_owned()
                        } else {
                            crate::kapi_privacy_guard::ERR_REMOTE_UNLOCK_UNLOCK_TIMEOUT.to_owned()
                        };
                    }
                }

                if unlocked {
                    self.refresh_video_display(None);
                }
            }
        }

        drop(password);
        let (final_locked, final_configured) =
            Self::fetch_kapi_remote_auto_unlock_live_status().await;
        let ok = error_code.is_empty();
        self.send_kapi_remote_auto_unlock_enroll_response(KapiRemoteAutoUnlockEnrollResponse {
            request_id,
            ok,
            error_code,
            saved_to_host,
            unlocked,
            screen_locked: final_locked,
            auto_unlock_configured: final_configured,
            has_live_state: true,
            ..Default::default()
        })
        .await;
    }

    fn try_sub_camera_displays(&mut self) {
        if let Some(s) = self.server.upgrade() {
            let mut s = s.write().unwrap();

            s.try_add_primary_camera_service();
            s.add_camera_connection(self.inner.clone());
        }
    }

    #[inline]
    fn is_remote(&self) -> bool {
        self.file_transfer.is_none()
            && !self.is_port_forward()
            && !self.view_camera
            && !self.terminal
    }

    #[inline]
    fn is_port_forward(&self) -> bool {
        self.port_forward_socket.is_some() || self.port_forward_mux.is_some()
    }

    fn try_sub_monitor_services(&mut self) {
        let is_remote = self.is_remote();
        if is_remote && !self.services_subed {
            self.services_subed = true;
            if let Some(s) = self.server.upgrade() {
                let mut noperms = Vec::new();
                if !self.peer_keyboard_enabled() && !self.show_remote_cursor {
                    noperms.push(NAME_CURSOR);
                }
                if !self.show_remote_cursor {
                    noperms.push(NAME_POS);
                }
                if !self.follow_remote_window {
                    noperms.push(NAME_WINDOW_FOCUS);
                }
                if !self.can_sub_clipboard_service() {
                    noperms.push(super::clipboard_service::NAME);
                }
                #[cfg(feature = "unix-file-copy-paste")]
                if !self.can_sub_file_clipboard_service() {
                    noperms.push(super::clipboard_service::FILE_NAME);
                }
                if !self.audio_enabled() {
                    noperms.push(super::audio_service::NAME);
                }
                let mut s = s.write().unwrap();
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                let _h = try_start_record_cursor_pos();
                self.auto_disconnect_timer = Self::get_auto_disconenct_timer();
                s.try_add_monitor_service(self.display_idx);
                s.add_monitor_connection(self.inner.clone(), &noperms, self.display_idx);
            }
        }
    }

    #[cfg(windows)]
    fn handle_windows_specific_session(
        &mut self,
        pi: &mut PeerInfo,
        wait_session_id_confirm: &mut bool,
    ) {
        let sessions = crate::platform::get_available_sessions(true);
        if let Some(current_sid) = crate::platform::get_current_process_session_id() {
            if crate::platform::is_installed()
                && crate::platform::is_share_rdp()
                && raii::AuthedConnID::non_port_forward_conn_count() == 1
                && sessions.len() > 1
                && sessions.iter().any(|e| e.sid == current_sid)
                && get_version_number(&self.lr.version) >= get_version_number("1.2.4")
            {
                pi.windows_sessions = Some(WindowsSessions {
                    sessions,
                    current_sid,
                    ..Default::default()
                })
                .into();
                *wait_session_id_confirm = true;
            }
        }
    }

    fn on_remote_authorized(&self) {
        self.update_codec_on_login();
        #[cfg(any(target_os = "windows", target_os = "linux"))]
        if config::option2bool(
            "allow-remove-wallpaper",
            &Config::get_option("allow-remove-wallpaper"),
        ) {
            // multi connections set once
            let mut wallpaper = WALLPAPER_REMOVER.lock().unwrap();
            if wallpaper.is_none() {
                match crate::platform::WallPaperRemover::new() {
                    Ok(remover) => {
                        *wallpaper = Some(remover);
                    }
                    Err(e) => {
                        log::info!("create wallpaper remover failed: {:?}", e);
                    }
                }
            }
        }
    }

    fn peer_keyboard_enabled(&self) -> bool {
        self.keyboard && !self.disable_keyboard && !self.kapi_join_mode.is_view_only()
    }

    fn clipboard_enabled(&self) -> bool {
        self.clipboard && !self.disable_clipboard && !self.kapi_join_mode.is_view_only()
    }

    #[inline]
    fn can_sub_clipboard_service(&self) -> bool {
        self.clipboard_enabled()
            && self.peer_keyboard_enabled()
            && crate::get_builtin_option(keys::OPTION_ONE_WAY_CLIPBOARD_REDIRECTION) != "Y"
    }

    fn audio_enabled(&self) -> bool {
        self.audio && !self.disable_audio
    }

    #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
    fn file_transfer_enabled(&self) -> bool {
        self.file && self.enable_file_transfer && !self.kapi_join_mode.is_view_only()
    }

    #[cfg(feature = "unix-file-copy-paste")]
    fn can_sub_file_clipboard_service(&self) -> bool {
        self.clipboard_enabled()
            && self.file_transfer_enabled()
            && crate::get_builtin_option(keys::OPTION_ONE_WAY_FILE_TRANSFER) != "Y"
    }

    fn kapi_cm_peer_name(&self) -> String {
        format_kapi_cm_peer_name(&self.lr.my_name, &self.kapi_actor_name)
    }

    fn try_start_cm(&mut self, peer_id: String, name: String, authorized: bool) {
        #[cfg(target_os = "macos")]
        if !self.cm_ui_requested {
            // Only the click-only and empty/wrong-password branches await host approval.
            // A successful login can also be unauthorized while waiting for the peer's TOTP.
            let interactive_approval_required =
                !self.awaiting_2fa && password::approve_mode() != ApproveMode::Password;
            if !should_spawn_macos_cm_ipc(
                authorized,
                password::hide_cm(),
                interactive_approval_required,
            ) {
                return;
            }
        }
        if !authorized || !self.cm_login_sent_authorized {
            self.queue_cm_login(peer_id, name, authorized);
        }
        #[cfg(target_os = "macos")]
        self.try_start_cm_ipc();
    }

    fn queue_cm_login(&mut self, peer_id: String, name: String, authorized: bool) {
        if authorized {
            self.cm_login_sent_authorized = true;
        }
        #[cfg(target_os = "macos")]
        {
            self.cm_ui_requested = true;
        }
        let vo = self.kapi_join_mode.is_view_only();
        let login = ipc::Data::Login {
            id: self.inner.id(),
            is_file_transfer: self.file_transfer.is_some(),
            is_view_camera: self.view_camera,
            is_terminal: self.terminal,
            port_forward: self.port_forward_address.clone(),
            peer_id,
            name,
            avatar: self.lr.avatar.clone(),
            authorized,
            keyboard: self.keyboard && !vo,
            clipboard: self.clipboard && !vo,
            audio: self.audio,
            file: self.file && !vo,
            file_transfer_enabled: self.file && !vo,
            restart: self.restart && !vo,
            recording: self.recording,
            block_input: self.block_input && !vo,
            privacy_mode: self.privacy_mode && !vo,
            from_switch: self.from_switch,
        };
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        self.start_cm_ipc_para
            .lock()
            .unwrap()
            .queue_login(&self.tx_to_cm, login);
        #[cfg(any(target_os = "android", target_os = "ios"))]
        self.send_to_cm(login);
    }

    #[inline]
    fn send_to_cm(&mut self, data: ipc::Data) {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if matches!(data, ipc::Data::Close | ipc::Data::Disconnected) {
            // Publish the terminal message and the closed flag together to the IPC pump.
            let mut state = self.start_cm_ipc_para.lock().unwrap();
            state.closed = true;
            if state.active {
                self.tx_to_cm.send(data).ok();
            }
            return;
        }
        // Keep both IPC endpoints alive, without accumulating messages for an absent UI.
        #[cfg(target_os = "macos")]
        if !self.cm_ui_requested {
            return;
        }
        self.tx_to_cm.send(data).ok();
    }

    fn handle_port_forward_channel(&mut self, ch: PortForwardChannel) {
        let Some(mux) = self.port_forward_mux.as_mut() else {
            log::debug!("port forward channel frame on a non-multiplexed connection");
            return;
        };
        mux.handle(ch, || {
            Self::permission(keys::OPTION_ENABLE_TUNNEL, &self.control_permissions)
        });
    }

    #[cfg(target_os = "macos")]
    fn ensure_macos_cm_ipc_for_interactive_ui(&mut self) {
        if !self.cm_ui_requested || (self.authorized && !self.cm_login_sent_authorized) {
            self.queue_cm_login(
                self.lr.my_id.clone(),
                self.kapi_cm_peer_name(),
                self.authorized,
            );
        }
        self.try_start_cm_ipc();
    }

    #[inline]
    fn send_fs(&mut self, data: ipc::FS) {
        #[cfg(target_os = "macos")]
        {
            if self.unattended_fs.is_none() {
                let state = self.start_cm_ipc_para.lock().unwrap();
                if should_use_unattended_fs(false, &state) {
                    let replies = state.tx_from_cm.clone();
                    drop(state);
                    self.unattended_fs = Some(unattended_fs::Worker::start(replies));
                }
            }
            if let Some(worker) = &self.unattended_fs {
                return worker.send_fs(data);
            }
        }
        self.send_to_cm(ipc::Data::FS(data));
    }

    async fn send_login_error<T: std::string::ToString>(&mut self, err: T) {
        let mut msg_out = Message::new();
        let mut res = LoginResponse::new();
        res.set_error(err.to_string());
        res.trusted_device_v2_supported =
            self.lr.trusted_device_v2_supported && self.trusted_device.is_some();
        msg_out.set_login_response(res);
        self.send(msg_out).await;
    }

    async fn send_login_error_before_close<T: std::string::ToString>(&mut self, err: T) {
        let mut msg_out = Message::new();
        let mut res = LoginResponse::new();
        res.set_error(err.to_string());
        res.trusted_device_v2_supported =
            self.lr.trusted_device_v2_supported && self.trusted_device.is_some();
        msg_out.set_login_response(res);
        self.send_before_close(msg_out).await;
    }

    /// For the last message before the connection closes, so WebRTC and KCP get to deliver it.
    async fn send_before_close(&mut self, msg: Message) {
        #[cfg(target_os = "macos")]
        mark_disconnected(&self.disconnected);
        match self.stream.send(&msg).await {
            Ok(()) => self.sent_final_message = true,
            Err(err) => log::debug!("Failed to send the last message before closing: {err}"),
        }
    }

    #[inline]
    pub fn send_block_input_error(
        s: &Sender,
        state: back_notification::BlockInputState,
        details: String,
    ) {
        let mut misc = Misc::new();
        let mut back_notification = BackNotification {
            details,
            ..Default::default()
        };
        back_notification.set_block_input_state(state);
        misc.set_back_notification(back_notification);
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        s.send((Instant::now(), Arc::new(msg_out))).ok();
    }

    #[inline]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn input_mouse(
        &self,
        msg: MouseEvent,
        conn_id: i32,
        username: String,
        argb: u32,
        simulate: bool,
        show_cursor: bool,
    ) {
        self.tx_input
            .send(MessageInput::Mouse(InputMouse {
                msg,
                conn_id,
                username,
                argb,
                simulate,
                show_cursor,
            }))
            .ok();
    }

    #[inline]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn input_pointer(&self, msg: PointerDeviceEvent, conn_id: i32) {
        self.tx_input
            .send(MessageInput::Pointer((msg, conn_id)))
            .ok();
    }

    #[inline]
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn input_key(&self, msg: KeyEvent, press: bool) {
        // to-do: if is the legacy mode, and the key is function key "LockScreen".
        // Switch to the primary display.
        self.tx_input.send(MessageInput::Key((msg, press))).ok();
    }

    // Auto Login: the password and Return the client would otherwise type itself, typed only if a
    // check right before finds the logon or lock screen.
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    async fn type_auto_login_password(&self, password: String) {
        // A peer can send this at any rate, hence the throttled logs.
        let at_logon_screen = tokio::task::spawn_blocking(crate::platform::is_logon_screen)
            .await
            .unwrap_or_else(|e| {
                hbb_common::throttled_log!(
                    Duration::from_secs(60),
                    error,
                    "Failed to check the logon screen: {}",
                    e
                );
                false
            });
        if !at_logon_screen {
            hbb_common::throttled_log!(
                Duration::from_secs(60),
                info,
                "Auto login dropped, not at the logon or lock screen"
            );
            return;
        }
        let mut key_event = KeyEvent::new();
        key_event.mode = KeyboardMode::Legacy.into();
        key_event.press = true;
        key_event.set_seq(password);
        self.input_key(key_event.clone(), false);
        key_event.set_control_key(ControlKey::Return);
        CLICK_TIME.store(get_time(), Ordering::SeqCst);
        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
        self.input_key(key_event, true);
    }

    fn verify_h1(&self, h1: &[u8]) -> bool {
        let mut hasher2 = Sha256::new();
        hasher2.update(h1);
        hasher2.update(self.hash.challenge.as_bytes());
        // A normal `==` on slices may short-circuit on the first mismatch, which can leak how many leading
        // bytes matched via timing. In typical remote scenarios this is difficult to exploit due to network
        // jitter, changing challenges, and login attempt throttling, but a constant-time comparison here is
        // low-cost defensive programming.
        constant_time_eq(&hasher2.finalize()[..], &self.lr.password[..])
    }

    fn validate_password_plain(&self, password: &str) -> bool {
        if password.is_empty() {
            return false;
        }

        let mut hasher = Sha256::new();
        hasher.update(password.as_bytes());
        hasher.update(self.hash.salt.as_bytes());
        let h1_plain = hasher.finalize();
        self.verify_h1(&h1_plain[..])
    }

    fn validate_password_storage(&self, storage: &str) -> bool {
        if storage.is_empty() {
            return false;
        }

        // Use strict decode success to detect hashed storage.
        // If decode fails, treat as legacy plaintext storage for compatibility.
        if let Some(h1) = decode_permanent_password_h1_from_storage(storage) {
            return self.verify_h1(&h1[..]);
        }

        // Legacy plaintext storage path.
        self.validate_password_plain(storage)
    }

    fn validate_preset_password_storage(&self, storage: &str, salt: &str) -> bool {
        if salt.is_empty() {
            return self.validate_password_plain(storage);
        }
        let Some(h1) = decode_preset_password_h1_from_storage(storage) else {
            return false;
        };
        self.verify_h1(&h1[..])
    }

    // This is coarse brute-force protection for the current temporary password value.
    // We only care whether the active temporary password itself was presented correctly,
    // not whether later authorization steps succeed. A successful temporary-password
    // match clears this state immediately, and the counter also resets whenever the
    // temporary password changes or is rotated.
    fn check_update_temporary_password(&self, temporary_password_success: bool) {
        const MAX_CONSECUTIVE_FAILURES: i32 = 10;
        #[derive(Default)]
        struct State {
            password: String,
            failures: i32,
        }
        lazy_static::lazy_static! {
            static ref TEMPORARY_PASSWORD_FAILURES: Mutex<State> =
                Mutex::new(State::default());
        }

        if !password::temporary_enabled() {
            return;
        }

        let mut state = TEMPORARY_PASSWORD_FAILURES.lock().unwrap();
        let current_password = password::temporary_password();
        if current_password.is_empty() {
            return;
        }
        if state.password != current_password {
            state.password = current_password;
            state.failures = 0;
        }

        if temporary_password_success {
            state.failures = 0;
            return;
        }
        state.failures += 1;

        if state.failures < MAX_CONSECUTIVE_FAILURES {
            return;
        }

        password::update_temporary_password();
        let new_password = password::temporary_password();
        log::warn!(
            "Temporary password rotated after too many consecutive wrong attempts: failures={}, ip={}",
            state.failures,
            self.ip,
        );
        state.password = new_password.clone();
        state.failures = 0;
        drop(state);
        crate::server::notify_agent_temporary_password_rotated(&new_password);
    }

    fn validate_password(&mut self, allow_permanent_password: bool) -> bool {
        if password::temporary_enabled() {
            let password = password::temporary_password();
            if self.validate_password_plain(&password) {
                self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::TemporaryPassword);
                raii::AuthedConnID::update_or_insert_session(
                    self.session_key(),
                    Some(password),
                    Some(false),
                );
                self.check_update_temporary_password(true);
                return true;
            }
        }
        if password::permanent_enabled() || allow_permanent_password {
            let print_fallback = || {
                if allow_permanent_password && !password::permanent_enabled() {
                    log::info!("Permanent password accepted via logon-screen fallback");
                }
            };
            // Strictly check storage usability before auth so malformed encrypted/hash storage
            // cannot fall back to being accepted as legacy plaintext.
            let (local_storage, local_salt) =
                Config::get_local_permanent_password_storage_and_salt();
            if !local_storage.is_empty() {
                if local_permanent_password_storage_is_usable_for_auth(&local_storage, &local_salt)
                    && self.validate_password_storage(&local_storage)
                {
                    self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::PermanentPassword);
                    print_fallback();
                    return true;
                }
            } else {
                let (hard, salt) = Config::get_preset_password_storage_and_salt();
                if preset_permanent_password_storage_is_usable_for_auth(&hard, &salt)
                    && self.validate_preset_password_storage(&hard, &salt)
                {
                    self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::PermanentPassword);
                    print_fallback();
                    return true;
                }
            }
        }
        false
    }

    fn is_recent_session(&mut self, tfa: bool) -> bool {
        SESSIONS
            .lock()
            .unwrap()
            .retain(|_, s| s.last_recv_time.lock().unwrap().elapsed() < SESSION_TIMEOUT);
        let session = SESSIONS
            .lock()
            .unwrap()
            .get(&self.session_key())
            .map(|s| s.to_owned());
        // last_recv_time is a mutex variable shared with connection, can be updated lively.
        if let Some(session) = session {
            if !self.lr.password.is_empty()
                && (tfa && session.tfa
                    || !tfa && self.validate_password_plain(&session.random_password))
            {
                if tfa {
                    self.set_conn_audit_two_factor(ConnAuditTwoFactor::Totp);
                } else {
                    self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::TemporaryPassword);
                }
                log::info!("is recent session");
                return true;
            }
        }
        false
    }

    #[inline]
    pub fn is_permission_enabled_locally(enable_prefix_option: &str) -> bool {
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if let Some(enabled) = desktop_access_preset(&Config::get_option("access-mode")) {
            return enabled;
        }
        config::option2bool(
            enable_prefix_option,
            &Config::get_option(enable_prefix_option),
        )
    }

    fn permission(
        enable_prefix_option: &str,
        control_permissions: &Option<ControlPermissions>,
    ) -> bool {
        use hbb_common::rendezvous_proto::control_permissions::Permission;
        if let Some(control_permissions) = control_permissions {
            let permission = match enable_prefix_option {
                keys::OPTION_ENABLE_KEYBOARD => Some(Permission::keyboard),
                keys::OPTION_ENABLE_REMOTE_PRINTER => Some(Permission::remote_printer),
                keys::OPTION_ENABLE_CLIPBOARD => Some(Permission::clipboard),
                keys::OPTION_ENABLE_FILE_TRANSFER => Some(Permission::file),
                keys::OPTION_ENABLE_AUDIO => Some(Permission::audio),
                keys::OPTION_ENABLE_CAMERA => Some(Permission::camera),
                keys::OPTION_ENABLE_TERMINAL => Some(Permission::terminal),
                keys::OPTION_ENABLE_TUNNEL => Some(Permission::tunnel),
                keys::OPTION_ENABLE_REMOTE_RESTART => Some(Permission::restart),
                keys::OPTION_ENABLE_RECORD_SESSION => Some(Permission::recording),
                keys::OPTION_ENABLE_BLOCK_INPUT => Some(Permission::block_input),
                keys::OPTION_ENABLE_PRIVACY_MODE => Some(Permission::privacy_mode),
                _ => None,
            };
            if let Some(permission) = permission {
                if let Some(enabled) =
                    crate::get_control_permission(control_permissions.permissions, permission)
                {
                    return enabled;
                }
            }
        }
        Self::is_permission_enabled_locally(enable_prefix_option)
    }

    fn update_codec_on_login(&self) {
        use scrap::codec::{Encoder, EncodingUpdate::*};
        if let Some(o) = self.lr.clone().option.as_ref() {
            if let Some(q) = o.supported_decoding.clone().take() {
                Encoder::update(Update(self.inner.id(), q));
            } else {
                Encoder::update(NewOnlyVP9(self.inner.id()));
            }
        } else {
            Encoder::update(NewOnlyVP9(self.inner.id()));
        }
    }

    fn reset_session_scope_for_login(&mut self) {
        self.file_transfer = None;
        self.view_camera = false;
        self.terminal = false;
        self.port_forward_address.clear();
        self.terminal_persistent = false;
        self.kapi_ticket_scope = None;
        self.kapi_actor_user_id = None;
        self.kapi_actor_username.clear();
        self.kapi_actor_name.clear();
        self.kapi_force_takeover = false;
        self.kapi_join_mode = crate::kapi_takeover::JoinMode::Takeover;
        self.kapi_host_authorized = false;
    }

    // Approval and whitelist decisions must stay bound to the same controller identity and
    // session scope across authentication retries.
    fn login_scope_digest(lr: &LoginRequest) -> [u8; 32] {
        let mut hasher = Sha256::new();
        // Length-prefixed so adjacent fields cannot alias.
        let mut push = |bytes: &[u8]| {
            hasher.update((bytes.len() as u64).to_le_bytes());
            hasher.update(bytes);
        };
        push(lr.my_id.as_bytes());
        // Payloads are destructured exhaustively: a new field fails to compile until it is
        // either latched here or deliberately ignored.
        match lr.union.as_ref() {
            Some(login_request::Union::FileTransfer(ft)) => {
                let FileTransfer {
                    dir,
                    show_hidden,
                    special_fields: _,
                } = ft;
                push(b"file_transfer");
                push(dir.as_bytes());
                push(&[*show_hidden as u8]);
            }
            Some(login_request::Union::ViewCamera(vc)) => {
                let ViewCamera { special_fields: _ } = vc;
                push(b"view_camera");
            }
            Some(login_request::Union::Terminal(t)) => {
                let Terminal {
                    service_id,
                    special_fields: _,
                } = t;
                push(b"terminal");
                push(service_id.as_bytes());
            }
            Some(login_request::Union::PortForward(pf)) => {
                let PortForward {
                    host,
                    port,
                    multiplex,
                    special_fields: _,
                } = pf;
                push(b"port_forward");
                push(host.as_bytes());
                push(&port.to_le_bytes());
                push(&[*multiplex as u8]);
            }
            // Variants this build does not know execute as remote, so they latch as remote.
            None | Some(_) => push(b"remote"),
        }
        hasher.finalize().into()
    }

    // Logging only; security decisions compare digests.
    fn login_scope_kind(lr: &LoginRequest) -> &'static str {
        match lr.union.as_ref() {
            Some(login_request::Union::FileTransfer(_)) => "file_transfer",
            Some(login_request::Union::ViewCamera(_)) => "view_camera",
            Some(login_request::Union::Terminal(_)) => "terminal",
            Some(login_request::Union::PortForward(_)) => "port_forward",
            _ => "remote",
        }
    }

    async fn check_login_scope(&mut self, lr: &LoginRequest) -> bool {
        let requested = Self::login_scope_digest(lr);
        match self.login_scope {
            Some(initial) if initial != requested => {
                // self.lr still holds the first accepted request, whose scope is the latched one.
                log::warn!(
                    "Rejected login scope change: conn_id={}, initial={}, requested={}",
                    self.inner.id(),
                    Self::login_scope_kind(&self.lr),
                    Self::login_scope_kind(lr),
                );
                self.send_login_error_before_close("Connection not allowed")
                    .await;
                false
            }
            Some(_) => true,
            None => {
                self.login_scope = Some(requested);
                true
            }
        }
    }

    fn sync_connecting_conn_metadata(&self) {
        if let Some(c) = CONNECTING_CONNS.lock().unwrap().get_mut(&self.inner.id()) {
            c.update_metadata(
                &self.lr,
                self.kapi_join_mode,
                &self.kapi_actor_name,
                &self.kapi_actor_username,
            );
        }
    }

    async fn handle_login_request_without_validation(&mut self, lr: &LoginRequest) {
        self.lr = lr.clone();
        self.sync_connecting_conn_metadata();
        self.peer_argb = crate::str2color(&format!("{}{}", &lr.my_id, &lr.my_platform), 0xff);
        if let Some(o) = lr.option.as_ref() {
            self.options_in_login = Some(o.clone());
        }
        self.video_ack_required = lr.video_ack_required;
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn try_start_cm_ipc(&mut self) {
        if let Some(p) = StartCmIpcPara::take(&self.start_cm_ipc_para) {
            tokio::spawn(async move {
                #[cfg(windows)]
                let tx_from_cm_clone = p.tx_from_cm.clone();
                let mount_grace = Duration::from_millis(1200);
                let connection = connect_cm(&CM_READY_BARRIER).await;
                if let Err(err) = start_ipc(p, connection, mount_grace, &CM_READY_BARRIER).await {
                    hbb_common::throttled_log!(
                        Duration::from_secs(60),
                        warn,
                        "ipc to connection manager exit: {}",
                        err
                    );
                    // https://github.com/rustdesk/rustdesk-server-pro/discussions/382#discussioncomment-10525725, cm may start failed
                    #[cfg(windows)]
                    if !crate::platform::is_prelogin()
                        && !err.to_string().contains(crate::platform::EXPLORER_EXE)
                        && !crate::hbbs_http::sync::is_pro()
                    {
                        allow_err!(tx_from_cm_clone.send(Data::CmErr(err.to_string())));
                    }
                }
            });
            #[cfg(all(windows, feature = "flutter"))]
            std::thread::spawn(move || {
                if crate::is_server() && !crate::check_process("--tray", false) {
                    crate::platform::run_as_user(vec!["--tray"]).ok();
                }
            });
        }
    }

    async fn on_message(&mut self, mut msg: Message) -> bool {
        if let Some(message::Union::Misc(misc)) = &msg.union {
            // Move the CloseReason forward, as this message needs to be received when unauthorized, especially for kcp.
            if let Some(misc::Union::CloseReason(s)) = &misc.union {
                log::info!("receive close reason: {}", s);
                self.on_close("Peer close", true).await;
                raii::AuthedConnID::check_remove_session(self.inner.id(), self.session_key());
                return false;
            }
        }
        if self.authorized {
            if matches!(msg.union.as_ref(), Some(message::Union::LoginRequest(_))) {
                return true;
            }
            if let Some(message) = self.authorized_scope_violation(&msg) {
                Self::zeroize_kapi_unlock_secrets(&mut msg);
                return self.handle_authorized_scope_violation(message).await;
            }
        }
        // After handling CloseReason messages, proceed to process other message types
        if let Some(message::Union::LoginRequest(lr)) = msg.union {
            if !self.check_login_scope(&lr).await {
                return false;
            }
            self.awaiting_2fa = false;
            self.trusted_device = None;
            if !self.authorized {
                self.require_2fa = crate::auth_2fa::get_2fa(None);
                self.reset_session_scope_for_login();
            }
            self.handle_login_request_without_validation(&lr).await;
            if self.authorized {
                return true;
            }
            if !self.check_id_whitelist().await {
                return false;
            }
            match lr.union {
                Some(login_request::Union::FileTransfer(ft)) => {
                    if !Self::permission(
                        keys::OPTION_ENABLE_FILE_TRANSFER,
                        &self.control_permissions,
                    ) {
                        self.send_login_error("No permission of file transfer")
                            .await;
                        sleep(1.).await;
                        return false;
                    }
                    self.file_transfer = Some((ft.dir, ft.show_hidden));
                }
                Some(login_request::Union::ViewCamera(_vc)) => {
                    if !Self::permission(keys::OPTION_ENABLE_CAMERA, &self.control_permissions) {
                        self.send_login_error("No permission of viewing camera")
                            .await;
                        sleep(1.).await;
                        return false;
                    }
                    self.view_camera = true;
                }
                Some(login_request::Union::Terminal(terminal)) => {
                    if !Self::permission(keys::OPTION_ENABLE_TERMINAL, &self.control_permissions) {
                        self.send_login_error("No permission of terminal").await;
                        sleep(1.).await;
                        return false;
                    }
                    #[cfg(target_os = "windows")]
                    if !lr.os_login.username.is_empty() && !crate::platform::is_installed() {
                        self.send_login_error("Supported only in the installed version.")
                            .await;
                        sleep(1.).await;
                        return false;
                    }

                    self.terminal = true;
                    if let Some(o) = self.options_in_login.as_ref() {
                        self.terminal_persistent =
                            o.terminal_persistent.enum_value() == Ok(BoolOption::Yes);
                    }
                    self.terminal_service_id = terminal.service_id;
                }
                Some(login_request::Union::PortForward(mut pf)) => {
                    if !Self::permission(keys::OPTION_ENABLE_TUNNEL, &self.control_permissions) {
                        self.send_login_error("No permission of IP tunneling").await;
                        sleep(1.).await;
                        return false;
                    }
                    let (addr, _is_rdp) = Self::normalize_port_forward_target(&mut pf);
                    self.port_forward_address = addr;
                }
                _ => {
                    self.kapi_force_takeover = lr.kapi_force_takeover;
                    self.kapi_join_mode = crate::kapi_takeover::JoinMode::parse(&lr.kapi_join_mode);
                    self.sync_connecting_conn_metadata();
                    if !self.should_defer_privacy_check_for_kapi_ticket(&lr)
                        && lr.password.is_empty()
                        && !self.check_privacy_mode_on().await
                    {
                        return false;
                    }
                }
            }

            let source = self.video_source();
            if let Some(queue) = &mut self.inner.video_queue {
                queue.source = source;
            }

            self.stream.set_send_timeout(
                if self.file_transfer.is_some()
                    || self.terminal
                    || matches!(self.lr.union, Some(login_request::Union::PortForward(_)))
                {
                    SEND_TIMEOUT_OTHER
                } else {
                    SEND_TIMEOUT_VIDEO
                },
            );

            if !crate::common::is_direct_ip_access(&lr.username) && lr.username != Config::get_id()
            {
                self.send_login_error_before_close(crate::client::LOGIN_MSG_OFFLINE)
                    .await;
                return false;
            }

            #[cfg(target_os = "windows")]
            if self.terminal
                && lr.os_login.username.trim().is_empty()
                && crate::platform::is_prelogin()
            {
                self.send_login_error(
                    "No active console user logged on, please connect and logon first.",
                )
                .await;
                sleep(1.).await;
                return false;
            }

            #[cfg(not(any(target_os = "android", target_os = "ios", target_os = "macos")))]
            if !should_use_terminal_os_login_scope(self.terminal, &lr.os_login.username) {
                self.try_start_cm_ipc();
            }

            // https://github.com/rustdesk/rustdesk-server-pro/discussions/646
            // `is_logon` is used to check login with `OPTION_ALLOW_LOGON_SCREEN_PASSWORD` == "Y".
            // `is_logon_ui()` is a fallback for logon UI detection on Windows.
            #[cfg(target_os = "windows")]
            let is_logon = || {
                crate::platform::is_prelogin() || crate::platform::is_locked() || {
                    match crate::platform::is_logon_ui() {
                        Ok(result) => result,
                        Err(e) => {
                            log::error!("Failed to detect logon UI: {:?}", e);
                            false
                        }
                    }
                }
            };
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            let is_logon = || crate::platform::is_prelogin() || crate::platform::is_locked();
            #[cfg(any(target_os = "android", target_os = "ios"))]
            let is_logon = || crate::platform::is_prelogin();

            let allow_logon_screen_password =
                crate::get_builtin_option(keys::OPTION_ALLOW_LOGON_SCREEN_PASSWORD) == "Y"
                    && is_logon();

            if !lr.kapi_account_ticket.is_empty() {
                let ticket = lr.kapi_account_ticket.clone();
                self.lr.kapi_account_ticket.clear();
                let verify_result = if !self.hash.kapi_account_ticket_supported
                    || self.hash.kapi_ticket_nonce.is_empty()
                {
                    Err(crate::kapi_account_trust::TicketVerifyError::Disabled)
                } else {
                    let ch = crate::kapi_account_trust::compute_challenge_hash(
                        &self.hash.salt,
                        &self.hash.challenge,
                        &self.hash.kapi_ticket_nonce,
                    );
                    crate::kapi_account_trust::verify_ticket_from_config(
                        &ticket,
                        &Config::get_id(),
                        &ch,
                    )
                };
                match verify_result {
                    Ok(verified) => {
                        log::info!(
                            "#{} Authorized via KapiDesk account ticket (scope={}, actor={})",
                            self.inner.id,
                            verified.scope,
                            verified.actor_username
                        );
                        self.kapi_ticket_scope = Some(verified.scope.clone());
                        self.kapi_actor_user_id = Some(verified.actor_user_id.clone());
                        self.kapi_actor_username = verified.actor_username.clone();
                        self.kapi_actor_name = verified.actor_name.clone();
                        self.kapi_force_takeover = lr.kapi_force_takeover;
                        self.sync_connecting_conn_metadata();
                        if !self.send_logon_response_and_keep_alive().await {
                            return false;
                        }
                        let peer_name = if !verified.actor_name.is_empty()
                            && !lr.my_name.contains(&verified.actor_name)
                        {
                            format!("{} ({})", lr.my_name, verified.actor_name)
                        } else {
                            lr.my_name.clone()
                        };
                        self.try_start_cm(lr.my_id.clone(), peer_name, self.authorized);
                        return true;
                    }
                    Err(err) => {
                        log::warn!(
                            "#{} Rejected KapiDesk account ticket: {}",
                            self.inner.id,
                            err
                        );
                        // Fail closed: if privacy-mode check was deferred awaiting ticket verification
                        // and no password fallback is provided, enforce it immediately.
                        if self.is_remote()
                            && lr.password.is_empty()
                            && !self.check_privacy_mode_on().await
                        {
                            return false;
                        }
                        if lr.password.is_empty() {
                            let click_only = (password::approve_mode() == ApproveMode::Click
                                && !allow_logon_screen_password)
                                || (password::approve_mode() == ApproveMode::Both
                                    && !password::has_valid_password());
                            if !click_only {
                                self.send_login_error(crate::client::LOGIN_MSG_PASSWORD_EMPTY)
                                    .await;
                                return true;
                            }
                        }
                    }
                }
            }

            if (password::approve_mode() == ApproveMode::Click && !allow_logon_screen_password)
                || password::approve_mode() == ApproveMode::Both && !password::has_valid_password()
            {
                if self.is_remote() && !self.check_privacy_mode_on().await {
                    return false;
                }
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                if should_use_terminal_os_login_scope(self.terminal, &lr.os_login.username) {
                    if let Some(keep_alive) = self.prepare_terminal_login_for_authorization().await
                    {
                        return keep_alive;
                    }
                }
                self.try_start_cm(lr.my_id, lr.my_name, false);
                if hbb_common::get_version_number(&lr.version)
                    >= hbb_common::get_version_number("1.2.0")
                {
                    self.send_login_error(crate::client::LOGIN_MSG_NO_PASSWORD_ACCESS)
                        .await;
                }
                return true;
            } else if self.is_recent_session(false) {
                if !self.send_logon_response_and_keep_alive().await {
                    return false;
                }
                self.try_start_cm(lr.my_id.clone(), lr.my_name.clone(), self.authorized);
            } else if lr.password.is_empty() {
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                if should_use_terminal_os_login_scope(self.terminal, &lr.os_login.username) {
                    if let Some(keep_alive) = self.prepare_terminal_login_for_authorization().await
                    {
                        return keep_alive;
                    }
                }
                self.try_start_cm(lr.my_id, lr.my_name, false);
            } else {
                let (failure, res) = self.check_failure(0).await;
                if !res {
                    return true;
                }
                if !self.validate_password(allow_logon_screen_password) {
                    self.update_failure_with_scope(failure, false, 0, FailureScope::Default);
                    self.check_update_temporary_password(false);
                    self.send_login_error(crate::client::LOGIN_MSG_PASSWORD_WRONG)
                        .await;
                    if !(self.is_remote() && privacy_mode::is_in_privacy_mode()) {
                        self.try_start_cm(lr.my_id, lr.my_name, false);
                    }
                } else {
                    self.update_failure_with_scope(failure, true, 0, FailureScope::Default);
                    if !self.begin_trusted_device().await {
                        return false;
                    }
                    if !self.send_logon_response_and_keep_alive().await {
                        return false;
                    }
                    self.try_start_cm(lr.my_id, lr.my_name, self.authorized);
                }
            }
        } else if let Some(message::Union::Auth2fa(tfa)) = msg.union {
            // A 2FA response may arrive after click authorization has completed.
            // Ignore it unless this connection is still waiting for the response.
            if !self.awaiting_2fa {
                return true;
            }
            let (failure, res) = self.check_failure(1).await;
            if !res {
                return true;
            }
            if let Some(totp) = self.require_2fa.as_ref() {
                if let Ok(res) = totp.check_current(&tfa.code) {
                    if res {
                        self.update_failure(failure, true, 1);
                        self.require_2fa.take();
                        self.set_conn_audit_two_factor(ConnAuditTwoFactor::Totp);
                        if let Some(attempt) = self.trusted_device.as_mut() {
                            attempt.enroll = tfa.trust_this_device;
                        }
                        raii::AuthedConnID::set_session_2fa(self.session_key());
                        if !self.send_logon_response_and_keep_alive().await {
                            return false;
                        }
                        self.try_start_cm(
                            self.lr.my_id.to_owned(),
                            self.lr.my_name.to_owned(),
                            self.authorized,
                        );
                    } else {
                        self.update_failure(failure, false, 1);
                        self.send_login_error(crate::client::LOGIN_MSG_2FA_WRONG)
                            .await;
                    }
                }
            }
        } else if let Some(message::Union::TestDelay(t)) = msg.union {
            if t.from_client {
                let mut msg_out = Message::new();
                msg_out.set_test_delay(t);
                self.inner.send(msg_out.into());
            } else {
                if let Some(tm) = self.last_test_delay {
                    self.last_test_delay = None;
                    let new_delay = tm.elapsed().as_millis() as u32;
                    video_service::VIDEO_QOS
                        .lock()
                        .unwrap()
                        .user_network_delay(self.inner.id(), new_delay);
                    self.network_delay = new_delay;
                }
            }
        } else if let Some(message::Union::SwitchSidesResponse(_s)) = msg.union {
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            if let Some(lr) = _s.lr.clone().take() {
                SWITCH_SIDES_UUID
                    .lock()
                    .unwrap()
                    .retain(|_, v| v.0.elapsed() < SWITCH_SIDES_UUID_TTL);
                let uuid_old = SWITCH_SIDES_UUID.lock().unwrap().remove(&lr.my_id);
                if let Ok(uuid) = uuid::Uuid::from_slice(_s.uuid.to_vec().as_ref()) {
                    let matched = match uuid_old {
                        Some((_instant, uuid_old)) => uuid == uuid_old,
                        None => crate::server::claim_outbound_switch_sides_uuid_via_agent(
                            &lr.my_id, &uuid,
                        ),
                    };
                    if matched {
                        if lr.union.is_some() {
                            log::warn!(
                                "Rejected switch sides response for non-remote-desktop session; closing connection"
                            );
                            self.send_login_error_before_close("Connection not allowed")
                                .await;
                            return false;
                        }
                        self.reset_session_scope_for_login();
                        self.handle_login_request_without_validation(&lr).await;
                        // Switching sides authorizes without a password, so it must not bypass
                        // the whitelist, which can be a locked policy pushed by the server.
                        if !self.check_id_whitelist().await {
                            return false;
                        }
                        self.from_switch = true;
                        self.trusted_device = None;
                        self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::SwitchSides);
                        if !self.send_logon_response_and_keep_alive().await {
                            return false;
                        }
                        self.try_start_cm(
                            lr.my_id.clone(),
                            lr.my_name.clone(),
                            self.authorized,
                        );
                        #[cfg(not(target_os = "macos"))]
                        self.try_start_cm_ipc();
                    }
                }
            }
        } else if self.authorized {
            if self.port_forward_socket.is_some() {
                Self::zeroize_kapi_unlock_secrets(&mut msg);
                return true;
            }
            #[cfg(target_os = "macos")]
            if requires_macos_interactive_ui(&msg) {
                self.ensure_macos_cm_ipc_for_interactive_ui();
            }
            match msg.union {
                #[allow(unused_mut)]
                Some(message::Union::MouseEvent(mut me)) => {
                    if self.is_authed_view_camera_conn() {
                        return true;
                    }
                    #[cfg(target_os = "android")]
                    if !self.peer_keyboard_enabled() {
                        self.update_auto_disconnect_timer();
                        return true;
                    }
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    if let Err(e) = call_main_service_pointer_input("mouse", me.mask, me.x, me.y) {
                        log::debug!("call_main_service_pointer_input fail:{}", e);
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    if self.peer_keyboard_enabled() {
                        if is_left_up(&me) {
                            CLICK_TIME.store(get_time(), Ordering::SeqCst);
                        } else {
                            MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
                        }
                        #[cfg(target_os = "macos")]
                        self.retina.on_mouse_event(&mut me, self.display_idx);
                        self.input_mouse(
                            me,
                            self.inner.id(),
                            self.lr.my_name.clone(),
                            self.peer_argb,
                            true,
                            self.show_my_cursor,
                        );
                    } else if self.show_my_cursor && !self.kapi_join_mode.is_view_only() {
                        #[cfg(target_os = "macos")]
                        self.retina.on_mouse_event(&mut me, self.display_idx);
                        self.input_mouse(
                            me,
                            self.inner.id(),
                            self.lr.my_name.clone(),
                            self.peer_argb,
                            false,
                            true,
                        );
                    }
                    self.update_auto_disconnect_timer();
                }
                Some(message::Union::PointerDeviceEvent(pde)) => {
                    if self.is_authed_view_camera_conn() {
                        return true;
                    }
                    #[cfg(target_os = "android")]
                    if !self.peer_keyboard_enabled() {
                        self.update_auto_disconnect_timer();
                        return true;
                    }
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    if let Err(e) = match pde.union {
                        Some(pointer_device_event::Union::TouchEvent(touch)) => match touch.union {
                            Some(touch_event::Union::PanStart(pan_start)) => {
                                call_main_service_pointer_input(
                                    "touch",
                                    4,
                                    pan_start.x,
                                    pan_start.y,
                                )
                            }
                            Some(touch_event::Union::PanUpdate(pan_update)) => {
                                call_main_service_pointer_input(
                                    "touch",
                                    5,
                                    pan_update.x,
                                    pan_update.y,
                                )
                            }
                            Some(touch_event::Union::PanEnd(pan_end)) => {
                                call_main_service_pointer_input("touch", 6, pan_end.x, pan_end.y)
                            }
                            _ => Ok(()),
                        },
                        _ => Ok(()),
                    } {
                        log::debug!("call_main_service_pointer_input fail:{}", e);
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    if self.peer_keyboard_enabled() {
                        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
                        self.input_pointer(pde, self.inner.id());
                    }
                    self.update_auto_disconnect_timer();
                }
                #[cfg(any(target_os = "ios"))]
                Some(message::Union::KeyEvent(..)) => {}
                #[cfg(any(target_os = "android"))]
                Some(message::Union::KeyEvent(mut me)) => {
                    if self.is_authed_view_camera_conn() {
                        return true;
                    }
                    if !self.peer_keyboard_enabled() {
                        return true;
                    }
                    let key = match me.mode.enum_value() {
                        Ok(KeyboardMode::Map) => {
                            Some(crate::keyboard::keycode_to_rdev_key(me.chr()))
                        }
                        Ok(KeyboardMode::Translate) => {
                            if let Some(key_event::Union::Chr(code)) = me.union {
                                Some(crate::keyboard::keycode_to_rdev_key(code & 0x0000FFFF))
                            } else {
                                None
                            }
                        }
                        _ => None,
                    }
                    .filter(crate::keyboard::is_modifier);

                    let is_press =
                        (me.press || me.down) && !(crate::is_modifier(&me) || key.is_some());

                    if let Some(key) = key {
                        if is_press {
                            self.pressed_modifiers.insert(key);
                        } else {
                            self.pressed_modifiers.remove(&key);
                        }
                    }

                    let mut modifiers = vec![];

                    for key in self.pressed_modifiers.iter() {
                        if let Some(control_key) = map_key_to_control_key(key) {
                            modifiers.push(EnumOrUnknown::new(control_key));
                        }
                    }

                    me.modifiers = modifiers;

                    let encode_result = me.write_to_bytes();

                    match encode_result {
                        Ok(data) => {
                            let result = call_main_service_key_event(&data);
                            if let Err(e) = result {
                                log::debug!("call_main_service_key_event fail: {}", e);
                            }
                        }
                        Err(e) => {
                            log::debug!("encode key event fail: {}", e);
                        }
                    }
                }
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                Some(message::Union::KeyEvent(me)) => {
                    if self.is_authed_view_camera_conn() {
                        return true;
                    }
                    if self.peer_keyboard_enabled() {
                        if is_enter(&me) {
                            CLICK_TIME.store(get_time(), Ordering::SeqCst);
                        }
                        // https://github.com/rustdesk/rustdesk/issues/8633
                        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);

                        let key = match me.mode.enum_value() {
                            Ok(KeyboardMode::Map) => {
                                Some(crate::keyboard::keycode_to_rdev_key(me.chr()))
                            }
                            Ok(KeyboardMode::Translate) => {
                                if let Some(key_event::Union::Chr(code)) = me.union {
                                    Some(crate::keyboard::keycode_to_rdev_key(code & 0x0000FFFF))
                                } else {
                                    None
                                }
                            }
                            _ => None,
                        }
                        .filter(crate::keyboard::is_modifier);

                        // handle all down as press
                        // fix unexpected repeating key on remote linux, seems also fix abnormal alt/shift, which
                        // make sure all key are released
                        // https://github.com/rustdesk/rustdesk/issues/6793
                        let is_press = if cfg!(target_os = "linux") {
                            (me.press || me.down) && !(crate::is_modifier(&me) || key.is_some())
                        } else {
                            me.press
                        };

                        if let Some(key) = key {
                            if is_press {
                                self.pressed_modifiers.insert(key);
                            } else {
                                self.pressed_modifiers.remove(&key);
                            }
                        }

                        if is_press {
                            match me.union {
                                Some(key_event::Union::Unicode(_))
                                | Some(key_event::Union::Seq(_)) => {
                                    self.input_key(me, false);
                                }
                                _ => {
                                    self.input_key(me, true);
                                }
                            }
                        } else {
                            self.input_key(me, false);
                        }
                    }
                    self.update_auto_disconnect_timer();
                }
                #[cfg(any(target_os = "windows", target_os = "macos"))]
                Some(message::Union::OsLogin(login)) => {
                    if self.peer_keyboard_enabled() {
                        self.type_auto_login_password(login.password).await;
                    }
                    self.update_auto_disconnect_timer();
                }
                Some(message::Union::Clipboard(cb)) => {
                    if self.should_handle_text_clipboard_message() && self.clipboard_enabled() {
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        update_clipboard(vec![cb], ClipboardSide::Host);
                        // ios as the controlled side is actually not supported for now.
                        // The following code is only used to preserve the logic of handling text clipboard on mobile.
                        #[cfg(target_os = "ios")]
                        {
                            let content = if cb.compress {
                                hbb_common::compress::decompress(&cb.content)
                            } else {
                                cb.content.into()
                            };
                            if let Ok(content) = String::from_utf8(content) {
                                let data =
                                    HashMap::from([("name", "clipboard"), ("content", &content)]);
                                if let Ok(data) = serde_json::to_string(&data) {
                                    let _ = crate::flutter::push_global_event(
                                        crate::flutter::APP_TYPE_MAIN,
                                        data,
                                    );
                                }
                            }
                        }
                        #[cfg(target_os = "android")]
                        crate::clipboard::handle_msg_clipboard(cb);
                    }
                }
                Some(message::Union::MultiClipboards(_mcb)) => {
                    if self.should_handle_text_clipboard_message() && self.clipboard_enabled() {
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        update_clipboard(_mcb.clipboards, ClipboardSide::Host);
                        #[cfg(target_os = "android")]
                        crate::clipboard::handle_msg_multi_clipboards(_mcb);
                    }
                }
                #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
                Some(message::Union::Cliprdr(clip)) => {
                    if let Some(cliprdr::Union::Files(files)) = &clip.union {
                        self.post_file_audit(
                            FileAuditType::RemoteReceive,
                            "",
                            files
                                .files
                                .iter()
                                .map(|f| (f.name.clone(), f.size as i64))
                                .collect::<Vec<(String, i64)>>(),
                            json!({}),
                        );
                    } else if is_file_data_request(&clip)
                        && crate::get_builtin_option(keys::OPTION_ONE_WAY_FILE_TRANSFER) == "Y"
                    {
                        // One-way file transfer: never serve this side's clipboard files to the peer.
                    } else if let Some(clip) = msg_2_clip(clip) {
                        #[cfg(target_os = "windows")]
                        if !self.kapi_join_mode.is_view_only() && self.file_transfer_enabled() {
                            self.send_to_cm(ipc::Data::ClipboardFile(clip));
                        }
                        #[cfg(feature = "unix-file-copy-paste")]
                        if crate::is_support_file_copy_paste(&self.lr.version)
                            && self.file_transfer_enabled()
                        {
                            let mut out_msgs = vec![];

                            #[cfg(target_os = "macos")]
                            if clipboard::platform::unix::macos::should_handle_msg(&clip) {
                                if let Err(e) = clipboard::ContextSend::make_sure_enabled() {
                                    log::error!("failed to restart clipboard context: {}", e);
                                } else {
                                    let _ =
                                        clipboard::ContextSend::proc(|context| -> ResultType<()> {
                                            context
                                                .server_clip_file(self.inner.id(), clip)
                                                .map_err(|e| e.into())
                                        });
                                }
                            } else {
                                out_msgs = unix_file_clip::serve_clip_messages(
                                    ClipboardSide::Host,
                                    clip,
                                    self.inner.id(),
                                );
                            }

                            #[cfg(not(target_os = "macos"))]
                            {
                                out_msgs = unix_file_clip::serve_clip_messages(
                                    ClipboardSide::Host,
                                    clip,
                                    self.inner.id(),
                                );
                            }

                            for msg in out_msgs.into_iter() {
                                if let Some(message::Union::Cliprdr(cliprdr)) = msg.union.as_ref() {
                                    if let Some(cliprdr::Union::Files(files)) =
                                        cliprdr.union.as_ref()
                                    {
                                        self.post_file_audit(
                                            FileAuditType::RemoteSend,
                                            "",
                                            files
                                                .files
                                                .iter()
                                                .map(|f| (f.name.clone(), f.size as i64))
                                                .collect::<Vec<(String, i64)>>(),
                                            json!({}),
                                        );
                                        continue;
                                    }
                                }
                                self.send(msg).await;
                            }
                        }
                    }
                }
                Some(message::Union::FileAction(fa)) => {
                    let mut handle_fa = self.file_transfer.is_some();
                    if !handle_fa {
                        if let Some(file_action::Union::Send(s)) = fa.union.as_ref() {
                            if JobType::from_proto(s.file_type) == JobType::Printer {
                                handle_fa = true;
                            }
                        }
                    }
                    if handle_fa {
                        if self.delayed_read_dir.is_some() {
                            if let Some(file_action::Union::ReadDir(rd)) = fa.union {
                                self.delayed_read_dir = Some((rd.path, rd.include_hidden));
                            }
                            return true;
                        }
                        if crate::get_builtin_option(keys::OPTION_ONE_WAY_FILE_TRANSFER) == "Y" {
                            let mut job_id = None;
                            match &fa.union {
                                Some(file_action::Union::Send(s)) => {
                                    job_id = Some(s.id);
                                }
                                Some(file_action::Union::RemoveFile(rf)) => {
                                    job_id = Some(rf.id);
                                }
                                Some(file_action::Union::Rename(r)) => {
                                    job_id = Some(r.id);
                                }
                                Some(file_action::Union::Create(c)) => {
                                    job_id = Some(c.id);
                                }
                                Some(file_action::Union::RemoveDir(rd)) => {
                                    job_id = Some(rd.id);
                                }
                                _ => {}
                            }
                            if let Some(job_id) = job_id {
                                self.send(fs::new_error(job_id, "one-way-file-transfer-tip", 0))
                                    .await;
                                return true;
                            }
                        }
                        // Android is scoped-storage only: reject any peer supplied path that
                        // escapes the app workspace before it reaches the filesystem.
                        #[cfg(target_os = "android")]
                        {
                            // (path, job id, allow empty) of the peer supplied path this action
                            // operates on.
                            let checked: Option<(&str, i32, bool)> = match &fa.union {
                                Some(file_action::Union::ReadEmptyDirs(rd)) => {
                                    Some((rd.path.as_str(), -1, false))
                                }
                                Some(file_action::Union::ReadDir(rd)) => {
                                    Some((rd.path.as_str(), 0, true))
                                }
                                Some(file_action::Union::AllFiles(f)) => {
                                    Some((f.path.as_str(), f.id, false))
                                }
                                Some(file_action::Union::Send(s)) => {
                                    // Printer jobs read from memory, `path` is only a lookup key.
                                    if JobType::from_proto(s.file_type) == JobType::Generic {
                                        Some((s.path.as_str(), s.id, false))
                                    } else {
                                        None
                                    }
                                }
                                Some(file_action::Union::Receive(r)) => {
                                    Some((r.path.as_str(), r.id, false))
                                }
                                Some(file_action::Union::RemoveDir(d)) => {
                                    Some((d.path.as_str(), d.id, false))
                                }
                                Some(file_action::Union::RemoveFile(f)) => {
                                    Some((f.path.as_str(), f.id, false))
                                }
                                Some(file_action::Union::Create(c)) => {
                                    Some((c.path.as_str(), c.id, false))
                                }
                                Some(file_action::Union::Rename(r)) => {
                                    Some((r.path.as_str(), r.id, false))
                                }
                                _ => None,
                            };
                            if let Some((path, job_id, allow_empty)) = checked {
                                if !crate::common::is_peer_path_allowed_async(path, allow_empty)
                                    .await
                                {
                                    log::warn!(
                                        "Reject file action outside the app workspace: {}",
                                        path
                                    );
                                    if job_id >= 0 {
                                        self.send(fs::new_error(job_id, "Permission denied", -1))
                                            .await;
                                    }
                                    return true;
                                }
                            }
                            if let Some(file_action::Union::Rename(r)) = &fa.union {
                                let destination = std::path::Path::new(&r.path)
                                    .parent()
                                    .map(|parent| parent.join(&r.new_name));
                                let allowed = match destination
                                    .as_deref()
                                    .and_then(std::path::Path::to_str)
                                {
                                    Some(path) => {
                                        crate::common::is_peer_path_allowed_async(path, false).await
                                    }
                                    None => false,
                                };
                                if !allowed {
                                    log::warn!(
                                        "Reject rename destination outside the app workspace: {:?}",
                                        destination
                                    );
                                    self.send(fs::new_error(r.id, "Permission denied", -1))
                                        .await;
                                    return true;
                                }
                            }
                        }
                        match fa.union {
                            Some(file_action::Union::ReadEmptyDirs(rd)) => {
                                self.read_empty_dirs(&rd.path, rd.include_hidden);
                            }
                            Some(file_action::Union::ReadDir(rd)) => {
                                self.read_dir(&rd.path, rd.include_hidden);
                            }
                            Some(file_action::Union::AllFiles(f)) => {
                                #[cfg(target_os = "android")]
                                if fs::android::is_path(std::path::Path::new(&f.path)) {
                                    self.send_fs(ipc::FS::ReadAllFiles {
                                        path: f.path,
                                        id: f.id,
                                        include_hidden: f.include_hidden,
                                        conn_id: self.inner.id(),
                                    });
                                    return true;
                                }
                                if crate::common::need_fs_cm_send_files() {
                                    self.send_fs(ipc::FS::ReadAllFiles {
                                        path: f.path,
                                        id: f.id,
                                        include_hidden: f.include_hidden,
                                        conn_id: self.inner.id(),
                                    });
                                } else {
                                    match fs::get_recursive_files(&f.path, f.include_hidden) {
                                        Err(err) => {
                                            log::error!(
                                                "Failed to get recursive files for {}: {}",
                                                f.path,
                                                err
                                            );
                                            self.send(fs::new_error(f.id, err, -1)).await;
                                        }
                                        Ok(files) => {
                                            if let Err(msg) =
                                                crate::ui_cm_interface::check_file_count_limit(
                                                    files.len(),
                                                )
                                            {
                                                self.send(fs::new_error(f.id, msg, -1)).await;
                                            } else {
                                                self.send(fs::new_dir(f.id, f.path, files)).await;
                                            }
                                        }
                                    }
                                }
                            }
                            Some(file_action::Union::Send(s)) => {
                                // server to client
                                let id = s.id;
                                let path = s.path.clone();
                                let job_type = JobType::from_proto(s.file_type);
                                match job_type {
                                    JobType::Generic => {
                                        let od = can_enable_overwrite_detection(
                                            get_version_number(&self.lr.version),
                                        );
                                        if crate::common::need_fs_cm_send_files() {
                                            // Delegate file reading to CM on Windows
                                            self.cm_read_job_ids.insert(id);
                                            self.send_fs(ipc::FS::ReadFile {
                                                path,
                                                id,
                                                file_num: s.file_num,
                                                include_hidden: s.include_hidden,
                                                conn_id: self.inner.id(),
                                                overwrite_detection: od,
                                            });
                                        } else {
                                            // Handle file reading in Connection on non-Windows
                                            let data_source =
                                                fs::DataSource::FilePath(PathBuf::from(&path));
                                            self.create_and_start_read_job(
                                                id,
                                                job_type,
                                                data_source,
                                                s.file_num,
                                                s.include_hidden,
                                                od,
                                                path,
                                                true, // check file count limit
                                            )
                                            .await;
                                        }
                                    }
                                    JobType::Printer => {
                                        if let Some((_, _, data)) = self
                                            .printer_data
                                            .iter()
                                            .position(|(_, p, _)| *p == path)
                                            .map(|index| self.printer_data.remove(index))
                                        {
                                            let data_source = fs::DataSource::MemoryCursor(
                                                std::io::Cursor::new(data),
                                            );
                                            // Printer jobs don't need file count limit check
                                            self.create_and_start_read_job(
                                                id,
                                                job_type,
                                                data_source,
                                                s.file_num,
                                                s.include_hidden,
                                                true, // always enable overwrite detection for printer
                                                path,
                                                false, // no file count limit for printer
                                            )
                                            .await;
                                        } else {
                                            // Ignore this message if the printer data is not found
                                            return true;
                                        }
                                    }
                                }
                                self.file_transferred = true;
                            }
                            Some(file_action::Union::Receive(r)) => {
                                // client to server
                                // note: 1.1.10 introduced identical file detection, which breaks original logic of send/recv files
                                // whenever got send/recv request, check peer version to ensure old version of rustdesk
                                let od = can_enable_overwrite_detection(get_version_number(
                                    &self.lr.version,
                                ));
                                self.send_fs(ipc::FS::NewWrite {
                                    path: r.path.clone(),
                                    id: r.id,
                                    file_num: r.file_num,
                                    files: r
                                        .files
                                        .to_vec()
                                        .drain(..)
                                        .map(|f| (f.name, f.modified_time))
                                        .collect(),
                                    overwrite_detection: od,
                                    total_size: r.total_size,
                                    conn_id: self.inner.id(),
                                });
                                self.post_file_audit(
                                    FileAuditType::RemoteReceive,
                                    &r.path,
                                    Self::get_files_for_audit(fs::JobType::Generic, r.files),
                                    json!({}),
                                );
                                self.file_transferred = true;
                            }
                            Some(file_action::Union::RemoveDir(d)) => {
                                self.send_fs(ipc::FS::RemoveDir {
                                    path: d.path.clone(),
                                    id: d.id,
                                    recursive: d.recursive,
                                });
                                self.file_remove_log_control.on_remove_dir(d);
                            }
                            Some(file_action::Union::RemoveFile(f)) => {
                                self.send_fs(ipc::FS::RemoveFile {
                                    path: f.path.clone(),
                                    id: f.id,
                                    file_num: f.file_num,
                                });
                                self.file_remove_log_control.on_remove_file(f);
                            }
                            Some(file_action::Union::Create(c)) => {
                                self.send_fs(ipc::FS::CreateDir {
                                    path: c.path.clone(),
                                    id: c.id,
                                });
                                self.send_to_cm(ipc::Data::FileTransferLog((
                                    "create_dir".to_string(),
                                    serde_json::to_string(&FileActionLog {
                                        id: c.id,
                                        conn_id: self.inner.id(),
                                        path: c.path,
                                        dir: true,
                                    })
                                    .unwrap_or_default(),
                                )));
                            }
                            Some(file_action::Union::Cancel(c)) => {
                                self.send_fs(ipc::FS::CancelWrite { id: c.id });
                                let _ = self.cm_read_job_ids.remove(&c.id);
                                self.send_fs(ipc::FS::CancelRead {
                                    id: c.id,
                                    conn_id: self.inner.id(),
                                });
                                if let Some(job) = fs::remove_job(c.id, &mut self.read_jobs) {
                                    self.send_to_cm(ipc::Data::FileTransferLog((
                                        "transfer".to_string(),
                                        fs::serialize_transfer_job(&job, false, true, ""),
                                    )));
                                }
                            }
                            Some(file_action::Union::SendConfirm(r)) => {
                                if let Some(job) = fs::get_job(r.id, &mut self.read_jobs) {
                                    job.confirm(&r).await;
                                } else if self.cm_read_job_ids.contains(&r.id) {
                                    // Forward to CM for CM-read jobs
                                    self.send_fs(ipc::FS::SendConfirmForRead {
                                        id: r.id,
                                        file_num: r.file_num,
                                        skip: r.skip(),
                                        offset_blk: r.offset_blk(),
                                        conn_id: self.inner.id(),
                                    });
                                } else {
                                    if let Ok(sc) = r.write_to_bytes() {
                                        self.send_fs(ipc::FS::SendConfirm(sc));
                                    }
                                }
                            }
                            Some(file_action::Union::Rename(r)) => {
                                self.send_fs(ipc::FS::Rename {
                                    id: r.id,
                                    path: r.path.clone(),
                                    new_name: r.new_name.clone(),
                                });
                                self.send_to_cm(ipc::Data::FileTransferLog((
                                    "rename".to_string(),
                                    serde_json::to_string(&FileRenameLog {
                                        conn_id: self.inner.id(),
                                        path: r.path,
                                        new_name: r.new_name,
                                    })
                                    .unwrap_or_default(),
                                )));
                            }
                            _ => {}
                        }
                    }
                }
                Some(message::Union::FileResponse(fr)) => match fr.union {
                    Some(file_response::Union::Block(block)) => {
                        self.send_fs(ipc::FS::WriteBlock {
                            id: block.id,
                            file_num: block.file_num,
                            data: block.data,
                            compressed: block.compressed,
                        });
                    }
                    Some(file_response::Union::Done(d)) => {
                        self.send_fs(ipc::FS::WriteDone {
                            id: d.id,
                            file_num: d.file_num,
                        });
                    }
                    Some(file_response::Union::Digest(d)) => {
                        self.send_fs(ipc::FS::CheckDigest {
                            id: d.id,
                            file_num: d.file_num,
                            file_size: d.file_size,
                            last_modified: d.last_modified,
                            is_upload: true,
                            is_resume: d.is_resume,
                        })
                    }
                    Some(file_response::Union::Error(e)) => {
                        self.send_fs(ipc::FS::WriteError {
                            id: e.id,
                            file_num: e.file_num,
                            err: e.error,
                        });
                    }
                    _ => {}
                },
                Some(message::Union::Misc(misc)) => match misc.union {
                    Some(misc::Union::SwitchDisplay(s)) => {
                        self.handle_switch_display(s).await;
                    }
                    Some(misc::Union::CaptureDisplays(displays)) => {
                        let add = displays.add.iter().map(|d| *d as usize).collect::<Vec<_>>();
                        let sub = displays.sub.iter().map(|d| *d as usize).collect::<Vec<_>>();
                        let set = displays.set.iter().map(|d| *d as usize).collect::<Vec<_>>();
                        self.capture_displays(&add, &sub, &set).await;
                    }
                    #[cfg(windows)]
                    Some(misc::Union::ToggleVirtualDisplay(t)) => {
                        if !self.view_camera
                            && !self.kapi_join_mode.is_view_only()
                            && self.peer_keyboard_enabled()
                        {
                            self.toggle_virtual_display(t).await;
                        }
                    }
                    Some(misc::Union::TogglePrivacyMode(t)) => {
                        if !self.view_camera {
                            self.toggle_privacy_mode(t).await;
                        }
                    }
                    Some(misc::Union::ChatMessage(c)) => {
                        self.send_to_cm(ipc::Data::ChatMessage { text: c.text });
                        self.chat_unanswered = true;
                        self.update_auto_disconnect_timer();
                    }
                    Some(misc::Union::Option(o)) => {
                        if self.authed_conn_type() == Some(AuthConnType::Remote) {
                            self.update_options(&o).await;
                        } else if let Some(option) = self.scoped_update_option_message(&o) {
                            self.update_options(&option).await;
                        }
                    }
                    Some(misc::Union::RefreshVideo(r)) => {
                        if self.should_handle_render_broadcast_message() {
                            if r {
                                // Refresh all videos.
                                // Compatibility with old versions and sciter(remote).
                                self.refresh_video_display(None);
                            }
                            self.update_auto_disconnect_timer();
                        }
                    }
                    Some(misc::Union::RefreshVideoDisplay(display)) => {
                        if self.should_handle_render_broadcast_message() {
                            self.refresh_video_display(Some(display as usize));
                            self.update_auto_disconnect_timer();
                        }
                    }
                    Some(misc::Union::VideoReceived(_)) => {
                        video_service::notify_video_frame_fetched_by_conn_id(
                            self.inner.id,
                            Some(Instant::now().into()),
                        );
                    }
                    Some(misc::Union::RestartRemoteDevice(_)) => {
                        #[cfg(not(any(target_os = "android", target_os = "ios")))]
                        if self.restart && !self.kapi_join_mode.is_view_only() {
                            // force_reboot, not work on linux vm and macos 14
                            #[cfg(any(target_os = "linux", target_os = "windows"))]
                            match system_shutdown::force_reboot() {
                                Ok(_) => log::info!("Restart by the peer"),
                                Err(e) => log::error!("Failed to restart: {}", e),
                            }
                            #[cfg(any(target_os = "linux", target_os = "macos"))]
                            match system_shutdown::reboot() {
                                Ok(_) => log::info!("Restart by the peer"),
                                Err(e) => log::error!("Failed to restart: {}", e),
                            }
                        }
                    }
                    #[cfg(windows)]
                    Some(misc::Union::ElevationRequest(r)) => match r.union {
                        Some(elevation_request::Union::Direct(_)) => {
                            self.handle_elevation_request(portable_client::StartPara::Direct)
                                .await;
                        }
                        Some(elevation_request::Union::Logon(r)) => {
                            self.handle_elevation_request(portable_client::StartPara::Logon(
                                r.username, r.password,
                            ))
                            .await;
                        }
                        _ => {}
                    },
                    Some(misc::Union::AudioFormat(format)) => {
                        if !self.disable_audio {
                            // Drop the audio sender previously.
                            drop(std::mem::replace(&mut self.audio_sender, None));
                            self.audio_sender = Some(start_audio_thread());
                            self.audio_sender
                                .as_ref()
                                .map(|a| allow_err!(a.send(MediaData::AudioFormat(format))));
                        }
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Some(misc::Union::SwitchSidesRequest(s)) => {
                        if self.kapi_join_mode.is_view_only() || !self.peer_keyboard_enabled() {
                            return true;
                        }
                        if let Ok(uuid) = uuid::Uuid::from_slice(&s.uuid.to_vec()[..]) {
                            let inserted = crate::server::insert_pending_switch_sides_uuid_via_agent(
                                &self.lr.my_id,
                                &uuid,
                            )
                            .unwrap_or_else(|| {
                                crate::server::insert_pending_switch_sides_uuid(
                                    self.lr.my_id.clone(),
                                    uuid.clone(),
                                )
                            });
                            if inserted {
                                crate::run_me(vec![
                                    "--connect",
                                    &self.lr.my_id,
                                    "--switch_uuid",
                                    uuid.to_string().as_ref(),
                                ])
                                .ok();
                            }
                            self.on_close("switch sides", false).await;
                            return false;
                        }
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Some(misc::Union::ChangeResolution(r)) => {
                        if !self.view_camera {
                            self.change_resolution(None, &r);
                        }
                    }
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Some(misc::Union::ChangeDisplayResolution(dr)) => {
                        if !self.view_camera {
                            self.change_resolution(Some(dr.display as _), &dr.resolution);
                        }
                    }
                    Some(misc::Union::AutoAdjustFps(fps)) => video_service::VIDEO_QOS
                        .lock()
                        .unwrap()
                        .user_auto_adjust_fps(self.inner.id(), fps),
                    Some(misc::Union::ClientRecordStatus(status)) => video_service::VIDEO_QOS
                        .lock()
                        .unwrap()
                        .user_record(self.inner.id(), status),
                    #[cfg(windows)]
                    Some(misc::Union::SelectedSid(sid)) => {
                        if let Some(current_process_sid) =
                            crate::platform::get_current_process_session_id()
                        {
                            let sessions = crate::platform::get_available_sessions(false);
                            if crate::platform::is_installed()
                                && crate::platform::is_share_rdp()
                                && raii::AuthedConnID::non_port_forward_conn_count() == 1
                                && sessions.len() > 1
                                && current_process_sid != sid
                                && sessions.iter().any(|e| e.sid == sid)
                            {
                                std::thread::spawn(move || {
                                    let _ = ipc::connect_to_user_session(Some(sid));
                                });
                                return false;
                            }
                            if self.file_transfer.is_some() {
                                if let Some((dir, show_hidden)) = self.delayed_read_dir.take() {
                                    self.read_dir(&dir, show_hidden);
                                }
                            } else if self.view_camera {
                                self.try_sub_camera_displays();
                            } else if !self.terminal {
                                if !self.apply_kapi_privacy_guard_on_connect().await {
                                    return false;
                                }
                                if !privacy_mode::is_in_privacy_mode()
                                    || privacy_mode::is_privacy_participant(self.inner.id())
                                {
                                    self.try_sub_monitor_services();
                                }
                                self.spawn_kapi_auto_unlock(true);
                            }
                        }
                    }
                    Some(misc::Union::MessageQuery(mq)) => {
                        if let Some(msg_out) = video_service::make_display_changed_msg(
                            mq.switch_display as _,
                            None,
                            self.video_source(),
                        ) {
                            self.send(msg_out).await;
                        }
                    }
                    // Only to a connection the cursor service would send the shape to.
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    Some(misc::Union::RequestCursorData(id)) => {
                        if self.is_remote()
                            && (self.peer_keyboard_enabled() || self.show_remote_cursor)
                        {
                            if let Some(msg) = input_service::cursor_data_message(id) {
                                self.send((*msg).clone()).await;
                            }
                        }
                    }
                    Some(misc::Union::KapiAutoUnlockStateQuery(true)) => {
                        self.spawn_kapi_auto_unlock(false);
                    }
                    Some(misc::Union::KapiAutoUnlockEnrollRequest(mut req)) => {
                        self.handle_kapi_remote_auto_unlock_enroll(&mut req).await;
                        self.update_auto_disconnect_timer();
                    }
                    _ => {}
                },
                Some(message::Union::AudioFrame(frame)) => {
                    if !self.disable_audio {
                        if let Some(sender) = &self.audio_sender {
                            allow_err!(sender.send(MediaData::AudioFrame(Box::new(frame))));
                        } else {
                            log::warn!(
                                "Processing audio frame without the voice call audio sender."
                            );
                        }
                    }
                }
                Some(message::Union::VoiceCallRequest(request)) => {
                    if request.is_connect {
                        self.voice_call_request_timestamp = Some(
                            NonZeroI64::new(request.req_timestamp)
                                .unwrap_or(NonZeroI64::new(get_time()).unwrap()),
                        );
                        // Notify the connection manager.
                        self.send_to_cm(Data::VoiceCallIncoming);
                    } else {
                        self.close_voice_call().await;
                    }
                }
                Some(message::Union::VoiceCallResponse(_response)) => {
                    // TODO: Maybe we can do a voice call from cm directly.
                }
                Some(message::Union::ScreenshotRequest(request)) => {
                    if let Some(tx) = self.inner.tx.clone() {
                        crate::video_service::set_take_screenshot(
                            self.video_source(),
                            request.display as _,
                            request.sid.clone(),
                            tx,
                        );
                        self.refresh_video_display(Some(request.display as usize));
                    }
                }
                Some(message::Union::PortForwardChannel(ch)) => self.handle_port_forward_channel(ch),
                Some(message::Union::TerminalAction(action)) => {
                    #[cfg(not(any(target_os = "android", target_os = "ios")))]
                    allow_err!(self.handle_terminal_action(action).await);
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    log::warn!("Terminal action received but not supported on this platform");
                }
                _ => {}
            }
        } else {
            Self::zeroize_kapi_unlock_secrets(&mut msg);
        }
        true
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn fill_terminal_user_token(
        &mut self,
        _username: &str,
        _password: &str,
    ) -> Option<&'static str> {
        self.terminal_user_token = Some(TerminalUserToken::SelfUser);
        None
    }

    // Try to fill user token for terminal connection.
    // If username is empty, use the user token of the current session.
    // If username is not empty, try to logon and check if the user is an administrator.
    //    If the user is an administrator, use the user token of current process (SYSTEM).
    //    If the user is not an administrator, return an error message.
    // Note: Only local and domain users are supported, Microsoft account (online account) not supported for now.
    #[cfg(target_os = "windows")]
    fn fill_terminal_user_token(&mut self, username: &str, password: &str) -> Option<&'static str> {
        // No need to check if the password is empty.
        if !username.is_empty() {
            return self.handle_administrator_check(username, password);
        }

        if crate::platform::is_prelogin() {
            self.terminal_user_token = None;
            return Some("No active console user logged on, please connect and logon first.");
        }

        if crate::platform::is_installed() {
            return self.handle_installed_user();
        }

        self.terminal_user_token = Some(TerminalUserToken::SelfUser);
        None
    }

    #[cfg(target_os = "windows")]
    fn handle_administrator_check(
        &mut self,
        username: &str,
        password: &str,
    ) -> Option<&'static str> {
        let check_admin_res =
            crate::platform::get_logon_user_token(username, password).map(|token| {
                let is_token_admin = crate::platform::is_user_token_admin(token);
                unsafe {
                    hbb_common::allow_err!(CloseHandle(HANDLE(token as _)));
                };
                is_token_admin
            });
        match check_admin_res {
            Ok(Ok(b)) => {
                if b {
                    self.terminal_user_token = Some(TerminalUserToken::SelfUser);
                    None
                } else {
                    Some(TERMINAL_OS_LOGIN_FAILED_MSG)
                }
            }
            Ok(Err(e)) => {
                log::error!("Failed to check if the user is an administrator: {}", e);
                Some(TERMINAL_OS_LOGIN_FAILED_MSG)
            }
            Err(e) => {
                log::error!("Failed to get logon user token: {}", e);
                Some(TERMINAL_OS_LOGIN_FAILED_MSG)
            }
        }
    }

    #[cfg(target_os = "windows")]
    fn handle_installed_user(&mut self) -> Option<&'static str> {
        let session_id = crate::platform::get_current_session_id(true);
        if session_id == 0xFFFFFFFF {
            return Some("Failed to get current session id.");
        }
        let token = crate::platform::get_user_token(session_id, true);
        if !token.is_null() {
            match crate::platform::ensure_primary_token(token) {
                Ok(t) => {
                    self.terminal_user_token = Some(TerminalUserToken::CurrentLogonUser(
                        crate::terminal_service::UserToken::new(t as usize),
                    ));
                }
                Err(e) => {
                    log::error!("Failed to ensure primary token: {}", e);
                    self.terminal_user_token = Some(TerminalUserToken::CurrentLogonUser(
                        crate::terminal_service::UserToken::new(token as usize),
                    ));
                }
            }
            None
        } else {
            log::error!(
                "Failed to get user token for terminal action, {}",
                std::io::Error::last_os_error()
            );
            Some("Failed to get user token.")
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    async fn prepare_terminal_login_for_authorization(&mut self) -> Option<bool> {
        if !self.terminal || self.terminal_user_token.is_some() {
            return None;
        }

        #[derive(Copy, Clone)]
        enum TerminalAuthorizationMode {
            OsLogin {
                failure: ((i32, i32, i32), i32),
                scope: FailureScope,
            },
            SessionUser,
        }

        let normalized_username = self.lr.os_login.username.trim().to_owned();
        let auth_mode = if should_use_terminal_os_login_scope(self.terminal, &normalized_username) {
            // Check failure state
            let failure_scope = FailureScope::TerminalOsLogin;
            let (failure, res) = self.check_failure_with_scope(0, failure_scope).await;
            if !res {
                log::warn!(
                    "OS credential login blocked by failure policy: ip={} conn_id={} scope={:?}",
                    self.ip,
                    self.inner.id(),
                    failure_scope
                );
                // Terminal OS login is sensitive. Close this connection instead of keeping it
                // alive for retries on the same socket after a rate-limit block.
                self.sent_final_message = true;
                return Some(false);
            }
            TerminalAuthorizationMode::OsLogin {
                failure,
                scope: failure_scope,
            }
        } else {
            TerminalAuthorizationMode::SessionUser
        };

        let is_terminal_os_login = matches!(auth_mode, TerminalAuthorizationMode::OsLogin { .. });
        let failure_scope = match auth_mode {
            TerminalAuthorizationMode::OsLogin { scope, .. } => scope,
            TerminalAuthorizationMode::SessionUser => FailureScope::Default,
        };

        let username = normalized_username;
        let password = self.lr.os_login.password.clone();
        let terminal_login_error = {
            #[cfg(target_os = "windows")]
            {
                // Concurrency gate for terminal OS login with credentials, to prevent brute-force attacks.
                let _os_login_concurrency_guard = if is_terminal_os_login {
                    let guard = try_acquire_os_credential_login_gate();
                    if guard.is_err() {
                        log::warn!(
                            "OS credential login blocked by concurrency gate: ip={} conn_id={} scope={:?}",
                            self.ip,
                            self.inner.id(),
                            failure_scope
                        );
                        self.send_login_error("Please try 1 minute later").await;
                        sleep(1.).await;
                        self.post_alarm_audit(
                            AlarmAuditType::TerminalOsLoginConcurrency,
                            json!({
                                "ip": self.ip,
                                "id": self.lr.my_id.clone(),
                                "name": self.lr.my_name.clone(),
                            }),
                        );
                        return Some(false);
                    }
                    guard.ok()
                } else {
                    None
                };
                self.fill_terminal_user_token(&username, &password)
            }
            #[cfg(not(target_os = "windows"))]
            {
                self.fill_terminal_user_token(&username, &password)
            }
        };
        if let Some(msg) = terminal_login_error {
            if let TerminalAuthorizationMode::OsLogin { failure, scope } = auth_mode {
                self.update_failure_with_scope(failure, false, 0, scope);
            }
            let auth_context = if is_terminal_os_login {
                "OS credential login verification"
            } else {
                "Terminal session-user authorization"
            };
            log::warn!(
                "{} failed: ip={} conn_id={} scope={:?} msg='{}'",
                auth_context,
                self.ip,
                self.inner.id(),
                failure_scope,
                msg
            );
            self.send_login_error(msg).await;
            sleep(1.).await;
            return Some(false);
        }
        if let TerminalAuthorizationMode::OsLogin { failure, scope } = auth_mode {
            self.update_failure_with_scope(failure, true, 0, scope);
        }

        if let Some(is_user) =
            terminal_service::is_service_specified_user(&self.terminal_service_id)
        {
            if let Some(user_token) = &self.terminal_user_token {
                let has_service_token = user_token.to_terminal_service_token().is_some();
                if is_user != has_service_token {
                    log::error!(
                        "Terminal service user mismatch: ip={} conn_id={} service_is_user={} has_service_token={}. The service ID may have been manually changed in the configuration, causing validation to fail.",
                        self.ip,
                        self.inner.id(),
                        is_user,
                        has_service_token
                    );
                    // No need to translate the following message, because it is in an abnormal case.
                    self.send_login_error("Terminal service user mismatch detected.")
                        .await;
                    sleep(1.).await;
                    return Some(false);
                }
            }
        }
        #[cfg(not(target_os = "macos"))]
        if is_terminal_os_login {
            self.try_start_cm_ipc();
        }
        None
    }

    #[cfg(any(target_os = "android", target_os = "ios"))]
    async fn prepare_terminal_login_for_authorization(&mut self) -> Option<bool> {
        None
    }

    // Try to parse connection IP as IPv6 address, returning /64, /56, and /48 prefixes.
    // Parsing an IPv4 address just returns None.
    // note: we specifically don't use hbb_common::is_ipv6_str to avoid divergence issues
    // between its regex and the system std::net::Ipv6Addr implementation.
    fn get_ipv6_prefixes(&self) -> Option<(String, String, String)> {
        fn mask_u128(addr: u128, prefix: u8) -> u128 {
            let mask = if prefix == 0 || prefix > 128 {
                0
            } else {
                (!0u128) << (128 - prefix)
            };
            addr & mask
        }
        // eliminate zone-ids like "fe80::1%eth0"
        let ip_only = self.ip.split('%').next().unwrap_or(&self.ip).trim();
        let ip = Ipv6Addr::from_str(ip_only).ok()?;

        let as_u128 = u128::from_be_bytes(ip.octets());

        let p64 = Ipv6Addr::from(mask_u128(as_u128, 64).to_be_bytes()).to_string() + "/64";
        let p56 = Ipv6Addr::from(mask_u128(as_u128, 56).to_be_bytes()).to_string() + "/56";
        let p48 = Ipv6Addr::from(mask_u128(as_u128, 48).to_be_bytes()).to_string() + "/48";

        Some((p64, p56, p48))
    }

    fn bump_failure_entry(mut cur: (i32, i32, i32), time: i32) -> (i32, i32, i32) {
        if cur.0 == time {
            cur.1 += 1;
            cur.2 += 1;
        } else {
            cur.0 = time;
            cur.1 = 1;
            cur.2 += 1;
        }
        cur
    }

    fn update_failure(&self, failure: ((i32, i32, i32), i32), remove: bool, i: usize) {
        self.update_failure_with_scope(failure, remove, i, FailureScope::Default);
    }

    fn update_failure_with_scope(
        &self,
        (failure, time): ((i32, i32, i32), i32),
        remove: bool,
        i: usize,
        scope: FailureScope,
    ) {
        let os_credential_scope = matches!(scope, FailureScope::TerminalOsLogin);
        if os_credential_scope {
            if !remove {
                record_os_credential_failure(scope);
            }
            return;
        }

        let map_mutex = &LOGIN_FAILURES[i];
        if remove {
            if failure.0 != 0 {
                if let Some((p64, p56, p48)) = self.get_ipv6_prefixes() {
                    let mut m = map_mutex.lock().unwrap();
                    m.remove(&p64);
                    m.remove(&p56);
                    m.remove(&p48);
                    m.remove(&self.ip);
                } else {
                    map_mutex.lock().unwrap().remove(&self.ip);
                }
            }
            return;
        }
        // Bump the prefixes, fetching existing values
        if let Some((p64, p56, p48)) = self.get_ipv6_prefixes() {
            let mut m = map_mutex.lock().unwrap();
            for key in [p64, p56, p48] {
                let cur = m.get(&key).copied().unwrap_or((0, 0, 0));
                m.insert(key, Self::bump_failure_entry(cur, time));
            }
            let current_ip = m.get(&self.ip).copied().unwrap_or((0, 0, 0));
            m.insert(self.ip.clone(), Self::bump_failure_entry(current_ip, time));
        } else {
            // Re-read the full IP bucket in case another failed attempt updated it.
            let mut m = map_mutex.lock().unwrap();
            let current_ip = m.get(&self.ip).copied().unwrap_or((0, 0, 0));
            m.insert(self.ip.clone(), Self::bump_failure_entry(current_ip, time));
        }
    }

    async fn check_failure_ipv6_prefix(
        &mut self,
        i: usize,
        time: i32,
        prefix: &str,
        prefix_num: i8,
        thresh: i32,
    ) -> Option<(((i32, i32, i32), i32), bool)> {
        let failure_prefix = LOGIN_FAILURES[i]
            .lock()
            .unwrap()
            .get(prefix)
            .copied()
            .unwrap_or((0, 0, 0));

        if failure_prefix.2 > thresh {
            self.send_login_error(format!(
                "Too many wrong attempts for IPv6 prefix /{}",
                prefix_num
            ))
            .await;
            self.post_alarm_audit(
                AlarmAuditType::ExceedIPv6PrefixAttempts,
                json!({
                            "ip": self.ip,
                            "id": self.lr.my_id.clone(),
                            "name": self.lr.my_name.clone(),
                }),
            );
            Some(((failure_prefix, time), false))
        } else {
            None
        }
    }

    async fn check_failure(&mut self, i: usize) -> (((i32, i32, i32), i32), bool) {
        self.check_failure_with_scope(i, FailureScope::Default)
            .await
    }

    async fn check_failure_with_scope(
        &mut self,
        i: usize,
        scope: FailureScope,
    ) -> (((i32, i32, i32), i32), bool) {
        let time = (get_time() / 60_000) as i32;

        if matches!(scope, FailureScope::TerminalOsLogin) {
            let decision = evaluate_os_credential_policy(scope, get_time());
            let res = if decision.allowed {
                true
            } else {
                log::warn!(
                    "OS credential login blocked by policy: ip={} conn_id={} i={} msg='{}'",
                    self.ip,
                    self.inner.id(),
                    i,
                    decision.login_error.as_deref().unwrap_or("")
                );
                if let Some(login_error) = decision.login_error {
                    // Rare branch and currently temporary response copy; translation can be added later if needed.
                    self.send_login_error(login_error).await;
                }
                if let Some(audit) = decision.audit {
                    // For OS blocked/backoff events, we currently emit one alarm report per blocked attempt.
                    // TODO: Add unified cumulative/aggregation fields across alarm producers.
                    self.post_alarm_audit(
                        audit,
                        json!({
                                    "ip": self.ip,
                                    "id": self.lr.my_id.clone(),
                                    "name": self.lr.my_name.clone(),
                        }),
                    );
                }
                false
            };
            return (((0, 0, 0), time), res);
        }

        // IPv6 addresses are cheap to make so we check prefix/netblock as well
        if let Some((p64, p56, p48)) = self.get_ipv6_prefixes() {
            if let Some(res) = self.check_failure_ipv6_prefix(i, time, &p64, 64, 60).await {
                return res;
            }
            if let Some(res) = self.check_failure_ipv6_prefix(i, time, &p56, 56, 80).await {
                return res;
            }
            if let Some(res) = self.check_failure_ipv6_prefix(i, time, &p48, 48, 100).await {
                return res;
            }
        }

        // checks IPv6 and IPv4 direct addresses
        let failure = LOGIN_FAILURES[i]
            .lock()
            .unwrap()
            .get(&self.ip)
            .copied()
            .unwrap_or((0, 0, 0));

        let res = if failure.2 > 30 {
            self.send_login_error("Too many wrong attempts").await;
            self.post_alarm_audit(
                AlarmAuditType::ExceedThirtyAttempts,
                json!({
                            "ip": self.ip,
                            "id": self.lr.my_id.clone(),
                            "name": self.lr.my_name.clone(),
                }),
            );
            false
        } else if time == failure.0 && failure.1 > 6 {
            self.send_login_error("Please try 1 minute later").await;
            self.post_alarm_audit(
                AlarmAuditType::SixAttemptsWithinOneMinute,
                json!({
                            "ip": self.ip,
                            "id": self.lr.my_id.clone(),
                            "name": self.lr.my_name.clone(),
                }),
            );
            false
        } else {
            true
        };
        ((failure, time), res)
    }

    fn refresh_video_display(&self, display: Option<usize>) {
        self.request_video_refresh(display, video_service::OPTION_REFRESH);
    }

    fn force_refresh_video_display(&self, display: Option<usize>) {
        self.request_video_refresh(display, video_service::OPTION_FORCE_REFRESH);
    }

    fn request_video_refresh(&self, display: Option<usize>, option: &str) {
        video_service::refresh();
        self.server.upgrade().map(|s| {
            s.read().unwrap().set_video_service_opt(
                display.map(|d| (self.video_source(), d)),
                option,
                super::service::SERVICE_OPTION_VALUE_TRUE,
            );
        });
    }

    async fn handle_switch_display(&mut self, s: SwitchDisplay) {
        let display_idx = s.display as usize;
        if self.display_idx != display_idx {
            if let Some(server) = self.server.upgrade() {
                if !self.switch_display_to(display_idx, server.clone()) {
                    return;
                }

                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                if !self.view_camera && s.width != 0 && s.height != 0 {
                    self.change_resolution(
                        None,
                        &Resolution {
                            width: s.width,
                            height: s.height,
                            ..Default::default()
                        },
                    );
                }
            }

            // Send display changed message.
            // 1. For compatibility with old versions ( < 1.2.4 ).
            // 2. Sciter version.
            // 3. Update `SupportedResolutions`.
            if let Some(msg_out) =
                video_service::make_display_changed_msg(self.display_idx, None, self.video_source())
            {
                self.send(msg_out).await;
            }
        }
    }

    fn video_source_count(video_source: VideoSource) -> usize {
        match video_source {
            VideoSource::Monitor => display_service::get_sync_displays().len(),
            VideoSource::Camera => camera::Cameras::get_sync_cameras().len(),
        }
    }

    fn video_source(&self) -> VideoSource {
        if self.view_camera {
            VideoSource::Camera
        } else {
            VideoSource::Monitor
        }
    }

    fn switch_display_to(&mut self, display_idx: usize, server: Arc<RwLock<Server>>) -> bool {
        let source_count = Self::video_source_count(self.video_source());
        if display_idx >= source_count {
            // Do not remap an explicit switch: its resolution belongs to the requested source.
            log::warn!(
                "Ignore switch to invalid {:?} index {}, available source count: {}",
                self.video_source(),
                display_idx,
                source_count
            );
            return false;
        }

        let new_service_name = video_service::get_service_name(self.video_source(), display_idx);
        let old_service_name =
            video_service::get_service_name(self.video_source(), self.display_idx);
        let mut lock = server.write().unwrap();
        if !lock.contains(&new_service_name) {
            lock.add_service(Box::new(video_service::new(
                self.video_source(),
                display_idx,
            )));
        }
        // For versions greater than 1.2.4, a `CaptureDisplays` message will be sent immediately.
        // Unnecessary capturers will be removed then.
        if !crate::common::is_support_multi_ui_session(&self.lr.version) {
            lock.subscribe(&old_service_name, self.inner.clone(), false);
        }
        lock.subscribe(&new_service_name, self.inner.clone(), true);
        self.display_idx = display_idx;
        true
    }

    #[cfg(windows)]
    async fn handle_elevation_request(&mut self, para: portable_client::StartPara) {
        let mut err;
        if !self.keyboard || self.kapi_join_mode.is_view_only() {
            err = "No permission".to_string();
        } else {
            err = "No need to elevate".to_string();
            if !crate::platform::is_installed() && !portable_client::running() {
                err = portable_client::start_portable_service(para)
                    .err()
                    .map_or("".to_string(), |e| e.to_string());
            }
        }

        let mut misc = Misc::new();
        misc.set_elevation_response(err);
        let mut msg = Message::new();
        msg.set_misc(misc);
        self.send(msg).await;
        self.update_auto_disconnect_timer();
    }

    async fn capture_displays(&mut self, add: &[usize], sub: &[usize], set: &[usize]) {
        let video_source = self.video_source();
        let source_count = Self::video_source_count(video_source);
        // Only add/set can create services; sub only narrows existing subscriptions.
        let valid_add = add
            .iter()
            .copied()
            .filter(|display| *display < source_count)
            .collect::<Vec<_>>();
        let valid_sub = sub
            .iter()
            .copied()
            .filter(|display| *display < source_count)
            .collect::<Vec<_>>();
        let valid_set = set
            .iter()
            .copied()
            .filter(|display| *display < source_count)
            .collect::<Vec<_>>();
        let invalid_count =
            add.len() + sub.len() + set.len() - valid_add.len() - valid_sub.len() - valid_set.len();
        if invalid_count != 0 {
            log::warn!(
                "Ignore {} invalid {:?} indices, available source count: {}",
                invalid_count,
                video_source,
                source_count
            );
        }
        // Passing an invalid sub request as an empty exclude list would unsubscribe all services.
        if (!add.is_empty() && valid_add.is_empty())
            || (add.is_empty() && !sub.is_empty() && valid_sub.is_empty())
            || (add.is_empty() && sub.is_empty() && !set.is_empty() && valid_set.is_empty())
        {
            return;
        }

        if let Some(server) = self.server.upgrade() {
            let mut lock = server.write().unwrap();
            for display in valid_add.iter() {
                let service_name = video_service::get_service_name(video_source, *display);
                if !lock.contains(&service_name) {
                    lock.add_service(Box::new(video_service::new(video_source, *display)));
                }
            }
            for display in valid_set.iter() {
                let service_name = video_service::get_service_name(video_source, *display);
                if !lock.contains(&service_name) {
                    lock.add_service(Box::new(video_service::new(video_source, *display)));
                }
            }
            if !add.is_empty() {
                lock.capture_displays(self.inner.clone(), video_source, &valid_add, true, false);
            } else if !sub.is_empty() {
                lock.capture_displays(self.inner.clone(), video_source, &valid_sub, false, true);
            } else {
                lock.capture_displays(self.inner.clone(), video_source, &valid_set, true, true);
            }
            self.multi_ui_session = lock.get_subbed_displays_count(self.inner.id()) > 1;
            if self.follow_remote_window {
                lock.subscribe(
                    NAME_WINDOW_FOCUS,
                    self.inner.clone(),
                    !self.multi_ui_session,
                );
            }
            drop(lock);
        }
    }

    #[cfg(windows)]
    async fn toggle_virtual_display(&mut self, t: ToggleVirtualDisplay) {
        let make_msg = |text: String| {
            let mut msg_out = Message::new();
            let res = MessageBox {
                msgtype: "nook-nocancel-hasclose".to_owned(),
                title: "Virtual display".to_owned(),
                text,
                link: "".to_owned(),
                ..Default::default()
            };
            msg_out.set_message_box(res);
            msg_out
        };

        if t.on {
            if !virtual_display_manager::is_virtual_display_supported() {
                self.send(make_msg("idd_not_support_under_win10_2004_tip".to_string()))
                    .await;
            } else {
                if let Err(e) = virtual_display_manager::plug_in_monitor(t.display as _, Vec::new())
                {
                    log::error!("Failed to plug in virtual display: {}", e);
                    self.send(make_msg(format!(
                        "Failed to plug in virtual display: {}",
                        e
                    )))
                    .await;
                }
            }
        } else {
            if let Err(e) = virtual_display_manager::plug_out_monitor(t.display, false, true) {
                log::error!("Failed to plug out virtual display {}: {}", t.display, e);
                self.send(make_msg(format!(
                    "Failed to plug out virtual displays: {}",
                    e
                )))
                .await;
            }
        }
    }

    async fn toggle_privacy_mode(&mut self, t: TogglePrivacyMode) {
        if t.on {
            self.turn_on_privacy(t.impl_key).await;
        } else {
            self.turn_off_privacy(t.impl_key).await;
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn change_resolution(&mut self, d: Option<usize>, r: &Resolution) {
        if r.width <= 0 || r.height <= 0 {
            return;
        }
        if self.keyboard && !self.kapi_join_mode.is_view_only() {
            if let Ok(displays) = display_service::try_get_displays() {
                let display_idx = d.unwrap_or(self.display_idx);
                if let Some(display) = displays.get(display_idx) {
                    let name = display.name();
                    #[cfg(windows)]
                    if let Some(_ok) =
                        virtual_display_manager::rustdesk_idd::change_resolution_if_is_virtual_display(
                            &name,
                            r.width as _,
                            r.height as _,
                        )
                    {
                        return;
                    }
                    #[allow(unused_mut)]
                    let mut record_changed = true;
                    #[cfg(windows)]
                    if virtual_display_manager::amyuni_idd::is_my_display(&name) {
                        record_changed = false;
                    }
                    let cur_resolution = crate::platform::current_resolution(&name).ok();
                    if let Some(cur) = cur_resolution.as_ref() {
                        if cur.width == r.width && cur.height == r.height {
                            return;
                        }
                    }
                    let original_hidpi = crate::platform::is_current_mode_hidpi(&name);
                    #[cfg(not(target_os = "macos"))]
                    let scale = 1.0;
                    #[cfg(target_os = "macos")]
                    let scale = display.scale();
                    let original = cur_resolution
                        .map(|cur| (cur.width, cur.height))
                        .unwrap_or_else(|| {
                            (
                                ((display.width() as f64) / scale).round() as _,
                                (display.height() as f64 / scale).round() as _,
                            )
                        });
                    if let Err(e) =
                        crate::platform::change_resolution(&name, r.width as _, r.height as _)
                    {
                        log::error!(
                            "Failed to change resolution '{}' to ({},{}): {:?}",
                            &name,
                            r.width,
                            r.height,
                            e
                        );
                    } else if record_changed {
                        display_service::set_last_changed_resolution(
                            &name,
                            original,
                            original_hidpi,
                            (r.width, r.height),
                        );
                    }
                }
            }
        }
    }

    pub async fn handle_voice_call(&mut self, accepted: bool) {
        if let Some(ts) = self.voice_call_request_timestamp.take() {
            let msg = new_voice_call_response(ts.get(), accepted);
            if accepted {
                crate::audio_service::set_voice_call_input_device(
                    crate::get_default_sound_input(),
                    false,
                );
                self.send_to_cm(Data::StartVoiceCall);
            } else {
                self.send_to_cm(Data::CloseVoiceCall("".to_owned()));
            }
            self.send(msg).await;
            self.voice_calling = accepted;
            if self.is_authed_view_camera_conn() {
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        super::audio_service::NAME,
                        self.inner.clone(),
                        self.audio_enabled() && accepted,
                    );
                }
            }
        } else {
            log::warn!("Possible a voice call attack.");
        }
    }

    pub async fn close_voice_call(&mut self) {
        crate::audio_service::set_voice_call_input_device(None, true);
        // Notify the connection manager that the voice call has been closed.
        self.send_to_cm(Data::CloseVoiceCall("".to_owned()));
        self.voice_calling = false;
        if self.is_authed_view_camera_conn() {
            if let Some(s) = self.server.upgrade() {
                s.write()
                    .unwrap()
                    .subscribe(super::audio_service::NAME, self.inner.clone(), false);
            }
        }
    }

    fn requested_image_quality(o: &OptionMessage) -> Option<i32> {
        let quality = match o.image_quality.enum_value().ok()? {
            ImageQuality::NotSet => o.custom_image_quality,
            q => q.value(),
        };
        (quality > 0).then_some(quality)
    }

    async fn update_options(&mut self, o: &OptionMessage) {
        log::info!("Option update: {:?}", o);
        if let Some(q) = Self::requested_image_quality(o) {
            video_service::VIDEO_QOS
                .lock()
                .unwrap()
                .user_image_quality(self.inner.id(), q);
            #[cfg(target_os = "macos")]
            sync_macos_mobile_capture_scale();
        }
        if o.custom_fps > 0 {
            video_service::VIDEO_QOS
                .lock()
                .unwrap()
                .user_custom_fps(self.inner.id(), o.custom_fps as _);
        }
        if let Some(q) = o.supported_decoding.clone().take() {
            scrap::codec::Encoder::update(scrap::codec::EncodingUpdate::Update(self.inner.id(), q));
        }
        if let Ok(q) = o.lock_after_session_end.enum_value() {
            if q != BoolOption::NotSet {
                self.lock_after_session_end = q == BoolOption::Yes;
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if let Ok(q) = o.show_remote_cursor.enum_value() {
            if q != BoolOption::NotSet {
                self.show_remote_cursor = q == BoolOption::Yes;
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        NAME_CURSOR,
                        self.inner.clone(),
                        self.peer_keyboard_enabled() || self.show_remote_cursor,
                    );
                    s.write().unwrap().subscribe(
                        NAME_POS,
                        self.inner.clone(),
                        self.show_remote_cursor,
                    );
                }
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if let Ok(q) = o.follow_remote_cursor.enum_value() {
            if q != BoolOption::NotSet {
                self.follow_remote_cursor = q == BoolOption::Yes;
            }
        }
        if let Ok(q) = o.follow_remote_window.enum_value() {
            if q != BoolOption::NotSet {
                self.follow_remote_window = q == BoolOption::Yes;
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        NAME_WINDOW_FOCUS,
                        self.inner.clone(),
                        self.follow_remote_window,
                    );
                }
            }
        }
        if let Ok(q) = o.disable_audio.enum_value() {
            if q != BoolOption::NotSet {
                self.disable_audio = q == BoolOption::Yes;
                if let Some(s) = self.server.upgrade() {
                    if self.is_authed_view_camera_conn() {
                        if self.voice_calling || !self.audio_enabled() {
                            s.write().unwrap().subscribe(
                                super::audio_service::NAME,
                                self.inner.clone(),
                                self.audio_enabled(),
                            );
                        }
                    } else {
                        s.write().unwrap().subscribe(
                            super::audio_service::NAME,
                            self.inner.clone(),
                            self.audio_enabled(),
                        );
                    }
                }
            }
        }
        #[cfg(any(target_os = "windows", feature = "unix-file-copy-paste"))]
        if let Ok(q) = o.enable_file_transfer.enum_value() {
            if q != BoolOption::NotSet {
                self.enable_file_transfer = q == BoolOption::Yes;
                #[cfg(target_os = "windows")]
                self.send_to_cm(ipc::Data::ClipboardFileEnabled(
                    self.file_transfer_enabled(),
                ));
                #[cfg(feature = "unix-file-copy-paste")]
                if !self.enable_file_transfer {
                    self.try_empty_file_clipboard();
                }
                #[cfg(feature = "unix-file-copy-paste")]
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        super::clipboard_service::FILE_NAME,
                        self.inner.clone(),
                        self.can_sub_file_clipboard_service(),
                    );
                }
            }
        }
        if let Ok(q) = o.disable_clipboard.enum_value() {
            if q != BoolOption::NotSet {
                self.disable_clipboard = q == BoolOption::Yes;
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        super::clipboard_service::NAME,
                        self.inner.clone(),
                        self.can_sub_clipboard_service(),
                    );
                }
            }
        }
        if let Ok(q) = o.disable_keyboard.enum_value() {
            if q != BoolOption::NotSet {
                self.disable_keyboard = q == BoolOption::Yes;
                if let Some(s) = self.server.upgrade() {
                    s.write().unwrap().subscribe(
                        super::clipboard_service::NAME,
                        self.inner.clone(),
                        self.can_sub_clipboard_service(),
                    );
                    #[cfg(feature = "unix-file-copy-paste")]
                    s.write().unwrap().subscribe(
                        super::clipboard_service::FILE_NAME,
                        self.inner.clone(),
                        self.can_sub_file_clipboard_service(),
                    );
                    s.write().unwrap().subscribe(
                        NAME_CURSOR,
                        self.inner.clone(),
                        self.peer_keyboard_enabled() || self.show_remote_cursor,
                    );
                }
            }
        }
        // For compatibility with old versions ( < 1.2.4 ).
        if hbb_common::get_version_number(&self.lr.version)
            < hbb_common::get_version_number("1.2.4")
        {
            if let Ok(q) = o.privacy_mode.enum_value() {
                if self.keyboard {
                    match q {
                        BoolOption::Yes => {
                            self.turn_on_privacy("".to_owned()).await;
                        }
                        BoolOption::No => {
                            self.turn_off_privacy("".to_owned()).await;
                        }
                        _ => {}
                    }
                }
            }
        }
        if let Ok(q) = o.block_input.enum_value() {
            if self.keyboard && self.block_input && !self.kapi_join_mode.is_view_only() {
                match q {
                    BoolOption::Yes => {
                        self.tx_input.send(MessageInput::BlockOn).ok();
                    }
                    BoolOption::No => {
                        self.tx_input.send(MessageInput::BlockOff).ok();
                    }
                    _ => {}
                }
            } else {
                if q != BoolOption::NotSet {
                    let state = if q == BoolOption::Yes {
                        back_notification::BlockInputState::BlkOnFailed
                    } else {
                        back_notification::BlockInputState::BlkOffFailed
                    };
                    if let Some(tx) = &self.inner.tx {
                        Self::send_block_input_error(tx, state, "No permission".to_string());
                    }
                }
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if let Ok(q) = o.terminal_persistent.enum_value() {
            if q != BoolOption::NotSet {
                self.update_terminal_persistence(q == BoolOption::Yes).await;
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        if let Ok(q) = o.show_my_cursor.enum_value() {
            if q != BoolOption::NotSet
                && (q != BoolOption::Yes || !self.kapi_join_mode.is_view_only())
            {
                use crate::whiteboard;
                self.show_my_cursor = q == BoolOption::Yes;
                #[cfg(target_os = "windows")]
                let is_lower_win10 = !crate::platform::windows::is_win_10_or_greater();
                #[cfg(not(target_os = "windows"))]
                let is_lower_win10 = false;
                #[cfg(target_os = "linux")]
                let is_linux_supported = crate::whiteboard::is_supported();
                #[cfg(not(target_os = "linux"))]
                let is_linux_supported = false;
                let not_support_msg = if is_lower_win10 {
                    "Windows 10 or greater is required."
                } else if cfg!(target_os = "linux") && !is_linux_supported {
                    "This feature is not supported on native Wayland, please install XWayland or switch to X11."
                } else {
                    ""
                };
                if q == BoolOption::Yes {
                    if not_support_msg.is_empty() {
                        whiteboard::register_whiteboard(whiteboard::get_key_cursor(self.inner.id));
                    } else {
                        let mut msg_out = Message::new();
                        let res = MessageBox {
                            msgtype: "nook-nocancel-hasclose".to_owned(),
                            title: "Show my cursor".to_owned(),
                            text: not_support_msg.to_owned(),
                            link: "".to_owned(),
                            ..Default::default()
                        };
                        msg_out.set_message_box(res);
                        self.send(msg_out).await;
                    }
                } else {
                    if not_support_msg.is_empty() {
                        whiteboard::unregister_whiteboard(whiteboard::get_key_cursor(
                            self.inner.id,
                        ));
                    }
                }
            }
        }
    }

    async fn turn_on_privacy(&mut self, impl_key: String) {
        if !self.is_authed_remote_conn() || !self.peer_keyboard_enabled() || !self.privacy_mode {
            let msg_out = crate::common::make_privacy_mode_msg(
                back_notification::PrivacyModeState::PrvOnFailedDenied,
                impl_key,
            );
            self.send(msg_out).await;
            return;
        }

        let msg_out = if !privacy_mode::is_privacy_mode_supported() {
            crate::common::make_privacy_mode_msg_with_details(
                back_notification::PrivacyModeState::PrvNotSupported,
                "Unsupported. 1 Multi-screen is not supported. 2 Please confirm the license is activated.".to_string(),
                impl_key,
            )
        } else {
            let is_pre_privacy_on = privacy_mode::is_in_privacy_mode();
            let pre_impl_key = privacy_mode::get_cur_impl_key();

            if is_pre_privacy_on
                && !crate::kapi_privacy_guard::can_client_disable_privacy_guard(
                    self.is_effective_privacy_guard_active(),
                    self.kapi_ticket_scope.as_deref(),
                )
            {
                let active_impl = pre_impl_key.unwrap_or(impl_key);
                let msg_out = crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvOnSucceeded,
                    crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                    active_impl,
                );
                self.send(msg_out).await;
                return;
            }

            if is_pre_privacy_on {
                if let Some(pre_impl_key) = pre_impl_key {
                    if !privacy_mode::is_current_privacy_mode_impl(&pre_impl_key) {
                        let off_msg = crate::common::make_privacy_mode_msg(
                            back_notification::PrivacyModeState::PrvOffSucceeded,
                            pre_impl_key,
                        );
                        self.send(off_msg).await;
                    }
                }
            }

            let turn_on_res = privacy_mode::turn_on_privacy(&impl_key, self.inner.id).await;
            match turn_on_res {
                Some(Ok(res)) => {
                    if res {
                        let err_msg = privacy_mode::check_privacy_mode_err(
                            self.inner.id,
                            self.display_idx,
                            5_000,
                        );
                        if err_msg.is_empty() {
                            if self.is_superseded_by_newer_remote_or_handoff() {
                                return;
                            }
                            privacy_mode::close_other_remote_connections_for_privacy(self.inner.id);
                            if crate::kapi_privacy_guard::is_privacy_guard_enabled() {
                                self.kapi_privacy_guard_active = true;
                            }
                            self.spawn_active_session_heartbeat();
                            crate::common::make_privacy_mode_msg_with_details(
                                back_notification::PrivacyModeState::PrvOnSucceeded,
                                crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                                impl_key,
                            )
                        } else {
                            log::error!(
                                "Check privacy mode failed: {}, turn off privacy mode.",
                                &err_msg
                            );
                            let _ = Self::turn_off_privacy_to_msg(self.inner.id, String::new());
                            crate::common::make_privacy_mode_msg_with_details(
                                back_notification::PrivacyModeState::PrvOnFailed,
                                err_msg,
                                impl_key,
                            )
                        }
                    } else {
                        crate::common::make_privacy_mode_msg(
                            back_notification::PrivacyModeState::PrvOnFailed,
                            impl_key,
                        )
                    }
                }
                Some(Err(e)) => {
                    log::error!("Failed to turn on privacy mode. {}", e);
                    if privacy_mode::is_in_privacy_mode() {
                        // Use this connection's ID so a failed request cannot disable another
                        // connection's privacy mode: INVALID_PRIVACY_MODE_CONN_ID would bypass
                        // the ownership check (see `check_off_conn_id`).
                        let _ = Self::turn_off_privacy_to_msg(self.inner.id, String::new());
                    }
                    crate::common::make_privacy_mode_msg_with_details(
                        back_notification::PrivacyModeState::PrvOnFailed,
                        e.to_string(),
                        impl_key,
                    )
                }
                None => crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvOffFailed,
                    "Not supported".to_string(),
                    impl_key,
                ),
            }
        };
        self.send(msg_out).await;
    }

    #[inline]
    fn is_effective_privacy_guard_active(&self) -> bool {
        self.kapi_privacy_guard_active
            || (privacy_mode::is_privacy_participant(self.inner.id())
                && crate::kapi_privacy_guard::is_privacy_guard_enabled())
    }

    async fn turn_off_privacy(&mut self, impl_key: String) {
        if !self.is_authed_remote_conn()
            || !self.peer_keyboard_enabled()
            || !self.privacy_mode
            || !crate::kapi_privacy_guard::can_client_disable_privacy_guard(
                self.is_effective_privacy_guard_active(),
                self.kapi_ticket_scope.as_deref(),
            )
        {
            let msg_out = crate::common::make_privacy_mode_msg_with_details(
                back_notification::PrivacyModeState::PrvOffFailed,
                "Privacy mode is enforced by host".to_string(),
                impl_key,
            );
            self.send(msg_out).await;
            return;
        }
        let msg_out = if !privacy_mode::is_privacy_mode_supported() {
            crate::common::make_privacy_mode_msg_with_details(
                back_notification::PrivacyModeState::PrvNotSupported,
                // This error message is used for magnifier. It is ok to use it here.
                "Unsupported. 1 Multi-screen is not supported. 2 Please confirm the license is activated.".to_string(),
                impl_key,
            )
        } else {
            let (turn_off_res, other_participants) =
                privacy_mode::turn_off_privacy_returning_participants(self.inner.id(), None);
            if matches!(turn_off_res, Some(Ok(_))) {
                self.kapi_privacy_guard_active = false;
                self.spawn_active_session_heartbeat();
                for other_cid in other_participants {
                    let conns = AUTHED_CONNS.lock().unwrap();
                    if let Some(c) = conns.iter().find(|c| c.conn_id == other_cid) {
                        let _ = c.sender.send(ipc::Data::PrivacyModeState((
                            other_cid,
                            privacy_mode::PrivacyModeState::OffSucceeded,
                            impl_key.clone(),
                        )));
                    }
                }
                crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvOffSucceeded,
                    crate::kapi_privacy_guard::KAPI_PRIVACY_SILENT_DETAILS.to_owned(),
                    impl_key,
                )
            } else {
                Self::turn_off_privacy_result_to_msg(turn_off_res, impl_key)
            }
        };
        self.send(msg_out).await;
    }

    pub fn turn_off_privacy_to_msg(_conn_id: i32, impl_key: String) -> Message {
        Self::turn_off_privacy_result_to_msg(
            privacy_mode::turn_off_privacy(_conn_id, None),
            impl_key,
        )
    }

    fn turn_off_privacy_result_to_msg(
        turn_off_res: Option<hbb_common::ResultType<()>>,
        impl_key: String,
    ) -> Message {
        match turn_off_res {
            Some(Ok(_)) => crate::common::make_privacy_mode_msg(
                back_notification::PrivacyModeState::PrvOffSucceeded,
                impl_key,
            ),
            Some(Err(e)) => {
                log::error!("Failed to turn off privacy mode {}", e);
                crate::common::make_privacy_mode_msg_with_details(
                    back_notification::PrivacyModeState::PrvOffFailed,
                    e.to_string(),
                    impl_key,
                )
            }
            None => crate::common::make_privacy_mode_msg_with_details(
                back_notification::PrivacyModeState::PrvOffFailed,
                "Not supported".to_string(),
                impl_key,
            ),
        }
    }

    #[cfg(target_os = "macos")]
    fn macos_close_privacy_serialized(
        conn_id: i32,
        session_key: &SessionKey,
        actor_user_id: Option<&str>,
        actor_scope: Option<&str>,
        guard_active: bool,
        auto_unlocked_hint: bool,
        lock_required: bool,
    ) -> bool {
        crate::kapi_privacy_guard::run_serialized_with_auto_unlock(|| {
            let cur_epoch = crate::kapi_privacy_guard::current_privacy_mode_epoch();
            let was_auto_unlocked = auto_unlocked_hint
                || crate::kapi_privacy_guard::is_session_auto_unlocked(conn_id)
                || (cur_epoch != 0
                    && !other_live_privacy_owner(conn_id)
                    && (crate::kapi_privacy_guard::is_epoch_auto_unlocked(cur_epoch)
                        || crate::kapi_privacy_guard::epoch_has_submitted_auto_unlock(cur_epoch)));
            let propagate_to_live_owner = || {
                other_live_privacy_owner(conn_id)
                    && privacy_mode::propagate_auto_unlocked_to_other_privacy_owner(
                        conn_id,
                        was_auto_unlocked,
                    )
                    && other_live_privacy_owner(conn_id)
            };
            let handoff_to_newer = || -> bool {
                let owns_now = privacy_mode::get_privacy_mode_conn_id() == Some(conn_id);
                if owns_now {
                    // Always hand off to a live KapiDesk takeover successor first (preserving
                    // Privacy Guard or manual Privacy Mode zero-flicker across devices).
                    if privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                        conn_id,
                        actor_user_id,
                        actor_scope,
                        None,
                        was_auto_unlocked,
                    )
                    .is_some()
                    {
                        return true;
                    }
                    let should_keep_shield = crate::kapi_privacy_guard::is_privacy_guard_enabled()
                        || guard_active
                        || was_auto_unlocked;
                    if should_keep_shield {
                        return privacy_mode::transfer_privacy_to_latest_session_remote(
                            conn_id,
                            session_key,
                            was_auto_unlocked,
                        )
                        .is_some();
                    } else if raii::AuthedConnID::latest_session_remote_conn_id(
                        conn_id,
                        session_key,
                    )
                    .is_some()
                    {
                        // Manual privacy mode (`kapi-privacy-guard=N`, `!guard_active && !was_auto_unlocked`):
                        // turn off cleanly and forward any concurrently pushed auto-unlocked mark.
                        privacy_mode::macos::turn_off_before_lock(conn_id);
                        let _ =
                            raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                                conn_id,
                                session_key,
                                false,
                            );
                        return true;
                    }
                    return false;
                }
                raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                    conn_id,
                    session_key,
                    was_auto_unlocked,
                )
                .is_some()
                    || raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                        conn_id,
                        actor_user_id,
                        actor_scope,
                        None,
                        was_auto_unlocked,
                    )
                    .is_some()
                    || privacy_mode::transfer_auto_unlocked_to_any_other_live_remote(
                        conn_id,
                        was_auto_unlocked,
                    )
            };
            if handoff_to_newer() {
                return false;
            }
            if propagate_to_live_owner() {
                return false;
            }
            if cur_epoch != 0 && UNCONFIRMED_RELOCK_EPOCH.load(Ordering::Acquire) == cur_epoch {
                if !crate::kapi_privacy_guard::is_screen_locked_fast() {
                    return true;
                }
                UNCONFIRMED_RELOCK_EPOCH.store(0, Ordering::Release);
            }
            let lock_for_privacy = crate::kapi_privacy_guard::is_privacy_lock_on_exit_enabled();
            if !lock_required && (!lock_for_privacy || (!guard_active && !was_auto_unlocked)) {
                crate::kapi_privacy_guard::clear_session_auto_unlocked(conn_id);
                privacy_mode::macos::turn_off_before_lock(conn_id);
                return false;
            }
            let mut locked_confirmed = false;
            if crate::kapi_privacy_guard::lock_screen_native() {
                for _ in 0..40 {
                    if crate::kapi_privacy_guard::is_screen_locked_fast() {
                        locked_confirmed = true;
                        break;
                    }
                    if handoff_to_newer() {
                        return false;
                    }
                    if propagate_to_live_owner() {
                        return false;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
            if !locked_confirmed {
                log::warn!(
                    "#{} Native lock unconfirmed; trying CGSession -suspend fallback before lifting shield",
                    conn_id
                );
                crate::kapi_privacy_guard::record_lock_on_close_now();
                crate::platform::macos::lock_screen();
                for _ in 0..10 {
                    if crate::kapi_privacy_guard::is_screen_locked_fast() {
                        locked_confirmed = true;
                        break;
                    }
                    if handoff_to_newer() {
                        return false;
                    }
                    if propagate_to_live_owner() {
                        return false;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(50));
                }
            }
            if handoff_to_newer() {
                return false;
            }
            if propagate_to_live_owner() {
                return false;
            }
            if !locked_confirmed {
                UNCONFIRMED_RELOCK_EPOCH.store(cur_epoch, Ordering::Release);
                log::error!(
                    "#{} Screen lock unconfirmed after native and CGSession attempts. Keeping privacy shield latched",
                    conn_id
                );
            }
            finalize_relock_shield(locked_confirmed, || {
                crate::kapi_privacy_guard::clear_session_auto_unlocked(conn_id);
                privacy_mode::macos::turn_off_before_lock(conn_id);
            })
        })
    }

    async fn on_close(&mut self, reason: &str, lock: bool) {
        #[cfg(target_os = "macos")]
        mark_disconnected(&self.disconnected);
        if self.closed {
            return;
        }
        self.closed = true;
        #[cfg(target_os = "macos")]
        self.auto_unlock_tasks.close();
        // If voice A,B -> C, and A,B has voice call
        // B disconnects, C will reset the voice call input.
        //
        // It may be acceptable, because it's not a common case,
        // and it's immediately known when the input device changes.
        // C can change the input device manually in cm interface.
        //
        // We can add a (Vec<conn_id>, input device) to avoid this.
        // But it's not necessary now and we have to consider two audio services(client, server).
        crate::audio_service::set_voice_call_input_device(None, true);
        log::info!("#{} Connection closed: {}", self.inner.id(), reason);
        let privacy_owner_snapshot = privacy_mode::get_privacy_mode_conn_id();
        let owns_privacy = privacy_owner_snapshot == Some(self.inner.id());
        let initial_other_owns = privacy_owner_snapshot.map_or(false, |id| {
            id != privacy_mode::INVALID_PRIVACY_MODE_CONN_ID && id != self.inner.id()
        });
        let effective_guard_active = self.kapi_privacy_guard_active
            || (owns_privacy && crate::kapi_privacy_guard::is_privacy_guard_enabled());
        let owns_or_had_privacy = effective_guard_active || owns_privacy;
        let cur_privacy_epoch = crate::kapi_privacy_guard::current_privacy_mode_epoch();
        let auto_unlocked = crate::kapi_privacy_guard::is_session_auto_unlocked(self.inner.id())
            || (owns_or_had_privacy
                && !initial_other_owns
                && (crate::kapi_privacy_guard::is_epoch_auto_unlocked(cur_privacy_epoch)
                    || crate::kapi_privacy_guard::epoch_has_submitted_auto_unlock(
                        cur_privacy_epoch,
                    )));
        // Resolve newer sibling and execute atomic handover ONCE before computing
        // `should_lock_on_close`, eliminating the TOCTOU window where a sibling exits
        // between `session_reconnected` and `latest_session_remote_conn_id`.
        let mut handed_off = false;
        let keep_shield = crate::kapi_privacy_guard::is_privacy_guard_enabled()
            || effective_guard_active
            || auto_unlocked;
        if owns_privacy {
            if privacy_mode::transfer_privacy_to_kapi_takeover_successor(
                self.inner.id(),
                self.kapi_actor_user_id.as_deref(),
                self.kapi_ticket_scope.as_deref(),
                None,
                auto_unlocked,
            )
            .is_some()
            {
                handed_off = true;
            } else if keep_shield {
                if privacy_mode::transfer_privacy_to_latest_session_remote(
                    self.inner.id(),
                    &self.session_key(),
                    auto_unlocked,
                )
                .is_some()
                {
                    handed_off = true;
                }
            } else if raii::AuthedConnID::latest_session_remote_conn_id(
                self.inner.id(),
                &self.session_key(),
            )
            .is_some()
            {
                // Manual privacy mode (`kapi-privacy-guard=N`, `!effective_guard_active && !auto_unlocked`):
                // turn off old conn's manual shield without locking the active reconnected sibling.
                #[cfg(target_os = "macos")]
                privacy_mode::macos::turn_off_before_lock(self.inner.id());
                #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
                if privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id()) {
                    let _ = privacy_mode::turn_off_privacy(self.inner.id(), None);
                }
                let _ = raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                    self.inner.id(),
                    &self.session_key(),
                    false,
                );
                handed_off = true;
            }
        }
        if !handed_off && privacy_mode::get_privacy_mode_conn_id() != Some(self.inner.id()) {
            if raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(
                self.inner.id(),
                &self.session_key(),
                auto_unlocked,
            )
            .is_some()
                || raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                    self.inner.id(),
                    self.kapi_actor_user_id.as_deref(),
                    self.kapi_ticket_scope.as_deref(),
                    None,
                    auto_unlocked,
                )
                .is_some()
                || privacy_mode::transfer_auto_unlocked_to_any_other_live_remote(
                    self.inner.id(),
                    auto_unlocked,
                )
            {
                handed_off = true;
            }
        }
        let other_owns_privacy = other_live_privacy_owner(self.inner.id());
        let privacy_lock_on_exit = crate::kapi_privacy_guard::is_privacy_lock_on_exit_enabled();
        let has_live_takeover_successor = raii::AuthedConnID::has_kapi_takeover_successor(
            self.inner.id(),
            self.kapi_actor_user_id.as_deref(),
            self.kapi_ticket_scope.as_deref(),
        );
        // Only suppress screen lock when a LIVE takeover successor exists (or privacy was already
        // handed off / owned by another live session). If a taking-over successor dropped before
        // inheriting our shield or auto-unlocked mark, fail-closed and lock before lifting shield.
        let should_lock_on_close = !other_owns_privacy
            && !has_live_takeover_successor
            && crate::kapi_privacy_guard::should_lock_on_close(
                self.authorized,
                handed_off,
                lock,
                self.lock_after_session_end,
                self.keyboard && !self.kapi_join_mode.is_view_only(),
                effective_guard_active,
                auto_unlocked,
                privacy_lock_on_exit,
            );
        if should_lock_on_close {
            #[cfg(target_os = "macos")]
            {
                // Hold `AUTO_UNLOCK_EXEC_LOCK` continuously across re-check, `SACLockScreenImmediate`,
                // lock confirmation (with `CGSession -suspend` fallback), and `turn_off_before_lock`
                // while keeping `AUTO_UNLOCKED_CONN_IDS` intact until inside the lock.
                let conn_id = self.inner.id();
                let session_key = self.session_key();
                let actor_id = self.kapi_actor_user_id.clone();
                let actor_scope = self.kapi_ticket_scope.clone();
                let guard_active = effective_guard_active;
                let need_fallback_lock = tokio::task::spawn_blocking(move || {
                    let _lifecycle_guard = lock_auto_unlock_lifecycle(&AUTO_UNLOCK_LIFECYCLE_LOCK);
                    Self::macos_close_privacy_serialized(
                        conn_id,
                        &session_key,
                        actor_id.as_deref(),
                        actor_scope.as_deref(),
                        guard_active,
                        auto_unlocked,
                        true,
                    )
                })
                .await
                .unwrap_or(false);
                if need_fallback_lock {
                    lock_screen().await;
                }
            }
            #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
            {
                crate::kapi_privacy_guard::clear_session_auto_unlocked(self.inner.id());
                if effective_guard_active
                    && privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id())
                {
                    let _ = privacy_mode::turn_off_privacy(self.inner.id(), None);
                }
                lock_screen().await;
            }
            #[cfg(any(target_os = "android", target_os = "ios"))]
            {
                crate::kapi_privacy_guard::clear_session_auto_unlocked(self.inner.id());
            }
        } else {
            if other_owns_privacy {
                let _ = privacy_mode::propagate_auto_unlocked_to_other_privacy_owner(
                    self.inner.id(),
                    auto_unlocked,
                );
            } else if !handed_off && !has_live_takeover_successor {
                if effective_guard_active || owns_privacy || auto_unlocked {
                    #[cfg(target_os = "macos")]
                    {
                        let conn_id = self.inner.id();
                        let session_key = self.session_key();
                        let actor_id = self.kapi_actor_user_id.clone();
                        let actor_scope = self.kapi_ticket_scope.clone();
                        let guard_active = self.authorized && effective_guard_active;
                        let auto_unlocked_auth = self.authorized && auto_unlocked;
                        let need_fallback_lock = tokio::task::spawn_blocking(move || {
                            let _lifecycle_guard =
                                lock_auto_unlock_lifecycle(&AUTO_UNLOCK_LIFECYCLE_LOCK);
                            Self::macos_close_privacy_serialized(
                                conn_id,
                                &session_key,
                                actor_id.as_deref(),
                                actor_scope.as_deref(),
                                guard_active,
                                auto_unlocked_auth,
                                false,
                            )
                        })
                        .await
                        .unwrap_or(false);
                        if need_fallback_lock {
                            lock_screen().await;
                        }
                    }
                    #[cfg(not(any(target_os = "macos", target_os = "android", target_os = "ios")))]
                    {
                        crate::kapi_privacy_guard::clear_session_auto_unlocked(self.inner.id());
                        if privacy_mode::get_privacy_mode_conn_id() == Some(self.inner.id()) {
                            let _ = privacy_mode::turn_off_privacy(self.inner.id(), None);
                        }
                    }
                    #[cfg(any(target_os = "android", target_os = "ios"))]
                    {
                        crate::kapi_privacy_guard::clear_session_auto_unlocked(self.inner.id());
                    }
                }
            }
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        let data = if self.chat_unanswered || self.file_transferred && cfg!(feature = "flutter") {
            ipc::Data::Disconnected
        } else {
            ipc::Data::Close
        };
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let data = ipc::Data::Close;
        self.send_to_cm(data);
        self.port_forward_socket.take();
        if let Some(mut mux) = self.port_forward_mux.take() {
            mux.close_all();
        }
    }

    // The `reason` should be consistent with `check_if_retry` if not empty
    async fn send_close_reason_no_retry(&mut self, reason: &str) {
        #[cfg(target_os = "macos")]
        mark_disconnected(&self.disconnected);
        let mut misc = Misc::new();
        if reason.is_empty() {
            misc.set_close_reason("Closed manually by the peer".to_string());
        } else {
            misc.set_close_reason(reason.to_string());
        }
        let mut msg_out = Message::new();
        msg_out.set_misc(misc);
        match self.stream.send(&msg_out).await {
            Ok(()) => self.sent_final_message = true,
            Err(err) => log::debug!("Failed to send CloseReason: {err}"),
        }
        raii::AuthedConnID::check_remove_session(self.inner.id(), self.session_key());
    }

    async fn handle_read_job_init_result(
        &mut self,
        id: i32,
        _file_num: i32,
        _include_hidden: bool,
        result: Result<Vec<u8>, String>,
    ) {
        // Check if this response is still expected (not stale/cancelled)
        if !self.cm_read_job_ids.contains(&id) {
            log::warn!(
                "Received ReadJobInitResult for unknown or stale job id={}, ignoring",
                id
            );
            return;
        }

        match result {
            Err(error) => {
                self.cm_read_job_ids.remove(&id);
                self.send(fs::new_error(id, error, 0)).await;
            }
            Ok(dir_bytes) => {
                // Deserialize FileDirectory from protobuf bytes
                let dir = match FileDirectory::parse_from_bytes(&dir_bytes) {
                    Ok(d) => d,
                    Err(e) => {
                        log::error!("Failed to parse FileDirectory: {}", e);
                        self.cm_read_job_ids.remove(&id);
                        self.send(fs::new_error(id, "internal error".to_string(), 0))
                            .await;
                        return;
                    }
                };

                let path_str = dir.path.clone();
                let file_entries: Vec<FileEntry> = dir.entries.into();

                // Send file directory to client
                self.send(fs::new_dir(id, path_str.clone(), file_entries.clone()))
                    .await;

                // Post audit for file transfer
                self.post_file_audit(
                    FileAuditType::RemoteSend,
                    &path_str,
                    Self::get_files_for_audit(fs::JobType::Generic, file_entries),
                    json!({}),
                );

                // CM will handle the actual file reading and send blocks via IPC
                self.file_transferred = true;
            }
        }
    }

    async fn handle_file_block_from_cm(
        &mut self,
        id: i32,
        file_num: i32,
        data: bytes::Bytes,
        compressed: bool,
    ) {
        // Check if the job is still valid (not cancelled)
        if !self.cm_read_job_ids.contains(&id) {
            log::debug!(
                "Dropping file block for cancelled/unknown job id={}, file_num={}",
                id,
                file_num
            );
            return;
        }

        // Forward file block to client
        let mut block = FileTransferBlock::new();
        block.id = id;
        block.file_num = file_num;
        block.data = data.to_vec().into();
        block.compressed = compressed;

        let mut msg = Message::new();
        let mut fr = FileResponse::new();
        fr.set_block(block);
        msg.set_file_response(fr);
        self.send(msg).await;
    }

    async fn handle_file_read_done(&mut self, id: i32, file_num: i32) {
        // Drop stale completions for cancelled/unknown jobs
        if !self.cm_read_job_ids.remove(&id) {
            log::debug!(
                "Dropping FileReadDone for cancelled/unknown job id={}, file_num={}",
                id,
                file_num
            );
            return;
        }

        // Forward done message to client
        let mut done = FileTransferDone::new();
        done.id = id;
        done.file_num = file_num;

        let mut msg = Message::new();
        let mut fr = FileResponse::new();
        fr.set_done(done);
        msg.set_file_response(fr);
        self.send(msg).await;
    }

    async fn handle_file_read_error(&mut self, id: i32, file_num: i32, err: String) {
        // Drop stale errors for cancelled/unknown jobs
        if !self.cm_read_job_ids.remove(&id) {
            log::debug!(
                "Dropping FileReadError for cancelled/unknown job id={}, file_num={}",
                id,
                file_num
            );
            return;
        }

        // Forward error to client
        self.send(fs::new_error(id, err, file_num)).await;
    }

    async fn handle_file_digest_from_cm(
        &mut self,
        id: i32,
        file_num: i32,
        last_modified: u64,
        file_size: u64,
        is_resume: bool,
    ) {
        // Check if the job is still valid (not cancelled)
        if !self.cm_read_job_ids.contains(&id) {
            log::debug!(
                "Dropping digest for cancelled/unknown job id={}, file_num={}",
                id,
                file_num
            );
            return;
        }

        // Forward digest to client for overwrite detection
        let mut digest = FileTransferDigest::new();
        digest.id = id;
        digest.file_num = file_num;
        digest.last_modified = last_modified;
        digest.file_size = file_size;
        digest.is_upload = false; // Server sending to client
        digest.is_resume = is_resume;

        let mut msg = Message::new();
        let mut fr = FileResponse::new();
        fr.set_digest(digest);
        msg.set_file_response(fr);
        self.send(msg).await;
    }

    async fn process_new_read_job(&mut self, mut job: fs::TransferJob, path: String) {
        let files = job.files().to_owned();
        let job_type = job.r#type;
        self.send(fs::new_dir(job.id, path.clone(), files.clone()))
            .await;
        job.is_remote = true;
        job.conn_id = self.inner.id();
        self.read_jobs.push(job);
        self.file_timer = crate::rustdesk_interval(time::interval(MILLI1));
        let audit_path = if job_type == fs::JobType::Printer {
            "Remote print".to_owned()
        } else {
            path
        };
        self.post_file_audit(
            FileAuditType::RemoteSend,
            &audit_path,
            Self::get_files_for_audit(job_type, files),
            json!({}),
        );
    }

    async fn handle_all_files_result(
        &mut self,
        id: i32,
        path: String,
        result: Result<Vec<u8>, String>,
    ) {
        match result {
            Err(err) => {
                self.send(fs::new_error(id, err, -1)).await;
            }
            Ok(bytes) => {
                // Deserialize FileDirectory from protobuf bytes and send as FileResponse
                match FileDirectory::parse_from_bytes(&bytes) {
                    Ok(fd) => {
                        let mut msg = Message::new();
                        let mut fr = FileResponse::new();
                        fr.set_dir(fd);
                        msg.set_file_response(fr);
                        self.send(msg).await;
                    }
                    Err(e) => {
                        self.send(fs::new_error(
                            id,
                            format!("deserialize failed for {}: {}", path, e),
                            -1,
                        ))
                        .await;
                    }
                }
            }
        }
    }

    fn read_empty_dirs(&mut self, dir: &str, include_hidden: bool) {
        let dir = dir.to_string();
        self.send_fs(ipc::FS::ReadEmptyDirs {
            dir,
            include_hidden,
        });
    }

    fn read_dir(&mut self, dir: &str, include_hidden: bool) {
        let dir = dir.to_string();
        self.send_fs(ipc::FS::ReadDir {
            dir,
            include_hidden,
        });
    }

    /// Create a new read job and start processing it (Connection-side).
    ///
    /// This is a generic Connection-side read job creation helper used for:
    /// - Generic file transfers on non-Windows platforms
    /// - Printer jobs on all platforms (including Windows)
    ///
    /// On Windows, generic file reads are delegated to CM via `start_read_job()` in
    /// `src/ui_cm_interface.rs` for elevated access. Printer jobs bypass this delegation
    /// since they read from in-memory data (`MemoryCursor`), not the filesystem.
    ///
    /// Both Connection-side and CM-side implementations use `TransferJob::new_read()`
    /// with similar parameters. When modifying job creation logic, ensure both paths
    /// stay in sync.
    async fn create_and_start_read_job(
        &mut self,
        id: i32,
        job_type: fs::JobType,
        data_source: fs::DataSource,
        file_num: i32,
        include_hidden: bool,
        overwrite_detection: bool,
        path: String,
        check_file_limit: bool,
    ) {
        #[cfg(target_os = "android")]
        let result = {
            let is_document = matches!(&data_source, fs::DataSource::FilePath(path) if fs::android::is_path(path));
            let read = move || {
                fs::TransferJob::new_read(
                    id,
                    job_type,
                    "".to_string(),
                    data_source,
                    file_num,
                    include_hidden,
                    false,
                    overwrite_detection,
                )
            };
            if is_document {
                tokio::task::spawn_blocking(read)
                    .await
                    .map_err(hbb_common::anyhow::Error::from)
                    .and_then(|result| result)
            } else {
                read()
            }
        };
        #[cfg(not(target_os = "android"))]
        let result = fs::TransferJob::new_read(
            id,
            job_type,
            "".to_string(),
            data_source,
            file_num,
            include_hidden,
            false,
            overwrite_detection,
        );
        match result {
            Err(err) => {
                self.send(fs::new_error(id, err, 0)).await;
            }
            Ok(job) => {
                if check_file_limit {
                    if let Err(msg) =
                        crate::ui_cm_interface::check_file_count_limit(job.files().len())
                    {
                        self.send(fs::new_error(id, msg, -1)).await;
                        return;
                    }
                }
                self.process_new_read_job(job, path).await;
            }
        }
    }

    #[inline]
    async fn send(&mut self, msg: Message) {
        // A newer switch may queue while this direct login or MessageQuery write is blocked.
        #[cfg(target_os = "macos")]
        let pre_send_seq = self
            .inner
            .video_queue
            .as_ref()
            .map_or(0, |queue| queue.stamp_direct_geometry(&msg));
        let result = self.stream.send(&msg).await;
        #[cfg(target_os = "macos")]
        if result.is_ok() {
            match &msg.union {
                Some(message::Union::LoginResponse(res)) if self.is_remote() => {
                    if let Some(login_response::Union::PeerInfo(pi)) = &res.union {
                        let changed = self
                            .retina
                            .set_displays_with_seq(&pi.displays, pre_send_seq);
                        if let Some(queue) = &self.inner.video_queue {
                            queue.flush_stale_frames(&changed, pre_send_seq);
                        }
                    }
                }
                Some(message::Union::Misc(m)) => {
                    if let Some(misc::Union::SwitchDisplay(sd)) = &m.union {
                        self.retina.on_switch_display(sd, pre_send_seq);
                        if let Some(queue) = &self.inner.video_queue {
                            queue.drop_older_switch_display(sd.display as usize, pre_send_seq);
                        }
                    }
                }
                _ => {}
            }
        }
        allow_err!(result);
    }

    pub fn alive_conns() -> Vec<i32> {
        ALIVE_CONNS.lock().unwrap().clone()
    }

    #[cfg(windows)]
    fn portable_check(&mut self) {
        if self.portable.is_installed
            || !self.is_remote()
            || !self.keyboard
            || self.kapi_join_mode.is_view_only()
        {
            return;
        }
        let running = portable_client::running();
        let show_elevation = !running;
        self.send_to_cm(ipc::Data::DataPortableService(
            ipc::DataPortableService::CmShowElevation(show_elevation),
        ));
        if self.authorized {
            let p = &mut self.portable;
            if Some(running) != p.last_running {
                p.last_running = Some(running);
                let mut misc = Misc::new();
                misc.set_portable_service_running(running);
                let mut msg = Message::new();
                msg.set_misc(misc);
                self.inner.send(msg.into());
            }
            let uac = crate::video_service::IS_UAC_RUNNING.lock().unwrap().clone();
            if p.last_uac != uac {
                p.last_uac = uac;
                if !uac || !running {
                    let mut misc = Misc::new();
                    misc.set_uac(uac);
                    let mut msg = Message::new();
                    msg.set_misc(misc);
                    self.inner.send(msg.into());
                }
            }
            let foreground_window_elevated = crate::video_service::IS_FOREGROUND_WINDOW_ELEVATED
                .lock()
                .unwrap()
                .clone();
            if p.last_foreground_window_elevated != foreground_window_elevated {
                p.last_foreground_window_elevated = foreground_window_elevated;
                if !foreground_window_elevated || !running {
                    let mut misc = Misc::new();
                    misc.set_foreground_window_elevated(foreground_window_elevated);
                    let mut msg = Message::new();
                    msg.set_misc(misc);
                    self.inner.send(msg.into());
                }
            }
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn release_pressed_modifiers(&mut self) {
        for modifier in self.pressed_modifiers.iter() {
            rdev::simulate(&rdev::EventType::KeyRelease(*modifier)).ok();
        }
        self.pressed_modifiers.clear();
    }

    fn get_auto_disconenct_timer() -> Option<(Instant, u64)> {
        if Config::get_option("allow-auto-disconnect") == "Y" {
            let mut minute: u64 = Config::get_option("auto-disconnect-timeout")
                .parse()
                .unwrap_or(10);
            if minute == 0 {
                minute = 10;
            }
            Some((Instant::now(), minute))
        } else {
            None
        }
    }

    fn update_auto_disconnect_timer(&mut self) {
        self.auto_disconnect_timer
            .as_mut()
            .map(|t| t.0 = Instant::now());
    }

    #[cfg(feature = "hwcodec")]
    fn update_supported_encoding(&mut self) {
        let Some(last) = &self.last_supported_encoding else {
            return;
        };
        let usable = scrap::codec::Encoder::usable_encoding();
        let Some(usable) = usable else {
            return;
        };
        if usable.vp8 != last.vp8
            || usable.av1 != last.av1
            || usable.h264 != last.h264
            || usable.h265 != last.h265
        {
            let mut misc: Misc = Misc::new();
            let supported_encoding = SupportedEncoding {
                vp8: usable.vp8,
                av1: usable.av1,
                h264: usable.h264,
                h265: usable.h265,
                ..last.clone()
            };
            log::info!("update supported encoding: {:?}", supported_encoding);
            self.last_supported_encoding = Some(supported_encoding.clone());
            misc.set_supported_encoding(supported_encoding);
            let mut msg = Message::new();
            msg.set_misc(misc);
            self.inner.send(msg.into());
        };
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    async fn handle_cursor_switch_display(&mut self, pos: CursorPosition) {
        if self.multi_ui_session {
            return;
        }
        #[cfg(target_os = "macos")]
        let d_index = self.retina.displays.iter().enumerate().position(|(i, d)| {
            let (w, h) = self.retina.logical_size(i, d);
            (d.x..d.x.saturating_add(w)).contains(&pos.x)
                && (d.y..d.y.saturating_add(h)).contains(&pos.y)
        });
        #[cfg(not(target_os = "macos"))]
        let displays = super::display_service::get_sync_displays();
        #[cfg(not(target_os = "macos"))]
        let d_index = displays.iter().position(|d| {
            let scale = d.scale;
            pos.x >= d.x
                && pos.y >= d.y
                && (pos.x - d.x) as f64 * scale < d.width as f64
                && (pos.y - d.y) as f64 * scale < d.height as f64
        });
        if let Some(d_index) = d_index {
            if self.display_idx != d_index {
                let mut misc = Misc::new();
                misc.set_follow_current_display(d_index as i32);
                let mut msg_out = Message::new();
                msg_out.set_misc(misc);
                self.send(msg_out).await;
            }
        }
    }

    #[inline]
    fn session_key(&self) -> SessionKey {
        SessionKey {
            peer_id: self.lr.my_id.clone(),
            name: self.lr.my_name.clone(),
            session_id: self.lr.session_id,
        }
    }

    fn is_authed_remote_conn(&self) -> bool {
        if let Some(id) = self.authed_conn_id.as_ref() {
            return id.conn_type() == AuthConnType::Remote;
        }
        false
    }

    fn is_authed_view_camera_conn(&self) -> bool {
        if let Some(id) = self.authed_conn_id.as_ref() {
            return id.conn_type() == AuthConnType::ViewCamera;
        }
        false
    }

    fn should_handle_render_broadcast_message(&self) -> bool {
        matches!(
            self.authed_conn_type(),
            Some(AuthConnType::Remote | AuthConnType::ViewCamera)
        )
    }

    fn should_handle_text_clipboard_message(&self) -> bool {
        matches!(self.authed_conn_type(), Some(AuthConnType::Remote))
    }

    fn scoped_update_option_message(&self, option: &OptionMessage) -> Option<OptionMessage> {
        match self.authed_conn_type() {
            Some(AuthConnType::ViewCamera) => Self::scoped_view_camera_option(option).0,
            Some(AuthConnType::Terminal) => Self::scoped_terminal_login_option(option).0,
            Some(AuthConnType::Remote | AuthConnType::FileTransfer | AuthConnType::PortForward)
            | None => None,
        }
    }

    fn authed_conn_type(&self) -> Option<AuthConnType> {
        self.authed_conn_id.as_ref().map(|id| id.conn_type())
    }

    async fn handle_authorized_scope_violation(&mut self, message: &'static str) -> bool {
        let conn_type = self
            .authed_conn_type()
            .map(AuthConnType::as_str)
            .unwrap_or("unknown");
        let is_first = self.scope_violation_messages.insert(message);
        if is_first {
            log::warn!(
                "Received out-of-scope message in {} session: {}",
                conn_type,
                message
            );
        } else {
            log::debug!(
                "Received repeated out-of-scope message in {} session: {}",
                conn_type,
                message
            );
        }
        if is_first && Config::get_bool_option(keys::OPTION_ALLOW_SCOPE_VIOLATION_ALARM) {
            self.post_session_scope_violation_alarm(message);
        }
        if Config::get_bool_option(keys::OPTION_ALLOW_SCOPE_VIOLATION_CLOSE) {
            self.send_close_reason_no_retry("Connection not allowed")
                .await;
            self.on_close("Session scope violation", true).await;
            return false;
        }
        true
    }

    fn authorized_scope_violation(&self, msg: &Message) -> Option<&'static str> {
        let Some(conn_type) = self.authed_conn_type() else {
            return (!Self::is_connection_housekeeping_message(msg)).then_some("session.auth_type");
        };
        Self::authorized_message_scope_violation(conn_type, msg)
    }

    async fn update_scoped_login_options(&mut self) {
        let Some(option) = self.options_in_login.take() else {
            return;
        };
        let Some(conn_type) = self.authed_conn_type() else {
            // Unreachable, but just in case, we drop the options if the connection type is unknown.
            log::warn!(
                "Dropping scoped login options because authorized connection type is unknown"
            );
            return;
        };
        let (scoped, violation) = Self::scoped_login_option(conn_type, &option);
        if let Some(message) = violation {
            log::debug!(
                "Filtering {} session login options outside scope: {}",
                conn_type.as_str(),
                message
            );
        }
        if let Some(option) = scoped {
            self.update_options(&option).await;
        }
    }

    fn scoped_login_option(
        conn_type: AuthConnType,
        option: &OptionMessage,
    ) -> (Option<OptionMessage>, Option<&'static str>) {
        match conn_type {
            AuthConnType::Remote => (Some(option.clone()), None),
            AuthConnType::ViewCamera => Self::scoped_view_camera_option(option),
            AuthConnType::Terminal => Self::scoped_terminal_login_option(option),
            AuthConnType::FileTransfer | AuthConnType::PortForward => {
                let violation = Self::option_has_any_field(option).then_some("login.option");
                (None, violation)
            }
        }
    }

    fn scoped_terminal_login_option(
        option: &OptionMessage,
    ) -> (Option<OptionMessage>, Option<&'static str>) {
        let mut scoped = OptionMessage::new();
        let mut violation = false;
        match option.terminal_persistent.enum_value() {
            Ok(value) => scoped.terminal_persistent = value.into(),
            Err(_) => violation = true,
        }
        if Self::option_has_non_terminal_login_field(option) {
            violation = true;
        }
        let scoped = Self::option_has_any_field(&scoped).then_some(scoped);
        (scoped, violation.then_some("login.option"))
    }

    fn authorized_message_scope_violation(
        conn_type: AuthConnType,
        msg: &Message,
    ) -> Option<&'static str> {
        if Self::is_connection_housekeeping_message(msg) {
            return None;
        }
        // Legacy clients can broadcast render-refresh messages to all opened sessions.
        // Clipboard messages may also be broadcast to FileTransfer/Terminal sessions while
        // the client still considers text clipboard sync required, and handlers ignore them.
        let noop_compat = match conn_type {
            AuthConnType::FileTransfer | AuthConnType::Terminal => {
                Self::is_render_broadcast_noop_compat_message(msg)
                    || Self::is_text_clipboard_noop_compat_message(msg)
            }
            AuthConnType::PortForward => Self::is_render_broadcast_noop_compat_message(msg),
            AuthConnType::ViewCamera => Self::is_text_clipboard_noop_compat_message(msg),
            _ => false,
        };
        if noop_compat {
            return None;
        }
        let allowed = match conn_type {
            AuthConnType::Remote => true,
            AuthConnType::FileTransfer => Self::is_file_transfer_scoped_message(msg),
            AuthConnType::PortForward => Self::is_port_forward_scoped_message(msg),
            AuthConnType::ViewCamera => Self::is_view_camera_scoped_message(msg),
            AuthConnType::Terminal => Self::is_terminal_scoped_message(msg),
        };
        (!allowed).then(|| Self::message_family(msg))
    }

    fn is_render_broadcast_noop_compat_message(msg: &Message) -> bool {
        let Some(message::Union::Misc(misc)) = msg.union.as_ref() else {
            return false;
        };
        match misc.union.as_ref() {
            Some(misc::Union::RefreshVideo(_)) | Some(misc::Union::RefreshVideoDisplay(_)) => true,
            Some(misc::Union::Option(option)) => Self::is_supported_decoding_only_option(option),
            _ => false,
        }
    }

    fn is_text_clipboard_noop_compat_message(msg: &Message) -> bool {
        matches!(
            msg.union.as_ref(),
            Some(message::Union::Clipboard(_)) | Some(message::Union::MultiClipboards(_))
        )
    }

    fn is_supported_decoding_only_option(option: &OptionMessage) -> bool {
        option.supported_decoding.is_some()
            && option.image_quality.enum_value() == Ok(ImageQuality::NotSet)
            && option.custom_image_quality == 0
            && option.custom_fps == 0
            && Self::is_bool_option_not_set(option.lock_after_session_end)
            && Self::is_bool_option_not_set(option.show_remote_cursor)
            && Self::is_bool_option_not_set(option.privacy_mode)
            && Self::is_bool_option_not_set(option.block_input)
            && Self::is_bool_option_not_set(option.disable_audio)
            && Self::is_bool_option_not_set(option.disable_clipboard)
            && Self::is_bool_option_not_set(option.enable_file_transfer)
            && Self::is_bool_option_not_set(option.disable_keyboard)
            && Self::is_bool_option_not_set(option.follow_remote_cursor)
            && Self::is_bool_option_not_set(option.follow_remote_window)
            && Self::is_bool_option_not_set(option.disable_camera)
            && Self::is_bool_option_not_set(option.terminal_persistent)
            && Self::is_bool_option_not_set(option.show_my_cursor)
    }

    fn is_connection_housekeeping_message(msg: &Message) -> bool {
        match msg.union.as_ref() {
            Some(message::Union::LoginRequest(_)) => true,
            Some(message::Union::TestDelay(_)) => true,
            Some(message::Union::Misc(misc)) => {
                matches!(misc.union.as_ref(), Some(misc::Union::CloseReason(_)))
            }
            _ => false,
        }
    }

    fn is_file_transfer_scoped_message(msg: &Message) -> bool {
        match msg.union.as_ref() {
            Some(message::Union::FileAction(_)) | Some(message::Union::FileResponse(_)) => true,
            Some(message::Union::Misc(misc)) => Self::is_file_transfer_scoped_misc(misc),
            _ => false,
        }
    }

    fn is_file_transfer_scoped_misc(misc: &Misc) -> bool {
        #[cfg(windows)]
        if matches!(misc.union.as_ref(), Some(misc::Union::SelectedSid(_))) {
            return true;
        }
        #[cfg(not(windows))]
        let _ = misc;
        false
    }

    fn is_port_forward_scoped_message(msg: &Message) -> bool {
        matches!(
            msg.union.as_ref(),
            Some(message::Union::PortForwardChannel(_))
        )
    }

    fn is_terminal_scoped_message(msg: &Message) -> bool {
        match msg.union.as_ref() {
            Some(message::Union::TerminalAction(_)) => true,
            Some(message::Union::Misc(misc)) => Self::is_terminal_scoped_misc(misc),
            _ => false,
        }
    }

    fn is_terminal_scoped_misc(misc: &Misc) -> bool {
        match misc.union.as_ref() {
            Some(misc::Union::ChatMessage(_)) => true,
            Some(misc::Union::Option(option)) => Self::is_terminal_scoped_option(option),
            _ => false,
        }
    }

    fn is_terminal_scoped_option(option: &OptionMessage) -> bool {
        Self::scoped_terminal_login_option(option).1.is_none()
    }

    fn is_view_camera_scoped_message(msg: &Message) -> bool {
        match msg.union.as_ref() {
            Some(message::Union::ScreenshotRequest(_)) => true,
            Some(message::Union::Misc(misc)) => Self::is_view_camera_scoped_misc(misc),
            // Legacy clients may send auto-login input during view-camera connect.
            // The handlers intentionally ignore these messages for view-camera sessions.
            Some(message::Union::MouseEvent(_))
            | Some(message::Union::PointerDeviceEvent(_))
            | Some(message::Union::KeyEvent(_)) => true,
            Some(message::Union::AudioFrame(_))
            | Some(message::Union::VoiceCallRequest(_))
            | Some(message::Union::VoiceCallResponse(_)) => true,
            _ => false,
        }
    }

    fn is_view_camera_scoped_misc(misc: &Misc) -> bool {
        match misc.union.as_ref() {
            Some(misc::Union::SwitchDisplay(_))
            | Some(misc::Union::CaptureDisplays(_))
            | Some(misc::Union::RefreshVideo(_))
            | Some(misc::Union::RefreshVideoDisplay(_))
            | Some(misc::Union::VideoReceived(_))
            | Some(misc::Union::ChatMessage(_))
            | Some(misc::Union::AudioFormat(_))
            | Some(misc::Union::ClientRecordStatus(_))
            // Though these messages are not expected in normal view-camera sessions,
            // keep them allowed to avoid breaking existing clients that may send them.
            | Some(misc::Union::MessageQuery(_))
            | Some(misc::Union::TogglePrivacyMode(_))
            | Some(misc::Union::ToggleVirtualDisplay(_))
            | Some(misc::Union::ChangeResolution(_))
            | Some(misc::Union::ChangeDisplayResolution(_)) => true,
            Some(misc::Union::Option(option)) => Self::is_view_camera_scoped_option(option),
            #[cfg(windows)]
            Some(misc::Union::SelectedSid(_)) => true,
            _ => false,
        }
    }

    fn is_view_camera_scoped_option(option: &OptionMessage) -> bool {
        Self::scoped_view_camera_option(option).1.is_none()
    }

    // Keep these OptionMessage field lists in sync with message.proto and update_options().
    // New fields must be classified here before limited session types can receive them.
    fn scoped_view_camera_option(
        option: &OptionMessage,
    ) -> (Option<OptionMessage>, Option<&'static str>) {
        let mut scoped = OptionMessage::new();
        let mut violation = false;
        if option.image_quality.enum_value().is_ok() {
            scoped.image_quality = option.image_quality;
        }
        if option.custom_image_quality >= 0 {
            scoped.custom_image_quality = option.custom_image_quality;
        }
        if option.custom_fps >= 0 {
            scoped.custom_fps = option.custom_fps;
        }
        scoped.supported_decoding = option.supported_decoding.clone();
        if let Ok(value) = option.disable_audio.enum_value() {
            scoped.disable_audio = value.into();
        }
        if Self::option_has_non_view_camera_login_field(option) {
            violation = true;
        }
        let scoped = Self::option_has_any_field(&scoped).then_some(scoped);
        (scoped, violation.then_some("login.option"))
    }

    fn option_has_non_view_camera_login_field(option: &OptionMessage) -> bool {
        !(Self::is_bool_option_not_set(option.lock_after_session_end)
            && Self::is_bool_option_not_set(option.show_remote_cursor)
            && Self::is_bool_option_not_set(option.privacy_mode)
            && Self::is_bool_option_not_set(option.block_input)
            && Self::is_bool_option_not_set(option.disable_clipboard)
            && Self::is_bool_option_not_set(option.enable_file_transfer)
            && Self::is_bool_option_not_set(option.disable_keyboard)
            && Self::is_bool_option_not_set(option.follow_remote_cursor)
            && Self::is_bool_option_not_set(option.follow_remote_window)
            && Self::is_bool_option_not_set(option.disable_camera)
            && Self::is_bool_option_not_set(option.terminal_persistent)
            && Self::is_bool_option_not_set(option.show_my_cursor))
    }

    fn option_has_non_terminal_login_field(option: &OptionMessage) -> bool {
        option.image_quality.enum_value() != Ok(ImageQuality::NotSet)
            || option.custom_image_quality != 0
            || option.custom_fps != 0
            || option.supported_decoding.is_some()
            || !Self::is_bool_option_not_set(option.lock_after_session_end)
            || !Self::is_bool_option_not_set(option.show_remote_cursor)
            || !Self::is_bool_option_not_set(option.privacy_mode)
            || !Self::is_bool_option_not_set(option.block_input)
            || !Self::is_bool_option_not_set(option.disable_audio)
            || !Self::is_bool_option_not_set(option.disable_clipboard)
            || !Self::is_bool_option_not_set(option.enable_file_transfer)
            || !Self::is_bool_option_not_set(option.disable_keyboard)
            || !Self::is_bool_option_not_set(option.follow_remote_cursor)
            || !Self::is_bool_option_not_set(option.follow_remote_window)
            || !Self::is_bool_option_not_set(option.disable_camera)
            || !Self::is_bool_option_not_set(option.show_my_cursor)
    }

    fn option_has_any_field(option: &OptionMessage) -> bool {
        Self::option_has_non_terminal_login_field(option)
            || !Self::is_bool_option_not_set(option.terminal_persistent)
    }

    fn is_bool_option_not_set(option: hbb_common::protobuf::EnumOrUnknown<BoolOption>) -> bool {
        option.enum_value() == Ok(BoolOption::NotSet)
    }

    fn message_family(msg: &Message) -> &'static str {
        match msg.union.as_ref() {
            Some(message::Union::MouseEvent(_)) => "mouse_event",
            Some(message::Union::AudioFrame(_)) => "audio_frame",
            Some(message::Union::PointerDeviceEvent(_)) => "pointer_device_event",
            Some(message::Union::KeyEvent(_)) => "key_event",
            Some(message::Union::Clipboard(_)) => "clipboard",
            Some(message::Union::FileAction(_)) => "file_action",
            Some(message::Union::FileResponse(_)) => "file_response",
            Some(message::Union::VoiceCallRequest(_)) => "voice_call_request",
            Some(message::Union::VoiceCallResponse(_)) => "voice_call_response",
            Some(message::Union::MultiClipboards(_)) => "multi_clipboards",
            Some(message::Union::ScreenshotRequest(_)) => "screenshot_request",
            Some(message::Union::ScreenshotResponse(_)) => "screenshot_response",
            Some(message::Union::TerminalAction(_)) => "terminal_action",
            Some(message::Union::TerminalResponse(_)) => "terminal_response",
            Some(message::Union::PortForwardChannel(_)) => "port_forward_channel",
            Some(message::Union::OsLogin(_)) => "os_login",
            Some(message::Union::Misc(misc)) => Self::misc_message_family(misc),
            Some(_) => "message.other",
            None => "empty",
        }
    }

    fn misc_message_family(misc: &Misc) -> &'static str {
        match misc.union.as_ref() {
            Some(misc::Union::ChatMessage(_)) => "misc.chat_message",
            Some(misc::Union::SwitchDisplay(_)) => "misc.switch_display",
            Some(misc::Union::Option(_)) => "misc.option",
            Some(misc::Union::AudioFormat(_)) => "misc.audio_format",
            Some(misc::Union::CaptureDisplays(_)) => "misc.capture_displays",
            Some(misc::Union::ClientRecordStatus(_)) => "misc.client_record_status",
            Some(misc::Union::TogglePrivacyMode(_)) => "misc.toggle_privacy_mode",
            Some(misc::Union::ToggleVirtualDisplay(_)) => "misc.toggle_virtual_display",
            Some(misc::Union::SelectedSid(_)) => "misc.selected_sid",
            Some(misc::Union::ChangeResolution(_)) => "misc.change_resolution",
            Some(misc::Union::ChangeDisplayResolution(_)) => "misc.change_display_resolution",
            Some(misc::Union::MessageQuery(_)) => "misc.message_query",
            Some(misc::Union::FollowCurrentDisplay(_)) => "misc.follow_current_display",
            Some(misc::Union::SwitchSidesRequest(_)) => "misc.switch_sides_request",
            Some(misc::Union::KapiAutoUnlockState(_)) => "misc.kapi_auto_unlock_state",
            Some(misc::Union::KapiAutoUnlockEnrollRequest(_)) => {
                "misc.kapi_auto_unlock_enroll_request"
            }
            Some(misc::Union::KapiAutoUnlockEnrollResponse(_)) => {
                "misc.kapi_auto_unlock_enroll_response"
            }
            Some(misc::Union::KapiAutoUnlockStateQuery(_)) => "misc.kapi_auto_unlock_state_query",
            Some(_) => "misc.other",
            None => "misc.empty",
        }
    }

    #[cfg(feature = "unix-file-copy-paste")]
    async fn handle_file_clip(&mut self, clip: clipboard::ClipboardFile) {
        if !self.authorized {
            log::debug!("Discarding file clipboard message before authorization");
            return;
        }
        let is_stopping_allowed = clip.is_stopping_allowed();
        let file_transfer_enabled = self.file_transfer_enabled();
        let stop = is_stopping_allowed && !file_transfer_enabled;
        log::debug!(
            "Process clipboard message from clip, stop: {}, is_stopping_allowed: {}, file_transfer_enabled: {}",
            stop, is_stopping_allowed, file_transfer_enabled);
        if !stop {
            use base::config::keys::OPTION_ONE_WAY_FILE_TRANSFER;
            // Note: Code will not reach here if `crate::get_builtin_option(OPTION_ONE_WAY_FILE_TRANSFER) == "Y"` is true.
            // Because `file-clipboard` service will not be subscribed.
            // But we still check it here to keep the same logic to windows version in `ui_cm_interface.rs`.
            if clip.is_beginning_message()
                && crate::get_builtin_option(OPTION_ONE_WAY_FILE_TRANSFER) == "Y"
            {
                // If one way file transfer is enabled, don't send clipboard file to client
            } else {
                // Maybe we should end the connection, because copy&paste files causes everything to wait.
                allow_err!(
                    self.stream
                        .send(&crate::clipboard_file::clip_2_msg(clip))
                        .await
                );
            }
        }
    }

    #[inline]
    #[cfg(feature = "unix-file-copy-paste")]
    fn try_empty_file_clipboard(&mut self) {
        try_empty_clipboard_files(ClipboardSide::Host, self.inner.id());
    }

    #[cfg(all(target_os = "windows", feature = "flutter"))]
    async fn send_printer_request(&mut self, data: Vec<u8>) {
        // This path is only used to identify the printer job.
        let path = format!("RustDesk://FsJob//Printer/{}", get_time());

        let msg = fs::new_send(0, fs::JobType::Printer, path.clone(), 1, false);
        self.send(msg).await;
        self.printer_data
            .retain(|(t, _, _)| t.elapsed().as_secs() < 60);
        self.printer_data.push((Instant::now(), path, data));
    }

    #[cfg(all(target_os = "windows", feature = "flutter"))]
    async fn send_remote_printing_disallowed(&mut self) {
        let mut msg_out = Message::new();
        let res = MessageBox {
            msgtype: "custom-nook-nocancel-hasclose".to_owned(),
            title: "remote-printing-disallowed-tile-tip".to_owned(),
            text: "remote-printing-disallowed-text-tip".to_owned(),
            link: "".to_owned(),
            ..Default::default()
        };
        msg_out.set_message_box(res);
        self.send(msg_out).await;
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    async fn update_terminal_persistence(&mut self, persistent: bool) {
        self.terminal_persistent = persistent;
        terminal_service::set_persistent(&self.terminal_service_id, persistent).ok();
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    async fn init_terminal_service(&mut self) {
        debug_assert!(self.terminal_user_token.is_some());
        let Some(user_token) = self.terminal_user_token.clone() else {
            // unreachable, but keep it for safety
            log::error!("Terminal user token is not set.");
            return;
        };
        if self.terminal_service_id.is_empty() {
            self.terminal_service_id = terminal_service::generate_service_id();
        }
        let s = Box::new(terminal_service::new(
            self.terminal_service_id.clone(),
            self.terminal_persistent,
            user_token.to_terminal_service_token(),
        ));
        s.on_subscribe(self.inner.clone());
        self.terminal_generic_service = Some(s);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    async fn handle_terminal_action(&mut self, action: TerminalAction) -> ResultType<()> {
        debug_assert!(self.terminal_user_token.is_some());
        let Some(user_token) = self.terminal_user_token.clone() else {
            // unreacheable, but keep it for safety
            bail!("Terminal user token is not set.");
        };
        let mut proxy = terminal_service::TerminalServiceProxy::new(
            self.terminal_service_id.clone(),
            Some(self.terminal_persistent),
            user_token.to_terminal_service_token(),
        );

        match proxy.handle_action(&action) {
            Ok(Some(response)) => {
                let mut msg_out = Message::new();
                msg_out.set_terminal_response(response);
                self.send(msg_out).await;
            }
            Ok(None) => {
                // No response needed
            }
            Err(err) => {
                let mut response = TerminalResponse::new();
                let mut error = TerminalError::new();
                error.message = format!("Failed to handle action: {}", err);
                response.set_error(error);
                let mut msg_out = Message::new();
                msg_out.set_terminal_response(response);
                self.send(msg_out).await;
            }
        }

        Ok(())
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn insert_switch_sides_uuid(id: String, uuid: uuid::Uuid) {
    SWITCH_SIDES_UUID
        .lock()
        .unwrap()
        .insert(id, (tokio::time::Instant::now(), uuid));
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn insert_pending_switch_sides_uuid(id: String, uuid: uuid::Uuid) -> bool {
    let mut uuids = PENDING_SWITCH_SIDES_UUID.lock().unwrap();
    uuids.retain(|_, (instant, _, _)| instant.elapsed() < SWITCH_SIDES_UUID_TTL);
    if uuids.get(&id).map(|(_, stored_uuid, _)| stored_uuid) == Some(&uuid) {
        return false;
    }
    uuids.insert(id, (tokio::time::Instant::now(), uuid, false));
    true
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn has_pending_switch_sides_uuid(id: &str, uuid: &uuid::Uuid) -> bool {
    let mut uuids = PENDING_SWITCH_SIDES_UUID.lock().unwrap();
    uuids.retain(|_, (instant, _, _)| instant.elapsed() < SWITCH_SIDES_UUID_TTL);
    uuids
        .get(id)
        .map(|(_, stored_uuid, claimed)| stored_uuid == uuid && !*claimed)
        == Some(true)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn claim_pending_switch_sides_uuid(id: &str, uuid: &uuid::Uuid) -> bool {
    let mut uuids = PENDING_SWITCH_SIDES_UUID.lock().unwrap();
    uuids.retain(|_, (instant, _, _)| instant.elapsed() < SWITCH_SIDES_UUID_TTL);
    // Keep claimed entries until expiry so replaying a request cannot launch another connection.
    if let Some((_, stored_uuid, claimed)) = uuids.get_mut(id) {
        if stored_uuid == uuid && !*claimed {
            *claimed = true;
            return true;
        }
    }
    false
}

#[cfg(any(target_os = "macos", test))]
#[derive(Default)]
struct CmPidExclusionRegistry {
    counts: HashMap<i32, usize>,
}

#[cfg(any(target_os = "macos", test))]
impl CmPidExclusionRegistry {
    fn snapshot(&self) -> Vec<i32> {
        let mut pids: Vec<i32> = self.counts.keys().copied().collect();
        pids.sort_unstable();
        pids
    }

    /// Registers `raw_pid` for a single CM IPC session slot (`slot`) and returns
    /// the updated sorted active PID list to push to ScreenCaptureKit.
    /// Returns `None` if `raw_pid` is invalid (`0` or `> i32::MAX`).
    fn register(&mut self, slot: &mut Option<i32>, raw_pid: u32) -> Option<Vec<i32>> {
        let pid = i32::try_from(raw_pid).ok().filter(|&p| p > 0)?;
        if *slot != Some(pid) {
            if let Some(old_pid) = slot.take() {
                if let Some(cnt) = self.counts.get_mut(&old_pid) {
                    if *cnt <= 1 {
                        self.counts.remove(&old_pid);
                    } else {
                        *cnt -= 1;
                    }
                }
            }
            *self.counts.entry(pid).or_insert(0) += 1;
            *slot = Some(pid);
        }
        Some(self.snapshot())
    }

    fn unregister(&mut self, slot: &mut Option<i32>) -> Option<Vec<i32>> {
        let old_pid = slot.take()?;
        if let Some(cnt) = self.counts.get_mut(&old_pid) {
            if *cnt <= 1 {
                self.counts.remove(&old_pid);
            } else {
                *cnt -= 1;
            }
        }
        Some(self.snapshot())
    }
}

#[cfg(target_os = "macos")]
lazy_static::lazy_static! {
    static ref CM_EXCLUDED_PIDS: Mutex<CmPidExclusionRegistry> =
        Mutex::new(CmPidExclusionRegistry::default());
}

#[cfg(target_os = "macos")]
struct CmPidExclusionGuard {
    registered_pid: Option<i32>,
}

#[cfg(target_os = "macos")]
impl CmPidExclusionGuard {
    fn new() -> Self {
        Self {
            registered_pid: None,
        }
    }

    fn register(&mut self, raw_pid: u32) {
        // Hold CM_EXCLUDED_PIDS across set_best_effort_excluded_pids so a
        // concurrent drop() from a displaced session can never publish a stale
        // snapshot after a newer session registers (lock order: CM_EXCLUDED_PIDS
        // -> leaf g_sckStateMutex + non-blocking dispatch_async).
        let mut reg = CM_EXCLUDED_PIDS
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if let Some(pids) = reg.register(&mut self.registered_pid, raw_pid) {
            crate::server::native_host::set_best_effort_excluded_pids_for_source("cm", &pids);
        }
    }
}

#[cfg(target_os = "macos")]
impl Drop for CmPidExclusionGuard {
    fn drop(&mut self) {
        let mut reg = CM_EXCLUDED_PIDS
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        if let Some(pids) = reg.unregister(&mut self.registered_pid) {
            crate::server::native_host::set_best_effort_excluded_pids_for_source("cm", &pids);
        }
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
async fn next_cm_message<T>(stream: &mut ipc::ConnectionTmpl<T>) -> ResultType<Option<ipc::Data>>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    #[cfg(feature = "flutter")]
    match stream.next().await? {
        Some(ipc::Data::SwitchSidesBack) => {}
        other => return Ok(other),
    }
    #[cfg(not(feature = "flutter"))]
    {
        // ipc::Data omits the GUI's SwitchSidesBack variant in native desktop builds.
        // Decode only that missing tag on the CM link, preserving the usual data path.
        #[derive(serde_derive::Deserialize)]
        #[serde(tag = "t", content = "c")]
        enum DesktopAction {
            SwitchSidesBack,
        }
        let raw = stream.next_raw().await?;
        if let Ok(data) = serde_json::from_slice(&raw) {
            return Ok(Some(data));
        }
        if serde_json::from_slice::<DesktopAction>(&raw).is_err() {
            return Ok(None);
        }
    }
    let mut misc = Misc::new();
    misc.set_switch_back(SwitchBack::default());
    let mut msg = Message::new();
    msg.set_misc(misc);
    Ok(Some(ipc::Data::RawMessage(msg.write_to_bytes()?)))
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
async fn connect_cm(
    barrier: &Mutex<CmReadyBarrier>,
) -> ResultType<(
    ipc::ConnectionTmpl<ipc::ConnClient>,
    Option<ColdSpawnGuard<'_>>,
)> {
    loop {
        if !crate::platform::is_prelogin() {
            break;
        }
        sleep(1.).await;
    }
    if let Ok(stream) = crate::ipc::connect(1000, "_cm").await {
        return Ok((stream, None));
    }
    let spawn = ColdSpawnGuard::new(barrier);
    {
        let args = vec!["--cm"];
        let run_done;
        if crate::platform::is_root() {
            let mut res = Ok(None);
            for _ in 0..10 {
                #[cfg(not(any(target_os = "linux")))]
                {
                    log::debug!("Start cm");
                    res = crate::platform::run_as_user(args.clone());
                }
                #[cfg(target_os = "linux")]
                {
                    log::debug!("Start cm");
                    res = crate::platform::run_as_user(args.clone(), None, None::<(&str, &str)>);
                }
                if res.is_ok() {
                    break;
                }
                log::error!("Failed to run cm: {res:?}");
                sleep(1.).await;
            }
            if let Some(task) = res? {
                super::CHILD_PROCESS.lock().unwrap().push(task);
            }
            run_done = true;
        } else {
            run_done = false;
        }
        if !run_done {
            log::debug!("Start cm");
            super::CHILD_PROCESS
                .lock()
                .unwrap()
                .push(crate::run_me(args)?);
        }
        for _ in 0..20 {
            sleep(0.3).await;
            if let Ok(stream) = crate::ipc::connect(1000, "_cm").await {
                return Ok((stream, Some(spawn)));
            }
        }
    }
    bail!("Failed to connect to connection manager");
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
#[derive(Clone, Copy, Default)]
enum CmUiBoot {
    #[default]
    Ready,
    Spawning,
    AwaitingPid(Instant),
    Mounting(Instant),
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl CmUiBoot {
    async fn wait(self) {
        match self {
            Self::Spawning => std::future::pending().await,
            Self::AwaitingPid(deadline) | Self::Mounting(deadline) => {
                time::sleep_until(deadline).await
            }
            Self::Ready => {}
        }
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
#[derive(Default)]
struct CmReadyBarrier {
    boot: CmUiBoot,
    active_spawners: usize,
    known_pid: Option<u32>,
    changed: Arc<Notify>,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
lazy_static::lazy_static! {
    static ref CM_READY_BARRIER: Mutex<CmReadyBarrier> = Default::default();
}

// Keep Spawning visible until the socket is registered, including across connect_cm's return.
#[cfg(not(any(target_os = "android", target_os = "ios")))]
struct ColdSpawnGuard<'a>(&'a Mutex<CmReadyBarrier>);

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl<'a> ColdSpawnGuard<'a> {
    fn new(barrier: &'a Mutex<CmReadyBarrier>) -> Self {
        barrier.lock().unwrap().on_cold_spawn();
        Self(barrier)
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl Drop for ColdSpawnGuard<'_> {
    fn drop(&mut self) {
        self.0.lock().unwrap().on_cold_spawn_finished();
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
impl CmReadyBarrier {
    fn current_state(&self, now: Instant) -> CmUiBoot {
        match self.boot {
            CmUiBoot::AwaitingPid(until) | CmUiBoot::Mounting(until) if now >= until => {
                CmUiBoot::Ready
            }
            boot => boot,
        }
    }

    fn on_cold_spawn(&mut self) {
        self.active_spawners += 1;
        if self.active_spawners == 1
            || self.known_pid.is_none()
            || matches!(self.current_state(Instant::now()), CmUiBoot::Ready)
        {
            self.known_pid = None;
            self.boot = CmUiBoot::Spawning;
            self.changed.notify_waiters();
        }
    }

    fn on_cold_spawn_finished(&mut self) {
        self.active_spawners = self.active_spawners.saturating_sub(1);
        if self.active_spawners == 0 && matches!(self.boot, CmUiBoot::Spawning) {
            self.boot = CmUiBoot::Ready;
            self.changed.notify_waiters();
        }
    }

    fn on_connected(&mut self, cold: bool, now: Instant, grace: Duration) {
        // The first socket can belong to a sibling that found the new CM already listening.
        if matches!(self.boot, CmUiBoot::Spawning)
            || (cold
                && self.known_pid.is_none()
                && matches!(self.current_state(now), CmUiBoot::Ready))
        {
            self.boot = CmUiBoot::AwaitingPid(now + Duration::from_secs(2).max(grace));
            self.changed.notify_waiters();
        }
    }

    fn on_cm_pid(&mut self, pid: u32, now: Instant, grace: Duration) {
        if self.known_pid == Some(pid) {
            return;
        }
        self.known_pid = Some(pid);
        if matches!(
            self.current_state(now),
            CmUiBoot::Spawning | CmUiBoot::AwaitingPid(_)
        ) {
            self.boot = CmUiBoot::Mounting(now + grace);
            self.changed.notify_waiters();
        }
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
async fn start_ipc<T>(
    mut params: StartCmIpcPara,
    connection: ResultType<(ipc::ConnectionTmpl<T>, Option<ColdSpawnGuard<'_>>)>,
    mount_grace: Duration,
    barrier: &Mutex<CmReadyBarrier>,
) -> ResultType<()>
where
    T: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin,
{
    let (mut stream, spawn) = connection?;
    let changed = {
        let mut shared = barrier.lock().unwrap();
        shared.on_connected(spawn.is_some(), Instant::now(), mount_grace);
        shared.changed.clone()
    };
    drop(spawn);
    let StartCmIpcPara {
        slot,
        rx_to_cm,
        tx_from_cm,
        buffered_ui,
    } = &mut params;
    let rx_to_cm = rx_to_cm.as_mut().context("missing CM receiver")?;
    let initial_login = {
        let mut state = slot.lock().unwrap();
        if state.closed {
            return Ok(());
        }
        state.login_to_send(true)
    };
    if let Some(login) = initial_login {
        stream.send(&login).await?;
    }
    {
        let mut state = slot.lock().unwrap();
        if state.closed {
            return Ok(());
        }
        state.connected = true;
    }
    #[cfg(target_os = "macos")]
    let mut cm_pid_guard = CmPidExclusionGuard::new();
    loop {
        if slot.lock().unwrap().closed {
            while let Ok(data) = rx_to_cm.try_recv() {
                if matches!(data, Data::FS(ipc::FS::CancelWrite { .. })) {
                    stream.send(&data).await?;
                } else if matches!(data, Data::Close | Data::Disconnected) {
                    stream.send(&data).await?;
                    break;
                }
            }
            return Ok(());
        }
        // Register before sampling the shared deadline. A sibling's CmPid may shorten
        // the fallback timeout or extend it past our original deadline.
        let notified = changed.notified();
        tokio::pin!(notified);
        let boot = if buffered_ui.is_empty() {
            CmUiBoot::Ready
        } else {
            notified.as_mut().enable();
            barrier.lock().unwrap().current_state(Instant::now())
        };
        tokio::select! {
            biased;
            res = next_cm_message(&mut stream) => {
                match res {
                    Err(err) => {
                        return Err(err.into());
                    }
                    Ok(Some(data)) => {
                        match data {
                            ipc::Data::ClickTime(_)=> {
                                let ct = CLICK_TIME.load(Ordering::SeqCst);
                                let data = ipc::Data::ClickTime(ct);
                                stream.send(&data).await?;
                            }
                            ipc::Data::Close | ipc::Data::Disconnected => {
                                slot.lock().unwrap().closed = true;
                                tx_from_cm.send(data)?;
                                return Ok(());
                            }
                            ipc::Data::CmPid(pid) => {
                                barrier.lock().unwrap().on_cm_pid(pid, Instant::now(), mount_grace);
                                #[cfg(target_os = "macos")]
                                cm_pid_guard.register(pid);
                            }
                            // FileBlockFromCM: data is always sent separately via send_raw.
                            // The data field has #[serde(skip)], so it's empty after deserialization.
                            // Read the raw data bytes following this message.
                            //
                            // Note: Empty data (for empty files) is correctly handled. BytesCodec with
                            // raw=false adds a length prefix, so next_raw() returns empty BytesMut for
                            // zero-length frames. This mirrors the WriteBlock pattern below.
                            ipc::Data::FileBlockFromCM { id, file_num, data: _, compressed, conn_id } => {
                                let raw_data = stream.next_raw().await?;
                                tx_from_cm.send(ipc::Data::FileBlockFromCM {
                                    id,
                                    file_num,
                                    data: raw_data.into(),
                                    compressed,
                                    conn_id,
                                })?;
                            }
                            _ => {
                                tx_from_cm.send(data)?;
                            }
                        }
                    }
                    _ => {}
                }
            }
            res = rx_to_cm.recv() => {
                let Some(data) = res else {
                    slot.lock().unwrap().closed = true;
                    return Ok(());
                };
                match data {
                    Data::Close | Data::Disconnected => {
                        slot.lock().unwrap().closed = true;
                        stream.send(&data).await?;
                        return Ok(());
                    }
                    Data::Login { .. } => {
                        let update = slot.lock().unwrap().login_to_send(false);
                        if let Some(login) = update {
                            stream.send(&login).await?;
                        }
                    }
                    Data::ChatMessage { .. } | Data::VoiceCallIncoming | Data::StartVoiceCall
                        | Data::CloseVoiceCall(_) => {
                        buffered_ui.push_back(data);
                    }
                    Data::FS(ipc::FS::WriteBlock { id, file_num, data, compressed }) => {
                        stream.send(&Data::FS(ipc::FS::WriteBlock{id, file_num, data: Bytes::new(), compressed})).await?;
                        stream.send_raw(data).await?;
                    }
                    _ => stream.send(&data).await?,
                }
            }
            _ = &mut notified, if !buffered_ui.is_empty() => {}
            _ = boot.wait(), if !buffered_ui.is_empty() => {
                if matches!(barrier.lock().unwrap().current_state(Instant::now()), CmUiBoot::Ready) {
                    if let Some(event) = buffered_ui.front() {
                        if slot.lock().unwrap().closed {
                            return Ok(());
                        }
                        // Keep ownership through the write so an early EOF can retry this event.
                        stream.send(event).await?;
                        buffered_ui.pop_front();
                    }
                }
            }
        }
    }
}

// in case screen is sleep and blank, here to activate it
fn try_activate_screen() {
    #[cfg(windows)]
    std::thread::spawn(|| {
        mouse_move_relative(-6, -6);
        std::thread::sleep(std::time::Duration::from_millis(30));
        mouse_move_relative(6, 6);
    });
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum AlarmAuditType {
    IpWhitelist = 0,
    ExceedThirtyAttempts = 1,
    SixAttemptsWithinOneMinute = 2,
    // ExceedThirtyLoginAttempts = 3,
    // MultipleLoginsAttemptsWithinOneMinute = 4,
    // MultipleLoginsAttemptsWithinOneHour = 5,
    ExceedIPv6PrefixAttempts = 6,
    TerminalOsLoginBackoff = 7,
    TerminalOsLoginConcurrency = 8,
    SessionScopeViolation = 9,
    IdWhitelist = 10,
}

pub enum FileAuditType {
    RemoteSend = 0,
    RemoteReceive = 1,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct FileActionLog {
    id: i32,
    conn_id: i32,
    path: String,
    dir: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct FileRenameLog {
    conn_id: i32,
    path: String,
    new_name: String,
}

struct FileRemoveLogControl {
    conn_id: i32,
    instant: Instant,
    removed_files: Vec<FileRemoveFile>,
    removed_dirs: Vec<FileRemoveDir>,
}

impl FileRemoveLogControl {
    fn new(conn_id: i32) -> Self {
        FileRemoveLogControl {
            conn_id,
            instant: Instant::now(),
            removed_files: vec![],
            removed_dirs: vec![],
        }
    }

    fn on_remove_file(&mut self, f: FileRemoveFile) -> Option<ipc::Data> {
        self.instant = Instant::now();
        self.removed_files.push(f.clone());
        Some(ipc::Data::FileTransferLog((
            "remove".to_string(),
            serde_json::to_string(&FileActionLog {
                id: f.id,
                conn_id: self.conn_id,
                path: f.path,
                dir: false,
            })
            .unwrap_or_default(),
        )))
    }

    fn on_remove_dir(&mut self, d: FileRemoveDir) -> Option<ipc::Data> {
        self.instant = Instant::now();
        let direct_child = |parent: &str, child: &str| {
            PathBuf::from(child).parent().map(|x| x.to_path_buf()) == Some(PathBuf::from(parent))
        };
        self.removed_files
            .retain(|f| !direct_child(&f.path, &d.path));
        self.removed_dirs
            .retain(|x| !direct_child(&d.path, &x.path));
        if !self
            .removed_dirs
            .iter()
            .any(|x| direct_child(&x.path, &d.path))
        {
            self.removed_dirs.push(d.clone());
        }
        Some(ipc::Data::FileTransferLog((
            "remove".to_string(),
            serde_json::to_string(&FileActionLog {
                id: d.id,
                conn_id: self.conn_id,
                path: d.path,
                dir: true,
            })
            .unwrap_or_default(),
        )))
    }

    fn on_timer(&mut self) -> Vec<ipc::Data> {
        if self.instant.elapsed().as_secs() < 1 {
            return vec![];
        }
        let mut v: Vec<ipc::Data> = vec![];
        self.removed_files
            .drain(..)
            .map(|f| {
                v.push(ipc::Data::FileTransferLog((
                    "remove".to_string(),
                    serde_json::to_string(&FileActionLog {
                        id: f.id,
                        conn_id: self.conn_id,
                        path: f.path,
                        dir: false,
                    })
                    .unwrap_or_default(),
                )));
            })
            .count();
        self.removed_dirs
            .drain(..)
            .map(|d| {
                v.push(ipc::Data::FileTransferLog((
                    "remove".to_string(),
                    serde_json::to_string(&FileActionLog {
                        id: d.id,
                        conn_id: self.conn_id,
                        path: d.path,
                        dir: true,
                    })
                    .unwrap_or_default(),
                )));
            })
            .count();
        v
    }
}

fn start_wakelock_thread() -> std::sync::mpsc::Sender<(usize, usize)> {
    // Check if we should keep awake during incoming sessions
    use crate::platform::{get_wakelock, WakeLock};
    let (tx, rx) = std::sync::mpsc::channel::<(usize, usize)>();
    std::thread::spawn(move || {
        let mut wakelock: Option<WakeLock> = None;
        let mut last_display = false;
        loop {
            match rx.recv() {
                Ok((conn_count, remote_count)) => {
                    let keep_awake = config::Config::get_bool_option(
                        keys::OPTION_KEEP_AWAKE_DURING_INCOMING_SESSIONS,
                    );
                    *WAKELOCK_KEEP_AWAKE_OPTION.lock().unwrap() = Some(keep_awake);
                    if conn_count == 0 || !keep_awake {
                        if wakelock.is_some() {
                            wakelock = None;
                            log::info!("drop wakelock");
                        }
                    } else {
                        let mut display = remote_count > 0;
                        if let Some(_w) = wakelock.as_mut() {
                            if display != last_display {
                                #[cfg(any(target_os = "windows", target_os = "macos"))]
                                {
                                    log::info!("set wakelock display to {display}");
                                    if let Err(e) = _w.set_display(display) {
                                        log::error!(
                                            "failed to set wakelock display to {display}: {e:?}"
                                        );
                                    }
                                }
                            }
                        } else {
                            if cfg!(target_os = "linux") {
                                display = true;
                            }
                            wakelock = Some(get_wakelock(display));
                        }
                        last_display = display;
                    }
                }
                Err(e) => {
                    log::error!("wakelock receive error: {e:?}");
                    break;
                }
            }
        }
    });
    tx
}

#[cfg(all(target_os = "windows", feature = "flutter"))]
pub fn on_printer_data(data: Vec<u8>) {
    crate::server::AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .filter(|c| c.printer)
        .next()
        .map(|c| {
            c.sender.send(Data::PrinterData(data)).ok();
        });
}

#[cfg(windows)]
pub struct PortableState {
    pub last_uac: bool,
    pub last_foreground_window_elevated: bool,
    pub last_running: Option<bool>,
    pub is_installed: bool,
}

#[cfg(windows)]
impl Default for PortableState {
    fn default() -> Self {
        Self {
            is_installed: crate::platform::is_installed(),
            last_uac: Default::default(),
            last_foreground_window_elevated: Default::default(),
            last_running: Default::default(),
        }
    }
}

impl Drop for Connection<'_> {
    fn drop(&mut self) {
        #[cfg(target_os = "macos")]
        mark_disconnected(&self.disconnected);
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        self.release_pressed_modifiers();

        if let Some(s) = self.terminal_generic_service.as_ref() {
            s.join();
        }

        #[cfg(target_os = "windows")]
        if let Some(TerminalUserToken::CurrentLogonUser(token)) = self.terminal_user_token.take() {
            if token.as_raw() != 0 {
                unsafe {
                    hbb_common::allow_err!(CloseHandle(HANDLE(token.as_raw() as _)));
                };
            }
        }
    }
}

extern "C" fn connection_shutdown_hook() {
    // https://stackoverflow.com/questions/35980148/why-does-an-atexit-handler-panic-when-it-accesses-stdout
    // Please make sure there is no print in the call stack
    #[cfg(any(target_os = "windows", target_os = "linux"))]
    {
        *WALLPAPER_REMOVER.lock().unwrap() = None;
    }
}

#[cfg(any(target_os = "macos", test))]
fn is_mobile_platform(platform: &str) -> bool {
    platform.eq_ignore_ascii_case("ios") || platform.eq_ignore_ascii_case("android")
}

#[cfg(any(target_os = "macos", test))]
fn only_mobile_viewers<'a>(mut platforms: impl Iterator<Item = &'a str>) -> bool {
    platforms.next().is_some_and(is_mobile_platform) && platforms.all(is_mobile_platform)
}

#[cfg(any(target_os = "macos", test))]
fn mobile_capture_limit(mobile_only: bool, quality: scrap::codec::Quality) -> Option<usize> {
    (mobile_only && !matches!(quality, scrap::codec::Quality::Best)).then_some(1600)
}

#[cfg(target_os = "macos")]
fn sync_macos_mobile_capture_scale() {
    let (mobile_only, remote_ids) = {
        let conns = AUTHED_CONNS.lock().unwrap();
        let remotes = conns
            .iter()
            .filter(|c| c.conn_type == AuthConnType::Remote && !c.sender.is_closed());
        let mobile_only =
            only_mobile_viewers(remotes.clone().map(|c| c.controller_platform.as_str()));
        (mobile_only, remotes.map(|c| c.conn_id).collect::<Vec<_>>())
    };
    let quality = video_service::VIDEO_QOS
        .lock()
        .unwrap()
        .latest_quality_for_users(&remote_ids);
    scrap::quartz::set_mobile_max_long_edge(mobile_capture_limit(mobile_only, quality));
}

#[cfg(target_os = "macos")]
#[derive(Debug, Default)]
struct Retina {
    displays: Vec<DisplayInfo>,
    logical_sizes: Vec<(i32, i32)>,
    last_peer_info_seq: u64,
    last_display_geometry_seq: HashMap<usize, u64>,
}

#[cfg(target_os = "macos")]
impl Retina {
    // None means every display is current. Only allocate when a direct reply overtook the queue.
    fn reconcile_peer_info(&self, displays: &[DisplayInfo], seq: u64) -> Option<Vec<DisplayInfo>> {
        if seq < self.last_peer_info_seq {
            return Some(self.displays.clone());
        }
        let mut patched = None;
        for (idx, current) in self.displays.iter().enumerate() {
            if seq < self.min_geometry_seq(idx) {
                // If the host logical display resolution changed in the incoming PeerInfo,
                // keep the overtaking capture dims only when logical width is unchanged so we
                // never preserve a stale scale computed from an older logical width.
                let mut replacement = current.clone();
                if let Some(incoming) = displays.get(idx) {
                    let old_logical = self.logical_size(idx, current);
                    let new_logical = incoming
                        .name
                        .parse()
                        .ok()
                        .map(scrap::quartz::Display::logical_size)
                        .map(|(w, h)| (w as i32, h as i32))
                        .filter(|&(w, h)| w > 0 && h > 0)
                        .unwrap_or_else(|| {
                            if incoming.scale > 0.0 {
                                (
                                    (incoming.width as f64 / incoming.scale).round() as i32,
                                    (incoming.height as f64 / incoming.scale).round() as i32,
                                )
                            } else {
                                (0, 0)
                            }
                        });
                    if new_logical.0 > 0 && old_logical.0 > 0 && new_logical.0 != old_logical.0 {
                        replacement.scale = replacement.width as f64 / new_logical.0 as f64;
                    }
                }
                let result = patched.get_or_insert_with(|| displays.to_vec());
                if idx >= result.len() {
                    // A stale removal must not shift a newer display to another index.
                    result.extend_from_slice(&self.displays[result.len()..=idx]);
                } else {
                    result[idx] = replacement;
                }
            }
        }
        patched
    }

    fn advance_peer_info_barrier(&mut self, seq: u64) {
        self.last_peer_info_seq = self.last_peer_info_seq.max(seq);
    }

    fn prepare_peer_info(&self, msg: &mut Arc<Message>, seq: u64) -> bool {
        if let Some(displays) = self.reconcile_peer_info(&msg.peer_info().displays, seq) {
            if displays == self.displays {
                return false;
            }
            Arc::make_mut(msg).mut_peer_info().displays = displays;
        }
        true
    }

    #[inline]
    fn set_displays_with_seq(&mut self, displays: &[DisplayInfo], seq: u64) -> Vec<usize> {
        let reconciled = self.reconcile_peer_info(displays, seq);
        let next = reconciled.as_deref().unwrap_or(displays);
        let changed: Vec<_> = (0..self.displays.len().max(next.len()))
            .filter(|&idx| self.displays.get(idx) != next.get(idx))
            .collect();
        self.last_peer_info_seq = self.last_peer_info_seq.max(seq);
        if changed.is_empty() {
            return changed;
        }
        self.displays = reconciled.unwrap_or_else(|| displays.to_vec());
        // Rounding each capture axis to an even number makes width/scale insufficient
        // to recover the logical height. Snapshot the actual bounds off the input path.
        self.logical_sizes = self
            .displays
            .iter()
            .map(|d| {
                d.name
                    .parse()
                    .ok()
                    .map(scrap::quartz::Display::logical_size)
                    .map(|(w, h)| (w as i32, h as i32))
                    .unwrap_or_default()
            })
            .collect();
        changed
    }

    fn logical_size(&self, current: usize, d: &DisplayInfo) -> (i32, i32) {
        self.logical_sizes
            .get(current)
            .copied()
            .filter(|&(w, h)| w > 0 && h > 0)
            .unwrap_or_else(|| {
                (
                    (d.width as f64 / d.scale).round() as i32,
                    (d.height as f64 / d.scale).round() as i32,
                )
            })
    }

    fn min_geometry_seq(&self, display: usize) -> u64 {
        self.last_peer_info_seq.max(
            self.last_display_geometry_seq
                .get(&display)
                .copied()
                .unwrap_or(0),
        )
    }

    fn is_stale_switch_display(&self, display: usize, seq: u64) -> bool {
        seq < self.min_geometry_seq(display)
    }

    fn on_switch_display(&mut self, sd: &SwitchDisplay, seq: u64) {
        let idx = sd.display as usize;
        if self.is_stale_switch_display(idx, seq) {
            return;
        }
        self.last_display_geometry_seq.insert(idx, seq);
        let Some(display) = self.displays.get(idx) else {
            return;
        };
        let (logical_w, _) = self.logical_size(idx, display);
        if sd.width <= 0 || sd.height <= 0 || logical_w <= 0 {
            return;
        }
        let display = &mut self.displays[idx];
        (display.x, display.y) = (sd.x, sd.y);
        (display.width, display.height) = (sd.width, sd.height);
        display.scale = sd.width as f64 / logical_w as f64;
    }

    fn map_position(&self, current: usize, x: i32, y: i32, to_video: bool) -> Option<(i32, i32)> {
        let d = self.displays.get(current)?;
        let s = d.scale;
        if !(s > 0.0) {
            return None;
        }
        let logical = self.logical_size(current, d);
        let axis = |value: i32, origin: i32, logical: i32, video: i32| {
            let (from, to) = if to_video {
                (logical, video)
            } else {
                (video, logical)
            };
            let offset = value.checked_sub(origin)?;
            if from <= 0 || !(0..=from).contains(&offset) || to <= 0 {
                return None;
            }
            let mapped = (offset as f64 * to as f64 / from as f64).round() as i32;
            origin.checked_add(mapped.clamp(0, to - 1))
        };
        Some((
            axis(x, d.x, logical.0, d.width)?,
            axis(y, d.y, logical.1, d.height)?,
        ))
    }

    #[inline]
    fn on_mouse_event(&mut self, e: &mut MouseEvent, current: usize) {
        let evt_type = e.mask & crate::input::MOUSE_TYPE_MASK;
        // Delta-based events do not contain absolute coordinates.
        // Avoid applying Retina coordinate scaling to them.
        if evt_type == crate::input::MOUSE_TYPE_WHEEL
            || evt_type == crate::input::MOUSE_TYPE_TRACKPAD
            || evt_type == crate::input::MOUSE_TYPE_MOVE_RELATIVE
        {
            return;
        }
        if let Some((x, y)) = self.map_position(current, e.x, e.y, false) {
            (e.x, e.y) = (x, y);
        }
    }

    #[inline]
    fn on_cursor_pos(&mut self, pos: &CursorPosition, current: usize) -> Option<Message> {
        let (x, y) = self.map_position(current, pos.x, pos.y, true)?;
        let mut pos = pos.clone();
        (pos.x, pos.y) = (x, y);
        let mut msg = Message::new();
        msg.set_cursor_position(pos);
        Some(msg)
    }
}

/// Get control permission state from CONTROL_PERMISSIONS_ARRAY.
/// Returns: Some(false) if any disable, Some(true) if any enable (and no disable), None if not set.
pub fn get_control_permission_state(
    permission: hbb_common::rendezvous_proto::control_permissions::Permission,
    disable_if_has_disabled: bool,
) -> Option<bool> {
    let control_permissions = CONTROL_PERMISSIONS_ARRAY.lock().unwrap();
    let mut has_enable = false;
    let mut has_disable = false;
    for (_, cp) in control_permissions.iter() {
        match crate::get_control_permission(cp.permissions, permission) {
            Some(false) => has_disable = true,
            Some(true) => has_enable = true,
            None => {}
        }
    }
    if disable_if_has_disabled {
        if has_disable {
            Some(false)
        } else if has_enable {
            Some(true)
        } else {
            None
        }
    } else {
        if has_enable {
            Some(true)
        } else if has_disable {
            Some(false)
        } else {
            None
        }
    }
}

#[cfg(target_os = "macos")]
pub fn notify_privacy_mode_exited_locally(
    conn_id: i32,
    impl_key: String,
    state: crate::privacy_mode::PrivacyModeState,
) {
    let conns = AUTHED_CONNS.lock().unwrap();
    if let Some(c) = conns.iter().find(|c| c.conn_id == conn_id) {
        let _ = c
            .sender
            .send(ipc::Data::PrivacyModeState((conn_id, state, impl_key)));
    }
}

// Privacy handoffs also iterate this registry from privacy_mode under the privacy
// lock. Filter there too, without removing the row before its RAII cleanup.
#[cfg(any(target_os = "macos", test))]
#[derive(Default)]
pub struct AuthedConnections(Vec<AuthedConn>);

#[cfg(any(target_os = "macos", test))]
impl AuthedConnections {
    pub fn iter(
        &self,
    ) -> std::iter::Filter<std::slice::Iter<'_, AuthedConn>, fn(&&AuthedConn) -> bool> {
        self.0.iter().filter(|c| {
            c.conn_type != AuthConnType::Remote || !c.disconnected.load(Ordering::Acquire)
        })
    }

    pub(crate) fn push(&mut self, conn: AuthedConn) {
        self.0.push(conn);
    }

    fn retain(&mut self, keep: impl FnMut(&AuthedConn) -> bool) {
        self.0.retain(keep);
    }

    fn len(&self) -> usize {
        self.iter().count()
    }
}

#[cfg(not(any(target_os = "macos", test)))]
pub type AuthedConnections = Vec<AuthedConn>;

pub struct AuthedConn {
    pub conn_id: i32,
    #[cfg(any(target_os = "macos", test))]
    disconnected: Arc<AtomicBool>,
    pub conn_type: AuthConnType,
    pub session_key: SessionKey,
    pub sender: mpsc::UnboundedSender<Data>,
    pub printer: bool,
    pub kapi_actor_user_id: Option<String>,
    pub kapi_actor_username: String,
    pub kapi_actor_name: String,
    pub kapi_actor_scope: Option<String>,
    pub kapi_co_connect: bool,
    pub controller_peer_id: String,
    pub controller_name: String,
    pub controller_platform: String,
    pub peer_addr: String,
    pub transport: String,
    pub view_only: bool,
    pub connected_at_epoch_secs: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ActiveSessionInfo {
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

struct ConnectingConn {
    info: ActiveSessionInfo,
    sender: mpsc::UnboundedSender<ipc::Data>,
    unauthorized: Arc<UnauthorizedShared>,
}

// A KCP hole punch carries the controller address. Only a matching numeric relay
// endpoint is positive evidence of relaying; never do DNS on the login path.
fn matches_configured_relay(addr: SocketAddr, configured: &str) -> bool {
    crate::check_port(configured.trim(), config::RELAY_PORT)
        .parse::<SocketAddr>()
        .is_ok_and(|relay| relay == addr)
}

// TCP erases the underlying socket and ConnectionMeta has no relay bit. Use the
// direct listener and local addresses as hints. Public TCP punches can look relayed.
fn infer_transport(
    webrtc: bool,
    websocket: bool,
    kcp: bool,
    is_relay: bool,
    direct_listener: bool,
    ip: IpAddr,
) -> &'static str {
    if webrtc {
        "webrtc"
    } else if websocket {
        "wss_relay"
    } else if kcp && is_relay {
        "udp_relay"
    } else if kcp
        || direct_listener
        || ip.is_loopback()
        || match ip {
            IpAddr::V4(v4) => v4.is_private() || v4.is_link_local(),
            IpAddr::V6(v6) => {
                v6.segments()[0] & 0xfe00 == 0xfc00 || v6.segments()[0] & 0xffc0 == 0xfe80
            }
        }
    {
        "direct"
    } else {
        "tcp_relay"
    }
}

impl ConnectingConn {
    fn update_metadata(
        &mut self,
        login: &LoginRequest,
        mode: crate::kapi_takeover::JoinMode,
        actor_name: &str,
        actor_username: &str,
    ) {
        self.info.controller_peer_id.clone_from(&login.my_id);
        self.info.controller_name.clone_from(&login.my_name);
        self.info.controller_platform.clone_from(&login.my_platform);
        self.info.view_only = mode.is_view_only();
        self.info.co_connect = mode.is_co_connect();
        self.info.actor_name = if actor_name.trim().is_empty() {
            actor_username
        } else {
            actor_name
        }
        .to_owned();
    }

    fn register(
        conn_id: i32,
        addr: SocketAddr,
        transport: &str,
        sender: mpsc::UnboundedSender<ipc::Data>,
        unauthorized: &UnauthorizedID,
    ) {
        let info = ActiveSessionInfo {
            conn_id,
            state: "connecting".into(),
            controller_name: String::new(),
            controller_peer_id: String::new(),
            controller_platform: String::new(),
            actor_name: String::new(),
            peer_addr: addr.to_string(),
            transport: transport.to_owned(),
            view_only: false,
            co_connect: false,
            privacy_active: false,
            connected_at_epoch_secs: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs(),
        };
        CONNECTING_CONNS.lock().unwrap().insert(
            conn_id,
            Self {
                info,
                sender,
                unauthorized: unauthorized.shared.clone(),
            },
        );
    }
}

pub fn list_active_session_infos() -> Vec<ActiveSessionInfo> {
    let mut sessions = {
        // Admission publishes under AUTHED_CONNS before finalize_admitted removes
        // the connecting entry. A single snapshot always prefers the authorized row.
        let authed = AUTHED_CONNS.lock().unwrap();
        let connecting = CONNECTING_CONNS.lock().unwrap();
        let mut rows = HashMap::new();
        for c in authed.iter().filter(|c| !c.sender.is_closed()) {
            let state = match c.conn_type {
                AuthConnType::Remote if c.view_only => "view_only",
                AuthConnType::Remote => "controlling",
                AuthConnType::ViewCamera => "camera",
                other => other.as_str(),
            };
            let actor = if c.kapi_actor_name.trim().is_empty() {
                &c.kapi_actor_username
            } else {
                &c.kapi_actor_name
            };
            rows.insert(
                c.conn_id,
                ActiveSessionInfo {
                    conn_id: c.conn_id,
                    state: state.to_owned(),
                    controller_name: c.controller_name.clone(),
                    controller_peer_id: c.controller_peer_id.clone(),
                    controller_platform: c.controller_platform.clone(),
                    actor_name: actor.clone(),
                    peer_addr: c.peer_addr.clone(),
                    transport: c.transport.clone(),
                    view_only: c.view_only,
                    co_connect: c.kapi_co_connect,
                    privacy_active: false,
                    connected_at_epoch_secs: c.connected_at_epoch_secs,
                },
            );
        }
        for (&id, c) in connecting.iter().filter(|(_, c)| !c.sender.is_closed()) {
            rows.entry(id).or_insert_with(|| c.info.clone());
        }
        rows.into_values().collect::<Vec<_>>()
    };
    // PRIVACY_MODE precedes AUTHED_CONNS in the takeover lock order.
    for row in &mut sessions {
        if row.state != "connecting" {
            row.privacy_active = privacy_mode::is_privacy_participant(row.conn_id);
        }
    }
    sessions.sort_unstable_by_key(|row| row.conn_id);
    sessions
}

fn disconnect_incoming(target: Option<i32>) -> usize {
    let authed = AUTHED_CONNS.lock().unwrap();
    let connecting = CONNECTING_CONNS.lock().unwrap();
    let mut seen = HashSet::new();
    let mut signal = |id, sender: &mpsc::UnboundedSender<ipc::Data>| {
        target.map_or(true, |wanted| wanted == id)
            && seen.insert(id)
            && sender.send(ipc::Data::KapiRemoteDisconnect).is_ok()
    };
    let mut count = authed
        .iter()
        .filter(|c| signal(c.conn_id, &c.sender))
        .count();
    for (&id, c) in connecting.iter() {
        if signal(id, &c.sender) {
            c.unauthorized.evicted.store(true, Ordering::Release);
            c.unauthorized.notify.notify_one();
            count += 1;
        }
    }
    count
}

pub fn disconnect_remote_connection(conn_id: i32) -> bool {
    disconnect_incoming(Some(conn_id)) != 0
}

pub fn disconnect_all_remote_connections() -> usize {
    disconnect_incoming(None)
}

mod raii {
    // ALIVE_CONNS: all connections, including unauthorized connections
    // AUTHED_CONNS: all authorized connections
    // CONTROL_PERMISSIONS_ARRAY: all non-None control permissions

    use super::*;
    pub struct ConnectionID(i32);

    impl ConnectionID {
        pub fn new(id: i32) -> Self {
            ALIVE_CONNS.lock().unwrap().push(id);
            Self(id)
        }
    }

    impl Drop for ConnectionID {
        fn drop(&mut self) {
            CONNECTING_CONNS.lock().unwrap().remove(&self.0);
            let mut active_conns_lock = ALIVE_CONNS.lock().unwrap();
            active_conns_lock.retain(|&c| c != self.0);
        }
    }

    pub struct AuthedConnID(i32, AuthConnType);

    impl AuthedConnID {
        pub(super) fn is_newer_session_remote(c: &AuthedConn, id: i32, key: &SessionKey) -> bool {
            #[cfg(any(target_os = "macos", test))]
            if c.disconnected.load(Ordering::Acquire) {
                return false;
            }
            c.conn_id > id && c.conn_type == AuthConnType::Remote && &c.session_key == key
        }

        /// Whether a newer remote control connection of this session has replaced this one. A
        /// controlling peer whose link dies reconnects while the connection it left behind runs
        /// on here until its own timeout; locking for that one would lock a session that has
        /// already resumed on its replacement.
        pub fn session_reconnected(id: i32, key: &SessionKey) -> bool {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns
                .iter()
                .any(|c| Self::is_newer_session_remote(c, id, key))
        }

        pub fn conn_matches_session(conn_id: i32, key: &SessionKey) -> bool {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns.iter().any(|c| {
                c.conn_id == conn_id && c.conn_type == AuthConnType::Remote && &c.session_key == key
            })
        }

        pub fn existing_session_remote_conn_ids(
            exclude_conn_id: i32,
            key: &SessionKey,
        ) -> Vec<i32> {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns
                .iter()
                .filter(|c| {
                    c.conn_id != exclude_conn_id
                        && c.conn_type == AuthConnType::Remote
                        && &c.session_key == key
                })
                .map(|c| c.conn_id)
                .collect()
        }

        pub fn latest_session_remote_conn_id(id: i32, key: &SessionKey) -> Option<i32> {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns
                .iter()
                .filter(|c| Self::is_newer_session_remote(c, id, key))
                .map(|c| c.conn_id)
                .max()
        }

        /// Atomically finds the newest live same-session remote sibling (`conn_id > id`) and
        /// propagates `AUTO_UNLOCKED_CONN_IDS` while holding `AUTHED_CONNS` (matching canonical
        /// lock order `PRIVACY_MODE -> AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS`).
        pub fn transfer_auto_unlocked_to_latest_session_remote(
            id: i32,
            key: &SessionKey,
            force_mark: bool,
        ) -> Option<i32> {
            let conns = AUTHED_CONNS.lock().unwrap();
            let newer_id = conns
                .iter()
                .filter(|c| Self::is_newer_session_remote(c, id, key))
                .map(|c| c.conn_id)
                .max()?;
            crate::kapi_privacy_guard::propagate_session_auto_unlocked(id, newer_id, force_mark);
            Some(newer_id)
        }

        pub fn is_conn_live_remote(conn_id: i32) -> bool {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns
                .iter()
                .any(|c| c.conn_id == conn_id && c.conn_type == AuthConnType::Remote)
        }

        pub fn is_conn_latest_live_remote(conn_id: i32) -> bool {
            let conns = AUTHED_CONNS.lock().unwrap();
            let Some(me) = conns
                .iter()
                .find(|c| c.conn_id == conn_id && c.conn_type == AuthConnType::Remote)
            else {
                return false;
            };
            !conns.iter().any(|c| {
                c.conn_type == AuthConnType::Remote
                    && c.conn_id != conn_id
                    && (c.conn_id > conn_id
                        || privacy_mode::is_kapi_takeover_successor_conn(
                            c,
                            conn_id,
                            me.kapi_actor_user_id.as_deref(),
                            me.kapi_actor_scope.as_deref(),
                        ))
            })
        }

        pub fn transfer_auto_unlocked_to_kapi_takeover_successor(
            old_conn_id: i32,
            old_actor_user_id: Option<&str>,
            old_actor_scope: Option<&str>,
            preferred_target_conn_id: Option<i32>,
            force_mark: bool,
        ) -> Option<i32> {
            let conns = AUTHED_CONNS.lock().unwrap();
            let target_id = preferred_target_conn_id
                .filter(|&tid| {
                    tid != old_conn_id
                        && conns
                            .iter()
                            .any(|c| c.conn_id == tid && c.conn_type == AuthConnType::Remote)
                })
                .or_else(|| {
                    conns
                        .iter()
                        .filter(|c| {
                            privacy_mode::is_kapi_takeover_successor_conn(
                                c,
                                old_conn_id,
                                old_actor_user_id,
                                old_actor_scope,
                            )
                        })
                        .map(|c| c.conn_id)
                        .max()
                })?;
            crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                old_conn_id,
                target_id,
                force_mark,
            );
            Some(target_id)
        }

        pub fn has_kapi_takeover_successor(
            old_conn_id: i32,
            old_actor_user_id: Option<&str>,
            old_actor_scope: Option<&str>,
        ) -> bool {
            let conns = AUTHED_CONNS.lock().unwrap();
            conns.iter().any(|c| {
                privacy_mode::is_kapi_takeover_successor_conn(
                    c,
                    old_conn_id,
                    old_actor_user_id,
                    old_actor_scope,
                )
            })
        }

        #[allow(clippy::too_many_arguments)]
        pub fn build_conn(
            conn_id: i32,
            conn_type: AuthConnType,
            session_key: SessionKey,
            sender: mpsc::UnboundedSender<Data>,
            #[cfg(any(target_os = "macos", test))] disconnected: Arc<AtomicBool>,
            lr: LoginRequest,
            kapi_join_mode: crate::kapi_takeover::JoinMode,
            kapi_actor_user_id: Option<String>,
            kapi_actor_username: String,
            kapi_actor_name: String,
            kapi_actor_scope: Option<String>,
        ) -> AuthedConn {
            let printer = conn_type == crate::server::AuthConnType::Remote
                && crate::is_support_remote_print(&lr.version)
                && lr.my_platform == hbb_common::whoami::Platform::Windows.to_string();
            let kapi_co_connect = kapi_join_mode.is_co_connect();
            let (peer_addr, transport, connected_at_epoch_secs) = CONNECTING_CONNS
                .lock()
                .unwrap()
                .get(&conn_id)
                .map(|c| {
                    (
                        c.info.peer_addr.clone(),
                        c.info.transport.clone(),
                        c.info.connected_at_epoch_secs,
                    )
                })
                .unwrap_or_default();
            AuthedConn {
                conn_id,
                conn_type,
                session_key,
                sender,
                #[cfg(any(target_os = "macos", test))]
                disconnected,
                printer,
                kapi_actor_user_id,
                kapi_actor_username,
                kapi_actor_name,
                kapi_actor_scope,
                kapi_co_connect,
                controller_peer_id: lr.my_id,
                controller_name: lr.my_name,
                controller_platform: lr.my_platform,
                peer_addr,
                transport,
                view_only: kapi_join_mode.is_view_only(),
                connected_at_epoch_secs,
            }
        }

        pub fn finalize_admitted(conn_id: i32, conn_type: AuthConnType) -> Self {
            CONNECTING_CONNS.lock().unwrap().remove(&conn_id);
            Self::check_wake_lock();
            use std::sync::Once;
            static _ONCE: Once = Once::new();
            _ONCE.call_once(|| {
                shutdown_hooks::add_shutdown_hook(connection_shutdown_hook);
            });
            if conn_type == AuthConnType::Remote || conn_type == AuthConnType::ViewCamera {
                video_service::VIDEO_QOS
                    .lock()
                    .unwrap()
                    .on_connection_open(conn_id);
            }
            Self(conn_id, conn_type)
        }

        #[allow(clippy::too_many_arguments)]
        pub fn new(
            conn_id: i32,
            conn_type: AuthConnType,
            session_key: SessionKey,
            sender: mpsc::UnboundedSender<Data>,
            #[cfg(any(target_os = "macos", test))] disconnected: Arc<AtomicBool>,
            lr: LoginRequest,
            kapi_join_mode: crate::kapi_takeover::JoinMode,
            kapi_actor_user_id: Option<String>,
            kapi_actor_username: String,
            kapi_actor_name: String,
            kapi_actor_scope: Option<String>,
        ) -> Self {
            let conn = Self::build_conn(
                conn_id,
                conn_type,
                session_key,
                sender,
                #[cfg(any(target_os = "macos", test))]
                disconnected,
                lr,
                kapi_join_mode,
                kapi_actor_user_id,
                kapi_actor_username,
                kapi_actor_name,
                kapi_actor_scope,
            );
            AUTHED_CONNS.lock().unwrap().push(conn);
            Self::finalize_admitted(conn_id, conn_type)
        }

        fn check_wake_lock() {
            let conn_count = AUTHED_CONNS.lock().unwrap().len();
            let remote_count = AUTHED_CONNS
                .lock()
                .unwrap()
                .iter()
                .filter(|c| c.conn_type == AuthConnType::Remote)
                .count();
            allow_err!(WAKELOCK_SENDER
                .lock()
                .unwrap()
                .send((conn_count, remote_count)));
        }

        pub fn check_wake_lock_on_setting_changed() {
            let current =
                config::Config::get_bool_option(keys::OPTION_KEEP_AWAKE_DURING_INCOMING_SESSIONS);
            let cached = *WAKELOCK_KEEP_AWAKE_OPTION.lock().unwrap();
            if cached != Some(current) {
                Self::check_wake_lock();
            }
        }

        #[cfg(windows)]
        pub fn non_port_forward_conn_count() -> usize {
            AUTHED_CONNS
                .lock()
                .unwrap()
                .iter()
                .filter(|c| c.conn_type != AuthConnType::PortForward)
                .count()
        }

        pub fn check_remove_session(conn_id: i32, key: SessionKey) {
            let mut lock = SESSIONS.lock().unwrap();
            let contains = lock.contains_key(&key);
            if contains {
                // Only remove the cached session when no OTHER live remote connection still
                // owns the same `SessionKey` (prevents a displaced stale socket from wiping
                // the replacement connection's temporary-password / 2FA session entry).
                let another_remote = AUTHED_CONNS.lock().unwrap().iter().any(|c| {
                    c.conn_id != conn_id
                        && c.session_key == key
                        && c.conn_type == AuthConnType::Remote
                });
                if !another_remote {
                    lock.remove(&key);
                    log::info!("remove session");
                } else {
                    // Keep the session if there is another remote connection with same peer_id and session_id.
                    log::info!("skip remove session");
                }
            }
        }

        pub fn update_or_insert_session(
            key: SessionKey,
            password: Option<String>,
            tfa: Option<bool>,
        ) {
            let mut lock = SESSIONS.lock().unwrap();
            let session = lock.get_mut(&key);
            if let Some(session) = session {
                if let Some(password) = password {
                    session.random_password = password;
                }
                if let Some(tfa) = tfa {
                    session.tfa = tfa;
                }
            } else {
                lock.insert(
                    key,
                    Session {
                        random_password: password.unwrap_or_default(),
                        tfa: tfa.unwrap_or_default(),
                        last_recv_time: Arc::new(Mutex::new(Instant::now())),
                    },
                );
            }
        }

        pub fn set_session_2fa(key: SessionKey) {
            let mut lock = SESSIONS.lock().unwrap();
            let session = lock.get_mut(&key);
            if let Some(session) = session {
                session.tfa = true;
            } else {
                lock.insert(
                    key,
                    Session {
                        last_recv_time: Arc::new(Mutex::new(Instant::now())),
                        random_password: "".to_owned(),
                        tfa: true,
                    },
                );
            }
        }

        pub fn conn_type(&self) -> AuthConnType {
            self.1
        }
    }

    impl Drop for AuthedConnID {
        fn drop(&mut self) {
            if self.1 == AuthConnType::Remote || self.1 == AuthConnType::ViewCamera {
                scrap::codec::Encoder::update(scrap::codec::EncodingUpdate::Remove(self.0));
                video_service::VIDEO_QOS
                    .lock()
                    .unwrap()
                    .on_connection_close(self.0);
            }
            // Clear per-connection state to avoid stale behavior if conn ids are reused.
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            clear_relative_mouse_active(self.0);
            AUTHED_CONNS.lock().unwrap().retain(|c| c.conn_id != self.0);
            #[cfg(target_os = "macos")]
            if matches!(self.1, AuthConnType::Remote | AuthConnType::ViewCamera) {
                sync_macos_mobile_capture_scale();
            }
            let remote_count = AUTHED_CONNS
                .lock()
                .unwrap()
                .iter()
                .filter(|c| c.conn_type == AuthConnType::Remote)
                .count();
            if remote_count == 0 {
                #[cfg(any(target_os = "windows", target_os = "linux"))]
                {
                    *WALLPAPER_REMOVER.lock().unwrap() = None;
                }
                #[cfg(not(any(target_os = "android", target_os = "ios")))]
                display_service::restore_resolutions();
                #[cfg(windows)]
                let _ = virtual_display_manager::reset_all();
                #[cfg(target_os = "linux")]
                if self.1 == AuthConnType::Remote || self.1 == AuthConnType::ViewCamera {
                    wayland::try_close_portal_session();
                }
            }
            Self::check_wake_lock();
            #[cfg(not(any(target_os = "android", target_os = "ios")))]
            {
                use crate::whiteboard;
                whiteboard::unregister_whiteboard(whiteboard::get_key_cursor(self.0));
            }
        }
    }

    pub struct ControlPermissionsID {
        id: i32,
        control_permissions: Option<ControlPermissions>,
    }

    impl Drop for ControlPermissionsID {
        fn drop(&mut self) {
            if self.control_permissions.is_some() {
                let mut lock = CONTROL_PERMISSIONS_ARRAY.lock().unwrap();
                lock.retain(|(conn_id, _)| *conn_id != self.id);
            }
        }
    }
    impl ControlPermissionsID {
        pub fn new(id: i32, control_permissions: &Option<ControlPermissions>) -> Self {
            if let Some(s) = control_permissions {
                CONTROL_PERMISSIONS_ARRAY
                    .lock()
                    .unwrap()
                    .push((id, s.clone()));
            }
            Self {
                id,
                control_permissions: control_permissions.clone(),
            }
        }
    }
}

// An empty whitelist allows everyone.
//
// A peer connecting across servers reports `<its id>@<its own server>` (see
// `create_login_msg`), so the bare id is matched as well. That suffix is self-asserted and
// unsigned, so matching only the full form would reject the honest cross-server peer while
// an attacker just reports the bare id: it can produce false rejects but no true ones.
fn id_whitelist_allows(id_whitelist: &[String], my_id: &str) -> bool {
    if id_whitelist.is_empty() {
        return true;
    }
    let bare_id = my_id.split('@').next().unwrap_or(my_id);
    id_whitelist
        .iter()
        .any(|x| wildcard_match(x, my_id) || wildcard_match(x, bare_id))
}

// Drop `keys` whose last failure (`.0`, in minutes) is at least `window` old. A backwards
// clock gives a negative age and keeps the entry, so it never widens access.
fn decay_stale_failures(
    failures: &mut HashMap<String, (i32, i32, i32)>,
    keys: &[String],
    now: i32,
    window: i32,
) {
    for key in keys {
        if failures
            .get(key)
            .is_some_and(|v| now.saturating_sub(v.0) >= window)
        {
            failures.remove(key);
        }
    }
}

// Unconditionally forget `keys`, unlike `update_failure`'s remove path which requires the
// per-address entry to exist.
fn clear_failures(failures: &mut HashMap<String, (i32, i32, i32)>, keys: &[String]) {
    for key in keys {
        failures.remove(key);
    }
}

// Simple glob matching for the ID whitelist: '*' matches any sequence of characters
// (including the empty one), '?' matches exactly one character. Case-insensitive.
fn wildcard_match(pattern: &str, text: &str) -> bool {
    let p: Vec<char> = pattern.trim().to_lowercase().chars().collect();
    let t: Vec<char> = text.trim().to_lowercase().chars().collect();
    let (mut pi, mut ti) = (0, 0);
    let mut star: Option<(usize, usize)> = None;
    while ti < t.len() {
        if pi < p.len() && p[pi] == '*' {
            star = Some((pi + 1, ti));
            pi += 1;
        } else if pi < p.len() && (p[pi] == '?' || p[pi] == t[ti]) {
            pi += 1;
            ti += 1;
        } else if let Some((sp, st)) = star {
            pi = sp;
            ti = st + 1;
            star = Some((sp, st + 1));
        } else {
            return false;
        }
    }
    while pi < p.len() && p[pi] == '*' {
        pi += 1;
    }
    pi == p.len()
}

// A space around an entry ("10.0.0.1, 10.0.0.2") is ignored: `IpCidr` rejects " 10.0.0.2", so
// that address was blocked. Entries that are empty after the trim are dropped, so a
// whitespace-only value turns the list off, as in `check_id_whitelist` and the dialogs.
fn ip_whitelist_entries(option: &str) -> Vec<String> {
    option
        .split(',')
        .map(|x| x.trim().to_owned())
        .filter(|x| !x.is_empty())
        .collect()
}

fn format_kapi_cm_peer_name(my_name: &str, actor_name: &str) -> String {
    if !actor_name.is_empty() && !my_name.contains(actor_name) {
        format!("{} ({})", my_name, actor_name)
    } else {
        my_name.to_owned()
    }
}

#[cfg(test)]
mod test {
    #[allow(unused)]
    use super::*;

    // The registry is process-global and the harness runs tests in parallel threads, so every
    // test that admits connections holds this first; a poisoned lock is still a lock.
    static UNAUTHORIZED_TESTS: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn unauthorized_count() -> usize {
        UNAUTHORIZED_CONNS.lock().unwrap().len()
    }

    #[test]
    fn macos_cm_only_starts_for_visible_interactive_approval() {
        for login in [
            "ticket",
            "trusted grant",
            "permanent password",
            "temporary password",
            "recent session",
            "switch sides",
        ] {
            for hidden in [false, true] {
                assert!(!should_spawn_macos_cm_ipc(true, hidden, false), "{login}");
                assert!(!should_spawn_macos_cm_ipc(true, hidden, true), "{login}");
            }
        }
        for prompt in [
            "click",
            "both without password",
            "empty password",
            "wrong password",
        ] {
            assert!(should_spawn_macos_cm_ipc(false, false, true), "{prompt}");
            assert!(!should_spawn_macos_cm_ipc(false, true, true), "{prompt}");
        }
        assert!(!should_spawn_macos_cm_ipc(false, false, false));
        assert!(!should_spawn_macos_cm_ipc(false, true, false));
    }

    #[test]
    fn only_explicit_chat_and_incoming_voice_need_ui_after_unattended_login() {
        assert!(!requires_macos_interactive_ui(&msg(
            |m| m.set_login_request(LoginRequest::new())
        )));
        assert!(!requires_macos_interactive_ui(&msg(
            |m| m.set_file_action(FileAction::new())
        )));
        assert!(requires_macos_interactive_ui(&misc_msg(
            |m| m.set_chat_message(ChatMessage::new())
        )));
        for is_connect in [false, true] {
            let request = msg(|m| {
                m.set_voice_call_request(VoiceCallRequest {
                    is_connect,
                    ..Default::default()
                })
            });
            assert_eq!(requires_macos_interactive_ui(&request), is_connect);
        }
    }

    #[cfg(target_os = "macos")]
    async fn file_reply(rx: &mut mpsc::UnboundedReceiver<ipc::Data>) -> Message {
        let reply = tokio::time::timeout(Duration::from_secs(3), rx.recv())
            .await
            .unwrap();
        let Some(ipc::Data::RawMessage(bytes)) = reply else {
            panic!("missing transfer reply")
        };
        Message::parse_from_bytes(&bytes).unwrap()
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn unattended_file_login_reads_directory_without_starting_cm() {
        let (_tx, rx_to_cm) = mpsc::unbounded_channel();
        let (tx_from_cm, mut rx) = mpsc::unbounded_channel();
        let slot = CmIpcState::new(rx_to_cm, tx_from_cm);
        assert!(!should_spawn_macos_cm_ipc(true, false, false));
        let dir = env!("CARGO_MANIFEST_DIR").to_owned();
        let worker = unattended_fs::Worker::start(slot.tx_from_cm.clone());
        worker.send_fs(ipc::FS::ReadDir {
            dir: dir.clone(),
            include_hidden: false,
        });
        let message = file_reply(&mut rx).await;
        let listing = message.file_response().dir();
        assert_eq!(listing.path, dir);
        assert!(listing.entries.iter().any(|e| e.name == "Cargo.toml"));
        assert!(!slot.active);
        assert!(slot.rx_to_cm.unwrap().is_empty());
    }

    #[cfg(target_os = "macos")]
    fn write_commands(dir: &std::path::Path, name: &str, data: &'static [u8]) -> [ipc::FS; 3] {
        use ipc::FS;
        [
            FS::NewWrite {
                id: 7,
                path: fs::get_string(dir),
                file_num: 0,
                files: vec![(name.into(), 1)],
                total_size: data.len() as u64,
                conn_id: 44,
                overwrite_detection: false,
            },
            FS::WriteBlock {
                id: 7,
                file_num: 0,
                data: Bytes::from_static(data),
                compressed: false,
            },
            FS::WriteDone { id: 7, file_num: 0 },
        ]
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn unattended_cancel_precedes_retry_with_the_same_job_id() {
        use ipc::FS;
        let dir = std::env::temp_dir().join(format!("kapidesk-reuse-{}", uuid::Uuid::new_v4()));
        let (replies, mut rx) = mpsc::unbounded_channel();
        let worker = unattended_fs::Worker::start(replies);
        let [start, block, _] = write_commands(&dir, "old", b"old");
        worker.send_fs(start);
        worker.send_fs(block);
        worker.send_fs(FS::ReadDir {
            dir: fs::get_string(&dir),
            include_hidden: true,
        });
        assert!(file_reply(&mut rx).await.file_response().has_dir());
        assert!(dir.join("old.download").is_file());

        // No yield between cancellation and reuse on the current-thread runtime.
        worker.send_fs(FS::CancelWrite { id: 7 });
        worker.send_fs(FS::CancelRead { id: 7, conn_id: 44 });
        for cmd in write_commands(&dir, "new", b"replacement") {
            worker.send_fs(cmd);
        }
        assert_eq!(file_reply(&mut rx).await.file_response().done().id, 7);
        assert!(!dir.join("old.download").exists() && !dir.join("old.digest").exists());
        assert!(!dir.join("old").exists());
        assert_eq!(std::fs::read(dir.join("new")).unwrap(), b"replacement");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn overflow_of_a_replacement_cancels_the_active_partial_write() {
        use ipc::FS;
        let dir = std::env::temp_dir().join(format!("kapidesk-partial-{}", uuid::Uuid::new_v4()));
        let (replies, mut rx) = mpsc::unbounded_channel();
        let worker = unattended_fs::Worker::start(replies);
        let [start, block, done] = write_commands(&dir, "old", b"partial");
        worker.send_fs(start);
        worker.send_fs(block);
        worker.send_fs(FS::ReadDir {
            dir: fs::get_string(&dir),
            include_hidden: true,
        });
        assert!(file_reply(&mut rx).await.file_response().has_dir());
        assert!(dir.join("old.download").is_file());

        for id in 0..7 {
            worker.send_fs(FS::CancelRead { id, conn_id: 44 });
        }
        let [replacement, _, _] = write_commands(&dir, "new", b"replacement");
        worker.send_fs(replacement);
        worker.send_fs(FS::CheckDigest {
            id: 7,
            file_num: 0,
            file_size: 11,
            last_modified: 1,
            is_upload: true,
            is_resume: false,
        });
        worker.send_fs(done);
        for expected in ["File transfer queue is full", "Missing write job"] {
            let reply = file_reply(&mut rx).await;
            let error = reply.file_response().error();
            assert_eq!((error.id, error.error.as_str()), (7, expected));
        }
        assert!(!dir.join("old").exists() && !dir.join("old.download").exists());
        assert!(!dir.join("old.digest").exists());
        std::fs::remove_dir(dir).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn unattended_digest_overflow_purges_queued_new_write_before_retry() {
        use ipc::FS;
        let dir = std::env::temp_dir().join(format!("kapidesk-overflow-{}", uuid::Uuid::new_v4()));
        let (replies, mut rx) = mpsc::unbounded_channel();
        let worker = unattended_fs::Worker::start(replies);
        for id in 0..7 {
            worker.send_fs(FS::CancelRead { id, conn_id: 44 });
        }
        let [start, _, done] = write_commands(&dir, "old", b"old");
        worker.send_fs(start);
        worker.send_fs(FS::CheckDigest {
            id: 7,
            file_num: 0,
            file_size: 3,
            last_modified: 1,
            is_upload: true,
            is_resume: false,
        });
        // A free slot and a missing job prove the aborted NewWrite was never installed.
        worker.send_fs(done);
        let response = file_reply(&mut rx).await;
        let error = response.file_response().error();
        assert_eq!(
            (error.id, error.file_num, error.error.as_str()),
            (7, 0, "File transfer queue is full")
        );
        assert_eq!(
            file_reply(&mut rx).await.file_response().error().error,
            "Missing write job"
        );
        for cmd in write_commands(&dir, "retry", b"success") {
            worker.send_fs(cmd);
        }
        assert_eq!(file_reply(&mut rx).await.file_response().done().id, 7);
        assert_eq!(std::fs::read(dir.join("retry")).unwrap(), b"success");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn unattended_writes_keep_digest_block_done_and_cancel_in_order() {
        use ipc::FS;
        let dir = std::env::temp_dir().join(format!("kapidesk-fs-{}", uuid::Uuid::new_v4()));
        let (tx_from_cm, mut rx) = mpsc::unbounded_channel();
        let pending = unattended_fs::Worker::start(tx_from_cm);
        let new_write = |id, name: &str| FS::NewWrite {
            id,
            path: fs::get_string(&dir),
            file_num: 0,
            files: vec![(name.to_owned(), 1)],
            total_size: 4,
            conn_id: 44,
            overwrite_detection: true,
        };
        let block = |id| FS::WriteBlock {
            id,
            file_num: 0,
            data: Bytes::from_static(b"test"),
            compressed: false,
        };
        for command in [
            FS::CreateDir {
                id: 3,
                path: fs::get_string(&dir),
            },
            new_write(1, "cancelled"),
            block(1),
            FS::CancelWrite { id: 1 },
            new_write(2, "saved"),
            FS::CheckDigest {
                id: 2,
                file_num: 0,
                file_size: 4,
                last_modified: 1,
                is_upload: true,
                is_resume: false,
            },
        ] {
            pending.send_fs(command);
        }
        assert_eq!(file_reply(&mut rx).await.file_response().done().id, 3);
        let confirm = file_reply(&mut rx).await;
        let request = confirm.file_action().send_confirm();
        assert_eq!(request.id, 2);
        pending
            .send_fs(FS::SendConfirm(request.write_to_bytes().unwrap()));
        pending.send_fs(block(2));
        pending.send_fs(FS::WriteDone { id: 2, file_num: 0 });
        assert_eq!(file_reply(&mut rx).await.file_response().done().id, 2);
        assert_eq!(std::fs::read(dir.join("saved")).unwrap(), b"test");
        assert!(!dir.join("cancelled.download").exists());
        assert!(!dir.join("cancelled").exists());
        for (id, command) in [
            (
                4,
                FS::Rename {
                    id: 4,
                    path: fs::get_string(&dir.join("saved")),
                    new_name: "renamed".into(),
                },
            ),
            (
                5,
                FS::RemoveFile {
                    id: 5,
                    path: fs::get_string(&dir.join("renamed")),
                    file_num: 0,
                },
            ),
            (
                6,
                FS::RemoveDir {
                    id: 6,
                    path: fs::get_string(&dir),
                    recursive: false,
                },
            ),
        ] {
            pending.send_fs(command);
            assert_eq!(file_reply(&mut rx).await.file_response().done().id, id);
        }
        assert!(!dir.exists());
    }

    #[test]
    fn only_explicit_best_exempts_mobile_only_viewers_from_the_capture_limit() {
        use scrap::codec::{Quality::*, BR_BEST};
        let limit = |platforms: &[&str], quality| {
            mobile_capture_limit(only_mobile_viewers(platforms.iter().copied()), quality)
        };
        assert_eq!(limit(&[], Balanced), None);
        assert_eq!(limit(&["iOS", "ANDROID"], Balanced), Some(1600));
        assert_eq!(limit(&["Android"], Low), Some(1600));
        assert_eq!(limit(&["ios", "macOS"], Low), None);
        assert_eq!(limit(&["Windows", "Android"], Balanced), None);
        assert_eq!(limit(&["ios"], Best), None);
        assert_eq!(limit(&["android"], Custom(BR_BEST)), Some(1600));
        assert_eq!(limit(&["ios"], Custom(1.6)), Some(1600));
        assert_eq!(limit(&["ios"], Custom(BR_BEST - 0.1)), Some(1600));
    }

    #[test]
    fn camera_quality_does_not_override_mobile_desktop_best() {
        let mut qos = crate::server::video_qos::VideoQoS::default();
        qos.on_connection_open(71);
        qos.on_connection_open(72);
        qos.user_image_quality(71, ImageQuality::Best.value());
        qos.user_image_quality(72, 75 << 8);
        assert_eq!(
            mobile_capture_limit(true, qos.latest_quality_for_users(&[71])),
            None
        );
        assert_eq!(
            mobile_capture_limit(true, qos.latest_quality_for_users(&[72])),
            Some(1600)
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn unit_scale_clamps_inclusive_mouse_and_cursor_edges() {
        let retina = Retina {
            displays: vec![DisplayInfo {
                width: 1512,
                height: 982,
                scale: 1.0,
                ..Default::default()
            }],
            ..Default::default()
        };
        for to_video in [false, true] {
            assert_eq!(
                retina.map_position(0, 1512, 491, to_video),
                Some((1511, 491))
            );
            assert_eq!(retina.map_position(0, 756, 982, to_video), Some((756, 981)));
            assert_eq!(retina.map_position(0, 756, 491, to_video), Some((756, 491)));
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn adaptive_mouse_and_cursor_round_trip_to_display_edges() {
        use scrap::{codec::Quality, quartz::compute_adaptive_capture_dimensions};
        for (w, h, backing, quality, expected) in [
            (1352, 878, 2., Quality::Balanced, (1352, 878)),
            (1728, 1117, 2., Quality::Balanced, (1448, 936)),
            (1920, 1080, 2., Quality::Balanced, (1600, 900)),
            (1920, 1080, 1., Quality::Balanced, (1920, 1080)),
            (1920, 1080, 2., Quality::Best, (3840, 2160)),
        ] {
            let limit = mobile_capture_limit(true, quality);
            let (cw, ch, scale) = compute_adaptive_capture_dimensions(w, h, backing, true, limit);
            assert_eq!((cw, ch), expected);
            let (w, h, cw, ch) = (w as i32, h as i32, cw as i32, ch as i32);
            for (x, y) in [(0, 0), (1920, 120), (-1920, -120)] {
                let mut retina = Retina {
                    displays: vec![DisplayInfo {
                        x,
                        y,
                        width: cw,
                        height: ch,
                        scale,
                        ..Default::default()
                    }],
                    logical_sizes: vec![(w, h)],
                    ..Default::default()
                };
                for i in 0..cw.max(ch) {
                    let (vx, vy) = (x + i.min(cw - 1), y + i.min(ch - 1));
                    let mut mouse = MouseEvent {
                        x: vx,
                        y: vy,
                        ..Default::default()
                    };
                    retina.on_mouse_event(&mut mouse, 0);
                    assert!((x..x + w).contains(&mouse.x) && (y..y + h).contains(&mouse.y));
                    assert!(((mouse.x - x) as f64 - (vx - x) as f64 / scale).abs() <= 1.);
                    assert!(
                        ((mouse.y - y) as f64 - (vy - y) as f64 * h as f64 / ch as f64).abs() <= 1.
                    );
                    let pos = CursorPosition {
                        x: mouse.x,
                        y: mouse.y,
                        ..Default::default()
                    };
                    let mapped = retina.on_cursor_pos(&pos, 0);
                    let video = mapped
                        .as_ref()
                        .map(Message::cursor_position)
                        .unwrap_or(&pos);
                    assert!((x..x + cw).contains(&video.x) && (y..y + ch).contains(&video.y));
                    assert!((video.x - vx).abs() <= 1 && (video.y - vy).abs() <= 1);
                }
                for i in 0..w.max(h) {
                    let pos = CursorPosition {
                        x: x + i.min(w - 1),
                        y: y + i.min(h - 1),
                        ..Default::default()
                    };
                    let mapped = retina.on_cursor_pos(&pos, 0);
                    let video = mapped
                        .as_ref()
                        .map(Message::cursor_position)
                        .unwrap_or(&pos);
                    let mut mouse = MouseEvent {
                        x: video.x,
                        y: video.y,
                        ..Default::default()
                    };
                    retina.on_mouse_event(&mut mouse, 0);
                    assert!((mouse.x - pos.x).abs() <= 1 && (mouse.y - pos.y).abs() <= 1);
                }
            }
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn switch_display_tracks_mobile_and_mixed_viewer_geometry_at_inclusive_edges() {
        let mut retina = Retina {
            displays: vec![DisplayInfo::default()],
            logical_sizes: vec![(2560, 1440)],
            ..Default::default()
        };
        for (x, y) in [(0, 0), (1920, 120)] {
            let mut sd = SwitchDisplay {
                x,
                y,
                width: 1600,
                height: 900,
                ..Default::default()
            };
            retina.on_switch_display(&sd, 1);
            assert_eq!(retina.displays[0].scale, 0.625);
            for ((vx, vy), (lx, ly)) in [
                ((1600, 450), (2559, 720)),
                ((800, 900), (1280, 1439)),
                ((1600, 900), (2559, 1439)),
            ] {
                assert_eq!(
                    retina.map_position(0, x + vx, y + vy, false),
                    Some((x + lx, y + ly))
                );
            }
            assert_eq!(retina.map_position(0, x + 1601, y, false), None);
            (sd.width, sd.height) = (5120, 2880);
            retina.on_switch_display(&sd, 1);
            assert_eq!(retina.displays[0].scale, 2.);
            assert_eq!(
                retina.map_position(0, x + 2560, y + 1440, false),
                Some((x + 1280, y + 720))
            );
            assert_eq!(
                retina.map_position(0, x + 1280, y + 720, true),
                Some((x + 2560, y + 1440))
            );
        }
    }

    fn queued_frame(display: i32, key: bool) -> Arc<Message> {
        let mut frame = VideoFrame {
            display,
            ..Default::default()
        };
        frame.mut_h265s().frames.push(EncodedVideoFrame {
            key,
            ..Default::default()
        });
        Arc::new(msg(|m| m.set_video_frame(frame)))
    }

    #[tokio::test]
    async fn outbound_control_preempts_a_ready_video_burst() {
        let (tx, mut rx) = mpsc::unbounded_channel();
        let (video, mut rx_video) = OutboundVideoQueue::channel();
        let mut conn = ConnInner::with_video_queue(71, Some(tx), video);
        for i in 0..MAX_PENDING_VIDEO_FRAMES_PER_DISPLAY {
            conn.send(queued_frame(0, i == 0));
        }
        let control = Arc::new(msg(|m| m.set_test_delay(Default::default())));
        conn.send(control.clone());
        tokio::select! {
            biased;
            Some((_, m)) = rx.recv() => assert!(Arc::ptr_eq(&control, &m)),
            _ = rx_video.ready() => panic!("video overtook ready control"),
        }
        assert!(is_video_keyframe(&rx_video.try_recv().unwrap().1));
    }

    #[test]
    fn idr_bursts_keep_only_the_newest_per_display_without_delivery_acks() {
        let (tx, mut rx) = OutboundVideoQueue::channel();
        let other = queued_frame(4, true);
        let newest = queued_frame(712, true);
        let switch = Arc::new(misc_msg(|m| m.set_switch_display(Default::default())));
        video_service::assert_no_monitor_ack(712, || {
            tx.push(73, queued_frame(712, true));
            tx.push(73, queued_frame(712, false));
            tx.push(73, other.clone());
            tx.push(73, switch.clone());
            for _ in 0..MAX_PENDING_VIDEO_FRAMES_PER_DISPLAY + 2 {
                assert_eq!(tx.push(73, queued_frame(712, true)), VideoEnqueue::Queued);
            }
            tx.push(73, newest.clone());
        });
        for expected in [other, switch, newest] {
            assert!(Arc::ptr_eq(&expected, &rx.try_recv().unwrap().1));
        }
        assert!(rx.try_recv().is_none());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn peer_info_flushes_only_changed_displays_and_older_switches() {
        let (ctrl, mut control) = mpsc::unbounded_channel();
        let (tx, mut rx) = OutboundVideoQueue::channel();
        let mut conn = ConnInner::with_video_queue(74, Some(ctrl), tx.clone());
        let display = |width, height| DisplayInfo {
            width,
            height,
            scale: width as f64 / 2560.,
            ..Default::default()
        };
        let mut retina = Retina::default();
        let unchanged = display(2560, 1440);
        retina.set_displays_with_seq(&[display(1600, 900), unchanged.clone()], 0);
        let old = SwitchDisplay {
            width: 1600,
            height: 900,
            ..Default::default()
        };
        let next = SwitchDisplay {
            width: 2560,
            height: 1440,
            ..Default::default()
        };
        let other = queued_frame(1, true);
        conn.send(queued_frame(0, true));
        conn.send(other.clone());
        conn.send(Arc::new(misc_msg(|m| m.set_switch_display(old.clone()))));
        conn.send(Arc::new(msg(|m| {
            m.set_peer_info(PeerInfo {
                displays: vec![display(5120, 2880), unchanged.clone()],
                ..Default::default()
            })
        })));
        conn.send(Arc::new(misc_msg(|m| m.set_switch_display(next.clone()))));
        let (_, info) = control.try_recv().unwrap();
        let seq = tx.take_peer_info_seq();
        let changed = retina.set_displays_with_seq(&info.peer_info().displays, seq);
        assert_eq!(changed, [0]);
        tx.flush_stale_frames(&changed, seq);
        // An older registration must not make the superseded switch valid again.
        retina.set_displays_with_seq(&info.peer_info().displays, 0);
        retina.on_switch_display(&old, seq - 1);
        assert_eq!(retina.displays[0].width, 5120);
        assert!(Arc::ptr_eq(&other, &rx.try_recv().unwrap().1));
        let (_, switch, switch_seq) = rx.try_recv().unwrap();
        assert_eq!(switch.misc().switch_display(), &next);
        assert!(switch_seq > seq);
        retina.on_switch_display(&next, switch_seq);
        assert_eq!(retina.displays[0].width, 2560);
        assert!(rx.try_recv().is_none());
        assert_eq!(
            tx.push(74, queued_frame(0, false)),
            VideoEnqueue::DroppedWaitingKeyframe
        );
        assert_eq!(tx.push(74, queued_frame(1, false)), VideoEnqueue::Queued);
        assert_eq!(tx.push(74, queued_frame(0, true)), VideoEnqueue::Queued);
        assert_eq!(
            retina.set_displays_with_seq(&[unchanged], switch_seq + 1),
            [1]
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn switch_queued_during_direct_write_survives_completion() {
        let (tx, mut rx) = OutboundVideoQueue::channel();
        let mut retina = Retina::default();
        retina.set_displays_with_seq(
            &[DisplayInfo {
                width: 2560,
                height: 1440,
                scale: 1.0,
                ..Default::default()
            }],
            0,
        );
        let direct = SwitchDisplay {
            width: 1600,
            height: 900,
            ..Default::default()
        };
        let newer = SwitchDisplay {
            width: 5120,
            height: 2880,
            ..Default::default()
        };
        let seq = tx.stamp_direct_geometry(&misc_msg(|m| m.set_switch_display(direct.clone())));
        assert_eq!(seq, 1);
        // The video service enqueues a switch before the direct socket write completes.
        tx.push(
            74,
            Arc::new(misc_msg(|m| m.set_switch_display(newer.clone()))),
        );
        retina.on_switch_display(&direct, seq);
        tx.drop_older_switch_display(0, seq);
        let (_, queued, queued_seq) = rx.try_recv().unwrap();
        assert_eq!(queued_seq, 2);
        assert_eq!(queued.misc().switch_display(), &newer);
        assert!(!retina.is_stale_switch_display(0, queued_seq));
        retina.on_switch_display(&newer, queued_seq);
        assert_eq!(
            (retina.displays[0].width, retina.displays[0].height),
            (5120, 2880)
        );
        let mut login = LoginResponse::new();
        login.set_peer_info(PeerInfo::new());
        assert_eq!(
            tx.stamp_direct_geometry(&msg(|m| m.set_login_response(login))),
            3
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn overtaken_peer_info_preserves_newer_geometry_on_wire_and_in_retina() {
        let display = |width, height| DisplayInfo {
            width,
            height,
            scale: width as f64 / 2560.,
            ..Default::default()
        };
        for mixed in [false, true] {
            let (tx, _rx) = OutboundVideoQueue::channel();
            let (control, mut receiver) = mpsc::unbounded_channel();
            let mut retina = Retina::default();
            let mut old = vec![display(1600, 900)];
            if mixed {
                old.push(display(2560, 1440));
            }
            retina.set_displays_with_seq(&old, tx.next_geometry_seq());
            if mixed {
                old[1] = display(1280, 720);
            }
            let original = Arc::new(msg(|m| {
                m.set_peer_info(PeerInfo {
                    displays: old.clone(),
                    ..Default::default()
                })
            }));
            tx.send_peer_info(&control, original.clone());
            let direct = SwitchDisplay {
                width: 5120,
                height: 2880,
                ..Default::default()
            };
            retina.on_switch_display(&direct, tx.next_geometry_seq());
            let (_, mut wire) = receiver.try_recv().unwrap();
            let seq = tx.take_peer_info_seq();
            assert_eq!(seq, 2);
            assert_eq!(retina.prepare_peer_info(&mut wire, seq), mixed);
            if mixed {
                assert_eq!(
                    wire.peer_info().displays,
                    [display(5120, 2880), display(1280, 720)]
                );
                assert_eq!(original.peer_info().displays, old);
                assert_eq!(
                    retina.set_displays_with_seq(&wire.peer_info().displays, seq),
                    [1]
                );
            }
            assert!(retina.set_displays_with_seq(&old, seq).is_empty());
            assert_eq!(retina.displays[0], display(5120, 2880));
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn direct_display_query_supersedes_only_older_switches_for_that_display() {
        let (tx, mut rx) = OutboundVideoQueue::channel();
        let mut retina = Retina::default();
        let display = DisplayInfo {
            width: 2560,
            height: 1440,
            scale: 1.0,
            ..Default::default()
        };
        retina.set_displays_with_seq(&[display.clone(), display], 0);
        let old = SwitchDisplay {
            width: 1600,
            height: 900,
            ..Default::default()
        };
        let other = SwitchDisplay {
            display: 1,
            ..old.clone()
        };
        for sd in [other.clone(), old.clone()] {
            tx.push(74, Arc::new(misc_msg(|m| m.set_switch_display(sd))));
        }
        let direct = SwitchDisplay {
            width: 5120,
            height: 2880,
            ..Default::default()
        };
        let seq = tx.next_geometry_seq();
        assert_eq!(seq, 3);
        retina.on_switch_display(&direct, seq);
        tx.drop_older_switch_display(0, seq);

        let (_, queued, queued_seq) = rx.try_recv().unwrap();
        assert_eq!(queued.misc().switch_display(), &other);
        assert!(rx.try_recv().is_none());
        assert!(retina.is_stale_switch_display(0, 2));
        retina.on_switch_display(&old, 2);
        assert_eq!(retina.displays[0].width, 5120);
        assert!(!retina.is_stale_switch_display(1, 2));
        retina.on_switch_display(&other, queued_seq);
        assert_eq!(retina.displays[1].width, 1600);
    }

    #[test]
    fn overflow_waits_for_an_idr_and_preserves_other_displays_and_switches() {
        use VideoEnqueue::*;
        let (tx, mut rx) = OutboundVideoQueue::channel();
        let push = |frame| tx.push(72, frame);
        let other = queued_frame(1, true);
        let switch = Arc::new(misc_msg(|m| m.set_switch_display(Default::default())));
        let idr = queued_frame(0, true);
        assert_eq!(push(queued_frame(0, true)), Queued);
        assert_eq!(push(other.clone()), Queued);
        assert_eq!(push(switch.clone()), Queued);
        for _ in 1..MAX_PENDING_VIDEO_FRAMES_PER_DISPLAY {
            assert_eq!(push(queued_frame(0, false)), Queued);
        }
        assert_eq!(push(queued_frame(0, false)), DroppedOverflow);
        assert!(is_video_keyframe(&rx.try_recv().unwrap().1));
        assert_eq!(push(queued_frame(0, false)), DroppedWaitingKeyframe);
        assert_eq!(push(idr.clone()), Queued);
        let delta = queued_frame(0, false);
        assert_eq!(push(delta.clone()), Queued);
        for expected in [other, switch, idr, delta] {
            assert!(Arc::ptr_eq(&expected, &rx.try_recv().unwrap().1));
        }
    }

    #[tokio::test]
    async fn tcp_pending_manual_disconnect_has_a_one_second_grace_period() {
        let (host, _peer, _) = stalled_incoming().await;
        assert_eq!(
            peer_close_timeout(&host, false, true, false),
            Some(Duration::from_secs(1))
        );
        assert_eq!(peer_close_timeout(&host, false, false, false), None);
    }

    #[test]
    fn pre_auth_manual_disconnect_delivers_close_reason_before_eviction() {
        let _serial = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        rt.block_on(async {
            let (host, mut controller, addr) = stalled_incoming().await;
            let id = 93005;
            let pending = admit_unauthorized(id, addr.ip()).unwrap();
            let task = tokio::spawn(Connection::start(
                addr,
                host,
                id,
                Default::default(),
                Default::default(),
                pending,
            ));
            // The initial challenge confirms the host is listening, before any login.
            let first = controller.next_timeout(3000).await.unwrap().unwrap();
            assert!(Message::parse_from_bytes(&first).unwrap().has_hash());
            assert!(disconnect_remote_connection(id));
            timeout(3000, async {
                while let Some(frame) = controller.next().await {
                    let msg = Message::parse_from_bytes(&frame.unwrap()).unwrap();
                    if let Some(misc::Union::CloseReason(reason)) = &msg.misc().union {
                        assert_eq!(reason, "当前远程会话已被设备主人断开");
                        return;
                    }
                }
                panic!("missing CloseReason");
            })
            .await
            .unwrap();
            drop(controller);
            timeout(3000, task).await.unwrap().unwrap();
        });
    }

    #[tokio::test]
    async fn tcp_upload_receives_manual_disconnect_reason() {
        use hbb_common::{bytes::Bytes, futures::stream};

        let reason = "Closed manually by the peer";
        let block = fs::new_block(FileTransferBlock {
            data: vec![0; 128 * 1024].into(),
            ..Default::default()
        });
        let upload_block = Bytes::from(block.write_to_bytes().unwrap());

        // A queued close reason can beat the reset even without the wait. Exercise several connections.
        for _ in 0..4 {
            let (mut controlled, mut controller, _) = stalled_incoming().await;
            let block = &block;
            let host = async move {
                controlled.next().await.unwrap().unwrap();
                controlled.send(block).await.unwrap();
                let close = misc_msg(|m| m.set_close_reason(reason.into()));
                controlled.send(&close).await.unwrap();
                let timeout = peer_close_timeout(&controlled, false, true, true).unwrap();
                wait_for_peer_close(&mut controlled, timeout).await;
            };
            let upload_block = upload_block.clone();
            let client = async move {
                let Stream::Tcp(tcp) = &mut controller else {
                    unreachable!("expected loopback TCP");
                };
                let (writer, mut reader) = (&mut tcp.0).split();
                let upload = stream::repeat(upload_block).map(Ok).forward(writer);
                let receive = async {
                    reader.next().await.unwrap().unwrap(); // File data queued ahead of CloseReason.
                    let frame = reader
                        .next()
                        .await
                        .expect("EOF before CloseReason")
                        .unwrap();
                    let message = Message::parse_from_bytes(&frame).unwrap();
                    assert_eq!(message.misc().close_reason(), reason);
                };
                tokio::select! {
                    result = upload => panic!("upload ended before CloseReason: {result:?}"),
                    () = receive => {}
                }
            };
            timeout(5_000, async { tokio::join!(host, client) })
                .await
                .unwrap();
        }
    }

    #[tokio::test]
    async fn webrtc_controller_receives_manual_disconnect_reason() {
        use hbb_common::webrtc::WebRTCStream;

        let (mut controller, mut controlled) = timeout(30_000, async {
            let offerer = WebRTCStream::new("", false, 20000).await.unwrap();
            let offer = offerer.get_local_endpoint().await.unwrap();
            let answerer = WebRTCStream::new(&offer, false, 20000).await.unwrap();
            let answer = answerer.get_local_endpoint().await.unwrap();
            offerer.set_remote_endpoint(&answer).await.unwrap();
            (Stream::WebRTC(offerer), Stream::WebRTC(answerer))
        })
        .await
        .expect("WebRTC setup timed out");

        let reason = "Closed manually by the peer";
        let message = misc_msg(|m| m.set_close_reason(reason.into()));
        let ping = msg(|m| m.set_test_delay(TestDelay::new()));
        controller.send(&ping).await.unwrap();
        controlled.send(&message).await.unwrap();
        let reader = tokio::spawn(async move {
            time::sleep(Duration::from_millis(100)).await;
            let frame = controller.next_timeout(3000).await.expect("close reason");
            Message::parse_from_bytes(&frame.unwrap()).unwrap()
        });
        let timeout = peer_close_timeout(&controlled, false, true, true).unwrap();
        wait_for_peer_close(&mut controlled, timeout).await;
        drop(controlled);
        assert_eq!(reader.await.unwrap().misc().close_reason(), reason);
    }

    #[tokio::test]
    async fn kcp_controller_receives_manual_disconnect_reason() {
        let ((_controller_guard, mut controller), (controlled_guard, mut controlled)) =
            crate::kcp_stream::tests::establish().await;
        let reason = "Closed manually by the peer";
        let sender = tokio::spawn(async move {
            let message = misc_msg(|m| m.set_close_reason(reason.into()));
            controlled.send(&message).await.unwrap();
            let timeout = peer_close_timeout(&controlled, true, true, true).unwrap();
            wait_for_peer_close(&mut controlled, timeout).await;
            drop(controlled);
            drop(controlled_guard);
        });
        let frame = controller
            .next_timeout(3000)
            .await
            .expect("close reason")
            .unwrap();
        let message = Message::parse_from_bytes(&frame).unwrap();
        assert_eq!(message.misc().close_reason(), reason);
        drop(controller);
        sender.await.unwrap();
    }

    #[test]
    fn test_ip_whitelist_entries_ignore_spaces_around_them() {
        let entries = ip_whitelist_entries("192.168.1.0/24, 10.0.0.1 ");
        assert_eq!(entries, vec!["192.168.1.0/24", "10.0.0.1"]);
        let ip: IpAddr = "10.0.0.1".parse().unwrap();
        assert!(entries
            .iter()
            .any(|x| IpCidr::from_str(x).map_or(false, |y| y.contains(ip))));
    }

    #[test]
    fn cm_err_keeps_authorized_session_alive_under_disk_pressure_only() {
        assert!(should_ignore_cm_err(false, "expected", false));
        // Unauthorized sessions must always remain fail-closed even when disk is full.
        assert!(!should_ignore_cm_err(false, "No space left on device (os error 28)", true));
        assert!(!should_ignore_cm_err(false, "There is not enough space on the disk. (os error 112)", true));
        // Already-authorized sessions survive disk-full / critically-low-disk --cm crashes.
        assert!(should_ignore_cm_err(true, "No space left on device (os error 28)", false));
        assert!(should_ignore_cm_err(true, "There is not enough space on the disk. (os error 112)", false));
        assert!(should_ignore_cm_err(true, "cm ipc closed unexpectedly", true));
        // Normal non-disk cm errors and prefix-colliding error codes still close as before.
        assert!(!should_ignore_cm_err(true, "cm process terminated", false));
        assert!(!should_ignore_cm_err(true, "unexpected failure (os error 1120)", false));
        assert!(!should_ignore_cm_err(true, "unexpected failure (os error 288)", false));
    }

    #[test]
    fn test_ip_whitelist_entries_whitespace_only_is_off() {
        for option in ["", ",", " ", " , "] {
            assert!(ip_whitelist_entries(option).is_empty(), "{option:?}");
        }
        assert_eq!(ip_whitelist_entries("10.0.0.1, "), vec!["10.0.0.1"]);
    }

    #[test]
    fn test_unauthorized_admission_is_per_address() {
        let _serial = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let a: IpAddr = "203.0.113.1".parse().unwrap();
        let b: IpAddr = "203.0.113.2".parse().unwrap();
        let held: Vec<_> = (0..MAX_UNAUTHORIZED_CONNS_PER_ADDR as i32)
            .map(|i| admit_unauthorized(1_000_000 + i, a).unwrap())
            .collect();
        assert!(admit_unauthorized(1_000_100, a).is_none());
        assert!(
            held.iter().all(|u| !u.is_evicted()),
            "a refusal evicts nobody"
        );
        let other = admit_unauthorized(1_000_101, b).unwrap();
        assert!(!other.is_evicted());
        drop(held);
        assert!(admit_unauthorized(1_000_102, a).is_some());
    }

    /// A loopback TCP connection as create_tcp_connection sees it, and the controller's end,
    /// which never speaks: the connection stalls in the identity handshake.
    async fn stalled_incoming() -> (Stream, Stream, SocketAddr) {
        let listener = hbb_common::tcp::new_listener("127.0.0.1:0", false)
            .await
            .unwrap();
        let host = listener.local_addr().unwrap().to_string();
        let controller = hbb_common::socket_client::connect_tcp_local(host, None, 3000)
            .await
            .unwrap();
        let (accepted, addr) = listener.accept().await.unwrap();
        let served = Stream::Tcp(hbb_common::tcp::FramedStream::from(accepted, addr));
        (served, controller, addr)
    }

    // Live connections, not bookkeeping: with the limit reached by connections stalled in the
    // handshake, one more arrival is refused and the oldest handshake is ended at once, not on
    // a timer tick, so the live count never exceeds the limit and a place opens only then.
    #[tokio::test]
    async fn test_unauthorized_limit_bounds_live_handshakes() {
        let _serial = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let server = crate::server::new_for_test();
        let mut controllers = Vec::new();
        let mut handshakes = Vec::new();
        for i in 0..MAX_UNAUTHORIZED_CONNS {
            let (served, controller, _) = stalled_incoming().await;
            controllers.push(controller);
            // Each from an address of its own, so only the global limit is in play.
            let addr: SocketAddr = format!("192.0.2.{}:1", i + 1).parse().unwrap();
            let server = server.clone();
            handshakes.push(tokio::spawn(async move {
                crate::server::create_tcp_connection(server, served, addr, true, Default::default())
                    .await
            }));
        }
        for _ in 0..200 {
            if unauthorized_count() == MAX_UNAUTHORIZED_CONNS {
                break;
            }
            hbb_common::sleep(0.02).await;
        }
        assert_eq!(unauthorized_count(), MAX_UNAUTHORIZED_CONNS);
        assert!(handshakes.iter().all(|h| !h.is_finished()));

        let (served, _controller, _) = stalled_incoming().await;
        let addr: SocketAddr = "192.0.2.200:1".parse().unwrap();
        let refused = crate::server::create_tcp_connection(
            server.clone(),
            served,
            addr,
            true,
            Default::default(),
        )
        .await;
        assert!(refused.is_err());
        let ended = hbb_common::timeout(2000, handshakes.remove(0)).await;
        assert!(
            matches!(ended, Ok(Ok(Err(_)))),
            "the oldest handshake ends on eviction"
        );
        assert_eq!(unauthorized_count(), MAX_UNAUTHORIZED_CONNS - 1);
        assert!(
            handshakes.iter().all(|h| !h.is_finished()),
            "only the oldest was ended"
        );

        drop(controllers);
        for h in handshakes {
            assert!(
                matches!(hbb_common::timeout(3000, h).await, Ok(Ok(Err(_)))),
                "a stalled handshake ends when its controller goes"
            );
        }
        assert_eq!(unauthorized_count(), 0, "no handshake outlives the test");
    }

    // The cap is on before the identity handshake reads. A header declaring one byte over it,
    // written to the wire as the codec would read it, ends the handshake on the header alone -
    // the payload is neither waited for nor read - and releases the place the connection held.
    #[tokio::test]
    async fn test_unauthorized_frame_is_refused_on_its_header() {
        use hbb_common::tokio::io::AsyncWriteExt;
        let _serial = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let server = crate::server::new_for_test();
        let listener = hbb_common::tcp::new_listener("127.0.0.1:0", false)
            .await
            .unwrap();
        let (controller, accepted) = tokio::join!(
            tokio::net::TcpStream::connect(listener.local_addr().unwrap()),
            listener.accept()
        );
        let (mut controller, (accepted, addr)) = (controller.unwrap(), accepted.unwrap());
        let served = Stream::Tcp(hbb_common::tcp::FramedStream::from(accepted, addr));
        let handshake = tokio::spawn(async move {
            crate::server::create_tcp_connection(server, served, addr, true, Default::default())
                .await
        });
        let n = MAX_UNAUTHORIZED_MESSAGE + 1;
        controller
            .write_all(&(((n << 2) | 0x3) as u32).to_le_bytes())
            .await
            .unwrap();
        match hbb_common::timeout(2000, handshake).await {
            Ok(Ok(Err(e))) => assert!(e.to_string().contains("Too big packet"), "{}", e),
            Ok(Ok(Ok(_))) => panic!("a frame over the cap was accepted"),
            Ok(Err(e)) => panic!("the handshake task panicked: {}", e),
            Err(_) => panic!("the handshake waited for a payload the header should have refused"),
        }
        assert_eq!(unauthorized_count(), 0);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn cm_login(authorized: bool) -> Data {
        Data::Login {
            id: 83,
            is_file_transfer: false,
            is_view_camera: false,
            is_terminal: false,
            peer_id: "peer".into(),
            name: "name".into(),
            avatar: String::new(),
            authorized,
            port_forward: String::new(),
            keyboard: true,
            clipboard: true,
            audio: true,
            file: true,
            file_transfer_enabled: true,
            restart: false,
            recording: false,
            block_input: false,
            privacy_mode: false,
            from_switch: false,
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn cm_slot(
        authorized: bool,
    ) -> (
        CmIpcSlot,
        mpsc::UnboundedSender<Data>,
        mpsc::UnboundedReceiver<Data>,
    ) {
        let (tx, rx_to_cm) = mpsc::unbounded_channel();
        let (tx_from_cm, rx) = mpsc::unbounded_channel();
        let mut state = CmIpcState::new(rx_to_cm, tx_from_cm);
        state.queue_login(&tx, cm_login(authorized));
        (Arc::new(Mutex::new(state)), tx, rx)
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn cm_socket(
        slot: &CmIpcSlot,
        cold: bool,
        grace: Duration,
        barrier: &Arc<Mutex<CmReadyBarrier>>,
    ) -> (
        ipc::ConnectionTmpl<tokio::io::DuplexStream>,
        tokio::task::JoinHandle<ResultType<()>>,
    ) {
        let params = StartCmIpcPara::take(slot).unwrap();
        let (host, cm) = tokio::io::duplex(4096);
        let barrier = barrier.clone();
        let task = tokio::spawn(async move {
            let spawn = cold.then(|| ColdSpawnGuard::new(&barrier));
            start_ipc(
                params,
                Ok((ipc::ConnectionTmpl::new(host), spawn)),
                grace,
                &barrier,
            )
            .await
        });
        (ipc::ConnectionTmpl::new(cm), task)
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn failed_interactive_cm_launch_still_serves_file_transfers() {
        let (slot, tx, mut rx) = cm_slot(false);
        let barrier = Arc::default();
        let grace = Duration::from_millis(20);
        let params = StartCmIpcPara::take(&slot).unwrap();
        let failed = Err(hbb_common::anyhow::anyhow!("CM not listening"));
        assert!(
            start_ipc::<tokio::io::DuplexStream>(params, failed, grace, &barrier)
                .await
                .is_err()
        );

        let replies = {
            let mut state = slot.lock().unwrap();
            let mut login = cm_login(true);
            if let Data::Login {
                is_file_transfer, ..
            } = &mut login
            {
                *is_file_transfer = true;
            }
            state.queue_login(&tx, login);
            assert!(should_use_unattended_fs(false, &state));
            state.tx_from_cm.clone()
        };
        let worker = unattended_fs::Worker::start(replies);
        let dir = env!("CARGO_MANIFEST_DIR").to_owned();
        worker.send_fs(ipc::FS::ReadDir {
            dir: dir.clone(),
            include_hidden: false,
        });
        let reply = file_reply(&mut rx).await;
        let listing = reply.file_response().dir();
        assert_eq!(listing.path, dir);
        assert!(listing
            .entries
            .iter()
            .any(|entry| entry.name == "Cargo.toml"));

        let (mut cm, task) = cm_socket(&slot, false, grace, &barrier);
        assert!(matches!(
            cm.next().await.unwrap(),
            Some(Data::Login {
                is_file_transfer: true,
                ..
            })
        ));
        assert!(!should_use_unattended_fs(false, &slot.lock().unwrap()));
        assert!(should_use_unattended_fs(true, &slot.lock().unwrap()));
        drop(cm);
        assert!(task.await.unwrap().is_err());
        assert!(should_use_unattended_fs(false, &slot.lock().unwrap()));
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn closed_cm_slot_never_sends_saved_login_or_ui() {
        let (slot, _tx, _rx) = cm_slot(true);
        slot.lock()
            .unwrap()
            .retry_ui
            .push_back(Data::VoiceCallIncoming);
        let params = StartCmIpcPara::take(&slot).unwrap();
        slot.lock().unwrap().closed = true;
        let (host, peer) = tokio::io::duplex(4096);
        start_ipc(
            params,
            Ok((ipc::ConnectionTmpl::new(host), None)),
            Duration::from_millis(20),
            &Mutex::default(),
        )
        .await
        .unwrap();
        assert!(ipc::ConnectionTmpl::new(peer).next().await.is_err());
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn cm_close_wins_over_a_simultaneously_ready_mount_deadline() {
        use hbb_common::futures::FutureExt;
        for publish_closed in [false, true] {
            let (slot, tx, _rx) = cm_slot(true);
            let barrier = Mutex::default();
            let grace = Duration::from_millis(20);
            let (host, peer) = tokio::io::duplex(4096);
            let mut cm = ipc::ConnectionTmpl::new(peer);
            let spawn = ColdSpawnGuard::new(&barrier);
            let mut pump = Box::pin(start_ipc(
                StartCmIpcPara::take(&slot).unwrap(),
                Ok((ipc::ConnectionTmpl::new(host), Some(spawn))),
                grace,
                &barrier,
            ));
            tx.send(Data::VoiceCallIncoming).unwrap();
            tx.send(Data::ChatMessage {
                text: "queued".into(),
            })
            .unwrap();
            assert!(pump.as_mut().now_or_never().is_none());
            assert!(matches!(cm.next().await.unwrap(), Some(Data::Login { .. })));
            barrier.lock().unwrap().on_cm_pid(42, Instant::now(), grace);
            assert!(pump.as_mut().now_or_never().is_none());

            // Do not poll the pump until both the timer and the terminal message are ready.
            time::advance(grace).await;
            if publish_closed {
                slot.lock().unwrap().closed = true;
            }
            tx.send(Data::Close).unwrap();
            pump.await.unwrap();
            assert!(matches!(cm.next().await.unwrap(), Some(Data::Close)));
            assert!(cm.next().await.is_err());
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn slow_cm_spawn_starts_the_pid_timeout_at_the_first_sibling_socket() {
        let barrier = Arc::default();
        let spawn = ColdSpawnGuard::new(&barrier);
        time::advance(Duration::from_millis(2500)).await;
        assert!(matches!(
            barrier.lock().unwrap().current_state(Instant::now()),
            CmUiBoot::Spawning
        ));

        let (slot, tx, _rx) = cm_slot(true);
        let grace = Duration::from_millis(40);
        let connected_at = Instant::now();
        let (mut cm, task) = cm_socket(&slot, false, grace, &barrier);
        tx.send(Data::ChatMessage {
            text: "wait for mount".into(),
        })
        .unwrap();
        assert!(matches!(cm.next().await.unwrap(), Some(Data::Login { .. })));
        assert!(
            matches!(barrier.lock().unwrap().current_state(Instant::now()),
            CmUiBoot::AwaitingPid(deadline) if deadline == connected_at + Duration::from_secs(2))
        );
        drop(spawn);
        assert!(time::timeout(grace, cm.next()).await.is_err());
        let pid_at = Instant::now();
        barrier.lock().unwrap().on_cm_pid(42, pid_at, grace);
        assert!(time::timeout(grace / 2, cm.next()).await.is_err());
        let event = time::timeout(grace, cm.next()).await.unwrap().unwrap();
        assert!(matches!(event, Some(Data::ChatMessage { text }) if text == "wait for mount"));
        assert!(Instant::now() >= pid_at + grace);
        tx.send(Data::Close).unwrap();
        task.await.unwrap().unwrap();

        let failed = Mutex::default();
        let first = ColdSpawnGuard::new(&failed);
        let second = ColdSpawnGuard::new(&failed);
        drop(first);
        assert!(matches!(
            failed.lock().unwrap().current_state(Instant::now()),
            CmUiBoot::Spawning
        ));
        drop(second);
        assert!(matches!(
            failed.lock().unwrap().current_state(Instant::now()),
            CmUiBoot::Ready
        ));
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn failed_cm_launch_restores_login_and_chat_for_an_immediate_warm_retry() {
        let (slot, tx, _rx) = cm_slot(true);
        let barrier = Arc::default();
        tx.send(Data::ChatMessage {
            text: "first".into(),
        })
        .unwrap();
        let failed = Err(hbb_common::anyhow::anyhow!("CM not listening"));
        let grace = Duration::from_millis(20);
        let params = StartCmIpcPara::take(&slot).unwrap();
        assert!(
            start_ipc::<tokio::io::DuplexStream>(params, failed, grace, &barrier)
                .await
                .is_err()
        );
        tx.send(Data::VoiceCallIncoming).unwrap();
        let now = Instant::now();
        let (mut cm, task) = cm_socket(&slot, false, grace, &barrier);
        assert!(matches!(
            cm.next().await.unwrap(),
            Some(Data::Login {
                authorized: true,
                ..
            })
        ));
        assert!(
            matches!(cm.next().await.unwrap(), Some(Data::ChatMessage { text }) if text == "first")
        );
        assert!(matches!(
            cm.next().await.unwrap(),
            Some(Data::VoiceCallIncoming)
        ));
        assert_eq!(Instant::now(), now);
        tx.send(Data::Close).unwrap();
        assert!(matches!(cm.next().await.unwrap(), Some(Data::Close)));
        task.await.unwrap().unwrap();
        assert!(StartCmIpcPara::take(&slot).is_none());
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn cm_retry_replaces_failed_approval_login_with_authorized_login() {
        let (slot, tx, _rx) = cm_slot(false);
        let barrier = Arc::default();
        let grace = Duration::from_millis(20);
        let params = StartCmIpcPara::take(&slot).unwrap();
        let failed = Err(hbb_common::anyhow::anyhow!("CM not listening"));
        assert!(
            start_ipc::<tokio::io::DuplexStream>(params, failed, grace, &barrier)
                .await
                .is_err()
        );

        slot.lock().unwrap().queue_login(&tx, cm_login(true));
        tx.send(Data::ChatMessage {
            text: "after approval".into(),
        })
        .unwrap();
        let (mut cm, task) = cm_socket(&slot, false, grace, &barrier);
        assert!(matches!(
            cm.next().await.unwrap(),
            Some(Data::Login {
                authorized: true,
                ..
            })
        ));
        assert!(
            matches!(cm.next().await.unwrap(), Some(Data::ChatMessage { text }) if text == "after approval")
        );
        tx.send(Data::Close).unwrap();
        task.await.unwrap().unwrap();
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn early_cm_eof_retries_unsent_chat_in_fifo_order() {
        let grace = Duration::from_millis(20);
        for after_login in [false, true] {
            let (slot, tx, _rx) = cm_slot(true);
            let barrier = Arc::default();
            tx.send(Data::ChatMessage {
                text: "first".into(),
            })
            .unwrap();
            let (mut cm, task) = cm_socket(&slot, true, grace, &barrier);
            if after_login {
                // Non-UI traffic passes the buffered first chat, proving the worker took it.
                tx.send(Data::ClickTime(42)).unwrap();
                assert!(matches!(cm.next().await.unwrap(), Some(Data::Login { .. })));
                assert!(matches!(
                    cm.next().await.unwrap(),
                    Some(Data::ClickTime(42))
                ));
            }
            drop(cm);
            assert!(task.await.unwrap().is_err());

            tx.send(Data::ChatMessage {
                text: "second".into(),
            })
            .unwrap();
            let (mut cm, task) = cm_socket(&slot, false, grace, &barrier);
            assert!(matches!(
                cm.next().await.unwrap(),
                Some(Data::Login {
                    authorized: true,
                    ..
                })
            ));
            cm.send(&Data::CmPid(0)).await.unwrap();
            for expected in ["first", "second"] {
                assert!(
                    matches!(cm.next().await.unwrap(), Some(Data::ChatMessage { text }) if text == expected)
                );
            }
            cm.send(&Data::Disconnected).await.unwrap();
            task.await.unwrap().unwrap();
            assert!(StartCmIpcPara::take(&slot).is_none());
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn cold_cm_pumps_ipc_and_releases_chat_and_voice_in_order_after_mount() {
        let (slot, tx, mut rx) = cm_slot(true);
        let grace = Duration::from_millis(20);
        let (mut cm, task) = cm_socket(&slot, true, grace, &Arc::default());
        tx.send(Data::ChatMessage {
            text: "first".into(),
        })
        .unwrap();
        tx.send(Data::VoiceCallIncoming).unwrap();
        tx.send(Data::ChatMessage {
            text: "second".into(),
        })
        .unwrap();
        assert!(matches!(cm.next().await.unwrap(), Some(Data::Login { .. })));
        assert!(time::timeout(grace * 2, cm.next()).await.is_err());
        cm.send(&Data::ClickTime(0)).await.unwrap();
        assert!(matches!(cm.next().await.unwrap(), Some(Data::ClickTime(_))));
        cm.send(&Data::CmPid(0)).await.unwrap();
        assert!(time::timeout(grace / 2, cm.next()).await.is_err());
        let first = time::timeout(grace, cm.next()).await.unwrap().unwrap();
        assert!(matches!(first, Some(Data::ChatMessage { text }) if text == "first"));
        assert!(matches!(
            cm.next().await.unwrap(),
            Some(Data::VoiceCallIncoming)
        ));
        assert!(
            matches!(cm.next().await.unwrap(), Some(Data::ChatMessage { text }) if text == "second")
        );
        cm.send(&Data::Close).await.unwrap();
        assert!(matches!(rx.recv().await, Some(Data::Close)));
        task.await.unwrap().unwrap();
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn concurrent_cm_connections_share_pid_and_mount_grace() {
        let grace = Duration::from_millis(40);
        let barrier = Arc::default();
        let (first, tx1, _rx1) = cm_slot(false);
        let (mut cm1, task1) = cm_socket(&first, true, grace, &barrier);
        assert!(matches!(
            cm1.next().await.unwrap(),
            Some(Data::Login {
                authorized: false,
                ..
            })
        ));
        first.lock().unwrap().queue_login(&tx1, cm_login(true));
        assert!(matches!(
            cm1.next().await.unwrap(),
            Some(Data::Login {
                authorized: true,
                ..
            })
        ));

        let (second, tx2, _rx2) = cm_slot(true);
        let (mut cm2, task2) = cm_socket(&second, false, grace, &barrier);
        tx2.send(Data::ChatMessage {
            text: "during boot".into(),
        })
        .unwrap();
        assert!(matches!(
            cm2.next().await.unwrap(),
            Some(Data::Login { .. })
        ));
        assert!(time::timeout(grace, cm2.next()).await.is_err());
        cm1.send(&Data::CmPid(0)).await.unwrap();
        cm1.send(&Data::ClickTime(0)).await.unwrap();
        assert!(matches!(
            cm1.next().await.unwrap(),
            Some(Data::ClickTime(_))
        ));
        assert!(time::timeout(grace / 2, cm2.next()).await.is_err());
        // A duplicate PID from a second connection must not extend the shared deadline.
        cm2.send(&Data::CmPid(0)).await.unwrap();
        let event = time::timeout(Duration::from_millis(30), cm2.next())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(event, Some(Data::ChatMessage { text }) if text == "during boot"));

        let (third, tx3, _rx3) = cm_slot(true);
        let now = Instant::now();
        let (mut cm3, task3) = cm_socket(&third, false, grace, &barrier);
        tx3.send(Data::VoiceCallIncoming).unwrap();
        assert!(matches!(
            cm3.next().await.unwrap(),
            Some(Data::Login { .. })
        ));
        assert!(matches!(
            cm3.next().await.unwrap(),
            Some(Data::VoiceCallIncoming)
        ));
        assert_eq!(Instant::now(), now);
        for (tx, task) in [(tx1, task1), (tx2, task2), (tx3, task3)] {
            tx.send(Data::Close).unwrap();
            task.await.unwrap().unwrap();
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test(start_paused = true)]
    async fn cold_cm_has_a_pid_timeout_and_discards_buffered_ui_on_disconnect() {
        for cancel in [true, false] {
            let (slot, tx, _rx) = cm_slot(true);
            let (mut cm, task) = cm_socket(&slot, true, Duration::from_millis(20), &Arc::default());
            tx.send(Data::ChatMessage {
                text: "first".into(),
            })
            .unwrap();
            assert!(matches!(cm.next().await.unwrap(), Some(Data::Login { .. })));
            if !cancel {
                assert!(time::timeout(Duration::from_millis(1900), cm.next())
                    .await
                    .is_err());
                let fallback = time::timeout(Duration::from_millis(150), cm.next())
                    .await
                    .unwrap()
                    .unwrap();
                assert!(matches!(fallback, Some(Data::ChatMessage { .. })));
            }
            tx.send(Data::Disconnected).unwrap();
            assert!(matches!(cm.next().await.unwrap(), Some(Data::Disconnected)));
            task.await.unwrap().unwrap();
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn desktop_access_presets_override_individual_permissions() {
        assert_eq!(desktop_access_preset("full"), Some(true));
        assert_eq!(desktop_access_preset("view"), Some(false));
        assert_eq!(desktop_access_preset("custom"), None);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[tokio::test]
    async fn desktop_cm_switch_back_reaches_the_peer() {
        let (host, cm) = tokio::io::duplex(256);
        let mut stream = ipc::ConnectionTmpl::new(host);
        let mut cm = ipc::ConnectionTmpl::new(cm);
        cm.send_raw(Bytes::from_static(br#"{"t":"SwitchSidesBack"}"#))
            .await
            .unwrap();
        let Some(ipc::Data::RawMessage(bytes)) = next_cm_message(&mut stream).await.unwrap() else {
            panic!("missing switch-back message");
        };
        let msg = Message::parse_from_bytes(&bytes).unwrap();
        assert!(matches!(msg.misc().union, Some(misc::Union::SwitchBack(_))));
        cm.send(&ipc::Data::Close).await.unwrap();
        assert!(matches!(
            next_cm_message(&mut stream).await.unwrap(),
            Some(ipc::Data::Close)
        ));
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn test_pending_switch_sides_uuid_is_claimed_once() {
        let id = uuid::Uuid::new_v4().to_string();
        let uuid = uuid::Uuid::new_v4();
        let other_uuid = uuid::Uuid::new_v4();
        assert!(insert_pending_switch_sides_uuid(id.clone(), uuid.clone()));

        assert!(!insert_pending_switch_sides_uuid(id.clone(), uuid.clone()));
        assert!(has_pending_switch_sides_uuid(&id, &uuid));
        assert!(!has_pending_switch_sides_uuid(&id, &other_uuid));
        assert!(!claim_pending_switch_sides_uuid("other-peer", &uuid));
        assert!(!claim_pending_switch_sides_uuid(&id, &other_uuid));
        assert!(claim_pending_switch_sides_uuid(&id, &uuid));
        assert!(!has_pending_switch_sides_uuid(&id, &uuid));
        assert!(!claim_pending_switch_sides_uuid(&id, &uuid));
        assert!(!insert_pending_switch_sides_uuid(id, uuid));
    }

    #[test]
    fn login_scope_latches_session_scope_across_login_retries() {
        let port_forward = |host: &str| {
            let mut lr = LoginRequest::new();
            lr.my_id = "peer".to_owned();
            lr.set_port_forward(PortForward {
                host: host.to_owned(),
                port: 3389,
                ..Default::default()
            });
            lr
        };
        let first = port_forward("localhost");
        let scope = |lr: &LoginRequest| Connection::login_scope_digest(lr);

        // A retry may carry new credentials, profile data, options, and unknown fields.
        let mut retry = port_forward("localhost");
        retry.password = "secret".into();
        retry.hwid = "hwid".into();
        retry.os_login = Some(OSLogin {
            username: "admin".to_owned(),
            ..Default::default()
        })
        .into();
        retry.my_name = "New Display Name".to_owned();
        retry.avatar = "data:image/png;base64,AAAA".to_owned();
        retry
            .special_fields
            .mut_unknown_fields()
            .add_varint(9999, 1);
        assert_eq!(scope(&first), scope(&retry));

        // It may not change the controller identity, move the target, or switch type.
        let mut rotated_id = first.clone();
        rotated_id.my_id = "rotated-id".to_owned();
        assert_ne!(scope(&first), scope(&rotated_id));
        assert_ne!(scope(&first), scope(&port_forward("10.0.0.5")));
        let mut moved_port = port_forward("localhost");
        moved_port.mut_port_forward().port = 22;
        assert_ne!(scope(&first), scope(&moved_port));
        let terminal = |service_id: &str| {
            let mut lr = LoginRequest::new();
            lr.my_id = "peer".to_owned();
            lr.set_terminal(Terminal {
                service_id: service_id.to_owned(),
                ..Default::default()
            });
            lr
        };
        assert_ne!(scope(&first), scope(&terminal("")));
        assert_ne!(scope(&terminal("a")), scope(&terminal("b")));
    }

    #[test]
    fn test_wildcard_match() {
        // Exact match.
        assert!(wildcard_match("123456789", "123456789"));
        assert!(!wildcard_match("123456789", "123456780"));
        assert!(!wildcard_match("12345678", "123456789"));
        assert!(!wildcard_match("123456789", "12345678"));
        // Case-insensitive.
        assert!(wildcard_match("MyCustomId", "mycustomid"));
        // '*' matches any sequence.
        assert!(wildcard_match("*", "123456789"));
        assert!(wildcard_match("*", ""));
        assert!(wildcard_match("*", "*abc"));
        assert!(wildcard_match("123*", "123456789"));
        assert!(wildcard_match("123*", "123"));
        assert!(wildcard_match("12*", "12*9"));
        assert!(!wildcard_match("123*", "124456789"));
        assert!(wildcard_match("*789", "123456789"));
        assert!(wildcard_match("1*9", "123456789"));
        assert!(wildcard_match("1*4*9", "123456789"));
        assert!(!wildcard_match("1*4*9", "123456780"));
        assert!(wildcard_match("*456*", "123456789"));
        // '?' matches exactly one character.
        assert!(wildcard_match("12345678?", "123456789"));
        assert!(!wildcard_match("123456789?", "123456789"));
        assert!(wildcard_match("???456???", "123456789"));
        assert!(wildcard_match("1?3*7?9", "123456789"));
        // Whitespace around entries is ignored.
        assert!(wildcard_match(" 123456789 ", "123456789"));
    }

    #[test]
    fn test_id_whitelist_allows() {
        let list = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();

        // An empty whitelist allows everyone.
        assert!(id_whitelist_allows(&[], "123456789"));

        // Same server: the peer reports a bare id.
        assert!(id_whitelist_allows(&list(&["123456789"]), "123456789"));
        assert!(!id_whitelist_allows(&list(&["123456789"]), "987654321"));

        // Cross server: the peer appends its own server, which must not reject it.
        assert!(id_whitelist_allows(
            &list(&["123456789"]),
            "123456789@example.com:21116"
        ));
        // Cross server from web, whose server is a WebSocket URI.
        assert!(id_whitelist_allows(
            &list(&["123456789"]),
            "123456789@wss://example.com:21118/ws/id"
        ));
        // A different id is still rejected, suffix or not.
        assert!(!id_whitelist_allows(
            &list(&["123456789"]),
            "987654321@example.com:21116"
        ));

        // An entry pinned to one server keeps matching that exact form.
        assert!(id_whitelist_allows(
            &list(&["123456789@example.com:21116"]),
            "123456789@example.com:21116"
        ));
        assert!(!id_whitelist_allows(
            &list(&["123456789@example.com:21116"]),
            "123456789@other.com:21116"
        ));
        // ... and no longer matches the bare id, which is the point of pinning.
        assert!(!id_whitelist_allows(
            &list(&["123456789@example.com:21116"]),
            "123456789"
        ));

        // Wildcards keep working on both forms.
        assert!(id_whitelist_allows(&list(&["abc*"]), "abcdef"));
        assert!(id_whitelist_allows(
            &list(&["abc*"]),
            "abcdef@example.com:21116"
        ));
        assert!(id_whitelist_allows(
            &list(&["*"]),
            "123456789@example.com:21116"
        ));

        // Any entry of the list is enough.
        assert!(id_whitelist_allows(
            &list(&["111111111", "123456789", "222222222"]),
            "123456789@example.com:21116"
        ));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn retina() {
        let mut retina = Retina {
            displays: vec![DisplayInfo {
                x: 10,
                y: 10,
                width: 1000,
                height: 1000,
                scale: 2.0,
                ..Default::default()
            }],
            ..Default::default()
        };
        let mut mouse: MouseEvent = MouseEvent {
            x: 510,
            y: 510,
            ..Default::default()
        };
        retina.on_mouse_event(&mut mouse, 0);
        assert_eq!(mouse.x, 260);
        assert_eq!(mouse.y, 260);
        let pos = CursorPosition {
            x: 260,
            y: 260,
            ..Default::default()
        };
        let msg = retina.on_cursor_pos(&pos, 0).unwrap();
        let pos = msg.cursor_position();
        assert_eq!(pos.x, 510);
        assert_eq!(pos.y, 510);
    }

    fn msg(set: impl FnOnce(&mut Message)) -> Message {
        let mut msg = Message::new();
        set(&mut msg);
        msg
    }

    fn misc_msg(set: impl FnOnce(&mut Misc)) -> Message {
        msg(|msg| {
            let mut misc = Misc::new();
            set(&mut misc);
            msg.set_misc(misc);
        })
    }

    fn option_msg(set: impl FnOnce(&mut OptionMessage)) -> Message {
        misc_msg(|misc| {
            let mut option = OptionMessage::new();
            set(&mut option);
            misc.set_option(option);
        })
    }

    fn assert_scopes(
        conn_type: AuthConnType,
        cases: impl IntoIterator<Item = (Message, Option<&'static str>)>,
    ) {
        for (msg, expected) in cases {
            assert_eq!(
                Connection::authorized_message_scope_violation(conn_type, &msg),
                expected
            );
        }
    }

    #[test]
    fn session_scope_allows_only_messages_for_authenticated_session_type() {
        let cases = [
            (
                AuthConnType::FileTransfer,
                vec![
                    (msg(|m| m.set_file_action(FileAction::new())), None),
                    (msg(|m| m.set_file_response(FileResponse::new())), None),
                    (msg(|m| m.set_login_request(LoginRequest::new())), None),
                    (
                        msg(|m| m.set_screenshot_request(ScreenshotRequest::new())),
                        Some("screenshot_request"),
                    ),
                    (
                        misc_msg(|m| m.set_capture_displays(CaptureDisplays::new())),
                        Some("misc.capture_displays"),
                    ),
                    (
                        misc_msg(|m| m.set_switch_sides_request(SwitchSidesRequest::new())),
                        Some("misc.switch_sides_request"),
                    ),
                    (msg(|m| m.set_clipboard(Clipboard::new())), None),
                    (
                        msg(|m| m.set_multi_clipboards(MultiClipboards::new())),
                        None,
                    ),
                    (misc_msg(|m| m.set_refresh_video(true)), None),
                    (misc_msg(|m| m.set_refresh_video_display(0)), None),
                    (
                        option_msg(|o| {
                            o.supported_decoding =
                                hbb_common::protobuf::MessageField::some(Default::default())
                        }),
                        None,
                    ),
                    (
                        option_msg(|o| {
                            o.supported_decoding =
                                hbb_common::protobuf::MessageField::some(Default::default());
                            o.disable_audio = BoolOption::Yes.into();
                        }),
                        Some("misc.option"),
                    ),
                    (
                        msg(|m| m.set_port_forward_channel(PortForwardChannel::new())),
                        Some("port_forward_channel"),
                    ),
                ],
            ),
            (
                AuthConnType::Terminal,
                vec![
                    (msg(|m| m.set_terminal_action(TerminalAction::new())), None),
                    (
                        option_msg(|o| o.terminal_persistent = BoolOption::Yes.into()),
                        None,
                    ),
                    (
                        msg(|m| m.set_screenshot_request(ScreenshotRequest::new())),
                        Some("screenshot_request"),
                    ),
                    (
                        msg(|m| m.set_file_action(FileAction::new())),
                        Some("file_action"),
                    ),
                    (
                        misc_msg(|m| m.set_toggle_privacy_mode(TogglePrivacyMode::new())),
                        Some("misc.toggle_privacy_mode"),
                    ),
                    (
                        misc_msg(|m| m.set_switch_sides_request(SwitchSidesRequest::new())),
                        Some("misc.switch_sides_request"),
                    ),
                    (misc_msg(|m| m.set_chat_message(ChatMessage::new())), None),
                    (msg(|m| m.set_clipboard(Clipboard::new())), None),
                    (
                        msg(|m| m.set_multi_clipboards(MultiClipboards::new())),
                        None,
                    ),
                    (
                        misc_msg(|m| m.set_toggle_virtual_display(ToggleVirtualDisplay::new())),
                        Some("misc.toggle_virtual_display"),
                    ),
                    (
                        misc_msg(|m| m.set_change_resolution(Resolution::new())),
                        Some("misc.change_resolution"),
                    ),
                    (
                        misc_msg(|m| m.set_change_display_resolution(DisplayResolution::new())),
                        Some("misc.change_display_resolution"),
                    ),
                    (misc_msg(|m| m.set_refresh_video(true)), None),
                    (misc_msg(|m| m.set_refresh_video_display(0)), None),
                    (
                        option_msg(|o| {
                            o.supported_decoding =
                                hbb_common::protobuf::MessageField::some(Default::default())
                        }),
                        None,
                    ),
                    (
                        option_msg(|o| {
                            o.supported_decoding =
                                hbb_common::protobuf::MessageField::some(Default::default());
                            o.disable_audio = BoolOption::Yes.into();
                        }),
                        Some("misc.option"),
                    ),
                    (
                        msg(|m| m.set_port_forward_channel(PortForwardChannel::new())),
                        Some("port_forward_channel"),
                    ),
                ],
            ),
            (
                AuthConnType::ViewCamera,
                vec![
                    (
                        misc_msg(|m| m.set_switch_display(SwitchDisplay::new())),
                        None,
                    ),
                    (misc_msg(|m| m.set_chat_message(ChatMessage::new())), None),
                    (
                        msg(|m| m.set_voice_call_request(VoiceCallRequest::new())),
                        None,
                    ),
                    (msg(|m| m.set_audio_frame(AudioFrame::new())), None),
                    (
                        option_msg(|o| o.image_quality = ImageQuality::Balanced.into()),
                        None,
                    ),
                    (
                        misc_msg(|m| m.set_toggle_privacy_mode(TogglePrivacyMode::new())),
                        None,
                    ),
                    (
                        misc_msg(|m| m.set_toggle_virtual_display(ToggleVirtualDisplay::new())),
                        None,
                    ),
                    (
                        misc_msg(|m| m.set_change_resolution(Resolution::new())),
                        None,
                    ),
                    (
                        misc_msg(|m| m.set_change_display_resolution(DisplayResolution::new())),
                        None,
                    ),
                    (msg(|m| m.set_mouse_event(MouseEvent::new())), None),
                    (
                        msg(|m| m.set_pointer_device_event(PointerDeviceEvent::new())),
                        None,
                    ),
                    (msg(|m| m.set_key_event(KeyEvent::new())), None),
                    (misc_msg(|m| m.set_client_record_status(true)), None),
                    (
                        msg(|m| m.set_file_response(FileResponse::new())),
                        Some("file_response"),
                    ),
                    (
                        msg(|m| m.set_terminal_action(TerminalAction::new())),
                        Some("terminal_action"),
                    ),
                    (
                        misc_msg(|m| m.set_switch_sides_request(SwitchSidesRequest::new())),
                        Some("misc.switch_sides_request"),
                    ),
                ],
            ),
            (
                AuthConnType::Remote,
                vec![
                    (
                        msg(|m| m.set_screenshot_request(ScreenshotRequest::new())),
                        None,
                    ),
                    (msg(|m| m.set_terminal_action(TerminalAction::new())), None),
                    (
                        misc_msg(|m| m.set_switch_sides_request(SwitchSidesRequest::new())),
                        None,
                    ),
                ],
            ),
            (
                AuthConnType::PortForward,
                vec![
                    (msg(|m| m.set_test_delay(TestDelay::new())), None),
                    (misc_msg(|m| m.set_close_reason("closed".to_owned())), None),
                    (
                        msg(|m| m.set_file_action(FileAction::new())),
                        Some("file_action"),
                    ),
                    (
                        msg(|m| m.set_terminal_action(TerminalAction::new())),
                        Some("terminal_action"),
                    ),
                    (
                        msg(|m| m.set_screenshot_request(ScreenshotRequest::new())),
                        Some("screenshot_request"),
                    ),
                    (
                        misc_msg(|m| m.set_switch_sides_request(SwitchSidesRequest::new())),
                        Some("misc.switch_sides_request"),
                    ),
                    (misc_msg(|m| m.set_refresh_video(true)), None),
                    (misc_msg(|m| m.set_refresh_video_display(0)), None),
                    (
                        option_msg(|o| {
                            o.supported_decoding =
                                hbb_common::protobuf::MessageField::some(Default::default())
                        }),
                        None,
                    ),
                    (
                        msg(|m| m.set_port_forward_channel(PortForwardChannel::new())),
                        None,
                    ),
                ],
            ),
        ];

        for (conn_type, messages) in cases {
            assert_scopes(conn_type, messages);
        }
    }

    #[test]
    fn session_scope_login_options_are_limited_to_authenticated_session_type() {
        let mut option = OptionMessage::new();
        option.image_quality = ImageQuality::Balanced.into();
        option.disable_audio = BoolOption::Yes.into();
        option.block_input = BoolOption::Yes.into();
        option.privacy_mode = BoolOption::Yes.into();

        let (scoped, violation) =
            Connection::scoped_login_option(AuthConnType::ViewCamera, &option);
        let scoped = scoped.unwrap();
        assert_eq!(violation, Some("login.option"));
        assert_eq!(
            scoped.image_quality.enum_value(),
            Ok(ImageQuality::Balanced)
        );
        assert_eq!(scoped.disable_audio.enum_value(), Ok(BoolOption::Yes));
        assert_eq!(scoped.block_input.enum_value(), Ok(BoolOption::NotSet));
        assert_eq!(scoped.privacy_mode.enum_value(), Ok(BoolOption::NotSet));

        let (scoped, violation) =
            Connection::scoped_login_option(AuthConnType::FileTransfer, &option);
        assert!(scoped.is_none());
        assert_eq!(violation, Some("login.option"));
    }

    #[test]
    fn only_a_newer_remote_control_of_the_same_session_keeps_the_screen_unlocked() {
        let replaced_by = super::raii::AuthedConnID::is_newer_session_remote;

        let key = |session_id, peer: &str| SessionKey {
            peer_id: peer.to_owned(),
            name: "".to_owned(),
            session_id,
        };
        let conn = |conn_id, conn_type, session_key| AuthedConn {
            conn_id,
            conn_type,
            session_key,
            sender: mpsc::unbounded_channel().0,
            disconnected: Default::default(),
            printer: false,
            kapi_actor_user_id: None,
            kapi_actor_username: String::new(),
            kapi_actor_name: String::new(),
            kapi_actor_scope: None,
            kapi_co_connect: false,
            controller_peer_id: String::new(),
            controller_name: String::new(),
            controller_platform: String::new(),
            peer_addr: "127.0.0.1:3000".into(),
            transport: "direct".into(),
            view_only: false,
            connected_at_epoch_secs: 123,
        };
        let mine = key(7, "peer");
        let remote = AuthConnType::Remote;

        assert!(replaced_by(&conn(3, remote, mine.clone()), 2, &mine));
        // An older one, and itself: of connections ending at once only the last still locks.
        assert!(!replaced_by(&conn(1, remote, mine.clone()), 2, &mine));
        assert!(!replaced_by(&conn(2, remote, mine.clone()), 2, &mine));
        // A kind that keeps no screen in use.
        assert!(!replaced_by(
            &conn(3, AuthConnType::Terminal, mine.clone()),
            2,
            &mine
        ));
        // Another session of this peer, and another peer on the same session id: `SessionKey`
        // is all three fields, and either of those is someone else's screen to lock.
        assert!(!replaced_by(&conn(3, remote, key(8, "peer")), 2, &mine));
        assert!(!replaced_by(&conn(3, remote, key(7, "other")), 2, &mine));
    }

    #[test]
    fn admit_and_commit_kapi_remote_takeover_transfers_auto_unlock_and_preserves_file_transfer() {
        let _guard = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let make_conn = |conn_id, conn_type, actor: Option<&str>, scope: Option<&str>, name: &str| {
            let (tx, rx) = mpsc::unbounded_channel();
            (
                AuthedConn {
                    conn_id,
                    conn_type,
                    session_key: SessionKey {
                        peer_id: format!("peer-{conn_id}"),
                        name: name.to_owned(),
                        session_id: conn_id as u64,
                    },
                    sender: tx,
                    disconnected: Default::default(),
                    printer: false,
                    kapi_actor_user_id: actor.map(|s| s.to_owned()),
                    kapi_actor_username: actor.unwrap_or("").to_owned(),
                    kapi_actor_name: actor.unwrap_or("").to_owned(),
                    kapi_actor_scope: scope.map(|s| s.to_owned()),
                    kapi_co_connect: false,
                    controller_peer_id: format!("peer-{conn_id}"),
                    controller_name: name.to_owned(),
                    controller_platform: "macOS".to_owned(),
                    peer_addr: "127.0.0.1:3000".into(),
                    transport: "direct".into(),
                    view_only: false,
                    connected_at_epoch_secs: 123,
                },
                rx,
            )
        };

        // Clean slate for test conn ids
        let test_ids = [91001, 91002, 91003, 91004, 91005];
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| !test_ids.contains(&c.conn_id));

        let (old_remote, mut old_rx) = make_conn(
            91001,
            AuthConnType::Remote,
            Some("u_alice"),
            Some("owner"),
            "Alice MacBook",
        );
        let (file_conn, mut file_rx) = make_conn(
            91002,
            AuthConnType::FileTransfer,
            Some("u_alice"),
            Some("owner"),
            "Alice MacBook",
        );
        {
            let mut lock = AUTHED_CONNS.lock().unwrap();
            lock.push(old_remote);
            lock.push(file_conn);
        }
        crate::kapi_privacy_guard::mark_session_auto_unlocked(91001);

        // 1a. Second device of same account without explicit choice must prompt (not steal).
        let (new_iphone_unconfirmed, _rx3a) = make_conn(
            91003,
            AuthConnType::Remote,
            Some("u_alice"),
            Some("owner"),
            "Alice iPhone",
        );
        let unconfirmed = privacy_mode::admit_and_commit_kapi_remote_takeover(
            new_iphone_unconfirmed,
            "u_alice",
            "owner",
            false,
        );
        assert!(matches!(
            unconfirmed.decision,
            crate::kapi_takeover::TakeoverDecision::RequireOwnerConfirm {
                same_account: true,
                session_count: 1,
                ..
            }
        ));
        assert!(unconfirmed.displaced_senders.is_empty());
        assert!(!AUTHED_CONNS.lock().unwrap().iter().any(|c| c.conn_id == 91003));

        // 1b. Confirmed force takeover from iPhone (91003) displaces 91001, preserves 91002
        // FileTransfer, and propagates AUTO_UNLOCKED_CONN_IDS atomically to 91003.
        let (new_iphone, _rx3) = make_conn(
            91003,
            AuthConnType::Remote,
            Some("u_alice"),
            Some("owner"),
            "Alice iPhone",
        );
        let takeover = privacy_mode::admit_and_commit_kapi_remote_takeover(
            new_iphone,
            "u_alice",
            "owner",
            true,
        );
        assert_eq!(
            takeover.decision,
            crate::kapi_takeover::TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![91001],
                by_owner: false,
            }
        );
        assert_eq!(takeover.displaced_senders.len(), 1);
        assert_eq!(takeover.displaced_senders[0].0, 91001);
        assert!(crate::kapi_privacy_guard::is_session_auto_unlocked(91003));
        assert!(file_rx.try_recv().is_err());
        let _ = old_rx.try_recv(); // channel alive until caller sends KapiTakeoverClose

        // 2. Shared colleague (u_bob, 91004) is rejected without entering AUTHED_CONNS.
        let (bob_conn, _rx4) = make_conn(
            91004,
            AuthConnType::Remote,
            Some("u_bob"),
            Some("shared"),
            "Bob PC",
        );
        let bob_admission =
            privacy_mode::admit_and_commit_kapi_remote_takeover(bob_conn, "u_bob", "shared", true);
        assert!(matches!(
            bob_admission.decision,
            crate::kapi_takeover::TakeoverDecision::RejectOccupiedByOther { .. }
        ));
        assert!(bob_admission.displaced_senders.is_empty());
        assert!(!AUTHED_CONNS.lock().unwrap().iter().any(|c| c.conn_id == 91004));

        // 3. Out-of-order owner takeover (smaller conn_id 91000 displacing colleague 91005)
        // must still be recognized as takeover successor for AUTO_UNLOCKED_CONN_IDS handoff
        // and latest-live-remote checks.
        let (colleague_conn, _rx5) = make_conn(
            91005,
            AuthConnType::Remote,
            Some("u_bob"),
            Some("shared"),
            "Bob Laptop",
        );
        {
            let mut lock = AUTHED_CONNS.lock().unwrap();
            lock.retain(|c| !test_ids.contains(&c.conn_id));
            lock.push(colleague_conn);
        }
        crate::kapi_privacy_guard::mark_session_auto_unlocked(91005);

        let (owner_smaller_id, _rx0) = make_conn(
            91000,
            AuthConnType::Remote,
            Some("u_alice"),
            Some("owner"),
            "Alice Mac",
        );
        let owner_admission = privacy_mode::admit_and_commit_kapi_remote_takeover(
            owner_smaller_id,
            "u_alice",
            "owner",
            true,
        );
        assert_eq!(
            owner_admission.decision,
            crate::kapi_takeover::TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![91005],
                by_owner: true,
            }
        );
        assert_eq!(owner_admission.displaced_senders.len(), 1);
        assert_eq!(owner_admission.displaced_senders[0].0, 91005);
        assert!(crate::kapi_privacy_guard::is_session_auto_unlocked(91000));
        assert!(super::raii::AuthedConnID::has_kapi_takeover_successor(
            91005,
            Some("u_bob"),
            Some("shared"),
        ));
        assert_eq!(
            super::raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                91005,
                Some("u_bob"),
                Some("shared"),
                None,
                true,
            ),
            Some(91000)
        );
        assert!(!super::raii::AuthedConnID::is_conn_latest_live_remote(91005));

        // Cleanup
        let all_cleanup_ids = [91000, 91001, 91002, 91003, 91004, 91005];
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| !all_cleanup_ids.contains(&c.conn_id));
        for id in all_cleanup_ids {
            crate::kapi_privacy_guard::clear_session_auto_unlocked(id);
        }
    }

    #[test]
    fn kapi_remote_auto_unlock_messages_are_restricted_to_remote_session_scope() {
        let mut enroll_misc = Misc::new();
        enroll_misc.set_kapi_auto_unlock_enroll_request(KapiRemoteAutoUnlockEnrollRequest::new());
        let mut enroll_msg = Message::new();
        enroll_msg.set_misc(enroll_misc);

        let mut query_misc = Misc::new();
        query_misc.set_kapi_auto_unlock_state_query(true);
        let mut query_msg = Message::new();
        query_msg.set_misc(query_misc);

        assert_eq!(
            Connection::authorized_message_scope_violation(AuthConnType::Remote, &enroll_msg),
            None
        );
        assert_eq!(
            Connection::authorized_message_scope_violation(AuthConnType::Remote, &query_msg),
            None
        );
        for restricted in [
            AuthConnType::FileTransfer,
            AuthConnType::PortForward,
            AuthConnType::ViewCamera,
            AuthConnType::Terminal,
        ] {
            assert_eq!(
                Connection::authorized_message_scope_violation(restricted, &enroll_msg),
                Some("misc.kapi_auto_unlock_enroll_request")
            );
            assert_eq!(
                Connection::authorized_message_scope_violation(restricted, &query_msg),
                Some("misc.kapi_auto_unlock_state_query")
            );
        }
    }

    static TEST_TAKEOVER_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn transport_prefers_negotiated_protocol_over_tcp_address_hints() {
        let remote = "203.0.113.9".parse().unwrap();
        let local = "192.168.1.3".parse().unwrap();
        let relay = SocketAddr::new(remote, config::RELAY_PORT as u16);
        assert!(matches_configured_relay(relay, "203.0.113.9"));
        assert!(matches_configured_relay(relay, &relay.to_string()));
        assert!(!matches_configured_relay(relay, "203.0.113.9:3000"));
        assert!(!matches_configured_relay(relay, "203.0.113.10"));
        assert!(!matches_configured_relay(relay, ""));
        assert_eq!(
            infer_transport(true, false, true, true, false, remote),
            "webrtc"
        );
        assert_eq!(
            infer_transport(false, true, false, false, false, local),
            "wss_relay"
        );
        assert_eq!(
            infer_transport(false, false, true, false, false, remote),
            "direct"
        );
        assert_eq!(
            infer_transport(false, false, true, true, false, remote),
            "udp_relay"
        );
        assert_eq!(
            infer_transport(false, false, false, true, false, remote),
            "tcp_relay"
        );
        assert_eq!(
            infer_transport(false, false, false, false, true, remote),
            "direct"
        );
        assert_eq!(
            infer_transport(false, false, false, false, false, local),
            "direct"
        );
    }

    fn register_test_controller(
        id: i32,
        mode: crate::kapi_takeover::JoinMode,
    ) -> mpsc::UnboundedReceiver<ipc::Data> {
        let (tx, rx) = mpsc::unbounded_channel();
        let key = SessionKey {
            peer_id: id.to_string(),
            name: format!("device-{id}"),
            session_id: id as u64,
        };
        let login = LoginRequest {
            my_id: key.peer_id.clone(),
            my_name: key.name.clone(),
            my_platform: "iOS".into(),
            ..Default::default()
        };
        let conn = raii::AuthedConnID::build_conn(
            id,
            AuthConnType::Remote,
            key,
            tx,
            Default::default(),
            login,
            mode,
            None,
            "username".into(),
            if mode.is_view_only() {
                String::new()
            } else {
                "Alice".into()
            },
            None,
        );
        AUTHED_CONNS.lock().unwrap().push(conn);
        rx
    }

    #[test]
    fn connecting_viewer_shows_verified_actor_and_join_mode_before_approval() {
        use crate::kapi_takeover::JoinMode;
        let _serial = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let id = 93008;
        let addr: SocketAddr = "192.168.1.2:3456".parse().unwrap();
        let pending = admit_unauthorized(id, addr.ip()).unwrap();
        let _lifetime = raii::ConnectionID::new(id);
        let (tx, _rx) = mpsc::unbounded_channel();
        ConnectingConn::register(id, addr, "direct", tx, &pending);
        let login = LoginRequest {
            my_id: "peer".into(),
            my_name: "Phone".into(),
            my_platform: "iOS".into(),
            ..Default::default()
        };
        let update = |name| {
            CONNECTING_CONNS
                .lock()
                .unwrap()
                .get_mut(&id)
                .unwrap()
                .update_metadata(&login, JoinMode::ViewOnly, name, "alice");
        };
        let row = || {
            list_active_session_infos()
                .into_iter()
                .find(|s| s.conn_id == id)
                .unwrap()
        };
        update("");
        assert_eq!(row().actor_name, "alice");
        update("Alice");
        let info = row();
        assert_eq!(info.state, "connecting");
        assert!(info.view_only && info.co_connect);
        assert_eq!(info.actor_name, "Alice");
        assert_eq!(info.controller_peer_id, "peer");
        assert_eq!(info.controller_name, "Phone");
        assert_eq!(info.controller_platform, "iOS");
    }

    #[test]
    fn active_sessions_deduplicate_admission_and_disconnect_each_target_once() {
        use crate::kapi_takeover::JoinMode;
        let _takeover = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let _pending = UNAUTHORIZED_TESTS.lock().unwrap_or_else(|e| e.into_inner());
        let addr: SocketAddr = "192.168.1.2:3456".parse().unwrap();
        let pending = admit_unauthorized(93001, addr.ip()).unwrap();
        let overlap = admit_unauthorized(93002, addr.ip()).unwrap();
        let _pending_id = raii::ConnectionID::new(93001);
        let _admitting_id = raii::ConnectionID::new(93002);
        let (tx, mut pending_rx) = mpsc::unbounded_channel();
        let (dup_tx, mut duplicate_rx) = mpsc::unbounded_channel();
        ConnectingConn::register(93001, addr, "direct", tx, &pending);
        ConnectingConn::register(93002, addr, "direct", dup_tx, &overlap);
        let mut controller = register_test_controller(93002, JoinMode::CoConnect);
        let mut viewer = register_test_controller(93003, JoinMode::ViewOnly);
        let rows = list_active_session_infos();
        assert_eq!(
            rows.iter().map(|c| c.state.as_str()).collect::<Vec<_>>(),
            ["connecting", "controlling", "view_only"]
        );
        assert_eq!(rows[1].actor_name, "Alice");
        assert_eq!(rows[1].peer_addr, addr.to_string());
        assert_eq!(rows[1].transport, "direct");
        assert_eq!(rows[2].actor_name, "username");
        assert!(rows[2].view_only && rows[2].co_connect);
        assert!(!disconnect_remote_connection(93999));
        assert!(disconnect_remote_connection(93002));
        assert!(matches!(
            controller.try_recv(),
            Ok(ipc::Data::KapiRemoteDisconnect)
        ));
        assert!(pending_rx.try_recv().is_err() && viewer.try_recv().is_err());
        assert_eq!(disconnect_all_remote_connections(), 3);
        for rx in [&mut pending_rx, &mut controller, &mut viewer] {
            assert!(matches!(rx.try_recv(), Ok(ipc::Data::KapiRemoteDisconnect)));
            assert!(rx.try_recv().is_err());
        }
        assert!(pending.is_evicted() && !overlap.is_evicted() && duplicate_rx.try_recv().is_err());
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| ![93002, 93003].contains(&c.conn_id));
        drop(_admitting_id);
        assert!(disconnect_remote_connection(93001));
        drop(_pending_id);
        assert!(list_active_session_infos().is_empty());
    }

    #[test]
    fn submitted_unlock_relocks_after_disconnect_even_with_lock_on_exit_disabled() {
        use crate::kapi_privacy_guard as guard;
        let _takeover = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let id = 93009;
        let _remote = register_test_controller(id, crate::kapi_takeover::JoinMode::Takeover);
        guard::mark_session_auto_unlocked(id);
        let disconnected = AtomicBool::new(false);
        assert!(!submitted_unlock_requires_relock(id, false, &disconnected));
        assert!(!guard::should_lock_on_close(
            true, false, false, false, true, true, true, false
        ));
        use hbb_common::{futures::FutureExt, tokio::io::AsyncWriteExt};
        let (mut socket, _stalled_peer) = tokio::io::duplex(1);
        let mut close = std::pin::pin!(async {
            mark_disconnected(&disconnected);
            socket.write_all(b"close reason").await
        });
        assert!(close.as_mut().now_or_never().is_none());
        assert!(raii::AuthedConnID::is_conn_live_remote(id));
        assert!(submitted_unlock_requires_relock(id, false, &disconnected));
        assert!(!submitted_unlock_requires_relock(id, true, &disconnected));
        AUTHED_CONNS.lock().unwrap().retain(|c| c.conn_id != id);
        guard::clear_session_auto_unlocked(id);
        assert!(submitted_unlock_requires_relock(
            id,
            false,
            &AtomicBool::new(false)
        ));
    }

    #[test]
    fn disconnect_cannot_lift_shield_between_unlock_and_mandatory_relock() {
        let _takeover = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let id = 93010;
        let _remote = register_test_controller(id, crate::kapi_takeover::JoinMode::Takeover);
        let disconnected = AtomicBool::new(false);
        let lifecycle = Mutex::new(());
        let tasks = tokio::sync::Semaphore::new(1);
        let (tx, _rx) = mpsc::unbounded_channel();
        let live = || auto_unlock_connection_live(id, &tx, &tasks, &disconnected);
        let relocked = AtomicBool::new(false);
        let (started, closing) = std_mpsc::channel();
        std::thread::scope(|scope| {
            let worker_guard = lock_auto_unlock_lifecycle(&lifecycle);
            assert!(live());
            scope.spawn(|| {
                mark_disconnected(&disconnected);
                started.send(lifecycle.try_lock().is_err()).unwrap();
                let _cleanup_guard = lock_auto_unlock_lifecycle(&lifecycle);
                assert!(
                    relocked.load(Ordering::Acquire),
                    "shield lifted before relock"
                );
            });
            assert!(closing.recv().unwrap());
            assert!(submitted_unlock_requires_relock(id, false, &disconnected));
            relocked.store(true, Ordering::Release);
            drop(worker_guard);
        });
        // A worker scheduled only after close must abort even if the registry still lists us.
        let _late_worker = lock_auto_unlock_lifecycle(&lifecycle);
        assert!(raii::AuthedConnID::is_conn_live_remote(id));
        assert!(!live());
        AUTHED_CONNS.lock().unwrap().retain(|c| c.conn_id != id);
    }

    #[test]
    fn disconnecting_successor_cannot_inherit_a_pending_relock() {
        use crate::kapi_privacy_guard as guard;
        let _takeover = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let (a, b) = (93011, 93012);
        let lifecycle = Mutex::new(());
        let key = SessionKey {
            peer_id: "peer".into(),
            name: "controller".into(),
            session_id: 11,
        };
        let register = |id| {
            let (tx, rx) = mpsc::unbounded_channel();
            let disconnected = Arc::new(AtomicBool::new(false));
            let conn = raii::AuthedConnID::build_conn(
                id,
                AuthConnType::Remote,
                key.clone(),
                tx,
                disconnected.clone(),
                LoginRequest::new(),
                crate::kapi_takeover::JoinMode::Takeover,
                Some("actor".into()),
                String::new(),
                String::new(),
                Some("owner".into()),
            );
            AUTHED_CONNS.lock().unwrap().push(conn);
            (disconnected, rx)
        };
        let (closing_a, _a_rx) = register(a);
        let (closing_b, _b_rx) = register(b);
        let (started, closing) = std_mpsc::channel();
        let relocked = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let worker = lock_auto_unlock_lifecycle(&lifecycle);
            guard::mark_session_auto_unlocked(a);
            mark_disconnected(&closing_a);
            assert_eq!(
                raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(a, &key, true),
                Some(b)
            );
            assert!(guard::is_session_auto_unlocked(b));
            scope.spawn(|| {
                mark_disconnected(&closing_b);
                started.send(lifecycle.try_lock().is_err()).unwrap();
                let _cleanup = lock_auto_unlock_lifecycle(&lifecycle);
                assert!(
                    relocked.load(Ordering::Acquire),
                    "B lifted the shield before A relocked"
                );
            });
            assert!(closing.recv().unwrap());
            assert!(!raii::AuthedConnID::is_conn_live_remote(b));
            let transferred =
                raii::AuthedConnID::transfer_auto_unlocked_to_latest_session_remote(a, &key, true)
                    .or_else(|| {
                        raii::AuthedConnID::transfer_auto_unlocked_to_kapi_takeover_successor(
                            a,
                            Some("actor"),
                            Some("owner"),
                            Some(b),
                            true,
                        )
                    })
                    .is_some();
            assert!(!transferred);
            assert!(!privacy_mode::transfer_auto_unlocked_to_any_other_live_remote(a, true));
            assert!(submitted_unlock_requires_relock(a, transferred, &closing_a));
            relocked.store(true, Ordering::Release);
            drop(worker);
        });
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| ![a, b].contains(&c.conn_id));
        guard::clear_session_auto_unlocked(b);
    }

    #[test]
    fn unconfirmed_relock_keeps_both_auto_unlock_latch_and_privacy_shield() {
        for confirmed in [false, true] {
            let (mut latched, mut shielded) = (true, true);
            let needs_fallback = finalize_relock_shield(confirmed, || {
                latched = false;
                shielded = false;
            });
            assert_eq!(
                (latched, shielded, needs_fallback),
                (!confirmed, !confirmed, !confirmed)
            );
        }
    }

    #[test]
    fn auto_unlock_output_requires_a_live_remote_and_open_control_channel() {
        let _takeover = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let tasks = tokio::sync::Semaphore::new(1);
        let disconnected = AtomicBool::new(false);
        let (tx, rx) = mpsc::unbounded_channel();
        assert!(!auto_unlock_connection_live(
            93004,
            &tx,
            &tasks,
            &disconnected
        ));
        let _remote = register_test_controller(93004, crate::kapi_takeover::JoinMode::Takeover);
        assert!(auto_unlock_connection_live(
            93004,
            &tx,
            &tasks,
            &disconnected
        ));
        assert!(!auto_unlock_connection_live(
            93004,
            &tx,
            &tasks,
            &AtomicBool::new(true)
        ));
        drop(rx);
        assert!(!auto_unlock_connection_live(
            93004,
            &tx,
            &tasks,
            &disconnected
        ));
        let (tx, _rx) = mpsc::unbounded_channel();
        tasks.close();
        assert!(!auto_unlock_connection_live(
            93004,
            &tx,
            &tasks,
            &disconnected
        ));
        AUTHED_CONNS.lock().unwrap().retain(|c| c.conn_id != 93004);
    }

    #[test]
    fn co_connect_preserves_existing_session_and_host_disconnect_signals_targets() {
        let _guard = TEST_TAKEOVER_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        let make_conn = |conn_id, actor: Option<&str>, scope: Option<&str>, co_connect: bool| {
            let (tx, rx) = mpsc::unbounded_channel();
            (
                AuthedConn {
                    conn_id,
                    conn_type: AuthConnType::Remote,
                    session_key: SessionKey {
                        peer_id: format!("peer-{conn_id}"),
                        name: format!("dev-{conn_id}"),
                        session_id: conn_id as u64,
                    },
                    sender: tx,
                    disconnected: Default::default(),
                    printer: false,
                    kapi_actor_user_id: actor.map(|s| s.to_owned()),
                    kapi_actor_username: actor.unwrap_or("").to_owned(),
                    kapi_actor_name: actor.unwrap_or("").to_owned(),
                    kapi_actor_scope: scope.map(|s| s.to_owned()),
                    kapi_co_connect: co_connect,
                    controller_peer_id: format!("peer-{conn_id}"),
                    controller_name: format!("dev-{conn_id}"),
                    controller_platform: "macOS".to_owned(),
                    peer_addr: "127.0.0.1:3000".into(),
                    transport: "direct".into(),
                    view_only: false,
                    connected_at_epoch_secs: 123,
                },
                rx,
            )
        };

        let test_ids = [92001, 92002, 92003];
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| !test_ids.contains(&c.conn_id));

        let (c1, mut rx1) = make_conn(92001, Some("u_alice"), Some("owner"), false);
        AUTHED_CONNS.lock().unwrap().push(c1);

        // Co-connect second device of same owner must keep 92001 alive, not mark it superseded,
        // and return 92001 in co_connect_notify_senders so A gets real-time peer-joined alert.
        let (c2, mut rx2) = make_conn(92002, Some("u_alice"), Some("owner"), true);
        let co_admission = privacy_mode::admit_and_commit_kapi_remote_takeover_with_mode(
            c2,
            "u_alice",
            "owner",
            false,
            crate::kapi_takeover::JoinMode::CoConnect,
        );
        assert!(matches!(
            co_admission.decision,
            crate::kapi_takeover::TakeoverDecision::AllowCoConnect { .. }
        ));
        assert!(co_admission.displaced_senders.is_empty());
        assert_eq!(co_admission.co_connect_notify_senders.len(), 1);
        assert_eq!(co_admission.co_connect_notify_senders[0].0, 92001);
        assert_eq!(co_admission.active_remote_count, 2);
        assert!(!super::raii::AuthedConnID::has_kapi_takeover_successor(
            92001,
            Some("u_alice"),
            Some("owner"),
        ));
        assert!(rx1.try_recv().is_err());

        // Password-only peer MUST NOT displace or co-connect into a verified `owner` session.
        let (c3_pw_vs_owner, _rx3a) = make_conn(92003, None, None, false);
        let pw_vs_owner = privacy_mode::admit_and_commit_password_remote(
            c3_pw_vs_owner,
            true,
            crate::kapi_takeover::JoinMode::Takeover,
            false,
        );
        assert!(matches!(
            pw_vs_owner.decision,
            crate::kapi_takeover::TakeoverDecision::RejectOccupiedByOther { .. }
        ));
        assert!(!AUTHED_CONNS.lock().unwrap().iter().any(|c| c.conn_id == 92003));

        // Physical host click-accept joins alongside existing owner session and notifies live peers.
        let (c3_click, mut rx3) = make_conn(92003, None, None, true);
        let click_admission = privacy_mode::admit_and_commit_password_remote(
            c3_click,
            false,
            crate::kapi_takeover::JoinMode::CoConnect,
            true,
        );
        assert!(matches!(
            click_admission.decision,
            crate::kapi_takeover::TakeoverDecision::AllowCoConnect {
                notify_peers: true,
                ..
            }
        ));
        assert_eq!(click_admission.co_connect_notify_senders.len(), 2);

        // Host disconnect command targets specific conn_id with KapiRemoteDisconnect.
        let signaled = privacy_mode::close_remote_connections_by_host_command(false, &[92002]);
        assert_eq!(signaled, 1);
        assert!(matches!(
            rx2.try_recv(),
            Ok(crate::ipc::Data::KapiRemoteDisconnect)
        ));
        assert!(rx3.try_recv().is_err());

        // Disconnect all signals remaining connections.
        let signaled_all = privacy_mode::close_remote_connections_by_host_command(true, &[]);
        assert!(signaled_all >= 2);
        assert!(matches!(
            rx3.try_recv(),
            Ok(crate::ipc::Data::KapiRemoteDisconnect)
        ));

        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| !test_ids.contains(&c.conn_id));

        // Password-only host (no verified owner): second password peer prompts RequireOwnerConfirm,
        // then explicit force takeover succeeds cleanly.
        let pw_ids = [92011, 92012, 92013];
        let (p1, _prx1) = make_conn(92011, None, None, false);
        AUTHED_CONNS.lock().unwrap().push(p1);
        let (p2_prompt, _prx2a) = make_conn(92012, None, None, false);
        let pw_prompt = privacy_mode::admit_and_commit_password_remote(
            p2_prompt,
            false,
            crate::kapi_takeover::JoinMode::Takeover,
            false,
        );
        assert!(matches!(
            pw_prompt.decision,
            crate::kapi_takeover::TakeoverDecision::RequireOwnerConfirm {
                session_count: 1,
                ..
            }
        ));
        let (p3_force, _prx3) = make_conn(92013, None, None, false);
        let pw_force = privacy_mode::admit_and_commit_password_remote(
            p3_force,
            true,
            crate::kapi_takeover::JoinMode::Takeover,
            false,
        );
        assert!(matches!(
            pw_force.decision,
            crate::kapi_takeover::TakeoverDecision::AllowTakeover { .. }
        ));
        assert_eq!(pw_force.displaced_senders.len(), 1);
        assert_eq!(pw_force.displaced_senders[0].0, 92011);
        AUTHED_CONNS
            .lock()
            .unwrap()
            .retain(|c| !pw_ids.contains(&c.conn_id));
        for id in test_ids.into_iter().chain(pw_ids) {
            privacy_mode::remove_privacy_co_owner(id);
            crate::kapi_privacy_guard::clear_session_auto_unlocked(id);
        }
    }

    #[test]
    fn kapi_takeover_cm_peer_name_formats_actor_without_duplication() {
        assert_eq!(
            super::format_kapi_cm_peer_name("MacBook Pro", "alice"),
            "MacBook Pro (alice)"
        );
        assert_eq!(
            super::format_kapi_cm_peer_name("alice-mac", "alice"),
            "alice-mac"
        );
        assert_eq!(
            super::format_kapi_cm_peer_name("MacBook Pro", ""),
            "MacBook Pro"
        );
    }

    #[test]
    fn cm_pid_exclusion_registry_refcounts_and_rejects_invalid_pids() {
        let mut reg = super::CmPidExclusionRegistry::default();
        let mut s1 = None;
        let mut s2 = None;

        // Invalid PIDs (0 or > i32::MAX) are rejected without mutating state.
        assert_eq!(reg.register(&mut s1, 0), None);
        assert_eq!(reg.register(&mut s1, (i32::MAX as u32) + 1), None);
        assert_eq!(s1, None);
        assert!(reg.snapshot().is_empty());

        // First session registers CM PID 99901; re-registering same PID on the
        // same session is idempotent (refcount stays 1, still returns snapshot
        // so ScreenCaptureKit refreshes on window re-show).
        assert_eq!(reg.register(&mut s1, 99901), Some(vec![99901]));
        assert_eq!(reg.register(&mut s1, 99901), Some(vec![99901]));

        // Second concurrent session shares the same CM PID; dropping s1 keeps
        // 99901 excluded until s2 also drops.
        assert_eq!(reg.register(&mut s2, 99901), Some(vec![99901]));
        assert_eq!(reg.unregister(&mut s1), Some(vec![99901]));
        assert_eq!(s1, None);
        assert_eq!(reg.unregister(&mut s1), None);

        // Replacing s2 with a new CM PID swaps refcounts cleanly.
        assert_eq!(reg.register(&mut s2, 42000), Some(vec![42000]));
        assert_eq!(reg.unregister(&mut s2), Some(vec![]));
        assert!(reg.snapshot().is_empty());
    }
}

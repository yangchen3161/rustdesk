//! KDUR v1 carries one KCP endpoint per relay registration. Authentication and
//! encryption use the same framed stream as a punched KCP connection.
// This module is shared by the client and a separately compiled host-only crate.
#![allow(unknown_lints, unexpected_cfgs)]

use hbb_common::{
    anyhow::{anyhow, bail},
    bytes::{Bytes, BytesMut},
    config::{use_ws, Config, CONNECT_TIMEOUT, RELAY_PORT},
    futures::{stream::FuturesUnordered, StreamExt},
    log, sodiumoxide,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWriteExt},
        net::{lookup_host, UdpSocket},
        sync::{mpsc, oneshot, Notify},
        time::{self, Instant},
    },
    websocket::is_ws_endpoint,
    ResultType, Stream,
};
use kcp_sys::{
    endpoint::KcpEndpoint,
    packet_def::{KcpPacket, KcpPacketHeader},
    stream,
};
use std::{
    collections::{HashMap, HashSet},
    future::Future,
    io,
    mem::size_of,
    net::SocketAddr,
    sync::{
        atomic::{AtomicU64, Ordering},
        Mutex,
    },
    time::Duration,
};

pub type KcpStreamHandle = crate::kcp_stream::KcpStream;
pub const KDUR_TCP_STAGGER_MS: u64 = 200;
const KDUR_KEEPALIVE_INTERVAL: Duration = Duration::from_secs(10);
const KCP_TIMEOUT: Duration = Duration::from_millis(CONNECT_TIMEOUT);
const HOST_POST_SIGNAL_PAIR_GRACE: Duration = Duration::from_millis(250);
const KCP_PAIR_GRACE: Duration = Duration::from_millis(1_500);
const KCP_READY_HOST: &[u8; 4] = b"KDOK";
const KCP_COMMIT_CLIENT: &[u8; 4] = b"KDGO";
const KCP_ACK_HOST: &[u8; 4] = b"KDAC";
const DNS_TIMEOUT: Duration = Duration::from_secs(3);
const PROBE_TIMEOUT: Duration = Duration::from_millis(250);
const PROBE_TTL: Duration = Duration::from_secs(300);
const MAX_PROBES: usize = 64;

const MAGIC: &[u8; 4] = b"KDUR";
const PING: u8 = 0x10;
const PONG: u8 = 0x11;
const REGISTER: u8 = 0x12;
const REGISTERED: u8 = 0x13;
const DATA: u8 = 0x14;
const REJECT: u8 = 0x15;
const CLOSE: u8 = 0x16;
const IN_HEADER: usize = 13;
const OUT_HEADER: usize = 21;

fn random_bytes<const N: usize>() -> ResultType<[u8; N]> {
    sodiumoxide::init().map_err(|_| anyhow!("KDUR random source unavailable"))?;
    let mut bytes = [0; N];
    sodiumoxide::randombytes::randombytes_into(&mut bytes);
    Ok(bytes)
}

fn register_packet(token: &[u8; 16], uuid: &str, key: &str) -> ResultType<Vec<u8>> {
    if !(1..=128).contains(&uuid.len()) || key.len() > 256 {
        bail!("Invalid KDUR uuid or licence key length");
    }
    let mut packet = Vec::with_capacity(25 + uuid.len() + key.len());
    packet.extend_from_slice(MAGIC);
    packet.push(REGISTER);
    packet.extend_from_slice(token);
    for field in [uuid, key] {
        packet.extend_from_slice(&(field.len() as u16).to_be_bytes());
        packet.extend_from_slice(field.as_bytes());
    }
    Ok(packet)
}

fn header(kind: u8, id: u64) -> [u8; IN_HEADER] {
    let mut buf = [0; IN_HEADER];
    buf[..4].copy_from_slice(MAGIC);
    buf[4] = kind;
    buf[5..].copy_from_slice(&id.to_be_bytes());
    buf
}

fn outbound(kind: u8, session_id: u64, tag: &[u8; 8]) -> [u8; OUT_HEADER] {
    let mut packet = [0; OUT_HEADER];
    packet[..IN_HEADER].copy_from_slice(&header(kind, session_id));
    packet[IN_HEADER..].copy_from_slice(tag);
    packet
}

enum Incoming<'a> {
    Registered(u64, bool),
    Data(&'a [u8]),
    Reject(u8),
    Close,
}

fn parse(packet: &[u8], session_id: u64) -> Option<Incoming<'_>> {
    if !packet.starts_with(MAGIC) {
        return None;
    }
    let kind = *packet.get(4)?;
    if kind == REJECT && packet.len() == 6 {
        return Some(Incoming::Reject(packet[5]));
    }
    let id = u64::from_be_bytes(packet.get(5..IN_HEADER)?.try_into().ok()?);
    if id == 0 || (session_id != 0 && id != session_id) {
        return None;
    }
    match kind {
        REGISTERED if packet.len() == 14 => Some(Incoming::Registered(id, packet[13] & 1 != 0)),
        DATA if id == session_id && packet.len() >= IN_HEADER + size_of::<KcpPacketHeader>() => {
            Some(Incoming::Data(&packet[IN_HEADER..]))
        }
        CLOSE if id == session_id && packet.len() == IN_HEADER => Some(Incoming::Close),
        _ => None,
    }
}

type ProbeKey = (String, String);
type ProbeEntry = (Instant, Option<SocketAddr>);

lazy_static::lazy_static! {
    static ref PROBES: Mutex<HashMap<ProbeKey, ProbeEntry>> = Mutex::new(HashMap::new());
    static ref IN_FLIGHT: Mutex<HashSet<ProbeKey>> = Mutex::new(HashSet::new());
}
static PROBE_EPOCH: AtomicU64 = AtomicU64::new(0);
static PROBE_FINISHED: Notify = Notify::const_new();

pub fn clear_probe_cache() {
    // Serialize invalidation with both publishing and releasing a probe slot.
    let mut in_flight = IN_FLIGHT.lock().unwrap();
    PROBE_EPOCH.fetch_add(1, Ordering::Relaxed);
    in_flight.clear();
    PROBES.lock().unwrap().clear();
    PROBE_FINISHED.notify_waiters();
}

fn probe_key(relay: &str, network_fp: Option<&str>) -> ProbeKey {
    (
        crate::check_port(relay, RELAY_PORT),
        network_fp.unwrap_or_default().to_owned(),
    )
}

fn cached_address(key: &ProbeKey) -> Option<Option<SocketAddr>> {
    let mut cache = PROBES.lock().unwrap();
    cache.retain(|_, (at, _)| at.elapsed() < PROBE_TTL);
    cache.get(key).map(|(_, addr)| *addr)
}

fn remember(key: ProbeKey, addr: Option<SocketAddr>) {
    let mut cache = PROBES.lock().unwrap();
    cache.retain(|_, (at, _)| at.elapsed() < PROBE_TTL);
    // A concurrent successful probe is stronger evidence than a lost PONG.
    if addr.is_none() && cache.contains_key(&key) {
        return;
    }
    if cache.len() >= MAX_PROBES && !cache.contains_key(&key) {
        if let Some(oldest) = cache
            .iter()
            .min_by_key(|(_, (at, _))| *at)
            .map(|(k, _)| k.clone())
        {
            cache.remove(&oldest);
        }
    }
    cache.insert(key, (Instant::now(), addr));
}

fn disabled(relay_server: &str) -> bool {
    Config::is_proxy() || use_ws() || is_ws_endpoint(relay_server) || crate::is_udp_disabled()
}

pub fn cached_udp_relay_supported(relay_server: &str, network_fp: Option<&str>) -> Option<bool> {
    if disabled(relay_server) {
        return Some(false);
    }
    cached_address(&probe_key(relay_server, network_fp)).map(|addr| addr.is_some())
}

async fn bind(addr: SocketAddr) -> io::Result<UdpSocket> {
    UdpSocket::bind(if addr.is_ipv4() {
        "0.0.0.0:0"
    } else {
        "[::]:0"
    })
    .await
}

async fn send_ping(addr: SocketAddr, packet: &[u8; IN_HEADER]) -> io::Result<UdpSocket> {
    let socket = bind(addr).await?;
    socket.send_to(packet, addr).await?;
    Ok(socket)
}

// A successful PONG is conclusive, but silence is only conclusive if every
// send succeeded and neither receive failed. DNS and the first send have a
// separate budget from the response window.
async fn ping_candidates<S, SendPing, Receive>(
    first: SocketAddr,
    retry: SocketAddr,
    send: impl Fn(SocketAddr) -> SendPing,
    receive: impl Fn(SocketAddr, S) -> Receive,
) -> ResultType<Option<SocketAddr>>
where
    SendPing: Future<Output = io::Result<S>>,
    Receive: Future<Output = io::Result<()>>,
{
    let mut last_error = None;
    let (addr, socket) = match send(first).await {
        Ok(socket) => (first, socket),
        Err(e) if first != retry => {
            last_error = Some(e);
            (retry, send(retry).await?)
        }
        Err(e) => return Err(e.into()),
    };
    let start = Instant::now();
    let deadline = start + PROBE_TIMEOUT;
    let send = &send;
    let receive = &receive;
    let candidate = |addr, sent: Option<S>| async move {
        let socket = match sent {
            Some(socket) => socket,
            None => {
                time::sleep_until(start + Duration::from_millis(100)).await;
                time::timeout_at(deadline, send(addr))
                    .await
                    .map_err(|_| io::Error::from(io::ErrorKind::TimedOut))??
            }
        };
        match time::timeout_at(deadline, receive(addr, socket)).await {
            Ok(result) => result.map(|()| Some(addr)),
            Err(_) => Ok(None),
        }
    };
    let mut probes = FuturesUnordered::new();
    probes.push(candidate(addr, Some(socket)));
    if last_error.is_none() {
        probes.push(candidate(retry, None));
    }
    while let Some(result) = probes.next().await {
        match result {
            Ok(Some(working)) => return Ok(Some(working)),
            Ok(None) => {}
            Err(e) => last_error = Some(e),
        }
    }
    match last_error {
        Some(e) => Err(e.into()),
        None => Ok(None),
    }
}

async fn ping<I: Iterator<Item = SocketAddr>>(
    lookup: impl Future<Output = io::Result<I>>,
) -> ResultType<Option<SocketAddr>> {
    let mut addrs = time::timeout(DNS_TIMEOUT, lookup).await??;
    let addr = addrs
        .next()
        .ok_or_else(|| anyhow!("No UDP relay address"))?;
    let retry_addr = addrs
        .find(|a| a.is_ipv4() != addr.is_ipv4())
        .unwrap_or(addr);
    let nonce = u64::from_be_bytes(random_bytes()?);
    let ping = header(PING, nonce);
    let pong = header(PONG, nonce);
    ping_candidates(
        addr,
        retry_addr,
        |addr| send_ping(addr, &ping),
        |addr, socket| async move {
            let mut buf = [0; IN_HEADER + 1];
            loop {
                let (len, from) = socket.recv_from(&mut buf).await?;
                if from == addr && buf[..len] == pong {
                    return Ok(());
                }
            }
        },
    )
    .await
}

#[cfg(any(not(feature = "headless"), test))]
pub async fn probe_udp_relay_supported(relay_server: &str, network_fp: Option<&str>) -> bool {
    !disabled(relay_server)
        && probe_address(&probe_key(relay_server, network_fp))
            .await
            .is_some()
}

struct Probe {
    key: ProbeKey,
    epoch: u64,
}

impl Probe {
    fn begin(key: ProbeKey) -> Option<Self> {
        let mut in_flight = IN_FLIGHT.lock().unwrap();
        if cached_address(&key).is_some() || !in_flight.insert(key.clone()) {
            return None;
        }
        Some(Self {
            key,
            epoch: PROBE_EPOCH.load(Ordering::Relaxed),
        })
    }

    async fn run(
        self,
        ping: impl Future<Output = ResultType<Option<SocketAddr>>>,
    ) -> Option<SocketAddr> {
        let addr = match ping.await {
            Ok(addr) => addr,
            Err(e) => {
                log::trace!("KDUR probe failed: {e}");
                return None;
            }
        };
        let _in_flight = IN_FLIGHT.lock().unwrap();
        if self.epoch != PROBE_EPOCH.load(Ordering::Relaxed) {
            return None;
        }
        remember(self.key.clone(), addr);
        addr
    }
}

impl Drop for Probe {
    fn drop(&mut self) {
        let mut in_flight = IN_FLIGHT.lock().unwrap();
        if self.epoch == PROBE_EPOCH.load(Ordering::Relaxed) {
            in_flight.remove(&self.key);
            PROBE_FINISHED.notify_waiters();
        }
    }
}

#[cfg(any(not(feature = "headless"), test))]
async fn probe_address(key: &ProbeKey) -> Option<SocketAddr> {
    if let Some(addr) = cached_address(key) {
        return addr;
    }
    if let Some(probe) = Probe::begin(key.clone()) {
        return probe.run(ping(lookup_host(&key.0))).await;
    }
    // An explicit probe may join a background warmup. Connection attempts never wait here.
    loop {
        let done = PROBE_FINISHED.notified();
        if !IN_FLIGHT.lock().unwrap().contains(key) {
            return cached_address(key).flatten();
        }
        done.await;
    }
}

fn spawn_probe(
    key: ProbeKey,
    ping: impl Future<Output = ResultType<Option<SocketAddr>>> + Send + 'static,
) {
    if let Some(probe) = Probe::begin(key) {
        tokio::spawn(probe.run(ping));
    }
}

pub fn warm_probe_in_background(relay_server: &str, network_fp: Option<&str>) {
    if !disabled(relay_server) {
        let key = probe_key(relay_server, network_fp);
        let target = key.0.clone();
        spawn_probe(key, async move { ping(lookup_host(target)).await });
    }
}

/// Only positive, current cache entries are allowed to delay a TCP dial.
pub(crate) fn use_kdur(relay_server: &str, network_fp: Option<&str>) -> bool {
    match cached_udp_relay_supported(relay_server, network_fp) {
        Some(supported) => supported,
        None => {
            warm_probe_in_background(relay_server, network_fp);
            false
        }
    }
}

struct Registration {
    socket: UdpSocket,
    relay: SocketAddr,
    session_id: u64,
    tag: [u8; 8],
    init_packet: Option<BytesMut>,
}

impl Registration {
    async fn register(relay: SocketAddr, uuid: &str, key: &str) -> ResultType<Self> {
        let token = random_bytes::<16>()?;
        let packet = register_packet(&token, uuid, key)?;
        let mut session = Self {
            socket: bind(relay).await?,
            relay,
            session_id: 0,
            tag: token[..8].try_into()?,
            init_packet: None,
        };
        let mut buf = [0; 2048];
        let mut delay = Duration::from_millis(80);
        loop {
            session.socket.send_to(&packet, relay).await?;
            let deadline = Instant::now() + delay;
            delay = (delay * 2).min(Duration::from_millis(400));
            loop {
                let received = time::timeout_at(deadline, session.socket.recv_from(&mut buf)).await;
                let (len, from) = match received {
                    Err(_) => break,
                    Ok(res) => res?,
                };
                if from != relay {
                    continue;
                }
                match parse(&buf[..len], session.session_id) {
                    Some(Incoming::Registered(id, ready)) => {
                        session.session_id = id;
                        if ready {
                            return Ok(session);
                        }
                    }
                    Some(Incoming::Data(payload)) => {
                        // The partner's KCP SYN can overtake the second REGISTERED.
                        session.init_packet = Some(BytesMut::from(payload));
                        return Ok(session);
                    }
                    Some(Incoming::Reject(code)) => {
                        let reason = match code {
                            1 => "bad_key",
                            2 => "blocked",
                            3 => "bad_packet",
                            _ => "unknown",
                        };
                        bail!("KDUR registration rejected: {reason} ({code})");
                    }
                    Some(Incoming::Close) => bail!("KDUR closed while pairing"),
                    None => {}
                }
            }
        }
    }
}

impl Drop for Registration {
    fn drop(&mut self) {
        if self.session_id != 0 {
            if let Err(e) = self
                .socket
                .try_send_to(&outbound(CLOSE, self.session_id, &self.tag), self.relay)
            {
                log::trace!("KDUR close: {e}");
            }
        }
    }
}

pub(crate) enum RelayChoice<K, T> {
    Kdur(K),
    Tcp(T),
}

// The caller retains the pinned futures. In particular, KDOK must not tear
// down an in-flight TCP splice that may still be needed if KDGO is lost.
async fn first_relay<K, T>(
    started: Instant,
    kdur: impl Future<Output = K>,
    tcp: impl Future<Output = T>,
) -> RelayChoice<K, T> {
    let deadline = started + Duration::from_millis(KDUR_TCP_STAGGER_MS);
    tokio::select! {
        biased;
        ready = kdur => RelayChoice::Kdur(ready),
        result = async {
            if Instant::now() < deadline {
                time::sleep_until(deadline).await;
            }
            tcp.await
        } => RelayChoice::Tcp(result),
    }
}

#[cfg(any(not(feature = "headless"), test))]
pub(crate) struct StagedKdur<K, F> {
    pub(crate) pending: K,
    pub(crate) started: Instant,
    pub(crate) tcp: Option<F>,
}

#[cfg(any(not(feature = "headless"), test))]
pub(crate) async fn race_kdur_staged<K, T, F>(
    started: Instant,
    kdur: impl Future<Output = ResultType<K>>,
    mut tcp: F,
    tcp_decides: impl FnOnce(&ResultType<T>) -> bool,
) -> ResultType<RelayChoice<StagedKdur<K, F>, T>>
where
    F: Future<Output = ResultType<T>> + Unpin,
{
    tokio::pin!(kdur);
    let (pending, tcp) = match first_relay(started, &mut kdur, &mut tcp).await {
        RelayChoice::Kdur(Ok(pending)) => (pending, Some(tcp)),
        RelayChoice::Kdur(Err(e)) => {
            log::trace!("KDUR unavailable, continuing on TCP: {e}");
            return tcp.await.map(RelayChoice::Tcp);
        }
        RelayChoice::Tcp(result) => {
            if tcp_decides(&result) {
                return result.map(RelayChoice::Tcp);
            }
            match kdur.await {
                Ok(pending) => (pending, None),
                Err(_) => return result.map(RelayChoice::Tcp),
            }
        }
    };
    Ok(RelayChoice::Kdur(StagedKdur {
        pending,
        started,
        tcp,
    }))
}

#[cfg(any(not(feature = "headless"), test))]
pub(crate) async fn race_kdur<K, T>(
    started: Instant,
    kdur: impl Future<Output = ResultType<K>>,
    tcp: impl Future<Output = ResultType<T>>,
    tcp_decides: impl FnOnce(&ResultType<T>) -> bool,
) -> ResultType<RelayChoice<K, T>> {
    tokio::pin!(tcp);
    match race_kdur_staged(started, kdur, tcp, tcp_decides).await? {
        RelayChoice::Kdur(staged) => Ok(RelayChoice::Kdur(staged.pending)),
        RelayChoice::Tcp(stream) => Ok(RelayChoice::Tcp(stream)),
    }
}

pub(crate) async fn race_host<K, T>(
    started: Instant,
    initiate: bool,
    signal: impl Future<Output = ResultType<()>>,
    kdur: impl Future<Output = ResultType<K>>,
    mut paired: oneshot::Receiver<()>,
    tcp: impl Future<Output = ResultType<T>>,
) -> ResultType<RelayChoice<K, T>> {
    let (sent, signaled) = oneshot::channel::<Instant>();
    let signal = async {
        signal.await?;
        let _ = sent.send(Instant::now());
        Ok(())
    };
    let race = async {
        let tcp = async {
            let result = tcp.await;
            (result, signaled.await.ok())
        };
        tokio::pin!(tcp, kdur);
        let (stream, signaled_at) = match first_relay(started, &mut kdur, &mut tcp).await {
            RelayChoice::Kdur(Ok(host)) => return Ok(RelayChoice::Kdur(host)),
            RelayChoice::Kdur(Err(_)) => return tcp.await.0.map(RelayChoice::Tcp),
            // No working fallback. Leave the entire connection budget to KDUR.
            RelayChoice::Tcp((Err(e), _)) => {
                return kdur.await.map(RelayChoice::Kdur).map_err(|_| e)
            }
            RelayChoice::Tcp((Ok(stream), at)) => (stream, at),
        };

        // A slow TCP dial can use up the entire window for learning a host-generated UUID.
        // Already paired peers still get their KCP grace once TCP is usable.
        let grace = async {
            let is_paired = match (paired.try_recv(), initiate, signaled_at) {
                (Ok(()), _, _) => true,
                (Err(oneshot::error::TryRecvError::Empty), true, Some(at)) => {
                    let deadline = at + HOST_POST_SIGNAL_PAIR_GRACE;
                    Instant::now() < deadline
                        && matches!(time::timeout_at(deadline, &mut paired).await, Ok(Ok(())))
                }
                _ => false,
            };
            if is_paired {
                time::sleep(KCP_PAIR_GRACE).await;
            }
        };
        tokio::select! {
            biased;
            result = &mut kdur => if let Ok(host) = result {
                return Ok(RelayChoice::Kdur(host));
            },
            _ = grace => {}
        }
        Ok(RelayChoice::Tcp(stream))
    };
    // A refusal must also release an already prepared KDUR session.
    let ((), winner) = tokio::try_join!(signal, race)?;
    Ok(winner)
}

async fn new_endpoint() -> KcpEndpoint {
    let mut endpoint = KcpEndpoint::new();
    endpoint.set_kcp_config_factory(Box::new(|conv| {
        let mut config = kcp_sys::ffi_safe::KcpConfig::new_turbo(conv);
        config.mtu = Some(1300);
        if crate::get_kcp_cc_enabled() {
            config.nc = Some(0);
        }
        config
    }));
    endpoint.run().await;
    endpoint
}

// kcp-sys retains its own input sender. A remote CLOSE must also wake the
// framed reader, using the connection identifiers from this endpoint's SYN.
fn reset_packet(syn: &KcpPacketHeader) -> KcpPacket {
    let mut reset = KcpPacket::new(0);
    reset
        .mut_header()
        .set_conv(syn.conv())
        .set_src_session_id(syn.src_session_id())
        .set_dst_session_id(syn.dst_session_id())
        .set_rst(true);
    reset
}

fn needs_rebind(error: &io::Error) -> bool {
    #[cfg(windows)]
    // WSAEINVAL, WSAEADDRNOTAVAIL, WSAENETDOWN, WSAEHOSTUNREACH.
    let fatal = matches!(error.raw_os_error(), Some(10022 | 10049 | 10050 | 10065));
    #[cfg(not(windows))]
    let fatal = matches!(
        error.raw_os_error(),
        Some(
            hbb_common::libc::EINVAL
                | hbb_common::libc::EADDRNOTAVAIL
                | hbb_common::libc::ENETDOWN
                | hbb_common::libc::EHOSTUNREACH
        )
    );
    fatal || error.kind() == io::ErrorKind::AddrNotAvailable
}

impl Registration {
    async fn rebind(&mut self) -> io::Result<()> {
        let socket = bind(self.relay).await?;
        socket
            .send_to(&outbound(DATA, self.session_id, &self.tag), self.relay)
            .await?;
        self.socket = socket;
        Ok(())
    }

    async fn pump(
        mut self,
        input: mpsc::Sender<KcpPacket>,
        mut output: mpsc::Receiver<KcpPacket>,
        mut stop: oneshot::Receiver<()>,
    ) {
        let mut buf = [0; 2048];
        let mut send_buf = Vec::with_capacity(1400);
        send_buf.extend_from_slice(&outbound(DATA, self.session_id, &self.tag));
        let mut keepalive = time::interval_at(
            Instant::now() + KDUR_KEEPALIVE_INTERVAL,
            KDUR_KEEPALIVE_INTERVAL,
        );
        keepalive.set_missed_tick_behavior(time::MissedTickBehavior::Skip);
        let mut reset = None;
        loop {
            let result = tokio::select! {
                _ = &mut stop => break,
                _ = keepalive.tick() => self.socket.send_to(&send_buf[..OUT_HEADER], self.relay).await,
                packet = output.recv() => {
                    let Some(packet) = packet else { break };
                    if reset.is_none() && packet.header().is_syn() {
                        reset = Some(reset_packet(packet.header()));
                    }
                    send_buf.truncate(OUT_HEADER);
                    send_buf.extend_from_slice(&packet.inner());
                    self.socket.send_to(&send_buf, self.relay).await
                }
                received = self.socket.recv_from(&mut buf) => match received {
                    Ok((len, from)) if from == self.relay => {
                        match parse(&buf[..len], self.session_id) {
                            Some(Incoming::Data(bytes)) => {
                                match input.try_send(BytesMut::from(bytes).into()) {
                                    Ok(()) => {}
                                    Err(mpsc::error::TrySendError::Full(_)) => log::trace!("KDUR input full"),
                                    Err(mpsc::error::TrySendError::Closed(_)) => break,
                                }
                            }
                            Some(Incoming::Close) => {
                                self.session_id = 0;
                                if let Some(rst) = reset {
                                    let _ = input.send(rst).await;
                                }
                                break;
                            }
                            _ => {}
                        }
                        continue;
                    }
                    Ok(_) => continue,
                    Err(e) => Err(e),
                }
            };
            if let Err(e) = result {
                hbb_common::throttled_log!(Duration::from_secs(5), debug, "KDUR packet lost: {e}");
                if needs_rebind(&e) {
                    if let Err(e) = self.rebind().await {
                        hbb_common::throttled_log!(
                            Duration::from_secs(5),
                            debug,
                            "KDUR rebind failed: {e}"
                        );
                    }
                }
                time::sleep(Duration::from_millis(10)).await;
            }
        }
        if self.session_id != 0 {
            let close_id = std::mem::replace(&mut self.session_id, 0);
            let _ = time::timeout(
                Duration::from_millis(50),
                self.socket
                    .send_to(&outbound(CLOSE, close_id, &self.tag), self.relay),
            )
            .await;
        }
    }

    async fn open(mut self, accept: bool) -> ResultType<KdurPending> {
        let local_addr = self.socket.local_addr().ok();
        let mut endpoint = new_endpoint().await;
        let input = endpoint.input_sender();
        let output = endpoint
            .output_receiver()
            .ok_or_else(|| anyhow!("Missing KDUR output"))?;
        if let Some(packet) = self.init_packet.take() {
            input.send(packet.into()).await?;
        }
        let (stop_sender, stop_receiver) = oneshot::channel();
        let mut pump = Box::pin(self.pump(input, output, stop_receiver));
        // Poll inline until established so cancellation, timeout, or an early
        // CLOSE releases the registration before TCP takes over.
        let conn_id = tokio::select! {
            _ = &mut pump => bail!("KDUR closed during KCP handshake"),
            result = async {
                if accept {
                    endpoint.accept().await
                } else {
                    endpoint.connect(KCP_TIMEOUT, 0, 0, Bytes::new()).await
                }
            } => result?,
        };
        let stream = stream::KcpStream::new(&endpoint, conn_id)
            .ok_or_else(|| anyhow!("Failed to create KDUR KCP stream"))?;
        tokio::spawn(pump);
        Ok(KdurPending {
            stream,
            local_addr,
            guard: KcpStreamHandle::from_parts(endpoint, conn_id, stop_sender),
        })
    }
}

// These four-byte records travel inside the reliable KCP stream, before the
// RustDesk framing codec. KDAC is sent only after the host drops its TCP leg.
pub(crate) struct KdurPending {
    stream: stream::KcpStream,
    local_addr: Option<SocketAddr>,
    guard: KcpStreamHandle,
}

impl KdurPending {
    fn into_framed(self) -> (Stream, KcpStreamHandle) {
        (
            KcpStreamHandle::create_framed_stream(self.stream, self.local_addr),
            self.guard,
        )
    }

    async fn expect_marker(&mut self, expected: &[u8; 4]) -> ResultType<()> {
        let mut marker = [0; 4];
        self.stream.read_exact(&mut marker).await?;
        if &marker != expected {
            bail!("Unexpected KDUR readiness marker");
        }
        Ok(())
    }

    async fn send_marker(&mut self, marker: &[u8; 4]) -> ResultType<()> {
        self.stream.write_all(marker).await?;
        self.stream.flush().await?;
        Ok(())
    }

    #[cfg(any(not(feature = "headless"), test))]
    async fn prepare_client(mut self) -> ResultType<Self> {
        self.expect_marker(KCP_READY_HOST).await?;
        Ok(self)
    }

    #[cfg(any(not(feature = "headless"), test))]
    pub(crate) async fn commit_client(mut self) -> ResultType<(Stream, KcpStreamHandle)> {
        time::timeout(KCP_TIMEOUT, async {
            self.send_marker(KCP_COMMIT_CLIENT).await?;
            // A flushed KDGO may still be lost. Wait for the host's choice.
            self.expect_marker(KCP_ACK_HOST).await
        })
        .await??;
        Ok(self.into_framed())
    }

    async fn prepare_host(mut self) -> ResultType<Self> {
        self.send_marker(KCP_READY_HOST).await?;
        self.expect_marker(KCP_COMMIT_CLIENT).await?;
        Ok(self)
    }

    pub(crate) async fn acknowledge_host(mut self) -> ResultType<(Stream, KcpStreamHandle)> {
        time::timeout(KCP_TIMEOUT, self.send_marker(KCP_ACK_HOST)).await??;
        Ok(self.into_framed())
    }
}

async fn register_cached(
    relay: &str,
    uuid: &str,
    key: &str,
    network_fp: Option<&str>,
) -> ResultType<Registration> {
    let addr = cached_address(&probe_key(relay, network_fp))
        .flatten()
        .ok_or_else(|| anyhow!("KDUR relay address expired"))?;
    Registration::register(addr, uuid, key).await
}

#[cfg(not(feature = "headless"))]
pub(crate) async fn prepare_client(
    relay: &str,
    uuid: &str,
    key: &str,
    network_fp: Option<&str>,
) -> ResultType<KdurPending> {
    time::timeout(KCP_TIMEOUT, async {
        register_cached(relay, uuid, key, network_fp)
            .await?
            .open(false)
            .await?
            .prepare_client()
            .await
    })
    .await?
}

pub(crate) async fn prepare_host(
    relay: &str,
    uuid: &str,
    key: &str,
    paired: oneshot::Sender<()>,
) -> ResultType<KdurPending> {
    time::timeout(KCP_TIMEOUT, async {
        let registration = register_cached(relay, uuid, key, None).await?;
        // An early SYN overtaking REGISTERED also proves that UDP paired.
        let _ = paired.send(());
        registration.open(true).await?.prepare_host().await
    })
    .await?
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    // A manual mediator restart invalidates every key, including unrelated test relays.
    pub(crate) static CACHE_TEST: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);

    const ID: u64 = 0x0102_0304_0506_0708;

    #[test]
    fn wire_lengths_endianness_and_session_checks() {
        assert_eq!(
            &header(PING, ID),
            b"KDUR\x10\x01\x02\x03\x04\x05\x06\x07\x08"
        );
        assert_eq!(
            &header(PONG, ID),
            b"KDUR\x11\x01\x02\x03\x04\x05\x06\x07\x08"
        );
        assert_eq!(
            register_packet(b"0123456789abcdef", "abc", "k").unwrap(),
            b"KDUR\x120123456789abcdef\x00\x03abc\x00\x01k"
        );
        let token = [0u8; 16];
        assert!(register_packet(&token, "", "").is_err());
        assert!(register_packet(&token, &"u".repeat(129), "").is_err());
        assert!(register_packet(&token, "u", &"k".repeat(257)).is_err());
        assert_eq!(
            register_packet(&token, &"u".repeat(128), &"k".repeat(256))
                .unwrap()
                .len(),
            409
        );
        let tag = b"abcdefgh";
        assert_eq!(
            &outbound(DATA, ID, tag),
            b"KDUR\x14\x01\x02\x03\x04\x05\x06\x07\x08abcdefgh"
        );
        assert_eq!(
            &outbound(CLOSE, ID, tag),
            b"KDUR\x16\x01\x02\x03\x04\x05\x06\x07\x08abcdefgh"
        );
        let ready = b"KDUR\x13\x01\x02\x03\x04\x05\x06\x07\x08\x81";
        assert!(matches!(
            parse(ready, 0),
            Some(Incoming::Registered(ID, true))
        ));
        for len in 0..ready.len() {
            assert!(parse(&ready[..len], 0).is_none());
        }
        assert!(parse(&[header(REGISTERED, 0).as_slice(), &[1]].concat(), 0).is_none());
        assert!(parse(ready, ID + 1).is_none());
        assert!(parse(&header(DATA, ID), ID).is_none());
        let data = [header(DATA, ID).as_slice(), &[7; 14]].concat();
        assert!(matches!(parse(&data, ID), Some(Incoming::Data(b)) if b == [7; 14]));
        assert!(parse(&data, ID + 1).is_none());
        assert!(parse(&data, 0).is_none());
        assert!(parse(&header(CLOSE, ID), ID + 1).is_none());
        assert!(matches!(
            parse(&header(CLOSE, ID), ID),
            Some(Incoming::Close)
        ));
        assert!(parse(b"KDUR\x15\x01x", ID).is_none());
    }

    #[tokio::test]
    async fn cached_silence_skips_the_stagger_and_expires_after_five_minutes() {
        use hbb_common::futures::FutureExt;

        let _permit = CACHE_TEST.acquire().await.unwrap();
        let relay = "kd-client.test";
        let network = Some("lab");
        let key = probe_key(relay, network);
        assert_eq!(key, probe_key("kd-client.test:21117", network));
        remember(key.clone(), None);
        assert_eq!(cached_udp_relay_supported(relay, network), Some(false));
        assert_eq!(cached_address(&probe_key(relay, Some("elsewhere"))), None);
        assert_eq!(
            probe_udp_relay_supported(relay, network).now_or_never(),
            Some(false)
        );
        assert!(!use_kdur(relay, network));
        PROBES.lock().unwrap().insert(
            key.clone(),
            (Instant::now() - Duration::from_secs(300), None),
        );
        assert_eq!(cached_address(&key), None);
    }

    // Only the root package enables Tokio's virtual clock for tests.
    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn cold_probe_is_detached_coalesced_and_keeps_a_220ms_pong() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let key = probe_key("warmup-only.test", Some("cold-probe-wifi"));
        let addr = "127.0.0.1:21117".parse().unwrap();
        let start = Instant::now();
        spawn_probe(
            key.clone(),
            ping_candidates(
                addr,
                addr,
                |_| async { Ok(()) },
                |_, ()| async {
                    time::sleep(Duration::from_millis(220)).await;
                    Ok(())
                },
            ),
        );
        // A cold connection starts TCP immediately, even during a warmup.
        assert!(!use_kdur(&key.0, Some(&key.1)));
        let (duplicate, mut polled) = oneshot::channel();
        spawn_probe(key.clone(), async move {
            let _ = duplicate.send(());
            Ok(Some(addr))
        });
        assert_eq!(cached_address(&key), None);
        assert_eq!(start.elapsed(), Duration::ZERO);
        time::sleep(Duration::from_millis(200)).await;
        assert_eq!(cached_address(&key), None);
        assert_eq!(probe_address(&key).await, Some(addr));
        assert_eq!(start.elapsed(), Duration::from_millis(220));
        assert!(matches!(
            polled.try_recv(),
            Err(oneshot::error::TryRecvError::Closed)
        ));
        assert_eq!(cached_address(&key), Some(Some(addr)));
        assert!(use_kdur(&key.0, Some(&key.1)));
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn only_a_full_probe_timeout_can_cache_silence() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let key = probe_key("probe-budget.test", Some("timeout-wifi"));
        let addr = "127.0.0.1:21117".parse().unwrap();
        let silent = || {
            Probe::begin(key.clone()).unwrap().run(ping_candidates(
                addr,
                addr,
                |_| async { Ok(()) },
                |_, ()| std::future::pending(),
            ))
        };
        assert!(time::timeout(Duration::from_millis(200), silent())
            .await
            .is_err());
        assert_eq!(cached_address(&key), None);
        let start = Instant::now();
        assert_eq!(silent().await, None);
        assert_eq!(start.elapsed(), Duration::from_millis(250));
        assert_eq!(
            cached_udp_relay_supported(&key.0, Some(&key.1)),
            Some(false)
        );
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn mixed_family_probe_only_caches_a_pong_or_clean_silence() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let v6 = "[::1]:21117".parse().unwrap();
        let v4 = "127.0.0.1:21117".parse().unwrap();
        for (network, send_error, recv_error, pong, expected) in [
            ("retry-send", Some(v4), None, None, None),
            ("first-send", Some(v6), None, None, None),
            ("retry-recv", None, Some(v4), None, None),
            ("silence", None, None, None, Some(None)),
            ("immediate", Some(v6), None, Some(v4), Some(Some(v4))),
            ("recovered", None, Some(v6), Some(v4), Some(Some(v4))),
        ] {
            let key = probe_key("dual-family.test", Some(network));
            let start = Instant::now();
            let probe = ping_candidates(
                v6,
                v4,
                |addr| async move {
                    if addr == v4 {
                        let delay = if send_error == Some(v6) { 0 } else { 100 };
                        assert_eq!(start.elapsed(), Duration::from_millis(delay));
                    }
                    if Some(addr) == send_error {
                        return Err(io::ErrorKind::AddrNotAvailable.into());
                    }
                    Ok(())
                },
                |addr, ()| async move {
                    if Some(addr) == recv_error {
                        return Err(io::ErrorKind::ConnectionReset.into());
                    }
                    if Some(addr) == pong {
                        return Ok(());
                    }
                    std::future::pending().await
                },
            );
            let result = probe.await;
            assert_eq!(result.is_err(), expected.is_none(), "{network}");
            let working = Probe::begin(key.clone())
                .unwrap()
                .run(std::future::ready(result))
                .await;
            assert_eq!(working, pong, "{network}");
            assert_eq!(cached_address(&key), expected, "{network}");
            if pong.is_none() {
                assert_eq!(start.elapsed(), PROBE_TIMEOUT);
            }
        }
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn slow_or_empty_dns_never_spends_the_pong_budget_or_caches_silence() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let relay = "dns-only.test";
        let fp = Some("slow-resolver");
        let key = probe_key(relay, fp);
        for delay in [400, 3_500, 0] {
            let start = Instant::now();
            let lookup = async {
                time::sleep(Duration::from_millis(delay)).await;
                if delay == 0 {
                    Ok(std::iter::empty::<SocketAddr>())
                } else {
                    Err(io::Error::from(io::ErrorKind::NotFound))
                }
            };
            assert_eq!(
                Probe::begin(key.clone()).unwrap().run(ping(lookup)).await,
                None
            );
            assert_eq!(cached_udp_relay_supported(relay, fp), None);
            assert_eq!(start.elapsed(), Duration::from_millis(delay.min(3_000)));
        }
    }

    #[tokio::test]
    async fn stale_probe_cannot_publish_or_remove_a_new_network_probe() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let key = probe_key("epoch-only.test", Some("epoch-handoff"));
        let old = Probe::begin(key.clone()).unwrap();
        clear_probe_cache();
        let new = Probe::begin(key.clone()).unwrap();
        assert_eq!(
            old.run(async { Ok(Some("127.0.0.1:21117".parse().unwrap())) })
                .await,
            None
        );
        assert_eq!(cached_address(&key), None);
        assert!(Probe::begin(key.clone()).is_none());
        drop(new);
        let cancelled = Probe::begin(key.clone()).unwrap();
        drop(cancelled);
        assert!(Probe::begin(key).is_some());
    }

    #[tokio::test]
    async fn probe_matches_exact_pong_and_caches_success_and_silence_per_network() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = relay.local_addr().unwrap().to_string();
        let reply = async {
            let mut buf = [0; 32];
            let (n, peer) = relay.recv_from(&mut buf).await.unwrap();
            assert_eq!(n, 13);
            assert_eq!(&buf[..5], b"KDUR\x10");
            buf[4] = 0x11;
            relay.send_to(&buf[..n], peer).await.unwrap();
        };
        let first = probe_key(&addr, Some("one"));
        let second = probe_key(&addr, Some("two"));
        let working = relay.local_addr().unwrap();
        let (ok, ()) = time::timeout(Duration::from_secs(2), async {
            tokio::join!(probe_address(&first), reply)
        })
        .await
        .unwrap();
        assert_eq!(ok, Some(working));
        assert_eq!(cached_address(&first), Some(Some(working)));
        assert_eq!(cached_address(&second), None);
        let wrong = async {
            let mut buf = [0; 32];
            for _ in 0..2 {
                let (n, peer) = relay.recv_from(&mut buf).await.unwrap();
                buf[4] = 0x11;
                relay.send_to(&buf[..n + 1], peer).await.unwrap();
                buf[5] ^= 1;
                relay.send_to(&buf[..n], peer).await.unwrap();
            }
        };
        let (ok, ()) = time::timeout(Duration::from_secs(2), async {
            tokio::join!(probe_address(&second), wrong)
        })
        .await
        .unwrap();
        assert_eq!(ok, None);
        assert_eq!(cached_address(&second), Some(None));
        assert_eq!(probe_address(&first).await, Some(working));
        assert!(!probe_udp_relay_supported(&addr, Some("two")).await);
        assert!(!probe_udp_relay_supported("wss://relay.example/ws/relay", None).await);
        assert!(relay.try_recv_from(&mut [0; 32]).is_err());
    }

    #[tokio::test]
    async fn reject_and_cancelled_waiting_slot_close_without_legacy_delay() {
        let relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = relay.local_addr().unwrap();
        for (code, reason) in [(1, "bad_key"), (2, "blocked"), (3, "bad_packet")] {
            let reject = async {
                let mut buf = [0; 512];
                let (_, peer) = relay.recv_from(&mut buf).await.unwrap();
                relay
                    .send_to(&[b'K', b'D', b'U', b'R', 0x15, code], peer)
                    .await
                    .unwrap();
            };
            let (result, ()) = time::timeout(Duration::from_secs(2), async {
                tokio::join!(Registration::register(addr, "id", ""), reject)
            })
            .await
            .unwrap();
            assert!(result.err().unwrap().to_string().contains(reason));
        }
        let legacy = async {
            let mut buf = [0; 512];
            let (len, peer) = relay.recv_from(&mut buf).await.unwrap();
            let register = buf[..len].to_vec();
            let waiting = [header(REGISTERED, ID).as_slice(), &[0]].concat();
            relay.send_to(&waiting, peer).await.unwrap();
            let (len, from) = relay.recv_from(&mut buf).await.unwrap();
            assert_eq!(from, peer);
            assert_eq!(buf[..len], register);
            let (len, from) = relay.recv_from(&mut buf).await.unwrap();
            assert_eq!(from, peer);
            assert_eq!(len, 21);
            assert_eq!(buf[..13], header(CLOSE, ID));
            assert_eq!(buf[13..21], register[5..13]);
        };
        let paired = race_kdur(
            Instant::now(),
            Registration::register(addr, "id", ""),
            std::future::ready(Ok(())),
            |_| true,
        );
        let (session, ()) = time::timeout(Duration::from_secs(2), async {
            tokio::join!(paired, legacy)
        })
        .await
        .unwrap();
        assert!(matches!(session, Ok(RelayChoice::Tcp(()))));
    }

    fn assert_race_time(start: Instant, expected_ms: u64) {
        let expected = Duration::from_millis(expected_ms);
        let elapsed = start.elapsed();
        // Only the root package enables Tokio's virtual clock.
        if cfg!(feature = "headless") {
            assert!(
                elapsed >= expected && elapsed < expected + Duration::from_millis(100),
                "expected {expected:?}, got {elapsed:?}"
            );
        } else {
            assert_eq!(elapsed, expected);
        }
    }

    #[cfg_attr(feature = "headless", tokio::test)]
    #[cfg_attr(not(feature = "headless"), tokio::test(start_paused = true))]
    async fn signaling_and_pairing_run_concurrently_before_the_tcp_stagger() {
        let start = Instant::now();
        let (tx, rx) = oneshot::channel();
        let (paired, waiting) = oneshot::channel();
        let register = async {
            tx.send(()).unwrap();
            paired.send(()).unwrap();
            Ok("paired")
        };
        let signal = async {
            rx.await.unwrap();
            time::sleep(Duration::from_millis(220)).await;
            Ok(())
        };
        let choice: ResultType<RelayChoice<_, ()>> =
            race_host(start, true, signal, register, waiting, async {
                panic!("unnecessary TCP")
            })
            .await;
        assert!(matches!(choice, Ok(RelayChoice::Kdur("paired"))));
        assert_race_time(start, 220);

        let (guard, dropped) = oneshot::channel::<()>();
        let (_, waiting) = oneshot::channel();
        let refused = race_host(
            Instant::now(),
            true,
            async {
                tokio::task::yield_now().await;
                bail!("refused")
            },
            std::future::ready(Ok(guard)),
            waiting,
            std::future::ready(Ok(())),
        )
        .await;
        assert_eq!(refused.err().unwrap().to_string(), "refused");
        assert!(dropped.await.is_err());
    }

    #[cfg_attr(feature = "headless", tokio::test)]
    #[cfg_attr(not(feature = "headless"), tokio::test(start_paused = true))]
    async fn host_dials_at_200ms_and_only_waits_for_a_new_uuid_after_signaling() {
        for (initiate, pair_ms, fail_ms, expected_ms) in [
            (false, None, None, 400),
            (true, None, None, 650),
            (true, Some(480), None, 700),
            (true, None, Some(0), 400),
            (true, None, Some(510), 510),
        ] {
            let start = Instant::now();
            let (paired, waiting) = oneshot::channel();
            let (register, mut dropped) = oneshot::channel::<()>();
            let kdur = async move {
                let _registration = register;
                if let Some(ms) = fail_ms {
                    if ms != 0 {
                        time::sleep(Duration::from_millis(ms)).await;
                    }
                    bail!("rejected");
                }
                if let Some(ms) = pair_ms {
                    time::sleep(Duration::from_millis(ms)).await;
                    paired.send(()).unwrap();
                    time::sleep(Duration::from_millis(220)).await;
                    Ok(())
                } else {
                    std::future::pending().await
                }
            };
            let signal = async {
                time::sleep(Duration::from_millis(400)).await;
                Ok(())
            };
            let tcp = async {
                assert_race_time(start, if fail_ms == Some(0) { 0 } else { 200 });
                time::sleep(Duration::from_millis(20)).await;
                Ok(())
            };
            let winner = race_host(start, initiate, signal, kdur, waiting, tcp)
                .await
                .unwrap();
            assert_eq!(matches!(winner, RelayChoice::Kdur(())), pair_ms.is_some());
            assert_race_time(start, expected_ms);
            assert!(matches!(
                dropped.try_recv(),
                Err(oneshot::error::TryRecvError::Closed)
            ));
        }
    }

    #[cfg_attr(feature = "headless", tokio::test)]
    #[cfg_attr(not(feature = "headless"), tokio::test(start_paused = true))]
    async fn host_pairing_deadline_runs_from_signaling_even_with_a_slow_tcp_dial() {
        for (tcp_ms, pair_early, expected_ms) in [
            (220, false, 270),
            (500, false, 500),
            (1_100, false, 1_100),
            (500, true, 700),
        ] {
            let start = Instant::now();
            let (paired, waiting) = oneshot::channel();
            let signal = async {
                time::sleep(Duration::from_millis(20)).await;
                Ok(())
            };
            let kdur = async {
                if !pair_early {
                    return std::future::pending().await;
                }
                time::sleep(Duration::from_millis(80)).await;
                paired.send(()).unwrap();
                time::sleep(Duration::from_millis(620)).await;
                Ok(())
            };
            let tcp = async {
                time::sleep_until(start + Duration::from_millis(tcp_ms)).await;
                Ok(())
            };
            let winner = race_host(start, true, signal, kdur, waiting, tcp)
                .await
                .unwrap();
            assert_eq!(matches!(winner, RelayChoice::Kdur(())), pair_early);
            assert_race_time(start, expected_ms);
        }
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn concurrent_tcp_can_win_at_250ms_or_lose_to_kdur_at_320ms() {
        for (kdur_ms, tcp_ms) in [(320, 600), (3_000, 50), (0, 0)] {
            let start = Instant::now();
            let kdur = async {
                if kdur_ms == 0 {
                    bail!("rejected");
                }
                time::sleep(Duration::from_millis(kdur_ms)).await;
                Ok(())
            };
            let tcp = async {
                assert_eq!(
                    start.elapsed(),
                    Duration::from_millis(if kdur_ms == 0 { 0 } else { 200 })
                );
                if tcp_ms != 0 {
                    time::sleep(Duration::from_millis(tcp_ms)).await;
                }
                Ok(())
            };
            let choice = race_kdur(start, kdur, tcp, |_| true).await.unwrap();
            assert_eq!(matches!(choice, RelayChoice::Kdur(())), kdur_ms == 320);
            assert_eq!(
                start.elapsed().as_millis(),
                match kdur_ms {
                    320 => 320,
                    0 => 0,
                    _ => 250,
                }
            );
        }
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn staged_kdur_preserves_the_deadline_and_never_repolls_failed_tcp() {
        for ready_ms in [10, 210, 300] {
            let start = Instant::now();
            let (dial, mut dialed) = oneshot::channel();
            let tcp = Box::pin(async {
                dial.send(start.elapsed()).unwrap();
                time::sleep(Duration::from_millis(20)).await;
                bail!("EOF")
            });
            let kdur = async {
                time::sleep(Duration::from_millis(ready_ms)).await;
                Ok(())
            };
            let stage = race_kdur_staged(start, kdur, tcp, |r: &ResultType<()>| r.is_ok())
                .await
                .unwrap();
            let RelayChoice::Kdur(stage) = stage else {
                panic!("unexpected TCP success")
            };
            assert_eq!(stage.tcp.is_some(), ready_ms < 220);
            if ready_ms < 200 {
                assert!(dialed.try_recv().is_err(), "fast KDOK opened TCP");
            }
            if let Some(tcp) = stage.tcp {
                let commit = async {
                    time::sleep_until(start + Duration::from_millis(250)).await;
                    Ok("KDAC")
                };
                let choice = race_kdur(stage.started, commit, tcp, |r| r.is_ok()).await;
                assert!(matches!(choice, Ok(RelayChoice::Kdur("KDAC"))));
            }
            assert_eq!(dialed.await.unwrap(), Duration::from_millis(200));
        }
    }

    #[cfg_attr(feature = "headless", tokio::test)]
    #[cfg_attr(not(feature = "headless"), tokio::test(start_paused = true))]
    async fn paired_host_limits_kcp_only_with_a_working_tcp_fallback() {
        for (tcp_ok, commit_ms, expected_ms) in [
            (true, 320, 320),
            (true, 2_000, 1_720),
            (false, 2_000, 2_000),
        ] {
            let start = Instant::now();
            let (paired, waiting) = oneshot::channel();
            let kdur = async {
                time::sleep(Duration::from_millis(150)).await;
                paired.send(()).unwrap();
                time::sleep(Duration::from_millis(commit_ms - 150)).await;
                Ok(())
            };
            let (guard, mut dropped) = oneshot::channel::<()>();
            let tcp = async {
                time::sleep(Duration::from_millis(20)).await;
                if !tcp_ok {
                    bail!("TCP unavailable");
                }
                Ok(guard)
            };
            let choice = race_host(start, false, async { Ok(()) }, kdur, waiting, tcp)
                .await
                .unwrap();
            assert_race_time(start, expected_ms);
            match choice {
                RelayChoice::Kdur(()) => {
                    assert_eq!(expected_ms, commit_ms);
                    assert!(matches!(
                        dropped.try_recv(),
                        Err(oneshot::error::TryRecvError::Closed)
                    ));
                }
                RelayChoice::Tcp(guard) => {
                    assert_eq!(expected_ms, 1_720);
                    guard.send(()).unwrap();
                    dropped.await.unwrap();
                }
            }
        }
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Handshake {
        Commit,
        Abandon,
        HostTimeout,
        LostCommit,
        LostFirstAck,
    }

    #[tokio::test]
    async fn encrypted_kcp_roundtrip_and_close_over_kdur_packets() {
        exercise_handshake(Handshake::Commit).await;
    }

    #[tokio::test]
    async fn first_kdac_loss_retransmits_before_encrypted_framing() {
        exercise_handshake(Handshake::LostFirstAck).await;
    }

    #[tokio::test]
    async fn abandoning_pending_client_wakes_host_without_kdgo() {
        exercise_handshake(Handshake::Abandon).await;
    }

    #[tokio::test]
    async fn delayed_syn_and_host_accept_timeout_never_make_client_ready() {
        exercise_handshake(Handshake::HostTimeout).await;
    }

    #[tokio::test]
    async fn lost_kdgo_keeps_both_endpoints_on_tcp_without_kdac() {
        exercise_handshake(Handshake::LostCommit).await;
    }

    async fn lost_commit_fallback(client: KdurPending, host: KdurPending) {
        let start = Instant::now();
        let (mut local, remote) = tokio::io::duplex(128);
        let (paired, waiting) = oneshot::channel();
        let host = async {
            let choice = race_host(
                start,
                false,
                async { Ok(()) },
                async {
                    paired.send(()).unwrap();
                    host.prepare_host().await
                },
                waiting,
                async { Ok(remote) },
            )
            .await
            .unwrap();
            let RelayChoice::Tcp(mut tcp) = choice else {
                panic!("host committed without KDGO")
            };
            assert!(start.elapsed() >= KCP_PAIR_GRACE);
            tcp.write_all(b"SignedId").await.unwrap();
        };

        let controller = async {
            let (dialed, in_flight) = oneshot::channel();
            let tcp = Box::pin(async {
                dialed.send(()).unwrap();
                let mut frame = [0; 8];
                local.read_exact(&mut frame).await?;
                Ok(frame)
            });
            let prepare = async {
                // Make sure the original TCP leg is already in flight at KDOK.
                in_flight.await.unwrap();
                client.prepare_client().await
            };
            let staged = race_kdur_staged(start, prepare, tcp, |r| r.is_ok())
                .await
                .unwrap();
            let RelayChoice::Kdur(staged) = staged else {
                panic!("TCP won before KDOK")
            };
            // Retain a reference to check that CLOSE wakes the KDAC read even
            // when the TCP frame wins before the reset arrives.
            let commit = staged.pending.commit_client();
            tokio::pin!(commit);
            let mut reset = false;
            let kdur = async {
                let result = commit.as_mut().await;
                assert!(result.is_err(), "client committed without KDAC");
                reset = true;
                result
            };
            let choice = race_kdur(staged.started, kdur, staged.tcp.unwrap(), |r| r.is_ok()).await;
            assert!(matches!(choice, Ok(RelayChoice::Tcp(frame)) if &frame == b"SignedId"));
            if !reset {
                assert!(time::timeout(Duration::from_secs(1), commit)
                    .await
                    .unwrap()
                    .is_err());
            }
        };
        tokio::join!(host, controller);
    }

    async fn exercise_handshake(case: Handshake) {
        // Drive the same endpoint, framing and direction-specific keys without
        // depending on a socket or a running relay.
        let (mut client, mut host) = tokio::join!(new_endpoint(), new_endpoint());
        let (stop, mut stopped) = oneshot::channel();
        let (host_stop, mut host_stopped) = oneshot::channel();
        let mut packets = client.output_receiver().unwrap();
        let mut replies = host.output_receiver().unwrap();
        let host_input = host.input_sender();
        let client_input = client.input_sender();
        let client_tag = random_bytes::<8>().unwrap();
        let host_tag = random_bytes::<8>().unwrap();
        let forward = async move {
            let mut reset = None;
            let mut client_reset = None;
            let mut dropped_commit = false;
            let mut ack_count = 0;
            loop {
                let (packet, tag, input) = tokio::select! {
                    biased;
                    _ = &mut stopped => {
                        if case == Handshake::LostFirstAck {
                            assert!(ack_count >= 2, "KDAC was not retransmitted");
                        }
                        let close = outbound(CLOSE, ID, &client_tag);
                        assert!(matches!(parse(&close[..13], ID), Some(Incoming::Close)));
                        host_input.send(reset.unwrap()).await.unwrap();
                        return;
                    }
                    _ = &mut host_stopped => {
                        if case == Handshake::LostCommit {
                            assert!(dropped_commit, "client never received KDOK");
                        }
                        client_input.send(client_reset.unwrap()).await.unwrap();
                        return;
                    }
                    Some(packet) = packets.recv() => {
                        if packet.header().is_syn() {
                            client_reset = Some(reset_packet(packet.header()));
                            if case == Handshake::HostTimeout {
                                time::sleep(Duration::from_millis(20)).await;
                            }
                        } else if case == Handshake::HostTimeout {
                            // Lose the final ACK: connect succeeds but accept cannot.
                            continue;
                        }
                        (packet, &client_tag, &host_input)
                    }
                    Some(packet) = replies.recv() => {
                        if packet.header().is_syn() {
                            reset = Some(reset_packet(packet.header()));
                        }
                        (packet, &host_tag, &client_input)
                    }
                };
                let packet = packet.inner();
                if case == Handshake::LostFirstAck
                    && tag == &host_tag
                    && packet.windows(4).any(|b| b == KCP_ACK_HOST)
                {
                    ack_count += 1;
                    if ack_count == 1 {
                        continue;
                    }
                }
                if case == Handshake::LostCommit
                    && tag == &client_tag
                    && packet.windows(4).any(|b| b == KCP_COMMIT_CLIENT)
                {
                    dropped_commit = true;
                    continue;
                }
                let mut data = outbound(DATA, ID, tag).to_vec();
                data.extend_from_slice(&packet);
                assert_eq!(&data[13..21], tag);
                data.drain(13..21);
                let Some(Incoming::Data(bytes)) = parse(&data, ID) else {
                    panic!("invalid DATA")
                };
                input.send(BytesMut::from(bytes).into()).await.unwrap();
            }
        };
        let exchange = async move {
            let a = client
                .connect(KCP_TIMEOUT, 0, 0, Bytes::new())
                .await
                .unwrap();
            let client = KdurPending {
                stream: stream::KcpStream::new(&client, a).unwrap(),
                local_addr: None,
                guard: KcpStreamHandle::from_parts(client, a, stop),
            };
            if case == Handshake::HostTimeout {
                assert!(time::timeout(Duration::from_millis(30), host.accept())
                    .await
                    .is_err());
                let prepare = client.prepare_client();
                tokio::pin!(prepare);
                assert!(hbb_common::futures::poll!(prepare.as_mut()).is_pending());
                host_stop.send(()).unwrap();
                assert!(prepare.await.is_err());
                return;
            }
            let b = host.accept().await.unwrap();
            let host = KdurPending {
                stream: stream::KcpStream::new(&host, b).unwrap(),
                local_addr: None,
                guard: KcpStreamHandle::from_parts(host, b, host_stop),
            };
            if case == Handshake::LostCommit {
                lost_commit_fallback(client, host).await;
                return;
            }
            if case == Handshake::Abandon {
                let abandon = async {
                    let pending = client.prepare_client().await.unwrap();
                    // A sibling WebRTC or direct branch took the connection.
                    drop(pending);
                };
                let ((), host) = tokio::join!(abandon, host.prepare_host());
                assert!(host.is_err(), "host committed without KDGO");
                return;
            }
            let accept = async { host.prepare_host().await.unwrap().acknowledge_host().await };
            let connect = async { client.prepare_client().await.unwrap().commit_client().await };
            let (client, host) = tokio::join!(connect, accept);
            let (mut tx, guard) = client.unwrap();
            let (mut rx, _host_guard) = host.unwrap();
            let key = sodiumoxide::crypto::secretbox::gen_key();
            let transcript = hbb_common::tcp::KxTranscript {
                initiator_pk: &[1; 32],
                responder_pk: &[2; 32],
                advertised: 1,
                picked: 1,
            };
            tx.set_negotiated_key(key.clone(), true, &transcript)
                .unwrap();
            rx.set_negotiated_key(key, false, &transcript).unwrap();
            let body = vec![7; 8192];
            tx.send_raw(body.clone()).await.unwrap();
            assert_eq!(rx.next().await.unwrap().unwrap(), body);
            rx.send_raw(b"reply".to_vec()).await.unwrap();
            assert_eq!(&tx.next().await.unwrap().unwrap()[..], b"reply");
            drop(guard);
            assert!(matches!(rx.next().await, None | Some(Err(_))));
        };
        time::timeout(Duration::from_secs(5), async {
            tokio::join!(forward, exchange);
        })
        .await
        .expect("in-memory KDUR roundtrip stalled");
    }

    #[tokio::test]
    async fn rebind_sends_tagged_empty_data_from_a_fresh_port() {
        let relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = relay.local_addr().unwrap();
        let mut session = Registration {
            socket: bind(addr).await.unwrap(),
            relay: addr,
            session_id: ID,
            tag: *b"abcdefgh",
            init_packet: None,
        };
        let original = session.socket.local_addr().unwrap().port();
        session.rebind().await.unwrap();
        let mut buf = [0; 64];
        let (len, from) = time::timeout(Duration::from_secs(1), relay.recv_from(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert_ne!(from.port(), original);
        assert_eq!(from.port(), session.socket.local_addr().unwrap().port());
        assert_eq!(len, 21);
        assert_eq!(
            &buf[..len],
            b"KDUR\x14\x01\x02\x03\x04\x05\x06\x07\x08abcdefgh"
        );
    }

    #[tokio::test]
    async fn loopback_reordered_syn_framed_roundtrip_and_remote_close() {
        loopback_roundtrip_and_close(false, false).await;
    }

    #[tokio::test]
    async fn dropping_host_guard_closes_client_stream() {
        loopback_roundtrip_and_close(true, false).await;
    }

    #[tokio::test]
    async fn loopback_dropped_kdgo_retransmissions_fall_back_to_tcp() {
        loopback_roundtrip_and_close(true, true).await;
    }

    async fn loopback_roundtrip_and_close(close_host: bool, lose_commit: bool) {
        time::timeout(Duration::from_secs(5), async {
            let relay = UdpSocket::bind("127.0.0.1:0").await.unwrap();
            let addr = relay.local_addr().unwrap();
            let mut buf = [0; 2048];
            let host = Registration::register(addr, "pair", "");
            tokio::pin!(host);
            let (n, host_addr) = tokio::select! {
                _ = &mut host => panic!("host paired before REGISTERED"),
                result = relay.recv_from(&mut buf) => result.unwrap(),
            };
            assert_eq!(&buf[..5], b"KDUR\x12");
            assert_eq!(&buf[21..n], b"\x00\x04pair\x00\x00");
            let host_tag = buf[5..13].to_vec();
            relay
                .send_to(&[&header(REGISTERED, ID)[..], &[0]].concat(), host_addr)
                .await
                .unwrap();
            // The host receives no peer-ready notification. Its only evidence of
            // pairing is the controller's first DATA carrying the KCP SYN.
            let forward = tokio::spawn(async move {
                let mut client = None;
                let mut dropped_commit = false;
                loop {
                    let (n, from) = relay.recv_from(&mut buf).await.unwrap();
                    assert_eq!(&buf[..4], b"KDUR");
                    if buf[4] == REGISTER {
                        if from != host_addr {
                            assert_eq!(&buf[21..n], b"\x00\x04pair\x00\x00");
                            client = Some((from, buf[5..13].to_vec()));
                            relay
                                .send_to(&[&header(REGISTERED, ID)[..], &[1]].concat(), from)
                                .await
                                .unwrap();
                        }
                        continue;
                    }
                    let (client_addr, client_tag) = client.as_ref().unwrap();
                    let (to, tag) = if from == host_addr {
                        (*client_addr, &host_tag)
                    } else {
                        assert_eq!(from, *client_addr);
                        (host_addr, client_tag)
                    };
                    assert_eq!(&buf[5..13], &ID.to_be_bytes());
                    assert_eq!(&buf[13..21], tag.as_slice());
                    if buf[4] == CLOSE {
                        assert_eq!(n, 21);
                        assert_eq!(from == host_addr, close_host);
                        assert_eq!(dropped_commit, lose_commit);
                        relay.send_to(&buf[..13], to).await.unwrap();
                        break;
                    }
                    assert_eq!(buf[4], DATA);
                    if lose_commit
                        && from == *client_addr
                        && buf[OUT_HEADER..n]
                            .windows(4)
                            .any(|b| b == KCP_COMMIT_CLIENT)
                    {
                        dropped_commit = true;
                        continue;
                    }
                    assert!(n <= OUT_HEADER + 1300 + size_of::<KcpPacketHeader>());
                    buf.copy_within(21..n, 13);
                    relay.send_to(&buf[..n - 8], to).await.unwrap();
                }
            });
            let (host, client) = tokio::join!(
                async { host.await.unwrap().open(true).await.unwrap() },
                async {
                    Registration::register(addr, "pair", "")
                        .await
                        .unwrap()
                        .open(false)
                        .await
                        .unwrap()
                },
            );
            if lose_commit {
                lost_commit_fallback(client, host).await;
                forward.await.unwrap();
                return;
            }
            let accept = async { host.prepare_host().await.unwrap().acknowledge_host().await };
            let connect = async { client.prepare_client().await.unwrap().commit_client().await };
            let (host, client) = tokio::join!(accept, connect);
            let (mut host, host_guard) = host.unwrap();
            let (mut client, client_guard) = client.unwrap();
            let payload = Bytes::from(vec![42; 8192]);
            client.send_bytes(payload.clone()).await.unwrap();
            assert_eq!(host.next().await.unwrap().unwrap(), payload);
            host.send_bytes(Bytes::from_static(b"reply")).await.unwrap();
            assert_eq!(&client.next().await.unwrap().unwrap()[..], b"reply");
            let remote = if close_host {
                drop(host_guard);
                &mut client
            } else {
                drop(client_guard);
                &mut host
            };
            let closed = time::timeout(Duration::from_secs(1), async {
                forward.await.unwrap();
                remote.next().await
            })
            .await
            .expect("KDUR CLOSE did not wake the remote reader");
            assert!(matches!(closed, None | Some(Err(_))));
        })
        .await
        .expect("KDUR loopback handshake or shutdown hung");
    }
}

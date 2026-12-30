//! KDUR v1 carries one KCP endpoint per relay registration. Authentication and
//! encryption use the same framed stream as a punched KCP connection.
// This module is shared by the client and a separately compiled host-only crate.
#![allow(unknown_lints, unexpected_cfgs)]

use hbb_common::{
    anyhow::{anyhow, bail},
    bytes::{Bytes, BytesMut},
    config::{use_ws, Config, CONNECT_TIMEOUT, RELAY_PORT},
    futures::future::select_ok,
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
const KCP_READY_HOST: &[u8; 4] = b"KDOK";
const KCP_COMMIT_CLIENT: &[u8; 4] = b"KDGO";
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

async fn ping(target: &str) -> ResultType<SocketAddr> {
    let mut addrs = lookup_host(target).await?;
    let addr = addrs
        .next()
        .ok_or_else(|| anyhow!("No UDP relay address"))?;
    let retry_addr = addrs
        .find(|a| a.is_ipv4() != addr.is_ipv4())
        .unwrap_or(addr);
    let nonce = u64::from_be_bytes(random_bytes()?);
    let ping = header(PING, nonce);
    let pong = header(PONG, nonce);
    let attempt = |addr, retry| async move {
        if retry {
            time::sleep(Duration::from_millis(100)).await;
        }
        let socket = bind(addr).await?;
        socket.send_to(&ping, addr).await?;
        let mut buf = [0; IN_HEADER + 1];
        loop {
            let (len, from) = socket.recv_from(&mut buf).await?;
            if from == addr && buf[..len] == pong {
                return Ok::<_, io::Error>(addr);
            }
        }
    };
    let (working, _) = select_ok([
        Box::pin(attempt(addr, false)),
        Box::pin(attempt(retry_addr, true)),
    ])
    .await?;
    Ok(working)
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

    async fn run(self, ping: impl Future<Output = ResultType<SocketAddr>>) -> Option<SocketAddr> {
        let addr = match time::timeout(PROBE_TIMEOUT, ping).await {
            Ok(Ok(addr)) => Some(addr),
            Ok(Err(e)) => {
                // A failed bind/DNS lookup is not evidence that the relay lacks KDUR.
                log::trace!("KDUR probe failed: {e}");
                return None;
            }
            Err(_) => None,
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
        return probe.run(ping(&key.0)).await;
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

fn spawn_probe(key: ProbeKey, ping: impl Future<Output = ResultType<SocketAddr>> + Send + 'static) {
    if let Some(probe) = Probe::begin(key) {
        tokio::spawn(probe.run(ping));
    }
}

pub fn warm_probe_in_background(relay_server: &str, network_fp: Option<&str>) {
    if !disabled(relay_server) {
        let key = probe_key(relay_server, network_fp);
        let target = key.0.clone();
        spawn_probe(key, async move { ping(&target).await });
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

/// The client starts the stagger immediately. The host starts it after signaling.
/// Only the client can choose TCP. On the host a TCP EOF may precede an in-flight KDGO.
pub(crate) async fn race_kdur<K, T, E>(
    kdur: impl Future<Output = ResultType<K>>,
    signal: impl Future<Output = Result<(), E>>,
    tcp: impl Future<Output = T>,
    tcp_decides: impl FnOnce(&T) -> bool,
) -> Result<RelayChoice<K, T>, E> {
    tokio::pin!(kdur, signal, tcp);
    let result = tokio::select! {
        biased;
        result = &mut kdur => {
            signal.await?;
            result
        }
        sent = &mut signal => {
            sent?;
            tokio::select! {
                biased;
                result = &mut kdur => result,
                value = async {
                    time::sleep(Duration::from_millis(KDUR_TCP_STAGGER_MS)).await;
                    tcp.as_mut().await
                } => {
                    if !tcp_decides(&value) {
                        if let Ok(ready) = kdur.await {
                            return Ok(RelayChoice::Kdur(ready));
                        }
                    }
                    return Ok(RelayChoice::Tcp(value));
                }
            }
        }
    };
    match result {
        Ok(ready) => Ok(RelayChoice::Kdur(ready)),
        Err(e) => {
            log::trace!("KDUR unavailable, continuing on TCP: {e}");
            Ok(RelayChoice::Tcp(tcp.await))
        }
    }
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
// RustDesk framing codec. Dropping the guard sends CLOSE without committing.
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
    pub(crate) async fn commit(mut self) -> ResultType<(Stream, KcpStreamHandle)> {
        time::timeout(KCP_TIMEOUT, self.send_marker(KCP_COMMIT_CLIENT)).await??;
        Ok(self.into_framed())
    }

    async fn establish_host(mut self) -> ResultType<(Stream, KcpStreamHandle)> {
        self.send_marker(KCP_READY_HOST).await?;
        self.expect_marker(KCP_COMMIT_CLIENT).await?;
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

pub(crate) async fn establish_host(
    relay: &str,
    uuid: &str,
    key: &str,
) -> ResultType<(Stream, KcpStreamHandle)> {
    time::timeout(KCP_TIMEOUT, async {
        register_cached(relay, uuid, key, None)
            .await?
            .open(true)
            .await?
            .establish_host()
            .await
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
        spawn_probe(key.clone(), async move {
            time::sleep(Duration::from_millis(220)).await;
            Ok(addr)
        });
        // A cold connection starts TCP immediately, even during a warmup.
        assert!(!use_kdur(&key.0, Some(&key.1)));
        let (duplicate, mut polled) = oneshot::channel();
        spawn_probe(key.clone(), async move {
            let _ = duplicate.send(());
            Ok(addr)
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
        let silent = || {
            Probe::begin(key.clone())
                .unwrap()
                .run(std::future::pending())
        };
        assert!(time::timeout(Duration::from_millis(200), silent())
            .await
            .is_err());
        assert_eq!(cached_address(&key), None);
        let start = Instant::now();
        assert_eq!(silent().await, None);
        assert_eq!(start.elapsed(), Duration::from_millis(250));
        assert_eq!(cached_address(&key), Some(None));
    }

    #[tokio::test]
    async fn stale_probe_cannot_publish_or_remove_a_new_network_probe() {
        let _permit = CACHE_TEST.acquire().await.unwrap();
        let key = probe_key("epoch-only.test", Some("epoch-handoff"));
        let old = Probe::begin(key.clone()).unwrap();
        clear_probe_cache();
        let new = Probe::begin(key.clone()).unwrap();
        assert_eq!(
            old.run(async { Ok("127.0.0.1:21117".parse().unwrap()) })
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
            Registration::register(addr, "id", ""),
            std::future::ready(Ok::<_, ()>(())),
            std::future::ready(()),
            |_| true,
        );
        let (session, ()) = time::timeout(Duration::from_secs(2), async {
            tokio::join!(paired, legacy)
        })
        .await
        .unwrap();
        assert!(matches!(session, Ok(RelayChoice::Tcp(()))));
    }

    #[cfg(not(feature = "headless"))]
    #[tokio::test(start_paused = true)]
    async fn signaling_and_pairing_run_concurrently_before_the_tcp_stagger() {
        let (tx, rx) = oneshot::channel();
        let register = async {
            tx.send(()).unwrap();
            Ok("paired")
        };
        let signal = async {
            rx.await.unwrap();
            time::sleep(Duration::from_millis(220)).await;
            Ok::<_, ()>(())
        };
        let choice = race_kdur(
            register,
            signal,
            async { panic!("unnecessary TCP") },
            |_| true,
        )
        .await;
        assert!(matches!(choice, Ok(RelayChoice::Kdur("paired"))));

        let (guard, dropped) = oneshot::channel::<()>();
        let refused = race_kdur(
            std::future::ready(Ok(guard)),
            async {
                tokio::task::yield_now().await;
                Err("refused")
            },
            std::future::ready(()),
            |_| true,
        )
        .await;
        assert!(matches!(refused, Err("refused")));
        assert!(dropped.await.is_err());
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
            };
            let choice = race_kdur(kdur, std::future::ready(Ok::<_, ()>(())), tcp, |_| true)
                .await
                .unwrap();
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
    async fn host_tcp_eof_before_inflight_kdgo_does_not_cancel_kdur() {
        let kdur = async {
            time::sleep(Duration::from_millis(320)).await;
            Ok(())
        };
        let choice = race_kdur(
            kdur,
            std::future::ready(Ok::<_, ()>(())),
            std::future::ready(()),
            |_| false,
        )
        .await;
        assert!(matches!(choice, Ok(RelayChoice::Kdur(()))));
    }

    #[derive(Clone, Copy, PartialEq)]
    enum Handshake {
        Commit,
        Abandon,
        HostTimeout,
    }

    #[tokio::test]
    async fn encrypted_kcp_roundtrip_and_close_over_kdur_packets() {
        exercise_handshake(Handshake::Commit).await;
    }

    #[tokio::test]
    async fn abandoning_pending_client_wakes_host_without_kdgo() {
        exercise_handshake(Handshake::Abandon).await;
    }

    #[tokio::test]
    async fn delayed_syn_and_host_accept_timeout_never_make_client_ready() {
        exercise_handshake(Handshake::HostTimeout).await;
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
            loop {
                let (packet, tag, input) = tokio::select! {
                    biased;
                    _ = &mut stopped => {
                        let close = outbound(CLOSE, ID, &client_tag);
                        assert!(matches!(parse(&close[..13], ID), Some(Incoming::Close)));
                        host_input.send(reset.unwrap()).await.unwrap();
                        return;
                    }
                    _ = &mut host_stopped => {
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
                let mut data = outbound(DATA, ID, tag).to_vec();
                data.extend_from_slice(&packet.inner());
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
            let prepare = async {
                let pending = client.prepare_client().await.unwrap();
                if case == Handshake::Abandon {
                    drop(pending);
                    None
                } else {
                    Some(pending.commit().await.unwrap())
                }
            };
            let (client, host) = tokio::join!(prepare, host.establish_host());
            if case == Handshake::Abandon {
                assert!(host.is_err(), "host committed without KDGO");
                return;
            }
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
        loopback_roundtrip_and_close(false).await;
    }

    #[tokio::test]
    async fn dropping_host_guard_closes_client_stream() {
        loopback_roundtrip_and_close(true).await;
    }

    async fn loopback_roundtrip_and_close(close_host: bool) {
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
                        relay.send_to(&buf[..13], to).await.unwrap();
                        break;
                    }
                    assert_eq!(buf[4], DATA);
                    assert!(n <= OUT_HEADER + 1300 + size_of::<KcpPacketHeader>());
                    buf.copy_within(21..n, 13);
                    relay.send_to(&buf[..n - 8], to).await.unwrap();
                }
            });
            let (host, client) = tokio::join!(
                async {
                    host.await
                        .unwrap()
                        .open(true)
                        .await
                        .unwrap()
                        .establish_host()
                        .await
                        .unwrap()
                },
                async {
                    Registration::register(addr, "pair", "")
                        .await
                        .unwrap()
                        .open(false)
                        .await
                        .unwrap()
                        .prepare_client()
                        .await
                        .unwrap()
                        .commit()
                        .await
                        .unwrap()
                },
            );
            let (mut host, host_guard) = host;
            let (mut client, client_guard) = client;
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

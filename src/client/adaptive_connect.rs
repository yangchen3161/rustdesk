#![cfg_attr(
    not(any(target_os = "android", target_os = "ios", test)),
    allow(dead_code)
)]

#[cfg(any(target_os = "android", target_os = "ios"))]
use base::config::keys;
use hbb_common::{
    config::{Config, LocalConfig},
    futures::FutureExt,
    rendezvous_proto::NatType,
    tokio::{
        self,
        sync::oneshot,
        time::{Duration, Instant},
    },
    webrtc::WebRTCStream,
    websocket::is_ws_endpoint,
    ResultType,
};
#[cfg(any(target_os = "android", target_os = "ios"))]
use hbb_common::tokio::sync::Mutex as TokioMutex;
use serde::{Deserialize, Serialize};
#[cfg(any(target_os = "android", target_os = "ios"))]
use std::collections::HashMap;
use std::{
    future::Future,
    net::IpAddr,
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const ADAPTIVE_ROUTE_CACHE_KEY: &str = "mobile-adaptive-route-cache";
pub(crate) const DESKTOP_ADAPTIVE_ROUTE_CACHE_KEY: &str = "desktop-adaptive-route-cache";
pub(crate) const ADAPTIVE_RECOVERY_RELAY_FLUTTER_KEY: &str = "mobile-adaptive-recovery-relay";
pub(crate) const MOBILE_ICE_SERVERS_BACKUP_KEY: &str = "mobile-full-ice-servers-backup";
pub(crate) const MAX_ADAPTIVE_ROUTE_RECORDS: usize = 32;
pub(crate) const ADAPTIVE_ROUTE_TTL_SECS: u64 = 24 * 60 * 60;
pub(crate) const RELAY_ONLY_PROBE_COOLDOWN_SECS: u64 = 15 * 60;
pub(crate) const RELAY_ONLY_PROBE_COOLDOWN_MAX_SECS: u64 = 60 * 60;

pub(crate) const COLD_RELAY_FIRST_MS: u64 = 150;
pub(crate) const DESKTOP_COLD_RELAY_FIRST_MS: u64 = 200;
pub(crate) const FAST_DIRECT_WINDOW_MS: u64 = 1_200;
pub(crate) const WSS_FAILOVER_STAGGER_MS: u64 = 1_200;

pub(crate) const TURN_ACTIVATION_HIGH_RTT_MS: u32 = 250;
pub(crate) const TURN_ACTIVATION_CONSECUTIVE_SAMPLES: u8 = 3;
pub(crate) const TURN_PREFERENCE_TTL_SECS: u64 = 10 * 60;

pub(crate) fn current_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Agile mobile backoff for `PunchHoleRequest` attempts (800ms / 1500ms / 3000ms).
#[inline]
pub(crate) fn mobile_punch_hole_attempt_timeout_ms(attempt: usize) -> u64 {
    match attempt {
        1 => 800,
        2 => 1_500,
        _ => 3_000,
    }
}

/// Agile mobile backoff for `RequestRelay` attempts (2000ms / 4000ms / CONNECT_TIMEOUT).
#[inline]
pub(crate) fn mobile_request_relay_attempt_timeout_ms(
    attempt: usize,
    connect_timeout_ms: u64,
) -> u64 {
    match attempt {
        1 => 2_000u64.min(connect_timeout_ms),
        2 => 4_000u64.min(connect_timeout_ms),
        _ => connect_timeout_ms,
    }
}

pub(crate) fn mobile_request_relay_native_wait_ms(
    attempt_timeout_ms: u64,
    can_failover_to_wss: bool,
) -> u64 {
    if can_failover_to_wss {
        attempt_timeout_ms.min(WSS_FAILOVER_STAGGER_MS)
    } else {
        attempt_timeout_ms
    }
}

/// Bounds a mobile direct TCP/UDP/IPv6/WebRTC punch attempt to the adaptive window
/// (`150ms` in `ColdRelayFirst`, `1200ms` in `KnownDirect`) whenever a relay server is
/// available, so a silently-dropped peer IP never stalls 4.5s before falling back.
#[inline]
pub(crate) fn mobile_direct_attempt_timeout_ms(
    computed_timeout_ms: u64,
    adaptive_window_ms: u64,
    has_relay_server: bool,
) -> u64 {
    if !has_relay_server || adaptive_window_ms == 0 {
        return computed_timeout_ms;
    }
    computed_timeout_ms.min(adaptive_window_ms)
}

/// Whether native rendezvous `KeyExchange` (`secure_tcp` / `secure_tcp_required`) should run
/// on this socket. When automatic mobile WSS-443 fallback was used, global `use_ws()` stays
/// false, yet the socket is already TLS-encrypted `wss://` and `hbbs` does NOT send a native
/// `KeyExchange` frame — attempting one would deadlock.
#[inline]
pub(crate) fn should_run_native_rendezvous_key_exchange(
    already_use_ws: bool,
    socket_used_wss_fallback: bool,
) -> bool {
    !already_use_ws && !socket_used_wss_fallback
}

/// Bounds the combined `punch_udp` + `KcpStream::connect` budget on mobile when an
/// adaptive race window (`150ms` / `1200ms`) applies with a relay server available, so
/// `punch_udp`'s internal 3-second deadline cannot outrun the adaptive fallback budget.
#[inline]
pub(crate) fn mobile_udp_nat_connect_total_budget_ms(
    ms_timeout: u64,
    bounded_adaptive_window: bool,
) -> Option<u64> {
    if bounded_adaptive_window && ms_timeout > 0 {
        Some(ms_timeout)
    } else {
        None
    }
}

/// Whether an error from `secure_tcp` / `secure_tcp_required` represents a cryptographic
/// or rendezvous identity authentication failure (signature mismatch, invalid public key,
/// malformed signed key-exchange parameters). We MUST NEVER fail over to WSS-443 on an
/// authentication failure — only on transport/IO/timeout/EOF errors.
pub(crate) fn is_rendezvous_auth_error_msg(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    [
        "signature mismatch",
        "invalid key exchange",
        "wrong their public length",
        "invalid public key",
        "signed key exchange parameters",
        "does not match its signature",
        "handshake failed",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

/// Typed marker attached ONLY to genuine rendezvous signature/key verification errors
/// originating from `rendezvous_key_exchange` or `secure_tcp`. Using a typed error in
/// `race_transports_prefer_webrtc` ensures untyped peer/transport errors (such as
/// `PunchHoleResponse.other_failure` containing `"handshake failed"`) never cancel a
/// healthy sibling leg.
#[derive(Debug)]
pub(crate) struct RendezvousAuthError(pub(crate) String);

impl std::fmt::Display for RendezvousAuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for RendezvousAuthError {}

#[inline]
pub(crate) fn wrap_rendezvous_auth_error(
    err: hbb_common::anyhow::Error,
) -> hbb_common::anyhow::Error {
    hbb_common::anyhow::Error::new(RendezvousAuthError(format!("{:#}", err)))
}

#[inline]
pub(crate) fn is_typed_rendezvous_auth_error(err: &hbb_common::anyhow::Error) -> bool {
    err.chain().any(|cause| cause.is::<RendezvousAuthError>())
}

#[inline]
pub(crate) fn should_failover_to_wss_on_key_exchange_error(
    err: &hbb_common::anyhow::Error,
) -> bool {
    !is_rendezvous_auth_error_msg(&format!("{:#}", err))
}

/// Whether an E2E `secure_connection` error is an identity/MITM authentication error
/// rather than a transport drop/timeout on `hbbr:21117`.
#[cfg_attr(not(test), allow(dead_code))]
pub(crate) fn is_e2e_identity_error_msg(msg: &str) -> bool {
    let lower = msg.to_ascii_lowercase();
    [
        "possible mitm",
        "signature mismatch",
        "invalid public key",
        "id mismatch",
        "not bound to peer identity",
        "refusing unbound channel",
        "handshake failed",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

/// Only a native relay connection can race the alternative WSS endpoint.
pub(crate) fn relay_wss_eligible(
    stream_type: &str,
    relay_server: &str,
    allow_websocket_opt: &str,
    already_use_ws: bool,
    is_proxy: bool,
) -> bool {
    stream_type == "Relay"
        && wss_443_fallback_url(
            relay_server,
            true,
            allow_websocket_opt,
            already_use_ws,
            is_proxy,
        )
        .is_some()
}

pub(crate) fn terminal_handshake_error(err: &hbb_common::anyhow::Error) -> bool {
    is_typed_rendezvous_auth_error(err)
        || err
            .chain()
            .any(|cause| cause.is::<super::PeerIdentityError>())
}

/// The stagger is a deadline to start a second attempt, never a deadline to
/// discard a live TCP connection. A received frame disarms the stagger.
pub(crate) async fn secure_relay_with_wss_failover<T>(
    native: impl Future<Output = ResultType<T>>,
    first_frame: oneshot::Receiver<()>,
    wss: impl Future<Output = ResultType<T>>,
) -> ResultType<T> {
    // A keyless connection can drop the sender without reporting a SignedId.
    let first_frame = first_frame.fuse();
    tokio::pin!(native, first_frame, wss);
    let result = tokio::select! {
        biased;
        result = &mut native => result,
        Ok(()) = &mut first_frame => native.as_mut().await,
        _ = tokio::time::sleep(Duration::from_millis(WSS_FAILOVER_STAGGER_MS)) => {
            tokio::select! {
                biased;
                result = &mut native => result,
                Ok(()) = &mut first_frame => native.as_mut().await,
                result = &mut wss => return match result {
                    Err(e) if !terminal_handshake_error(&e) => native.await,
                    other => other,
                },
            }
        }
    };
    match result {
        Err(e) if !terminal_handshake_error(&e) => wss.await,
        other => other,
    }
}

/// Whether a mobile rendezvous attempt that connected over native TCP should fail over once
/// to WSS-443 because a middlebox accepted TCP SYN and then dropped/reset signaling frames.
#[inline]
pub(crate) fn should_fallback_to_wss_after_signaling_failure(
    has_wss_url: bool,
    already_used_wss: bool,
    send_or_early_eof: bool,
    attempts_without_reply: usize,
) -> bool {
    has_wss_url && !already_used_wss && (send_or_early_eof || attempts_without_reply >= 2)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum AdaptiveRoute {
    Direct,
    RelayOnly,
}

/// Back off direct retries for consecutive relay outcomes on this network.
#[inline]
pub(crate) fn relay_only_probe_cooldown_secs(consecutive_failures: u8) -> u64 {
    let shift = consecutive_failures.saturating_sub(1).min(2) as u32;
    RELAY_ONLY_PROBE_COOLDOWN_SECS
        .saturating_mul(1u64 << shift)
        .min(RELAY_ONLY_PROBE_COOLDOWN_MAX_SECS)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct AdaptiveRouteRecord {
    pub peer: String,
    pub network_fp: String,
    pub route: AdaptiveRoute,
    pub relay_rtt_ms: Option<u32>,
    pub direct_rtt_ms: Option<u32>,
    pub updated_epoch_secs: u64,
    pub probe_cooldown_until_secs: u64,
    #[serde(default)]
    pub consecutive_relay_only_probes: u8,
}

impl AdaptiveRouteRecord {
    pub(crate) fn is_fresh(&self, now_epoch_secs: u64) -> bool {
        now_epoch_secs >= self.updated_epoch_secs
            && now_epoch_secs.saturating_sub(self.updated_epoch_secs) <= ADAPTIVE_ROUTE_TTL_SECS
    }

    pub(crate) fn is_probe_in_cooldown(&self, now_epoch_secs: u64) -> bool {
        now_epoch_secs < self.probe_cooldown_until_secs
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct AdaptiveRouteCache {
    pub records: Vec<AdaptiveRouteRecord>,
}

impl AdaptiveRouteCache {
    pub(crate) fn from_json(raw: &str) -> Self {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Self::default();
        }
        serde_json::from_str::<Self>(trimmed).unwrap_or_default()
    }

    pub(crate) fn to_json(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }

    pub(crate) fn load_from_local_config() -> Self {
        Self::from_json(&LocalConfig::get_option(ADAPTIVE_ROUTE_CACHE_KEY))
    }

    pub(crate) fn save_to_local_config(&self) {
        LocalConfig::set_option(ADAPTIVE_ROUTE_CACHE_KEY.to_owned(), self.to_json());
    }

    pub(crate) fn load_desktop_from_local_config() -> Self {
        Self::from_json(&LocalConfig::get_option(DESKTOP_ADAPTIVE_ROUTE_CACHE_KEY))
    }

    pub(crate) fn save_desktop_to_local_config(&self) {
        LocalConfig::set_option(DESKTOP_ADAPTIVE_ROUTE_CACHE_KEY.to_owned(), self.to_json());
    }

    pub(crate) fn prune_expired(&mut self, now_epoch_secs: u64) {
        self.records.retain(|r| {
            !r.peer.is_empty() && !r.network_fp.is_empty() && r.is_fresh(now_epoch_secs)
        });
    }

    pub(crate) fn get(
        &self,
        peer: &str,
        network_fp: &str,
        now_epoch_secs: u64,
    ) -> Option<&AdaptiveRouteRecord> {
        if peer.is_empty() || network_fp.is_empty() {
            return None;
        }
        self.records
            .iter()
            .find(|r| r.peer == peer && r.network_fp == network_fp && r.is_fresh(now_epoch_secs))
    }

    pub(crate) fn upsert(&mut self, record: AdaptiveRouteRecord, now_epoch_secs: u64) {
        if record.peer.is_empty() || record.network_fp.is_empty() {
            return;
        }
        self.prune_expired(now_epoch_secs);
        self.records
            .retain(|r| !(r.peer == record.peer && r.network_fp == record.network_fp));
        self.records.push(record);
        // Bound total entries to MAX_ADAPTIVE_ROUTE_RECORDS by evicting oldest updated_epoch_secs.
        while self.records.len() > MAX_ADAPTIVE_ROUTE_RECORDS {
            if let Some((oldest_idx, _)) = self
                .records
                .iter()
                .enumerate()
                .min_by_key(|(_, r)| r.updated_epoch_secs)
            {
                self.records.remove(oldest_idx);
            } else {
                break;
            }
        }
    }

    pub(crate) fn record_connect_outcome(
        &mut self,
        peer: &str,
        network_fp: &str,
        direct: bool,
        direct_attempted: bool,
        rtt_ms: Option<u32>,
        now: u64,
    ) -> bool {
        if direct {
            self.record_direct(peer, network_fp, rtt_ms, None, now);
        } else if direct_attempted {
            self.record_relay_only(peer, network_fp, rtt_ms, None, now);
        } else {
            // Reusing a relay tells us nothing about whether punching would fail again.
            return false;
        }
        true
    }

    pub(crate) fn record_direct(
        &mut self,
        peer: &str,
        network_fp: &str,
        direct_rtt_ms: Option<u32>,
        relay_rtt_ms: Option<u32>,
        now_epoch_secs: u64,
    ) {
        self.upsert(
            AdaptiveRouteRecord {
                peer: peer.to_owned(),
                network_fp: network_fp.to_owned(),
                route: AdaptiveRoute::Direct,
                relay_rtt_ms,
                direct_rtt_ms,
                updated_epoch_secs: now_epoch_secs,
                probe_cooldown_until_secs: 0,
                consecutive_relay_only_probes: 0,
            },
            now_epoch_secs,
        );
    }

    pub(crate) fn record_relay_only(
        &mut self,
        peer: &str,
        network_fp: &str,
        relay_rtt_ms: Option<u32>,
        direct_rtt_ms: Option<u32>,
        now_epoch_secs: u64,
    ) {
        let prior_failures = self
            .get(peer, network_fp, now_epoch_secs)
            .filter(|r| r.route == AdaptiveRoute::RelayOnly)
            .map(|r| r.consecutive_relay_only_probes)
            .unwrap_or(0);
        let consecutive_failures = prior_failures.saturating_add(1).max(1);
        let cooldown_secs = relay_only_probe_cooldown_secs(consecutive_failures);
        self.upsert(
            AdaptiveRouteRecord {
                peer: peer.to_owned(),
                network_fp: network_fp.to_owned(),
                route: AdaptiveRoute::RelayOnly,
                relay_rtt_ms,
                direct_rtt_ms,
                updated_epoch_secs: now_epoch_secs,
                probe_cooldown_until_secs: now_epoch_secs.saturating_add(cooldown_secs),
                consecutive_relay_only_probes: consecutive_failures,
            },
            now_epoch_secs,
        );
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum AdaptiveConnectMode {
    KnownRelayFastPath,
    KnownDirect,
    ColdRelayFirst,
    ForcedRelay,
}

impl AdaptiveConnectMode {
    pub(crate) fn as_str(self) -> &'static str {
        match self {
            Self::KnownRelayFastPath => "known_relay_fast",
            Self::KnownDirect => "known_direct",
            Self::ColdRelayFirst => "cold_relay_first",
            Self::ForcedRelay => "forced_relay",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct AdaptiveConnectPlan {
    pub mode: AdaptiveConnectMode,
    pub skip_direct_prep: bool,
    pub relay_delay_ms: u64,
}

fn effective_symmetric_nat(use_ws: bool, is_proxy: bool, nat_type: i32) -> bool {
    // test_nat_only writes a synthetic SYMMETRIC value when STUN is bypassed.
    !use_ws && !is_proxy && nat_type == NatType::SYMMETRIC as i32
}

pub(crate) fn symmetric_nat() -> bool {
    effective_symmetric_nat(
        hbb_common::config::use_ws(),
        Config::is_proxy(),
        Config::get_nat_type(),
    )
}

pub(crate) fn plan_mobile_connect(
    force_relay: bool,
    record: Option<&AdaptiveRouteRecord>,
    base_delay_ms: u64,
    now_epoch_secs: u64,
    has_verified_network: bool,
    is_symmetric_nat: bool,
) -> AdaptiveConnectPlan {
    plan_connect(
        force_relay,
        record.filter(|_| has_verified_network),
        base_delay_ms,
        now_epoch_secs,
        is_symmetric_nat,
        COLD_RELAY_FIRST_MS,
    )
}

pub(crate) fn plan_desktop_connect(
    force_relay: bool,
    record: Option<&AdaptiveRouteRecord>,
    base_delay_ms: u64,
    now_epoch_secs: u64,
    has_verified_network: bool,
    is_symmetric_nat: bool,
) -> AdaptiveConnectPlan {
    plan_connect(
        force_relay,
        record.filter(|_| has_verified_network),
        base_delay_ms,
        now_epoch_secs,
        is_symmetric_nat,
        DESKTOP_COLD_RELAY_FIRST_MS,
    )
}

fn plan_connect(
    force_relay: bool,
    record: Option<&AdaptiveRouteRecord>,
    base_delay_ms: u64,
    now: u64,
    is_symmetric_nat: bool,
    cold_delay_ms: u64,
) -> AdaptiveConnectPlan {
    let record = record.filter(|r| r.is_fresh(now));
    let (mode, delay) = if force_relay {
        (AdaptiveConnectMode::ForcedRelay, 0)
    } else if is_symmetric_nat
        || record
            .is_some_and(|r| r.route == AdaptiveRoute::RelayOnly && r.is_probe_in_cooldown(now))
    {
        (AdaptiveConnectMode::KnownRelayFastPath, 0)
    } else if record.is_some_and(|r| r.route == AdaptiveRoute::Direct) {
        (AdaptiveConnectMode::KnownDirect, FAST_DIRECT_WINDOW_MS)
    } else {
        (AdaptiveConnectMode::ColdRelayFirst, cold_delay_ms)
    };
    AdaptiveConnectPlan {
        mode,
        skip_direct_prep: delay == 0,
        relay_delay_ms: base_delay_ms.min(delay),
    }
}

/// Zero-wire-packet kernel routing lookup returning the local source IP used to reach the
/// rendezvous host (e.g. `desktop:v4:10.119.45.88`). Automatically changes whenever the user
/// switches between office Wi-Fi, home Wi-Fi, hotspot, or VPN.
pub(crate) fn desktop_local_network_fingerprint(rendezvous_hint: &str) -> Option<String> {
    use std::net::{SocketAddr, UdpSocket};

    let candidate_ip = rendezvous_hint
        .trim()
        .strip_prefix("ws://")
        .or_else(|| rendezvous_hint.trim().strip_prefix("wss://"))
        .unwrap_or_else(|| rendezvous_hint.trim())
        .split('/')
        .next()
        .unwrap_or("")
        .parse::<SocketAddr>()
        .ok()
        .map(|sa| sa.ip())
        .or_else(|| {
            let host = rendezvous_hint.trim().split(':').next().unwrap_or("");
            host.parse::<IpAddr>().ok()
        });

    let probes: [SocketAddr; 2] = match candidate_ip {
        Some(IpAddr::V4(v4)) => [
            SocketAddr::new(IpAddr::V4(v4), 21116),
            SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::new(1, 1, 1, 1)), 53),
        ],
        _ => [
            SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::new(116, 62, 224, 127)), 21116),
            SocketAddr::new(IpAddr::V4(std::net::Ipv4Addr::new(1, 1, 1, 1)), 53),
        ],
    };

    for target in probes {
        if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
            if sock.connect(target).is_ok() {
                if let Ok(local) = sock.local_addr() {
                    if !local.ip().is_unspecified() && !local.ip().is_loopback() {
                        return Some(format!("desktop:v4:{}", local.ip()));
                    }
                }
            }
        }
    }
    None
}

static DESKTOP_ROUTE_CACHE: std::sync::OnceLock<std::sync::Mutex<Option<AdaptiveRouteCache>>> =
    std::sync::OnceLock::new();

fn desktop_route_cache() -> &'static std::sync::Mutex<Option<AdaptiveRouteCache>> {
    DESKTOP_ROUTE_CACHE.get_or_init(|| std::sync::Mutex::new(None))
}

pub(crate) fn prepare_desktop_connect_plan(
    peer: &str,
    rendezvous_hint: &str,
    force_relay: bool,
    base_delay_ms: u64,
) -> (AdaptiveConnectPlan, Option<String>) {
    let fp = desktop_local_network_fingerprint(rendezvous_hint);
    let now_epoch = current_epoch_secs();
    let mut guard = desktop_route_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let cache = guard.get_or_insert_with(AdaptiveRouteCache::load_desktop_from_local_config);
    let record = fp
        .as_deref()
        .and_then(|key| cache.get(peer, key, now_epoch));
    let plan = plan_desktop_connect(
        force_relay,
        record,
        base_delay_ms,
        now_epoch,
        fp.is_some(),
        symmetric_nat(),
    );
    (plan, fp)
}

pub(crate) fn record_desktop_connect_outcome(
    peer: &str,
    network_fp: Option<&str>,
    direct: bool,
    relay_rtt_ms: Option<u32>,
    force_relay: bool,
    direct_attempted: bool,
) {
    if force_relay || peer.trim().is_empty() {
        return;
    }
    let Some(fp) = network_fp.filter(|s| !s.trim().is_empty()) else {
        return;
    };
    let now_epoch = current_epoch_secs();
    let mut guard = desktop_route_cache()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let cache = guard.get_or_insert_with(AdaptiveRouteCache::load_desktop_from_local_config);
    if cache.record_connect_outcome(peer, fp, direct, direct_attempted, relay_rtt_ms, now_epoch) {
        cache.save_desktop_to_local_config();
    }
}

/// Resolves an automatic 443 `wss://` fallback URL for a domain endpoint when
/// native TCP 21116/21117 fails on mobile.
///
/// Returns `None` if:
/// - Proxy mode is active (`is_proxy`)
/// - Already a WebSocket endpoint (`ws://` / `wss://`) or `use_ws` is already on
/// - User explicitly disabled WebSocket (`allow_websocket_opt == "N"`)
/// - Target is a raw IPv4/IPv6 address or localhost (no domain for 443 reverse proxy)
pub(crate) fn wss_443_fallback_url(
    target: &str,
    is_relay: bool,
    allow_websocket_opt: &str,
    already_use_ws: bool,
    is_proxy: bool,
) -> Option<String> {
    if is_proxy || already_use_ws || is_ws_endpoint(target) {
        return None;
    }
    let opt = allow_websocket_opt.trim();
    if opt.eq_ignore_ascii_case("N") || opt.eq_ignore_ascii_case("false") || opt == "0" {
        return None;
    }
    let trimmed = target.trim();
    if trimmed.is_empty() || trimmed.starts_with('[') || trimmed.contains("://") {
        return None;
    }
    let host = match trimmed.rsplit_once(':') {
        Some((h, port_str)) if !h.contains(':') && port_str.parse::<u16>().is_ok() => h,
        _ => trimmed,
    };
    if host.is_empty()
        || host.eq_ignore_ascii_case("localhost")
        || !host.contains('.')
        || host.parse::<IpAddr>().is_ok()
    {
        return None;
    }
    let path = if is_relay { "/ws/relay" } else { "/ws/id" };
    Some(format!("wss://{host}{path}"))
}

/// Tracks live relay health samples (`TestDelay`) to decide whether weak-network
/// TURN-UDP should be armed for the next recovery/reconnect.
#[derive(Clone, Debug, Default)]
pub(crate) struct RelayHealthMonitor {
    consecutive_high_rtt: u8,
    pub(crate) turn_armed: bool,
}

impl RelayHealthMonitor {
    /// Observes a relay RTT sample in ms. Returns `true` on the transition that arms TURN-UDP.
    pub(crate) fn observe_rtt(&mut self, rtt_ms: u32) -> bool {
        if rtt_ms >= TURN_ACTIVATION_HIGH_RTT_MS {
            self.consecutive_high_rtt = self.consecutive_high_rtt.saturating_add(1);
            if !self.turn_armed && self.consecutive_high_rtt >= TURN_ACTIVATION_CONSECUTIVE_SAMPLES {
                self.turn_armed = true;
                return true;
            }
        } else if rtt_ms > 0 {
            self.consecutive_high_rtt = 0;
        }
        false
    }

    /// Observes a sustained relay stall / disconnect watchdog event.
    pub(crate) fn observe_relay_stall(&mut self) -> bool {
        if !self.turn_armed {
            self.turn_armed = true;
            return true;
        }
        false
    }
}

/// Pure weak-network TURN-UDP activation gate.
///
/// On good networks, lightweight `hbbr TCP` / `WSS-443` stays default and TURN ports
/// are NOT allocated. TURN-UDP is activated only when `has_turn_server` is true AND
/// either weak-network relay degradation was observed (within TTL on the same network)
/// or policy explicitly requests TURN under relay policy.
pub(crate) fn should_activate_turn_udp(
    has_turn_server: bool,
    weak_network_turn_armed: bool,
    policy_explicitly_requests_turn: bool,
) -> bool {
    has_turn_server && (weak_network_turn_armed || policy_explicitly_requests_turn)
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
pub(crate) fn mobile_webrtc_offer(
    skip_webrtc_direct: bool,
    weak_network_turn_armed: bool,
    has_turn_server: bool,
) -> (bool, bool, bool) {
    if skip_webrtc_direct {
        let allow_turn = should_activate_turn_udp(has_turn_server, weak_network_turn_armed, false);
        (allow_turn, true, allow_turn)
    } else {
        (true, false, weak_network_turn_armed)
    }
}

#[inline]
pub(crate) fn is_turn_ice_entry(entry: &str) -> bool {
    let trimmed = entry.trim();
    trimmed
        .get(..5)
        .is_some_and(|p| p.eq_ignore_ascii_case("turn:"))
        || trimmed
            .get(..6)
            .is_some_and(|p| p.eq_ignore_ascii_case("turns:"))
}

pub(crate) fn contains_turn_ice_server(raw: &str) -> bool {
    raw.split(|c| c == ',' || c == ';' || c == '\n' || c == '\r')
        .any(is_turn_ice_entry)
}

/// Strips `turn:` / `turns:` entries from a configured `OPTION_ICE_SERVERS` value so healthy
/// mobile connects do not allocate TURN relay ports. Falls back to
/// `DOMESTIC_ICE_SERVERS` if the original list contained only TURN entries.
pub(crate) fn strip_turn_ice_servers(raw: &str) -> String {
    let kept: Vec<&str> = raw
        .split(|c| c == ',' || c == ';' || c == '\n' || c == '\r')
        .map(str::trim)
        .filter(|e| !e.is_empty() && !is_turn_ice_entry(e))
        .collect();
    if kept.is_empty() {
        crate::common::DOMESTIC_ICE_SERVERS.to_owned()
    } else {
        kept.join(",")
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct IceServersBackup {
    pub full: String,
    pub temp_stun_only: String,
}

/// Crash-recovery helper for scoped mobile ICE filtering:
/// - If a prior process crashed during temporary STUN-only scoping (`current == temp_stun_only`),
///   returns `(full, true)` so the user's configured TURN entries are restored losslessly.
/// - If the user manually edited `OPTION_ICE_SERVERS` offline (`current != temp_stun_only`),
///   returns `(current, true)` to respect the user's edit and clear the stale backup.
/// - If no valid backup exists, returns `(current, false)`.
pub(crate) fn recover_ice_servers_from_backup_if_needed(
    current: &str,
    backup_json: &str,
) -> (String, bool) {
    let trimmed = backup_json.trim();
    if trimmed.is_empty() {
        return (current.to_owned(), false);
    }
    let Ok(backup) = serde_json::from_str::<IceServersBackup>(trimmed) else {
        return (current.to_owned(), true);
    };
    if current.trim() == backup.temp_stun_only.trim() && !backup.full.trim().is_empty() {
        (backup.full, true)
    } else {
        (current.to_owned(), true)
    }
}

pub(crate) fn has_configured_turn_server() -> bool {
    if WebRTCStream::has_turn_server() {
        return true;
    }
    let backup_raw = LocalConfig::get_option(MOBILE_ICE_SERVERS_BACKUP_KEY);
    serde_json::from_str::<IceServersBackup>(backup_raw.trim())
        .map(|b| contains_turn_ice_server(&b.full))
        .unwrap_or(false)
}

/// Whether `MobileIceServersRestoreGuard::drop` should restore the pre-scope
/// `OPTION_ICE_SERVERS` value. Returns `false` if a serialized mobile user/bulk
/// settings write occurred after this guard wrote `written_filtered` (even when the
/// user explicitly removed TURN and saved the exact same STUN-only string) or if an
/// external edit changed `OPTION_ICE_SERVERS` away from `written_filtered`.
#[inline]
pub(crate) fn should_restore_ice_servers_on_drop(
    current: &str,
    written_filtered: &str,
    current_write_gen: u64,
    written_gen: u64,
) -> bool {
    current_write_gen == written_gen && current == written_filtered
}

/// Whether mobile WebRTC creation should be skipped because `allow_turn == false` (healthy
/// network) yet `OPTION_ICE_SERVERS` STILL contains a TURN server
/// after writing the STUN-only filter (e.g. managed `OVERWRITE_SETTINGS` precedence).
#[inline]
pub(crate) fn should_skip_webrtc_due_to_locked_turn(
    allow_turn: bool,
    effective_ice_servers: &str,
) -> bool {
    !allow_turn && contains_turn_ice_server(effective_ice_servers)
}

#[cfg(any(target_os = "android", target_os = "ios"))]
#[derive(Default)]
struct MobileIceOptionState {
    write_gen: u64,
    /// While a `MobileIceServersRestoreGuard` temporarily holds a STUN-only list in
    /// `Config::OPTION_ICE_SERVERS`, readers (`get_mobile_option_serialized`,
    /// `get_mobile_options_serialized`) observe `active_full_ice` transparently so
    /// unrelated UI reads/saves never snapshot the temporary STUN-only string.
    active_full_ice: Option<String>,
}

#[cfg(any(target_os = "android", target_os = "ios"))]
lazy_static::lazy_static! {
    static ref MOBILE_ICE_CONFIG_LOCK: TokioMutex<()> = TokioMutex::new(());
    /// Serializes mobile `OPTION_ICE_SERVERS` / bulk-options reads and writes against
    /// `MobileIceServersRestoreGuard` and carries a monotonic generation counter plus
    /// read-through `active_full_ice` snapshot.
    static ref MOBILE_ICE_OPTION_WRITE_LOCK: std::sync::Mutex<MobileIceOptionState> =
        std::sync::Mutex::new(MobileIceOptionState::default());
}

/// Acquires the outer async mobile ICE configuration lock so async config sync paths
/// (e.g. Android heartbeat `hbbs_http::sync::handle_config_options`) never overlap with
/// a live `MobileIceServersRestoreGuard`.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) async fn lock_mobile_ice_config() -> hbb_common::tokio::sync::MutexGuard<'static, ()> {
    MOBILE_ICE_CONFIG_LOCK.lock().await
}

/// Serialized mobile single-key `Config::get_option` read that returns the pre-filter
/// full ICE list transparently if a temporary STUN-only guard is currently active, and
/// recovers any un-restored crash backup before reading.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) fn get_mobile_option_serialized(key: &str) -> String {
    if key == keys::OPTION_ICE_SERVERS {
        let state = MOBILE_ICE_OPTION_WRITE_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if let Some(ref full) = state.active_full_ice {
            return full.clone();
        }
        let current = Config::get_option(key);
        let backup_raw = LocalConfig::get_option(MOBILE_ICE_SERVERS_BACKUP_KEY);
        let (recovered, clear_backup) =
            recover_ice_servers_from_backup_if_needed(&current, &backup_raw);
        if clear_backup {
            if recovered != current {
                Config::set_option(keys::OPTION_ICE_SERVERS.to_owned(), recovered.clone());
            }
            LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
            return recovered;
        }
        return current;
    }
    Config::get_option(key)
}

/// Serialized mobile `Config::get_options` read that substitutes `active_full_ice`
/// transparently (and recovers any crash backup when no guard is active) so unrelated
/// bulk UI saves never snapshot the temporary STUN-only list.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) fn get_mobile_options_serialized() -> HashMap<String, String> {
    let state = MOBILE_ICE_OPTION_WRITE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if state.active_full_ice.is_none() {
        let current = Config::get_option(keys::OPTION_ICE_SERVERS);
        let backup_raw = LocalConfig::get_option(MOBILE_ICE_SERVERS_BACKUP_KEY);
        let (recovered, clear_backup) =
            recover_ice_servers_from_backup_if_needed(&current, &backup_raw);
        if clear_backup {
            if recovered != current {
                Config::set_option(keys::OPTION_ICE_SERVERS.to_owned(), recovered);
            }
            LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
        }
    }
    let mut options = Config::get_options();
    if let Some(ref full) = state.active_full_ice {
        if full.is_empty() {
            options.remove(keys::OPTION_ICE_SERVERS);
        } else {
            options.insert(keys::OPTION_ICE_SERVERS.to_owned(), full.clone());
        }
    }
    options
}

/// Serializes mobile single-key `Config::set_option` writes against
/// `MobileIceServersRestoreGuard` so a concurrent UI edit to `ice-servers` never races
/// with drop restoration and explicit TURN removal is never undone.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) fn set_mobile_option_serialized(key: String, value: String) {
    if key == keys::OPTION_ICE_SERVERS {
        let mut state = MOBILE_ICE_OPTION_WRITE_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        Config::set_option(key, value);
        state.active_full_ice = None;
        state.write_gen = state.write_gen.wrapping_add(1);
        LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
    } else {
        Config::set_option(key, value);
    }
}

/// Serializes mobile bulk `trusted_devices::config::set_options` writes against
/// `MobileIceServersRestoreGuard`:
/// - If a temporary STUN-only guard is active and the caller's map still carries the
///   unchanged pre-filter `active_full_ice` value (unrelated settings edit), keep the
///   temporary STUN-only value in `Config` while `WebRTCStream::new` runs and preserve
///   `active_full_ice`/`write_gen` so `guard.drop` restores TURN without leaking TURN
///   into a healthy-network connection.
/// - Otherwise (explicit ICE edit, including TURN removal), write the caller's ICE
///   servers directly, bump `write_gen`, and clear `active_full_ice` and backup.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) fn try_set_mobile_options_serialized(
    mut m: HashMap<String, String>,
) -> ResultType<()> {
    let mut state = MOBILE_ICE_OPTION_WRITE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let unchanged_during_active_guard = state.active_full_ice.as_ref().is_some_and(|full| {
        let incoming = m
            .get(keys::OPTION_ICE_SERVERS)
            .map(String::as_str)
            .unwrap_or("");
        incoming == full.as_str()
    });
    if unchanged_during_active_guard {
        let current_temp = Config::get_option(keys::OPTION_ICE_SERVERS);
        if current_temp.is_empty() {
            m.remove(keys::OPTION_ICE_SERVERS);
        } else {
            m.insert(keys::OPTION_ICE_SERVERS.to_owned(), current_temp);
        }
        crate::trusted_devices::config::set_options(m)?;
        return Ok(());
    }
    crate::trusted_devices::config::set_options(m)?;
    state.active_full_ice = None;
    state.write_gen = state.write_gen.wrapping_add(1);
    LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
    Ok(())
}

/// Serializes mobile auth-only option updates (`2fa`, trusted-device policy) against
/// `MobileIceServersRestoreGuard` without bumping the ICE edit generation so toggling
/// auth settings while WebRTC init is running neither races with guard drop nor discards
/// the user's temporarily-stripped TURN servers.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) fn try_set_mobile_auth_option_serialized(
    key: String,
    value: String,
) -> ResultType<()> {
    let _state = MOBILE_ICE_OPTION_WRITE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let mut options = Config::get_options();
    if value.is_empty() {
        options.remove(&key);
    } else {
        options.insert(key, value);
    }
    crate::trusted_devices::config::set_options(options)
}

#[cfg(any(target_os = "android", target_os = "ios"))]
struct MobileIceServersRestoreGuard {
    original: Option<String>,
    written_filtered: String,
    written_gen: u64,
}

#[cfg(any(target_os = "android", target_os = "ios"))]
impl Drop for MobileIceServersRestoreGuard {
    fn drop(&mut self) {
        if let Some(original) = self.original.take() {
            let mut state = MOBILE_ICE_OPTION_WRITE_LOCK
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            state.active_full_ice = None;
            let current = Config::get_option(keys::OPTION_ICE_SERVERS);
            if should_restore_ice_servers_on_drop(
                &current,
                &self.written_filtered,
                state.write_gen,
                self.written_gen,
            ) {
                Config::set_option(keys::OPTION_ICE_SERVERS.to_owned(), original);
            }
            LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
        }
    }
}

/// Creates a `WebRTCStream` on mobile while strictly preventing TURN relay port allocation
/// on healthy networks (`allow_turn == false`).
///
/// Serialized under `MOBILE_ICE_CONFIG_LOCK` + synchronous `MOBILE_ICE_OPTION_WRITE_LOCK`
/// with a crash-safe backup, read-through `active_full_ice`, and RAII restore guard so
/// concurrent connects, mobile UI settings reads/writes, and Android heartbeat sync
/// never race or drop TURN, concurrent explicit user edits are preserved on drop, and
/// managed `OVERWRITE_SETTINGS` TURN locks cleanly return `Ok(None)` when
/// `allow_turn == false` instead of silently allocating TURN ports on healthy Wi-Fi.
#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) async fn create_mobile_webrtc_stream(
    allow_turn: bool,
    relay_only: bool,
    timeout_ms: u64,
) -> ResultType<Option<WebRTCStream>> {
    let _lock = MOBILE_ICE_CONFIG_LOCK.lock().await;
    let (_restore_guard, effective) = {
        let mut state = MOBILE_ICE_OPTION_WRITE_LOCK
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let backup_raw = LocalConfig::get_option(MOBILE_ICE_SERVERS_BACKUP_KEY);
        let current = Config::get_option(keys::OPTION_ICE_SERVERS);
        let (recovered, clear_backup) =
            recover_ice_servers_from_backup_if_needed(&current, &backup_raw);
        if clear_backup {
            if recovered != current {
                Config::set_option(keys::OPTION_ICE_SERVERS.to_owned(), recovered);
            }
            LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), String::new());
        }
        crate::ensure_domestic_ice_servers();
        let original = Config::get_option(keys::OPTION_ICE_SERVERS);
        let restore_guard = if !allow_turn && contains_turn_ice_server(&original) {
            let stun_only = strip_turn_ice_servers(&original);
            if let Ok(json) = serde_json::to_string(&IceServersBackup {
                full: original.clone(),
                temp_stun_only: stun_only.clone(),
            }) {
                LocalConfig::set_option(MOBILE_ICE_SERVERS_BACKUP_KEY.to_owned(), json);
            }
            Config::set_option(keys::OPTION_ICE_SERVERS.to_owned(), stun_only.clone());
            state.active_full_ice = Some(original.clone());
            Some(MobileIceServersRestoreGuard {
                original: Some(original),
                written_filtered: stun_only,
                written_gen: state.write_gen,
            })
        } else {
            None
        };
        let effective = Config::get_option(keys::OPTION_ICE_SERVERS);
        (restore_guard, effective)
    };
    if should_skip_webrtc_due_to_locked_turn(allow_turn, &effective) {
        hbb_common::log::debug!(
            "Skipping WebRTC offerer on direct path because managed ICE servers lock TURN"
        );
        return Ok(None);
    }
    WebRTCStream::new("", relay_only, timeout_ms)
        .await
        .map(Some)
}

/// 4-stage connection timing telemetry captured in `Client::_start` and `Remote::io_loop`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ConnectStageTelemetry {
    pub round: u32,
    pub prep_ms: u64,
    pub signaling_ms: u64,
    pub transport_ms: u64,
    pub auth_ms: Option<u64>,
    pub first_frame_ms: Option<u64>,
    pub mode: &'static str,
    pub transport: &'static str,
    pub direct: bool,
    pub network_fp: Option<String>,
    pub connect_relay_rtt_ms: Option<u32>,
    pub relay_server: Option<String>,
}

impl ConnectStageTelemetry {
    pub(crate) fn event_fields(&self) -> Vec<(&'static str, String)> {
        let mut fields = vec![
            ("round", self.round.to_string()),
            ("prep_ms", self.prep_ms.to_string()),
            ("signaling_ms", self.signaling_ms.to_string()),
            ("transport_ms", self.transport_ms.to_string()),
            ("mode", self.mode.to_owned()),
            ("transport", self.transport.to_owned()),
            ("direct", self.direct.to_string()),
        ];
        if let Some(auth_ms) = self.auth_ms {
            fields.push(("auth_ms", auth_ms.to_string()));
        }
        if let Some(first_frame_ms) = self.first_frame_ms {
            fields.push(("first_frame_ms", first_frame_ms.to_string()));
        }
        fields
    }
}

#[derive(Default)]
pub(crate) struct MobileAdaptiveSessionState {
    pub(crate) telemetry: Option<ConnectStageTelemetry>,
    pub(crate) auth_start: Option<Instant>,
    pub(crate) peer_info_at: Option<Instant>,
    pub(crate) first_frame_at: Option<Instant>,
    pub(crate) relay_health: RelayHealthMonitor,
    pub(crate) auto_login_sent: bool,
    pub(crate) interactive_login: bool,
}

impl MobileAdaptiveSessionState {
    // Silent network handover must never re-prompt for approval, a password, or 2FA.
    pub(crate) fn can_handover(&self, peer_version: &str) -> bool {
        self.auto_login_sent
            && !self.interactive_login
            && hbb_common::get_version_number(peer_version)
                >= hbb_common::get_version_number("1.2.0")
    }

    pub(crate) fn on_peer_info(&mut self) -> Option<u64> {
        let auth_start = self.auth_start.take()?;
        let auth_ms = auth_start.elapsed().as_millis() as u64;
        self.peer_info_at = Some(Instant::now());
        if let Some(ref mut telemetry) = self.telemetry {
            telemetry.auth_ms = Some(auth_ms);
        }
        Some(auth_ms)
    }

    /// Records arrival of the first decoded video frame for this round and returns
    /// `(first_frame_ms, total_ms)` when telemetry is attached.
    pub(crate) fn on_first_frame(&mut self) -> Option<(u64, u64)> {
        if self.first_frame_at.is_some() {
            return None;
        }
        let now = Instant::now();
        self.first_frame_at = Some(now);
        let first_frame_ms = self
            .peer_info_at
            .or(self.auth_start)
            .map(|t| now.saturating_duration_since(t).as_millis() as u64)
            .unwrap_or(0);
        if let Some(ref mut telemetry) = self.telemetry {
            telemetry.first_frame_ms = Some(first_frame_ms);
            let total_ms = telemetry
                .prep_ms
                .saturating_add(telemetry.signaling_ms)
                .saturating_add(telemetry.transport_ms)
                .saturating_add(telemetry.auth_ms.unwrap_or(0))
                .saturating_add(first_frame_ms);
            return Some((first_frame_ms, total_ms));
        }
        None
    }
}

#[cfg(test)]
mod adaptive_connect_tests {
    use super::*;
    use crate::{
        client::{tcp_relay_decides, PeerIdentityError},
        udp_relay::{race_kdur, RelayChoice},
    };

    #[tokio::test(start_paused = true)]
    async fn slow_tcp_identity_keeps_its_full_budget_and_early_activity_cancels_wss() {
        for first_ms in [100, 4_000] {
            let (tx, rx) = oneshot::channel();
            let start = Instant::now();
            let native = async move {
                tokio::time::sleep(Duration::from_millis(first_ms)).await;
                let _ = tx.send(());
                tokio::time::sleep(Duration::from_secs(4)).await;
                Ok("TCP")
            };
            let wss = async {
                assert_eq!(first_ms, 4_000, "early SignedId must disarm failover");
                tokio::time::sleep(Duration::from_secs(12)).await;
                Ok("WSS")
            };
            assert_eq!(
                secure_relay_with_wss_failover(native, rx, wss)
                    .await
                    .unwrap(),
                "TCP"
            );
            assert!(start.elapsed() >= Duration::from_secs(4));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn signed_id_after_stagger_disarms_wss_during_backpressured_reply() {
        let (tx, rx) = oneshot::channel();
        let start = Instant::now();
        let native = async move {
            tokio::time::sleep(Duration::from_millis(1_300)).await;
            tx.send(()).unwrap();
            tokio::time::sleep(Duration::from_millis(2_700)).await;
            Ok("TCP")
        };
        let wss = async {
            assert_eq!(start.elapsed(), Duration::from_millis(1_200));
            tokio::time::sleep(Duration::from_millis(2_300)).await;
            Ok("WSS")
        };
        assert_eq!(
            secure_relay_with_wss_failover(native, rx, wss)
                .await
                .unwrap(),
            "TCP"
        );
        assert_eq!(start.elapsed(), Duration::from_secs(4));
    }

    #[test]
    fn keyless_request_relay_caps_only_native_attempts_with_a_wss_fallback() {
        let attempt = mobile_request_relay_attempt_timeout_ms(1, 18_000);
        assert_eq!(mobile_request_relay_native_wait_ms(attempt, true), 1_200);
        assert_eq!(mobile_request_relay_native_wait_ms(attempt, false), 2_000);
        assert_eq!(mobile_request_relay_native_wait_ms(800, true), 800);
    }

    #[test]
    fn mobile_ws_keeps_full_ice_and_known_relay_recovers_only_with_armed_turn() {
        let symmetric = NatType::SYMMETRIC as i32;
        let ws_nat = effective_symmetric_nat(true, false, symmetric);
        let measured = effective_symmetric_nat(false, false, symmetric);
        assert!(!ws_nat);
        assert!(!effective_symmetric_nat(false, true, symmetric));
        assert!(measured);
        let mut cache = AdaptiveRouteCache::default();
        cache.record_relay_only("peer", "wifi", None, None, 42);
        for plan in [plan_mobile_connect, plan_desktop_connect] {
            let ws = plan(false, None, 2500, 42, true, ws_nat);
            assert_eq!(ws.mode, AdaptiveConnectMode::ColdRelayFirst);
            assert!(!ws.skip_direct_prep);
            assert_eq!(
                mobile_webrtc_offer(ws.skip_direct_prep, false, true),
                (true, false, false)
            );
            assert_eq!(
                mobile_webrtc_offer(ws.skip_direct_prep, true, true),
                (true, false, true)
            );
            let cached = plan(false, cache.get("peer", "wifi", 42), 2500, 42, true, ws_nat);
            assert_eq!(cached.mode, AdaptiveConnectMode::KnownRelayFastPath);
            assert!(cached.skip_direct_prep);
            let fast = plan(false, None, 2500, 42, true, measured);
            assert_eq!(fast.mode, AdaptiveConnectMode::KnownRelayFastPath);
            assert_eq!(fast.relay_delay_ms, 0);
            assert!(fast.skip_direct_prep);
        }
        let fast = plan_mobile_connect(false, None, 2500, 42, false, measured);
        assert_eq!(
            mobile_webrtc_offer(fast.skip_direct_prep, false, true),
            (false, true, false)
        );
        assert_eq!(
            mobile_webrtc_offer(fast.skip_direct_prep, true, true),
            (true, true, true)
        );
        assert_eq!(
            mobile_webrtc_offer(fast.skip_direct_prep, true, false),
            (false, true, false)
        );
    }

    #[tokio::test(start_paused = true)]
    async fn blackholed_tcp_starts_wss_at_1200ms_and_eof_starts_it_immediately() {
        for eof in [false, true] {
            let (_tx, rx) = oneshot::channel();
            let start = Instant::now();
            let native = async {
                if !eof {
                    std::future::pending::<()>().await;
                }
                Err(hbb_common::anyhow::anyhow!("Reset by the peer"))
            };
            let result = secure_relay_with_wss_failover(native, rx, async { Ok("WSS") }).await;
            assert_eq!(result.unwrap(), "WSS");
            assert_eq!(
                start.elapsed(),
                Duration::from_millis(if eof { 0 } else { 1_200 })
            );
        }
    }

    #[tokio::test(start_paused = true)]
    async fn identity_error_on_either_relay_aborts_the_race() {
        for (tcp_ms, wss_ms) in [(10, 60_000), (1_500, 60_000), (60_000, 10)] {
            let (_tx, rx) = oneshot::channel();
            let start = Instant::now();
            let fail = |ms| async move {
                tokio::time::sleep(Duration::from_millis(ms)).await;
                Err::<(), _>(hbb_common::anyhow::Error::new(PeerIdentityError(
                    "Peer signature mismatch (possible MITM)",
                )))
            };
            let wss = async {
                assert!(
                    tcp_ms > 1_200,
                    "must not start WSS after an identity failure"
                );
                fail(wss_ms).await
            };
            let err = secure_relay_with_wss_failover(fail(tcp_ms), rx, wss)
                .await
                .unwrap_err();
            assert!(is_e2e_identity_error_msg(&err.to_string()));
            assert!(start.elapsed() < Duration::from_secs(2));
        }
    }

    #[tokio::test(start_paused = true)]
    async fn only_typed_auth_errors_cancel_the_other_relay() {
        use hbb_common::anyhow::{anyhow, Error};

        for kdur in [true, false] {
            for (error, terminal) in [
                (anyhow!("handshake failed"), false),
                (
                    anyhow!("WebSocket TLS handshake failed: peer reset").context("relay"),
                    false,
                ),
                (
                    Error::new(PeerIdentityError("bad signature")).context("relay"),
                    true,
                ),
                (
                    wrap_rendezvous_auth_error(anyhow!("bad signature")).context("relay"),
                    true,
                ),
            ] {
                let start = Instant::now();
                let surviving = async {
                    tokio::time::sleep(Duration::from_millis(1_400)).await;
                    Ok("working")
                };
                let failed = async { Err(error) };
                let result = if kdur {
                    race_kdur(start, surviving, failed, tcp_relay_decides)
                        .await
                        .map(|choice| match choice {
                            RelayChoice::Kdur(stream) => stream,
                            RelayChoice::Tcp(_) => panic!("failed TCP won"),
                        })
                } else {
                    let (_tx, rx) = oneshot::channel();
                    secure_relay_with_wss_failover(surviving, rx, failed).await
                };
                if terminal {
                    assert!(terminal_handshake_error(&result.unwrap_err()));
                    assert_eq!(
                        start.elapsed(),
                        Duration::from_millis(if kdur { 200 } else { 1_200 })
                    );
                } else {
                    assert_eq!(result.unwrap(), "working");
                }
            }
        }
    }

    #[test]
    fn relay_cooldown_is_network_scoped_and_expires_on_both_platforms() {
        let mut cache = AdaptiveRouteCache::default();
        let now = 1_750_000_000;
        cache.record_relay_only("peer", "office", Some(25), None, now);
        let until = now + RELAY_ONLY_PROBE_COOLDOWN_SECS;
        for mobile in [false, true] {
            let plan = |fp, at| {
                let record = cache.get("peer", fp, at);
                if mobile {
                    plan_mobile_connect(false, record, 2500, at, true, false)
                } else {
                    plan_desktop_connect(false, record, 2500, at, true, false)
                }
            };
            assert_eq!(
                plan("office", until - 1),
                AdaptiveConnectPlan {
                    mode: AdaptiveConnectMode::KnownRelayFastPath,
                    skip_direct_prep: true,
                    relay_delay_ms: 0,
                }
            );
            for cold in [plan("home", now), plan("office", until)] {
                assert_eq!(cold.mode, AdaptiveConnectMode::ColdRelayFirst);
                assert!(!cold.skip_direct_prep);
                assert_eq!(cold.relay_delay_ms, if mobile { 150 } else { 200 });
            }
        }
    }

    #[test]
    fn relay_reconnects_without_punching_do_not_renew_the_cooldown() {
        for plan in [plan_mobile_connect, plan_desktop_connect] {
            let mut cache = AdaptiveRouteCache::default();
            let now = 1_750_000_000;
            cache.record_connect_outcome("peer", "wifi", false, true, Some(25), now);
            let original = cache.get("peer", "wifi", now).unwrap().clone();
            let reconnect = now + 600;
            let fast = plan(false, Some(&original), 2500, reconnect, true, false);
            assert_eq!(fast.mode, AdaptiveConnectMode::KnownRelayFastPath);
            assert!(!cache.record_connect_outcome(
                "peer",
                "wifi",
                false,
                !fast.skip_direct_prep,
                Some(50),
                reconnect,
            ));
            let record = cache.get("peer", "wifi", now + 900);
            assert_eq!(record, Some(&original));
            assert_eq!(original.probe_cooldown_until_secs, now + 900);
            assert_eq!(
                plan(false, record, 2500, now + 900, true, false).mode,
                AdaptiveConnectMode::ColdRelayFirst
            );
            cache.record_connect_outcome("peer", "wifi", true, false, None, now + 1200);
            let direct = cache.get("peer", "wifi", now + 1200).unwrap();
            assert_eq!(direct.route, AdaptiveRoute::Direct);
            assert_eq!(direct.consecutive_relay_only_probes, 0);
        }
    }

    #[test]
    fn symmetric_nat_bypasses_direct_even_without_a_route_or_with_a_direct_hit() {
        let mut cache = AdaptiveRouteCache::default();
        cache.record_direct("peer", "home", Some(12), None, 42);
        let direct = cache.get("peer", "home", 42);
        for plan in [plan_mobile_connect, plan_desktop_connect] {
            let known = plan(false, direct, 2500, 42, true, false);
            assert_eq!(known.mode, AdaptiveConnectMode::KnownDirect);
            assert_eq!(known.relay_delay_ms, FAST_DIRECT_WINDOW_MS);
            for record in [None, direct] {
                let fast = plan(false, record, 2500, 42, record.is_some(), true);
                assert_eq!(fast.mode, AdaptiveConnectMode::KnownRelayFastPath);
                assert!(fast.skip_direct_prep);
                assert_eq!(fast.relay_delay_ms, 0);
            }
            let forced = plan(true, direct, 2500, 42, true, true);
            assert_eq!(forced.mode, AdaptiveConnectMode::ForcedRelay);
            assert!(forced.skip_direct_prep);
            assert_eq!(forced.relay_delay_ms, 0);
        }
    }
}

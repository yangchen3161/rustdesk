#![cfg_attr(
    not(any(target_os = "android", target_os = "ios", test)),
    allow(dead_code)
)]

#[cfg(any(target_os = "android", target_os = "ios"))]
use base::config::keys;
use hbb_common::{
    config::{self, LocalConfig},
    get_version_number,
    tokio::{
        sync::oneshot,
        task::JoinHandle,
        time::{Duration, Instant},
    },
    webrtc::WebRTCStream,
    websocket::is_ws_endpoint,
};
#[cfg(any(target_os = "android", target_os = "ios"))]
use hbb_common::{
    config::Config,
    tokio::sync::Mutex as TokioMutex,
    ResultType,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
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
pub(crate) const P2P_RTT_QUALITY_MARGIN_MS: u32 = 15;
pub(crate) const BG_P2P_PROBE_STABILIZE_DELAY: Duration = Duration::from_secs(1);
pub(crate) const BG_P2P_PROBE_TIMEOUT_MS: u64 = 4_500;
pub(crate) const MOBILE_TCP_BEFORE_WSS_TIMEOUT_MS: u64 = 3_500;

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

/// Resolves `(peer_id, key, token)` for a mobile background direct-P2P probe using the
/// exact same foreign-server semantics as `Client::_start` / `LoginConfigHandler::initialize`:
/// - Strips `@other-server` suffix (and any `/r` or `\r` relay tag)
/// - Uses the foreign server's key (empty for disabled `@public` / `*.rustdesk.com` targets)
/// - ALWAYS clears the home-server `token` when targeting a foreign server so home tokens
///   never leak to foreign rendezvous servers.
pub(crate) fn resolve_probe_peer_credentials(
    peer: &str,
    key: &str,
    token: &str,
    other_server: Option<&(String, String, String)>,
) -> (String, String, String) {
    if let Some((real_id, _server, other_key)) = other_server {
        return (real_id.clone(), other_key.clone(), String::new());
    }
    if let Some((raw_id, rest)) = peer.split_once('@') {
        let mut server_key = rest.split('?');
        let server = server_key.next().unwrap_or_default();
        let args = server_key.next().unwrap_or_default();
        let resolved_key = if server.eq_ignore_ascii_case("public") || crate::is_public(server) {
            String::new()
        } else {
            let mut args_map: HashMap<String, &str> = HashMap::new();
            for arg in args.split('&') {
                if let Some(kv) = arg.find('=') {
                    let k = arg[0..kv].to_lowercase();
                    let v = &arg[kv + 1..];
                    args_map.insert(k, v);
                }
            }
            args_map.remove("key").unwrap_or_default().to_owned()
        };
        let clean_id = if raw_id.ends_with(r"\r") || raw_id.ends_with(r"/r") {
            &raw_id[0..raw_id.len() - 2]
        } else {
            raw_id
        };
        return (clean_id.to_owned(), resolved_key, String::new());
    }
    (peer.to_owned(), key.to_owned(), token.to_owned())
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
/// healthy sibling leg or held relay.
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

/// Whether a mobile native TCP `Relay` (`hbbr:21117`) connection that failed during
/// `secure_connection` (e.g. middlebox accepted TCP SYN and then dropped/reset frames)
/// should perform a single bounded failover to `/ws/relay` over 443 WSS.
pub(crate) fn should_failover_relay_data_to_wss(
    stream_type: &str,
    relay_server: &str,
    allow_websocket_opt: &str,
    already_use_ws: bool,
    is_proxy: bool,
    err_msg: &str,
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
        && !is_e2e_identity_error_msg(err_msg)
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

/// Capped exponential backoff for consecutive failed direct P2P probes on the same
/// `(peer, network)`: 15m -> 30m -> 60m (capped), avoiding 6-hour over-locking after
/// a single transient failure while still limiting background probes on persistently
/// relay-only firewalls.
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
    pub should_schedule_bg_p2p_probe: bool,
}

/// Computes the mobile adaptive connection plan for a connection attempt.
///
/// Guardrails:
/// - Explicit `force_relay` ALWAYS takes `ForcedRelay` with `should_schedule_bg_p2p_probe = false`
///   and never overwrites auto route memory.
/// - Known `RelayOnly` on the current verified network skips all direct prep (0ms fast relay).
/// - Known `Direct` on the current verified network gives P2P a bounded 1200ms race window.
/// - Cold / unknown network (or after network switch) uses 150ms Relay-first and schedules
///   a Phase 1 background P2P probe if the verified network lands on relay.
pub(crate) fn plan_mobile_connect(
    force_relay: bool,
    record: Option<&AdaptiveRouteRecord>,
    base_delay_ms: u64,
    now_epoch_secs: u64,
    has_verified_network: bool,
) -> AdaptiveConnectPlan {
    if force_relay {
        return AdaptiveConnectPlan {
            mode: AdaptiveConnectMode::ForcedRelay,
            skip_direct_prep: true,
            relay_delay_ms: 0,
            should_schedule_bg_p2p_probe: false,
        };
    }

    if has_verified_network {
        if let Some(rec) = record.filter(|r| r.is_fresh(now_epoch_secs)) {
            return match rec.route {
                AdaptiveRoute::RelayOnly => AdaptiveConnectPlan {
                    mode: AdaptiveConnectMode::KnownRelayFastPath,
                    skip_direct_prep: true,
                    relay_delay_ms: 0,
                    should_schedule_bg_p2p_probe: !rec.is_probe_in_cooldown(now_epoch_secs),
                },
                AdaptiveRoute::Direct => AdaptiveConnectPlan {
                    mode: AdaptiveConnectMode::KnownDirect,
                    skip_direct_prep: false,
                    relay_delay_ms: base_delay_ms.min(FAST_DIRECT_WINDOW_MS),
                    // If KnownDirect misses its 1200ms window and falls back to relay,
                    // allow Phase 1 probe to verify whether direct is still viable or
                    // should transition to RelayOnly + cooldown.
                    should_schedule_bg_p2p_probe: true,
                },
            };
        }
    }

    AdaptiveConnectPlan {
        mode: AdaptiveConnectMode::ColdRelayFirst,
        skip_direct_prep: false,
        relay_delay_ms: base_delay_ms.min(COLD_RELAY_FIRST_MS),
        should_schedule_bg_p2p_probe: has_verified_network,
    }
}

/// Computes the desktop adaptive connection plan for a connection attempt.
///
/// Guardrails:
/// - Explicit `force_relay` ALWAYS takes `ForcedRelay`.
/// - Known `RelayOnly` on the current local network skips all direct prep (0ms fast relay)
///   while inside the exponential cooldown (15m -> 30m -> 60m); once cooldown expires, falls
///   back to a single 200ms `ColdRelayFirst` attempt so direct P2P self-heals if the network
///   policy changes without stalling the user.
/// - Known `Direct` gives P2P a bounded 1200ms race window.
/// - Cold / unknown network (or after Wi-Fi/VPN/hotspot switch) uses 200ms `ColdRelayFirst`
///   with parallel relay Happy Eyeballs so LAN P2P (<20ms) still wins outright while
///   firewalled networks settle on relay in ~250ms instead of hanging 4.5s.
pub(crate) fn plan_desktop_connect(
    force_relay: bool,
    record: Option<&AdaptiveRouteRecord>,
    base_delay_ms: u64,
    now_epoch_secs: u64,
    has_verified_network: bool,
) -> AdaptiveConnectPlan {
    if force_relay {
        return AdaptiveConnectPlan {
            mode: AdaptiveConnectMode::ForcedRelay,
            skip_direct_prep: true,
            relay_delay_ms: 0,
            should_schedule_bg_p2p_probe: false,
        };
    }

    if has_verified_network {
        if let Some(rec) = record.filter(|r| r.is_fresh(now_epoch_secs)) {
            return match rec.route {
                AdaptiveRoute::RelayOnly if rec.is_probe_in_cooldown(now_epoch_secs) => {
                    AdaptiveConnectPlan {
                        mode: AdaptiveConnectMode::KnownRelayFastPath,
                        skip_direct_prep: true,
                        relay_delay_ms: 0,
                        should_schedule_bg_p2p_probe: false,
                    }
                }
                AdaptiveRoute::RelayOnly => AdaptiveConnectPlan {
                    mode: AdaptiveConnectMode::ColdRelayFirst,
                    skip_direct_prep: false,
                    relay_delay_ms: base_delay_ms.min(DESKTOP_COLD_RELAY_FIRST_MS),
                    should_schedule_bg_p2p_probe: false,
                },
                AdaptiveRoute::Direct => AdaptiveConnectPlan {
                    mode: AdaptiveConnectMode::KnownDirect,
                    skip_direct_prep: false,
                    relay_delay_ms: base_delay_ms.min(FAST_DIRECT_WINDOW_MS),
                    should_schedule_bg_p2p_probe: false,
                },
            };
        }
    }

    AdaptiveConnectPlan {
        mode: AdaptiveConnectMode::ColdRelayFirst,
        skip_direct_prep: false,
        relay_delay_ms: base_delay_ms.min(DESKTOP_COLD_RELAY_FIRST_MS),
        should_schedule_bg_p2p_probe: false,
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
    let plan = plan_desktop_connect(force_relay, record, base_delay_ms, now_epoch, fp.is_some());
    (plan, fp)
}

pub(crate) fn record_desktop_connect_outcome(
    peer: &str,
    network_fp: Option<&str>,
    direct: bool,
    relay_rtt_ms: Option<u32>,
    force_relay: bool,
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
    if direct {
        cache.record_direct(peer, fp, None, None, now_epoch);
    } else {
        cache.record_relay_only(peer, fp, relay_rtt_ms, None, now_epoch);
    }
    cache.save_desktop_to_local_config();
}

/// Phase 1 RTT quality gate (strictly apples-to-apples):
/// Only qualify P2P if direct succeeded AND a live `TestDelay` relay RTT sample exists AND
/// `p2p_rtt_ms <= relay_rtt_ms + 15ms`. Fails closed when no live relay RTT sample exists.
pub(crate) fn passes_p2p_rtt_quality_gate(
    p2p_rtt_ms: u32,
    relay_rtt_ms: Option<u32>,
) -> bool {
    if p2p_rtt_ms == 0 {
        return false;
    }
    match relay_rtt_ms.filter(|&rtt| rtt > 0) {
        Some(relay_rtt) => p2p_rtt_ms <= relay_rtt.saturating_add(P2P_RTT_QUALITY_MARGIN_MS),
        None => false,
    }
}

/// Tracks per-round authentication evidence so mobile silent P2P upgrade only runs when the
/// current round is *proven* to have authenticated silently via saved password on a host
/// that will not re-prompt click approval or 2FA.
///
/// Hosts >= 1.2.0 in `ApproveMode::Click` (or `ApproveMode::Both` without a valid password)
/// always send `LoginResponse::Error(LOGIN_MSG_NO_PASSWORD_ACCESS)` prior to click approval;
/// any `LoginResponse::Error`, interactive UI login/2FA, or legacy host version (< 1.2.0)
/// fails closed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct RoundAuthProof {
    pub auto_password_sent: bool,
    pub had_login_error_or_prompt: bool,
    pub had_interactive_auth: bool,
    pub peer_info_received: bool,
    pub peer_version_checked_ok: bool,
}

impl RoundAuthProof {
    pub(crate) fn mark_auto_password_sent(&mut self, sent: bool) {
        if sent {
            self.auto_password_sent = true;
        }
    }

    pub(crate) fn mark_login_error(&mut self) {
        self.had_login_error_or_prompt = true;
    }

    pub(crate) fn mark_interactive_auth(&mut self) {
        self.had_interactive_auth = true;
    }

    pub(crate) fn mark_peer_info(&mut self, peer_version: &str) {
        self.peer_info_received = true;
        self.peer_version_checked_ok =
            get_version_number(peer_version) >= get_version_number("1.2.0");
    }

    pub(crate) fn is_silent_upgrade_eligible(&self) -> bool {
        self.auto_password_sent
            && !self.had_login_error_or_prompt
            && !self.had_interactive_auth
            && self.peer_info_received
            && self.peer_version_checked_ok
    }
}

/// Guardrail check shared by Phase 1 probe start and Phase 2 upgrade emission.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct BackgroundProbeGuard {
    pub is_default_conn: bool,
    pub force_relay: bool,
    pub auto_login_eligible: bool,
    pub has_active_file_jobs: bool,
    pub has_active_voice_call: bool,
    pub plan_allows_probe: bool,
    pub connected_direct: bool,
    pub has_verified_network: bool,
}

impl BackgroundProbeGuard {
    pub(crate) fn can_probe(self) -> bool {
        self.is_default_conn
            && !self.force_relay
            && self.auto_login_eligible
            && !self.has_active_file_jobs
            && !self.has_active_voice_call
            && self.plan_allows_probe
            && !self.connected_direct
            && self.has_verified_network
    }

    pub(crate) fn can_upgrade(self, network_unchanged: bool) -> bool {
        self.can_probe() && network_unchanged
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
/// mobile connects and Phase 1 direct probes do not allocate TURN relay ports. Falls back to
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
/// network or Phase 1 direct probe) yet `OPTION_ICE_SERVERS` STILL contains a TURN server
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
///   into a healthy-network probe.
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
/// on healthy networks and Phase 1 direct P2P probes (`allow_turn == false`).
///
/// Serialized under `MOBILE_ICE_CONFIG_LOCK` + synchronous `MOBILE_ICE_OPTION_WRITE_LOCK`
/// with a crash-safe backup, read-through `active_full_ice`, and RAII restore guard so
/// concurrent connects/probes, mobile UI settings reads/writes, and Android heartbeat sync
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
            "Skipping WebRTC offerer on healthy/probe path because managed ICE servers lock TURN"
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
    pub should_schedule_bg_p2p_probe: bool,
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

/// Result returned from a Phase 1 background direct-only P2P probe.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct BackgroundProbeOutcome {
    pub peer: String,
    pub network_fp: String,
    pub direct_rtt_ms: Option<u32>,
    pub relay_rtt_ms: Option<u32>,
    pub transport: &'static str,
    pub qualified_for_upgrade: bool,
    pub round: u32,
}

/// Per-session mobile adaptive state owned by `Remote<T>` in `src/client/io_loop.rs`.
/// Automatically aborts any in-flight background probe on drop.
#[derive(Default)]
pub(crate) struct MobileAdaptiveSessionState {
    pub(crate) telemetry: Option<ConnectStageTelemetry>,
    pub(crate) auth_start: Option<Instant>,
    pub(crate) peer_info_at: Option<Instant>,
    pub(crate) first_frame_at: Option<Instant>,
    pub(crate) latest_relay_rtt_ms: Option<u32>,
    pub(crate) relay_health: RelayHealthMonitor,
    pub(crate) auth_proof: RoundAuthProof,
    pub(crate) probe_context: Option<BackgroundProbeContext>,
    pub(crate) probe_started: bool,
    pub(crate) probe_handle: Option<JoinHandle<()>>,
    pub(crate) probe_rx: Option<oneshot::Receiver<BackgroundProbeOutcome>>,
}

#[derive(Clone, Debug)]
pub(crate) struct BackgroundProbeContext {
    pub(crate) cache_peer: String,
    pub(crate) peer: String,
    pub(crate) key: String,
    pub(crate) token: String,
    pub(crate) other_server: Option<(String, String, String)>,
    pub(crate) rendezvous_server: String,
    pub(crate) network_fp: String,
    pub(crate) round: u32,
}

impl MobileAdaptiveSessionState {
    /// Returns ONLY a real live `TestDelay` RTT sample from the active relay session
    /// (never falls back to connect/handshake timers) so the RTT quality gate is strictly
    /// apples-to-apples against the probe's `TestDelay` wire RTT.
    pub(crate) fn effective_relay_rtt_ms(&self) -> Option<u32> {
        self.latest_relay_rtt_ms.filter(|&rtt| rtt > 0)
    }

    pub(crate) fn on_peer_info(&mut self, peer_version: &str) -> Option<u64> {
        self.auth_proof.mark_peer_info(peer_version);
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

    pub(crate) fn ready_to_start_probe(&self) -> bool {
        self.ready_to_start_probe_at(Instant::now())
    }

    pub(crate) fn ready_to_start_probe_at(&self, now: Instant) -> bool {
        !self.probe_started
            && self.probe_context.is_some()
            && self.auth_proof.is_silent_upgrade_eligible()
            && self.effective_relay_rtt_ms().is_some()
            && self
                .first_frame_at
                .is_some_and(|t| now.saturating_duration_since(t) >= BG_P2P_PROBE_STABILIZE_DELAY)
    }

    pub(crate) fn cancel_probe(&mut self) {
        if let Some(handle) = self.probe_handle.take() {
            handle.abort();
        }
        self.probe_rx = None;
    }
}

impl Drop for MobileAdaptiveSessionState {
    fn drop(&mut self) {
        self.cancel_probe();
    }
}

#[cfg(test)]
mod desktop_adaptive_tests {
    use super::*;

    #[test]
    fn desktop_connect_plan_transitions_across_cold_direct_relay_cooldown_and_network_switch() {
        let mut cache = AdaptiveRouteCache::default();
        let t0 = 1_750_000_000u64;
        let base = 2_500u64;
        let office_fp = "desktop:v4:10.10.20.30";
        let home_fp = "desktop:v4:192.168.1.50";

        // Cold network -> 200ms ColdRelayFirst.
        let cold = plan_desktop_connect(false, cache.get("peer1", office_fp, t0), base, t0, true);
        assert_eq!(cold.mode, AdaptiveConnectMode::ColdRelayFirst);
        assert!(!cold.skip_direct_prep);
        assert_eq!(cold.relay_delay_ms, DESKTOP_COLD_RELAY_FIRST_MS);

        // Landing on relay records RelayOnly -> 0ms KnownRelayFastPath during 15m cooldown.
        cache.record_relay_only("peer1", office_fp, Some(25), None, t0);
        let fast = plan_desktop_connect(
            false,
            cache.get("peer1", office_fp, t0 + 60),
            base,
            t0 + 60,
            true,
        );
        assert_eq!(fast.mode, AdaptiveConnectMode::KnownRelayFastPath);
        assert!(fast.skip_direct_prep);
        assert_eq!(fast.relay_delay_ms, 0);

        // After 15m cooldown expires -> single 200ms ColdRelayFirst re-probe.
        let reprobe = plan_desktop_connect(
            false,
            cache.get("peer1", office_fp, t0 + RELAY_ONLY_PROBE_COOLDOWN_SECS + 1),
            base,
            t0 + RELAY_ONLY_PROBE_COOLDOWN_SECS + 1,
            true,
        );
        assert_eq!(reprobe.mode, AdaptiveConnectMode::ColdRelayFirst);
        assert!(!reprobe.skip_direct_prep);
        assert_eq!(reprobe.relay_delay_ms, DESKTOP_COLD_RELAY_FIRST_MS);

        // Switching to a different network immediately escapes RelayOnly without waiting cooldown.
        let switched = plan_desktop_connect(false, cache.get("peer1", home_fp, t0 + 60), base, t0 + 60, true);
        assert_eq!(switched.mode, AdaptiveConnectMode::ColdRelayFirst);

        // Direct win promotes to KnownDirect (1200ms window).
        cache.record_direct("peer1", home_fp, Some(12), None, t0 + 60);
        let direct = plan_desktop_connect(false, cache.get("peer1", home_fp, t0 + 120), base, t0 + 120, true);
        assert_eq!(direct.mode, AdaptiveConnectMode::KnownDirect);
        assert!(!direct.skip_direct_prep);
        assert_eq!(direct.relay_delay_ms, FAST_DIRECT_WINDOW_MS);

        // Explicit force_relay always takes ForcedRelay.
        let forced = plan_desktop_connect(true, cache.get("peer1", home_fp, t0 + 120), base, t0 + 120, true);
        assert_eq!(forced.mode, AdaptiveConnectMode::ForcedRelay);
        assert!(forced.skip_direct_prep);
        assert_eq!(forced.relay_delay_ms, 0);
    }
}

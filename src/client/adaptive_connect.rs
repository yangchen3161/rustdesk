#![cfg_attr(
    not(any(target_os = "android", target_os = "ios", test)),
    allow(dead_code)
)]

use hbb_common::{
    config::LocalConfig,
    tokio::{
        sync::oneshot,
        task::JoinHandle,
        time::{Duration, Instant},
    },
    websocket::is_ws_endpoint,
};
use serde::{Deserialize, Serialize};
use std::{
    net::IpAddr,
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const ADAPTIVE_ROUTE_CACHE_KEY: &str = "mobile-adaptive-route-cache";
pub(crate) const ADAPTIVE_RECOVERY_RELAY_FLUTTER_KEY: &str = "mobile-adaptive-recovery-relay";
pub(crate) const MAX_ADAPTIVE_ROUTE_RECORDS: usize = 32;
pub(crate) const ADAPTIVE_ROUTE_TTL_SECS: u64 = 24 * 60 * 60;
pub(crate) const RELAY_ONLY_PROBE_COOLDOWN_SECS: u64 = 6 * 60 * 60;

pub(crate) const COLD_RELAY_FIRST_MS: u64 = 150;
pub(crate) const FAST_DIRECT_WINDOW_MS: u64 = 600;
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

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) enum AdaptiveRoute {
    Direct,
    RelayOnly,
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
        self.upsert(
            AdaptiveRouteRecord {
                peer: peer.to_owned(),
                network_fp: network_fp.to_owned(),
                route: AdaptiveRoute::RelayOnly,
                relay_rtt_ms,
                direct_rtt_ms,
                updated_epoch_secs: now_epoch_secs,
                probe_cooldown_until_secs: now_epoch_secs
                    .saturating_add(RELAY_ONLY_PROBE_COOLDOWN_SECS),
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
/// - Known `Direct` on the current verified network gives P2P a bounded 600ms race window.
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
                    // If KnownDirect misses its 600ms window and falls back to relay,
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

/// Phase 1 RTT quality gate:
/// Only qualify P2P if direct succeeded AND `p2p_rtt_ms <= relay_rtt_ms + 15ms`
/// (when a valid non-zero relay RTT sample is known). Never downgrade a good relay
/// to a materially slower cross-ISP P2P path.
pub(crate) fn passes_p2p_rtt_quality_gate(
    p2p_rtt_ms: u32,
    relay_rtt_ms: Option<u32>,
) -> bool {
    if p2p_rtt_ms == 0 {
        return false;
    }
    match relay_rtt_ms.filter(|&rtt| rtt > 0) {
        Some(relay_rtt) => p2p_rtt_ms <= relay_rtt.saturating_add(P2P_RTT_QUALITY_MARGIN_MS),
        None => p2p_rtt_ms <= 250,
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

/// 4-stage connection timing telemetry captured in `Client::_start` and `Remote::io_loop`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ConnectStageTelemetry {
    pub prep_ms: u64,
    pub signaling_ms: u64,
    pub transport_ms: u64,
    pub auth_ms: Option<u64>,
    pub mode: &'static str,
    pub transport: &'static str,
    pub direct: bool,
    pub should_schedule_bg_p2p_probe: bool,
    pub network_fp: Option<String>,
    pub connect_relay_rtt_ms: Option<u32>,
}

impl ConnectStageTelemetry {
    pub(crate) fn event_fields(&self) -> Vec<(&'static str, String)> {
        let mut fields = vec![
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
}

/// Per-session mobile adaptive state owned by `Remote<T>` in `src/client/io_loop.rs`.
/// Automatically aborts any in-flight background probe on drop.
#[derive(Default)]
pub(crate) struct MobileAdaptiveSessionState {
    pub(crate) telemetry: Option<ConnectStageTelemetry>,
    pub(crate) auth_start: Option<Instant>,
    pub(crate) first_frame_at: Option<Instant>,
    pub(crate) latest_relay_rtt_ms: Option<u32>,
    pub(crate) relay_health: RelayHealthMonitor,
    pub(crate) probe_context: Option<BackgroundProbeContext>,
    pub(crate) probe_started: bool,
    pub(crate) probe_handle: Option<JoinHandle<()>>,
    pub(crate) probe_rx: Option<oneshot::Receiver<BackgroundProbeOutcome>>,
}

#[derive(Clone, Debug)]
pub(crate) struct BackgroundProbeContext {
    pub(crate) peer: String,
    pub(crate) key: String,
    pub(crate) token: String,
    pub(crate) rendezvous_server: String,
    pub(crate) network_fp: String,
    pub(crate) round: u32,
}

impl MobileAdaptiveSessionState {
    pub(crate) fn effective_relay_rtt_ms(&self) -> Option<u32> {
        self.latest_relay_rtt_ms
            .filter(|&rtt| rtt > 0)
            .or_else(|| {
                self.telemetry
                    .as_ref()
                    .and_then(|t| t.connect_relay_rtt_ms)
                    .filter(|&rtt| rtt > 0)
            })
    }

    pub(crate) fn on_first_frame(&mut self) {
        if self.first_frame_at.is_none() {
            self.first_frame_at = Some(Instant::now());
        }
    }

    pub(crate) fn ready_to_start_probe(&self) -> bool {
        !self.probe_started
            && self.probe_context.is_some()
            && self
                .first_frame_at
                .is_some_and(|t| t.elapsed() >= BG_P2P_PROBE_STABILIZE_DELAY)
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

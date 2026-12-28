use std::{
    collections::HashMap,
    net::{Ipv4Addr, Ipv6Addr},
    time::Duration,
};

const BRIEF_RECONNECT_HINT_TTL: Duration = Duration::from_secs(20);
const FAST_RECONNECT_RELAY_DELAY_MS: u64 = 250;
const FAST_RECONNECT_DIRECT_DELAY_MS: u64 = 1200;
const MAX_PEERS: usize = 32;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct LocalNetworkFingerprint {
    ipv4: Option<Ipv4Addr>,
    ipv6: Option<Ipv6Addr>,
    // Two different interfaces can be assigned the same private address.
    interface_index: u32,
}

impl LocalNetworkFingerprint {
    fn is_empty(self) -> bool {
        self.interface_index == 0 || (self.ipv4.is_none() && self.ipv6.is_none())
    }

    pub(crate) fn to_key_string(self) -> Option<String> {
        if self.is_empty() {
            return None;
        }
        let v4 = self
            .ipv4
            .map(|ip| ip.to_string())
            .unwrap_or_else(|| "-".to_owned());
        let v6 = self
            .ipv6
            .map(|ip| ip.to_string())
            .unwrap_or_else(|| "-".to_owned());
        Some(format!("if{}:{v4}:{v6}", self.interface_index))
    }
}

fn is_verified_physical_interface(name: &str, flags: u32) -> bool {
    // IFF_UP and IFF_LOOPBACK have the same ABI values on Darwin and Android.
    const IFF_UP: u32 = 0x1;
    const IFF_LOOPBACK: u32 = 0x8;
    if flags & IFF_UP == 0 || flags & IFF_LOOPBACK != 0 {
        return false;
    }
    #[cfg(any(target_os = "ios", test))]
    for prefix in ["en", "pdp_ip"] {
        if name
            .strip_prefix(prefix)
            .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
        {
            return true;
        }
    }
    #[cfg(any(target_os = "android", test))]
    for prefix in [
        "wlan", "swlan", "eth", "rmnet", "ccmni", "v4-rmnet", "v4-ccmni", "clat", "seth_lte", "usb",
    ] {
        if name.strip_prefix(prefix).is_some_and(|suffix| {
            suffix.is_empty()
                || suffix.starts_with(['_', '-'])
                || suffix.as_bytes()[0].is_ascii_digit()
        }) {
            return true;
        }
    }
    false
}

fn monotonic_timestamp(sec: i64, nsec: i64) -> Option<Duration> {
    if sec < 0 || !(0..1_000_000_000).contains(&nsec) {
        return None;
    }
    Some(Duration::new(sec as u64, nsec as u32))
}

fn is_brief(armed_at: Duration, now: Duration) -> bool {
    now.checked_sub(armed_at)
        .is_some_and(|age| age <= BRIEF_RECONNECT_HINT_TTL)
}

fn delay_at_release(verified: u64, base: u64, armed_at: Duration, now: Option<Duration>) -> u64 {
    if now.is_some_and(|now| is_brief(armed_at, now)) {
        verified
    } else {
        base
    }
}

struct PeerReconnectHint {
    round: u32,
    // The watchdog precedes the close flush. Only its own round may use this time.
    deferred_reset_at: Option<Duration>,
    fp: LocalNetworkFingerprint,
    prev_direct: bool,
    connected_at: Duration,
    armed_at: Option<Duration>,
}

#[derive(Default)]
struct MobileReconnectState {
    last_observed_fp: Option<LocalNetworkFingerprint>,
    last_connected_fp: Option<LocalNetworkFingerprint>,
    peer_hints: HashMap<String, PeerReconnectHint>,
    deferred_cache_reset: bool,
}

impl MobileReconnectState {
    fn matches_network(&self, fp: LocalNetworkFingerprint) -> bool {
        !fp.is_empty() && self.last_connected_fp == Some(fp)
    }

    fn invalidate(&mut self, last_observed_fp: Option<LocalNetworkFingerprint>) -> bool {
        let had_cache = self.deferred_cache_reset || self.last_connected_fp.is_some();
        *self = Self {
            last_observed_fp,
            ..Self::default()
        };
        had_cache
    }

    fn record_connected(
        &mut self,
        peer: String,
        round: u32,
        direct: bool,
        initial_fp: LocalNetworkFingerprint,
        fp: LocalNetworkFingerprint,
        now: Duration,
    ) -> bool {
        if fp.is_empty() || fp != initial_fp {
            let had_cache = self.invalidate(Some(fp));
            // Even an offline or first handshake can have populated IPv6/NAT caches on its initial state.
            return had_cache || fp != initial_fp;
        }
        if !self.matches_network(fp) {
            self.peer_hints.clear();
        }
        self.last_observed_fp = Some(fp);
        self.last_connected_fp = Some(fp);
        self.peer_hints.insert(
            peer,
            PeerReconnectHint {
                round,
                deferred_reset_at: None,
                fp,
                prev_direct: direct,
                connected_at: now,
                armed_at: None,
            },
        );
        if self.peer_hints.len() > MAX_PEERS {
            let oldest = self
                .peer_hints
                .iter()
                .min_by_key(|(_, hint)| hint.connected_at)
                .map(|(key, _)| key.clone());
            if let Some(oldest) = oldest {
                self.peer_hints.remove(&oldest);
            }
        }
        false
    }

    fn request_cache_reset(
        &mut self,
        session: Option<(&str, u32)>,
        fp: LocalNetworkFingerprint,
        now: Duration,
    ) -> bool {
        if !self.matches_network(fp) {
            self.invalidate(None);
            return true;
        }
        self.deferred_cache_reset = true;
        if let Some((peer, round)) = session {
            if let Some(hint) = self
                .peer_hints
                .get_mut(peer)
                .filter(|hint| hint.round == round)
            {
                hint.deferred_reset_at.get_or_insert(now);
            }
        }
        false
    }

    fn disconnect(
        &mut self,
        peer: &str,
        round: u32,
        fp: LocalNetworkFingerprint,
        now: Duration,
    ) -> bool {
        let same_network = self.matches_network(fp);
        let Some(hint) = self
            .peer_hints
            .get_mut(peer)
            .filter(|hint| hint.round == round)
        else {
            return false;
        };
        if !same_network {
            return self.invalidate(None);
        }
        hint.armed_at
            .get_or_insert(hint.deferred_reset_at.unwrap_or(now));
        false
    }

    fn prepare(
        &mut self,
        peer: &str,
        base: u64,
        fp: LocalNetworkFingerprint,
        now: Duration,
    ) -> (u64, Option<Duration>, bool) {
        if !self.matches_network(fp) {
            // A failed handshake may already have cached NAT/IPv6 on its route.
            let route_changed = self.last_observed_fp.is_some_and(|prior| prior != fp);
            let had_cache = self.invalidate(Some(fp));
            return (base, None, had_cache || route_changed);
        }
        if let Some(hint) = self.peer_hints.remove(peer) {
            if let Some(at) = hint
                .armed_at
                .or(hint.deferred_reset_at)
                .filter(|&at| hint.fp == fp && is_brief(at, now))
            {
                let cap = if hint.prev_direct {
                    FAST_RECONNECT_DIRECT_DELAY_MS
                } else {
                    FAST_RECONNECT_RELAY_DELAY_MS
                };
                return (base.min(cap), Some(at), false);
            }
        }
        (base, None, std::mem::take(&mut self.deferred_cache_reset))
    }

    fn verify_race(
        &mut self,
        original: LocalNetworkFingerprint,
        current: LocalNetworkFingerprint,
        armed_at: Duration,
        now: Duration,
        prepared: u64,
        base: u64,
    ) -> (u64, bool) {
        if !self.matches_network(original) {
            return (base, false);
        }
        if original != current || current.is_empty() {
            self.invalidate(None);
            return (base, true);
        }
        if !is_brief(armed_at, now) {
            return (base, std::mem::take(&mut self.deferred_cache_reset));
        }
        (prepared, false)
    }
}

#[cfg(any(target_os = "android", target_os = "ios"))]
pub(crate) mod mobile {
    use super::{
        delay_at_release, is_verified_physical_interface, monotonic_timestamp, Duration, HashMap,
        Ipv4Addr, Ipv6Addr, LocalNetworkFingerprint, MobileReconnectState,
    };
    use crate::client::adaptive_connect::{
        current_epoch_secs, plan_mobile_connect, AdaptiveConnectMode, AdaptiveConnectPlan,
        AdaptiveRouteCache, COLD_RELAY_FIRST_MS, TURN_PREFERENCE_TTL_SECS,
    };
    use hbb_common::{
        libc, log,
        tokio::{self, sync::oneshot},
    };
    use std::{
        ffi::CStr,
        future::Future,
        net::{IpAddr, SocketAddr, UdpSocket},
        sync::{mpsc, Mutex, OnceLock},
        thread,
    };

    #[derive(Default)]
    struct MobileWorkerState {
        reconnect: MobileReconnectState,
        adaptive_cache: Option<AdaptiveRouteCache>,
        turn_preferences: HashMap<(String, String), u64>,
    }

    impl MobileWorkerState {
        fn adaptive_cache_mut(&mut self) -> &mut AdaptiveRouteCache {
            self.adaptive_cache
                .get_or_insert_with(AdaptiveRouteCache::load_from_local_config)
        }

        fn is_turn_preferred(&mut self, peer_id: &str, network_fp: &str, now_epoch: u64) -> bool {
            self.turn_preferences
                .retain(|_, expires_at| *expires_at > now_epoch);
            self.turn_preferences
                .get(&(peer_id.to_owned(), network_fp.to_owned()))
                .is_some_and(|&expires_at| expires_at > now_epoch)
        }

        fn mark_turn_preferred(&mut self, peer_id: String, network_fp: String, now_epoch: u64) {
            if peer_id.is_empty() || network_fp.is_empty() {
                return;
            }
            self.turn_preferences
                .retain(|_, expires_at| *expires_at > now_epoch);
            self.turn_preferences.insert(
                (peer_id, network_fp),
                now_epoch.saturating_add(TURN_PREFERENCE_TTL_SECS),
            );
        }

        fn clear_turn_preferred(&mut self, peer_id: &str, network_fp: &str) {
            self.turn_preferences
                .remove(&(peer_id.to_owned(), network_fp.to_owned()));
        }
    }

    type Work = Box<dyn FnOnce(&Mutex<MobileWorkerState>) + Send>;

    // The watchdog hook is synchronous. Queue its probe before the next attempt's
    // probe, even when the watchdog's Tokio runtime exits immediately afterwards.
    fn enqueue(work: impl FnOnce(&Mutex<MobileWorkerState>) + Send + 'static) -> bool {
        static QUEUE: OnceLock<Option<mpsc::Sender<Work>>> = OnceLock::new();
        let queue = QUEUE.get_or_init(|| {
            let (tx, rx) = mpsc::channel::<Work>();
            let worker = thread::Builder::new()
                .name("mobile-reconnect".into())
                .spawn(move || {
                    let tracker = Mutex::new(MobileWorkerState::default());
                    for work in rx {
                        work(&tracker);
                    }
                });
            match worker {
                Ok(_) => Some(tx),
                Err(e) => {
                    log::warn!("Cannot start mobile reconnect worker: {e}");
                    None
                }
            }
        });
        let Some(queue) = queue else {
            return false;
        };
        if queue.send(Box::new(work)).is_err() {
            log::trace!("Mobile reconnect worker unavailable");
            return false;
        }
        true
    }

    fn route_source(bind: IpAddr, target: IpAddr) -> Option<IpAddr> {
        let socket = UdpSocket::bind(SocketAddr::new(bind, 0)).ok()?;
        socket.connect(SocketAddr::new(target, 53)).ok()?;
        Some(socket.local_addr().ok()?.ip())
    }

    fn fingerprint() -> LocalNetworkFingerprint {
        let ipv4 = match route_source(
            Ipv4Addr::UNSPECIFIED.into(),
            Ipv4Addr::new(8, 8, 8, 8).into(),
        ) {
            Some(IpAddr::V4(ip)) => Some(ip),
            _ => None,
        };
        let ipv6 = match route_source(
            Ipv6Addr::UNSPECIFIED.into(),
            crate::common::IPV6_ROUTE_PROBE.into(),
        ) {
            Some(IpAddr::V6(ip)) => Some(ip),
            _ => None,
        };
        let interface_index = if ipv4.is_some() || ipv6.is_some() {
            source_interface(ipv4, ipv6)
        } else {
            None
        };
        LocalNetworkFingerprint {
            ipv4,
            ipv6,
            interface_index: interface_index.unwrap_or_default(),
        }
    }

    // Accept only one unambiguous interface owning all the kernel-selected sources.
    fn source_interface(ipv4: Option<Ipv4Addr>, ipv6: Option<Ipv6Addr>) -> Option<u32> {
        let mut list = std::ptr::null_mut();
        #[cfg(target_os = "android")]
        let bionic = unsafe { hbb_common::libloading::Library::new("libc.so") }.ok()?;
        #[cfg(target_os = "android")]
        let (getifaddrs, freeifaddrs) = unsafe {
            // API 24+ has a matched allocator/free pair in bionic. The bundled
            // API 21 shim uses RTM_GETLINK, restricted for modern Android apps.
            type Get = unsafe extern "C" fn(*mut *mut libc::ifaddrs) -> libc::c_int;
            type Free = unsafe extern "C" fn(*mut libc::ifaddrs);
            match (
                bionic.get::<Get>(b"getifaddrs\0"),
                bionic.get::<Free>(b"freeifaddrs\0"),
            ) {
                (Ok(get), Ok(free)) => (*get, *free),
                _ => (libc::getifaddrs as Get, libc::freeifaddrs as Free),
            }
        };
        #[cfg(target_os = "ios")]
        let (getifaddrs, freeifaddrs) = (libc::getifaddrs, libc::freeifaddrs);
        // SAFETY: getifaddrs owns this list until the matching freeifaddrs below.
        unsafe {
            if getifaddrs(&mut list) != 0 {
                return None;
            }
            let mut current = list;
            let (mut found_v4, mut found_v6, mut index) = (false, false, 0);
            while let Some(entry) = current.as_ref() {
                current = entry.ifa_next;
                let Some(addr) = entry.ifa_addr.as_ref() else {
                    continue;
                };
                match i32::from(addr.sa_family) {
                    libc::AF_INET => {
                        let addr = (*entry.ifa_addr.cast::<libc::sockaddr_in>())
                            .sin_addr
                            .s_addr;
                        if Some(Ipv4Addr::from(addr.to_ne_bytes())) != ipv4 {
                            continue;
                        }
                        found_v4 = true;
                    }
                    libc::AF_INET6 => {
                        let addr = (*entry.ifa_addr.cast::<libc::sockaddr_in6>())
                            .sin6_addr
                            .s6_addr;
                        if Some(Ipv6Addr::from(addr)) != ipv6 {
                            continue;
                        }
                        found_v6 = true;
                    }
                    _ => continue,
                }
                let next = if entry.ifa_name.is_null() {
                    0
                } else {
                    let name = CStr::from_ptr(entry.ifa_name).to_str().unwrap_or_default();
                    if is_verified_physical_interface(name, entry.ifa_flags) {
                        libc::if_nametoindex(entry.ifa_name)
                    } else {
                        0
                    }
                };
                if next == 0 || (index != 0 && index != next) {
                    index = 0;
                    break;
                }
                index = next;
            }
            freeifaddrs(list);
            (index != 0 && found_v4 == ipv4.is_some() && found_v6 == ipv6.is_some())
                .then_some(index)
        }
    }

    fn sleep_aware_now() -> Option<Duration> {
        #[cfg(target_os = "android")]
        let clock = libc::CLOCK_BOOTTIME;
        #[cfg(target_os = "ios")]
        let clock = libc::CLOCK_MONOTONIC;
        let mut ts = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        if unsafe { libc::clock_gettime(clock, &mut ts) } != 0 {
            return None;
        }
        monotonic_timestamp(ts.tv_sec as i64, ts.tv_nsec as i64)
    }

    fn observation(
        fp: LocalNetworkFingerprint,
        now: Option<Duration>,
    ) -> (LocalNetworkFingerprint, Duration) {
        match now {
            Some(now) => (fp, now),
            None => Default::default(),
        }
    }

    #[derive(Clone)]
    struct SessionRound {
        peer_id: String,
        peer: String,
        round: u32,
    }

    // Client::start and the watchdog run inside this I/O future. Keep the immutable
    // round that owns both callbacks even if the UI has already started a new one.
    tokio::task_local! { static SESSION: SessionRound; }

    pub(crate) async fn track_session(
        peer: &str,
        session_id: u64,
        round: u32,
        io: impl Future<Output = ()>,
    ) {
        let session = SessionRound {
            peer_id: peer.to_owned(),
            peer: format!("{peer}/{session_id}"),
            round,
        };
        SESSION.scope(session.clone(), io).await;
        let now = sleep_aware_now();
        enqueue(move |state| {
            let (fp, now) = observation(fingerprint(), now);
            if state
                .lock()
                .unwrap()
                .reconnect
                .disconnect(&session.peer, session.round, fp, now)
            {
                crate::common::clear_network_caches_for_connect(true);
            }
        });
    }

    pub(crate) fn on_cache_reset_requested() {
        let session = SESSION.try_with(Clone::clone).ok();
        let now = sleep_aware_now();
        if !enqueue(move |state| {
            let (fp, now) = observation(fingerprint(), now);
            let owner = session.as_ref().map(|s| (s.peer.as_str(), s.round));
            if state
                .lock()
                .unwrap()
                .reconnect
                .request_cache_reset(owner, fp, now)
            {
                crate::common::clear_network_caches_for_connect(true);
            }
        }) {
            crate::common::clear_network_caches_for_connect(true);
        }
    }

    pub(crate) async fn current_network_fp_key() -> Option<String> {
        let (tx, rx) = oneshot::channel();
        if !enqueue(move |_state| {
            let _ = tx.send(fingerprint().to_key_string());
        }) {
            return None;
        }
        rx.await.ok().flatten()
    }

    pub(crate) fn record_probe_outcome(
        peer_id: String,
        network_fp: String,
        direct_qualified: bool,
        direct_rtt_ms: Option<u32>,
        relay_rtt_ms: Option<u32>,
    ) {
        enqueue(move |state| {
            let now_epoch = current_epoch_secs();
            let mut guard = state.lock().unwrap();
            let cache = guard.adaptive_cache_mut();
            if direct_qualified {
                cache.record_direct(&peer_id, &network_fp, direct_rtt_ms, relay_rtt_ms, now_epoch);
            } else {
                cache.record_relay_only(
                    &peer_id,
                    &network_fp,
                    relay_rtt_ms,
                    direct_rtt_ms,
                    now_epoch,
                );
            }
            cache.save_to_local_config();
            if direct_qualified {
                guard.clear_turn_preferred(&peer_id, &network_fp);
            }
        });
    }

    pub(crate) fn mark_turn_preferred(peer_id: String, network_fp: String) {
        enqueue(move |state| {
            let now_epoch = current_epoch_secs();
            state
                .lock()
                .unwrap()
                .mark_turn_preferred(peer_id, network_fp, now_epoch);
        });
    }

    #[derive(Clone, Copy)]
    pub(crate) struct RaceDelay<'a> {
        pub(crate) base_ms: u64,
        pub(crate) attempt: Option<&'a Attempt>,
    }

    impl From<u64> for RaceDelay<'_> {
        fn from(base_ms: u64) -> Self {
            Self {
                base_ms,
                attempt: None,
            }
        }
    }

    impl RaceDelay<'_> {
        pub(crate) async fn verified(self) -> u64 {
            match self.attempt {
                Some(attempt) => {
                    attempt
                        .relay_delay_for_race(attempt.prepared_ms, self.base_ms)
                        .await
                }
                None => self.base_ms,
            }
        }
    }

    pub(crate) struct Attempt {
        session: SessionRound,
        fp: LocalNetworkFingerprint,
        network_fp_key: Option<String>,
        prepared_ms: u64,
        armed_at: Option<Duration>,
        plan: AdaptiveConnectPlan,
        weak_network_turn_armed: bool,
    }

    impl Attempt {
        pub(crate) async fn prepare_adaptive(base: u64, force_relay: bool) -> Option<Self> {
            let session = SESSION.try_with(Clone::clone).ok()?;
            let (tx, rx) = oneshot::channel();
            if !enqueue(move |state| {
                let (fp, now) = observation(fingerprint(), sleep_aware_now());
                let now_epoch = current_epoch_secs();
                let network_fp_key = fp.to_key_string();
                let mut guard = state.lock().unwrap();
                let (prepared_ms, armed_at, clear) =
                    guard.reconnect.prepare(&session.peer, base, fp, now);
                if clear {
                    crate::common::clear_network_caches_for_connect(true);
                }
                let plan = {
                    let cache = guard.adaptive_cache_mut();
                    let record = network_fp_key
                        .as_deref()
                        .and_then(|key| cache.get(&session.peer_id, key, now_epoch));
                    plan_mobile_connect(
                        force_relay,
                        record,
                        base,
                        now_epoch,
                        network_fp_key.is_some(),
                    )
                };
                let weak_network_turn_armed = network_fp_key
                    .as_deref()
                    .is_some_and(|key| guard.is_turn_preferred(&session.peer_id, key, now_epoch));
                let _ = tx.send(Self {
                    session,
                    fp,
                    network_fp_key,
                    prepared_ms,
                    armed_at,
                    plan,
                    weak_network_turn_armed,
                });
            }) {
                return None;
            }
            rx.await.ok()
        }

        pub(crate) fn plan(&self) -> AdaptiveConnectPlan {
            self.plan
        }

        pub(crate) fn network_fp_key(&self) -> Option<&str> {
            self.network_fp_key.as_deref()
        }

        pub(crate) fn weak_network_turn_armed(&self) -> bool {
            self.weak_network_turn_armed
        }

        pub(crate) async fn relay_delay_for_race(
            &self,
            prepared_delay_ms: u64,
            base_delay_ms: u64,
        ) -> u64 {
            if matches!(
                self.plan.mode,
                AdaptiveConnectMode::ForcedRelay | AdaptiveConnectMode::KnownRelayFastPath
            ) {
                return 0;
            }
            let adaptive_cap = self.plan.relay_delay_ms.min(base_delay_ms);
            let original = self.fp;
            let armed_at = self.armed_at;
            let (tx, rx) = oneshot::channel();
            if !enqueue(move |state| {
                let (fp, now) = observation(fingerprint(), sleep_aware_now());
                let mut guard = state.lock().unwrap();
                let (delay, clear) = if !original.is_empty() && (fp != original || fp.is_empty()) {
                    let _ = guard.reconnect.invalidate(None);
                    (base_delay_ms.min(COLD_RELAY_FIRST_MS), true)
                } else if let Some(at) = armed_at {
                    let (verified, clear) = guard.reconnect.verify_race(
                        original,
                        fp,
                        at,
                        now,
                        prepared_delay_ms,
                        base_delay_ms,
                    );
                    (verified.min(adaptive_cap), clear)
                } else {
                    (adaptive_cap, false)
                };
                if clear {
                    crate::common::clear_network_caches_for_connect(true);
                }
                let _ = tx.send(delay);
            }) {
                return adaptive_cap;
            }
            match rx.await {
                Ok(delay) => {
                    if let Some(at) = armed_at {
                        delay_at_release(delay, adaptive_cap, at, sleep_aware_now())
                            .min(adaptive_cap)
                    } else {
                        delay.min(base_delay_ms)
                    }
                }
                Err(_) => adaptive_cap,
            }
        }

        pub(crate) fn record_connected(
            self,
            direct: bool,
            rtt_ms: Option<u32>,
            force_relay: bool,
        ) {
            let now = sleep_aware_now();
            enqueue(move |state| {
                let (fp, now) = observation(fingerprint(), now);
                let now_epoch = current_epoch_secs();
                let mut guard = state.lock().unwrap();
                let clear = guard.reconnect.record_connected(
                    self.session.peer,
                    self.session.round,
                    direct,
                    self.fp,
                    fp,
                    now,
                );
                if clear {
                    crate::common::clear_network_caches_for_connect(true);
                }
                if !force_relay && fp == self.fp {
                    if let Some(fp_key) = fp.to_key_string() {
                        if direct {
                            let cache = guard.adaptive_cache_mut();
                            cache.record_direct(
                                &self.session.peer_id,
                                &fp_key,
                                rtt_ms,
                                None,
                                now_epoch,
                            );
                            cache.save_to_local_config();
                            guard.clear_turn_preferred(&self.session.peer_id, &fp_key);
                        }
                    }
                }
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: u64 = 2500;
    const CONNECT: Duration = Duration::from_secs(2);
    const DROP: Duration = Duration::from_secs(302);
    const A: &str = "peer/1";
    const B: &str = "peer/2";

    fn route() -> LocalNetworkFingerprint {
        LocalNetworkFingerprint {
            ipv4: Some(Ipv4Addr::new(10, 0, 0, 1)),
            ipv6: Some(Ipv6Addr::LOCALHOST),
            interface_index: 1,
        }
    }

    fn connected() -> MobileReconnectState {
        let mut state = MobileReconnectState::default();
        state.record_connected(A.to_owned(), 1, false, route(), route(), CONNECT);
        state.record_connected(B.to_owned(), 1, true, route(), route(), CONNECT);
        state
    }

    #[test]
    fn failed_handshakes_clear_caches_only_when_the_observed_route_changes() {
        let mut s = MobileReconnectState::default();
        let cellular = route();
        let wifi = LocalNetworkFingerprint {
            interface_index: 2,
            ..cellular
        };
        for (fp, clear) in [
            (cellular, false),
            (wifi, true),
            (wifi, false),
            (cellular, true),
        ] {
            // No successful connection or disconnect between these attempts.
            assert_eq!(s.prepare(A, BASE, fp, CONNECT), (BASE, None, clear));
        }
    }

    #[test]
    fn wifi_after_an_unverified_route_clears_the_cache_without_shortening_the_delay() {
        let offline = LocalNetworkFingerprint::default();
        for connected_without_verified_route in [false, true] {
            let mut s = MobileReconnectState::default();
            assert_eq!(s.prepare(A, BASE, offline, CONNECT), (BASE, None, false));
            assert_eq!(s.prepare(A, BASE, offline, CONNECT), (BASE, None, false));
            if connected_without_verified_route {
                s.record_connected(A.to_owned(), 1, false, offline, offline, CONNECT);
            }
            assert_eq!(s.prepare(A, BASE, route(), CONNECT), (BASE, None, true));
            assert_eq!(s.prepare(A, BASE, route(), CONNECT), (BASE, None, false));
        }
    }

    #[test]
    fn first_handshake_clears_departed_caches_when_the_route_changes_before_success() {
        let mut s = MobileReconnectState::default();
        let cellular = route();
        let wifi = LocalNetworkFingerprint {
            interface_index: 2,
            ..cellular
        };
        assert_eq!(s.prepare(A, BASE, cellular, CONNECT), (BASE, None, false));
        assert!(s.record_connected(A.to_owned(), 1, true, cellular, wifi, CONNECT));
        assert!(s.last_connected_fp.is_none());
        assert!(s.peer_hints.is_empty());
        assert_eq!(s.prepare(A, BASE, wifi, DROP), (BASE, None, false));
        assert!(!s.record_connected(A.to_owned(), 2, true, wifi, wifi, DROP));
    }

    #[test]
    fn watchdog_can_retry_before_close_flush_without_arming_another_round() {
        let mut s = connected();
        let expired = DROP - Duration::from_secs(30);
        let retry = DROP + Duration::from_millis(1);
        assert!(!s.disconnect(B, 1, route(), expired));
        assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
        assert_eq!(s.prepare(A, BASE, route(), retry), (250, Some(DROP), false));
        assert_eq!(s.prepare(B, BASE, route(), retry), (BASE, None, true));

        s.record_connected(A.to_owned(), 2, true, route(), route(), retry);
        let late = DROP + Duration::from_millis(30);
        assert!(!s.disconnect(A, 1, route(), late));
        assert!(!s.disconnect(A, 1, LocalNetworkFingerprint::default(), late));
        let replacement = &s.peer_hints[A];
        assert_eq!(replacement.round, 2);
        assert_eq!(replacement.armed_at, None);
        assert_eq!(replacement.deferred_reset_at, None);
        assert!(!s.disconnect(A, 2, route(), late));
        assert_eq!(s.prepare(A, BASE, route(), late), (1200, Some(late), false));
    }

    #[test]
    fn a_watchdog_cannot_renew_an_earlier_disconnect_or_arm_a_live_sibling() {
        let mut s = connected();
        let expired = DROP - Duration::from_secs(30);
        assert!(!s.disconnect(A, 1, route(), expired));
        assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
        assert_eq!(s.prepare(B, BASE, route(), DROP), (BASE, None, true));
        assert_eq!(s.prepare(A, BASE, route(), DROP), (BASE, None, false));
    }

    #[test]
    fn ordinary_eof_clears_departed_route_once_without_probing_a_fresh_connect() {
        let wifi = LocalNetworkFingerprint {
            interface_index: 2,
            ..route()
        };
        for switch_before_eof in [false, true] {
            let mut s = connected();
            let disconnect_fp = if switch_before_eof { wifi } else { route() };
            assert_eq!(s.disconnect(A, 1, disconnect_fp, DROP), switch_before_eof);
            assert_eq!(
                s.prepare(A, BASE, wifi, DROP),
                (BASE, None, !switch_before_eof)
            );
            assert_eq!(s.prepare(A, BASE, wifi, DROP), (BASE, None, false));
        }
        let mut cold = MobileReconnectState::default();
        assert_eq!(cold.prepare(A, BASE, wifi, DROP), (BASE, None, false));
    }

    #[test]
    fn caller_rechecks_deadline_after_receiving_the_workers_short_delay() {
        let deadline = DROP + BRIEF_RECONNECT_HINT_TTL;
        let mut s = connected();
        assert!(!s.disconnect(A, 1, route(), DROP));
        let (delay, armed, _) = s.prepare(A, BASE, route(), DROP);
        let at = armed.unwrap();
        let (verified, _) = s.verify_race(route(), route(), at, deadline, delay, BASE);
        assert_eq!(delay_at_release(verified, BASE, at, Some(deadline)), 250);
        assert_eq!(
            delay_at_release(verified, BASE, at, Some(deadline + Duration::from_nanos(1))),
            BASE
        );
        assert_eq!(delay_at_release(verified, BASE, at, None), BASE);
    }

    #[test]
    fn only_up_physical_interfaces_qualify() {
        for name in [
            "en0",
            "pdp_ip0",
            "wlan0",
            "swlan0",
            "eth0",
            "rmnet_data0",
            "ccmni0",
            "v4-rmnet_data0",
            "v4-ccmni0",
            "clat4",
            "seth_lte0",
            "usb0",
        ] {
            assert!(is_verified_physical_interface(name, 1), "{name}");
            assert!(!is_verified_physical_interface(name, 0), "{name} down");
            assert!(!is_verified_physical_interface(name, 9), "{name} loopback");
        }
        for name in [
            "utun0",
            "tun0",
            "tap0",
            "wg0",
            "ipsec0",
            "ppp0",
            "tailscale0",
            "lo0",
            "encrypted0",
            "wlanvpn",
            "custom0",
        ] {
            assert!(!is_verified_physical_interface(name, 1), "{name}");
        }
    }

    #[test]
    fn eof_after_five_minutes_arms_only_the_disconnected_session_once() {
        let mut s = connected();
        assert!(!s.disconnect(A, 1, route(), DROP));
        assert_eq!(s.prepare(B, BASE, route(), DROP), (BASE, None, false));
        assert_eq!(
            s.prepare(A, BASE, route(), DROP + BRIEF_RECONNECT_HINT_TTL),
            (250, Some(DROP), false)
        );
        assert_eq!(s.prepare(A, BASE, route(), DROP), (BASE, None, false));
    }

    #[test]
    fn watchdog_deferral_does_not_arm_siblings_and_direct_honors_user_cap() {
        for (base, expected) in [(BASE, 1200), (80, 80)] {
            let mut s = connected();
            assert!(!s.request_cache_reset(Some((B, 1)), route(), DROP));
            assert!(!s.disconnect(B, 1, route(), DROP));
            assert_eq!(
                s.prepare(B, base, route(), DROP),
                (expected, Some(DROP), false)
            );
            assert_eq!(s.prepare(A, base, route(), DROP), (base, None, true));
            assert_eq!(s.prepare(A, base, route(), DROP), (base, None, false));
        }
    }

    #[test]
    fn sleep_expires_hint_without_rearming_or_extending_it() {
        let wake = DROP + Duration::from_secs(60);
        let mut s = connected();
        assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
        assert!(!s.disconnect(A, 1, route(), DROP));
        assert!(!s.disconnect(A, 1, route(), wake));
        assert_eq!(s.prepare(A, BASE, route(), wake), (BASE, None, true));
        assert!(!is_brief(wake, DROP));
        assert_eq!(monotonic_timestamp(1, 123), Some(Duration::new(1, 123)));
        for (sec, ns) in [(-1, 0), (1, -1), (1, 1_000_000_000)] {
            assert_eq!(monotonic_timestamp(sec, ns), None);
        }
    }

    #[test]
    fn cold_attempt_flushes_deferred_reset_once() {
        for changed in [
            LocalNetworkFingerprint::default(),
            LocalNetworkFingerprint {
                ipv4: None,
                ..route()
            },
            LocalNetworkFingerprint {
                interface_index: 2,
                ..route()
            },
        ] {
            let mut s = MobileReconnectState::default();
            assert_eq!(s.prepare(A, BASE, changed, DROP), (BASE, None, false));
            let mut s = connected();
            assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
            assert_eq!(s.prepare(A, BASE, changed, DROP), (BASE, None, true));
            assert_eq!(s.prepare(A, BASE, changed, DROP), (BASE, None, false));

            let mut s = connected();
            assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
            assert!(s.disconnect(A, 1, changed, DROP));
            assert_eq!(s.prepare(A, BASE, changed, DROP), (BASE, None, false));
            let mut s = connected();
            assert!(s.request_cache_reset(Some((A, 1)), changed, DROP));
            assert_eq!(s.prepare(A, BASE, changed, DROP), (BASE, None, false));
        }
    }

    #[test]
    fn handoff_or_sleep_during_negotiation_restores_the_full_race_window() {
        for (current, now) in [
            (
                LocalNetworkFingerprint {
                    ipv6: None,
                    ..route()
                },
                DROP,
            ),
            (
                LocalNetworkFingerprint {
                    interface_index: 2,
                    ..route()
                },
                DROP,
            ),
            (LocalNetworkFingerprint::default(), DROP),
            (route(), DROP + Duration::from_secs(60)),
        ] {
            let mut s = connected();
            assert!(!s.request_cache_reset(Some((A, 1)), route(), DROP));
            assert!(!s.disconnect(A, 1, route(), DROP));
            let (delay, armed, _) = s.prepare(A, BASE, route(), DROP);
            assert_eq!(
                s.verify_race(route(), route(), armed.unwrap(), DROP, delay, BASE),
                (250, false)
            );
            assert_eq!(
                s.verify_race(route(), current, armed.unwrap(), now, delay, BASE),
                (BASE, true)
            );
            assert_eq!(
                s.verify_race(route(), current, armed.unwrap(), now, delay, BASE),
                (BASE, false)
            );
        }
    }

    #[test]
    fn recent_32_sessions_keep_their_own_hints() {
        let mut s = MobileReconnectState::default();
        for n in 0..=32 {
            s.record_connected(
                n.to_string(),
                1,
                false,
                route(),
                route(),
                CONNECT + Duration::from_secs(n),
            );
        }
        for n in 0..=32 {
            let peer = n.to_string();
            assert!(!s.disconnect(&peer, 1, route(), DROP));
            let expected = if n == 0 {
                (BASE, None, false)
            } else {
                (250, Some(DROP), false)
            };
            assert_eq!(s.prepare(&peer, BASE, route(), DROP), expected);
        }
    }

    #[test]
    fn offline_start_completing_on_wifi_clears_negative_ipv6_cache() {
        let offline = LocalNetworkFingerprint::default();
        let wifi = route();
        let mut s = MobileReconnectState::default();
        // First offline attempt records empty observation without needless cold reset.
        assert_eq!(s.prepare(A, BASE, offline, CONNECT), (BASE, None, false));
        // Retry begins offline and completes once Wi-Fi comes online mid-handshake.
        assert_eq!(s.prepare(A, BASE, offline, CONNECT), (BASE, None, false));
        assert!(s.record_connected(A.into(), 1, false, offline, wifi, CONNECT));
        // Subsequent Wi-Fi attempt now starts with fresh caches and full base window.
        assert_eq!(s.prepare(A, BASE, wifi, DROP), (BASE, None, false));
    }

    #[test]
    fn adaptive_route_cache_lru_and_ttl_eviction() {
        use crate::client::adaptive_connect::{
            AdaptiveRoute, AdaptiveRouteCache, ADAPTIVE_ROUTE_TTL_SECS, MAX_ADAPTIVE_ROUTE_RECORDS,
        };
        let fp = route().to_key_string().unwrap();
        let mut cache = AdaptiveRouteCache::default();
        let t0 = 1_700_000_000u64;
        for i in 0..=(MAX_ADAPTIVE_ROUTE_RECORDS + 3) {
            cache.record_relay_only(
                &format!("peer-{i}"),
                &fp,
                Some(35),
                None,
                t0 + i as u64,
            );
        }
        assert_eq!(cache.records.len(), MAX_ADAPTIVE_ROUTE_RECORDS);
        // Oldest entries (0..=3) evicted; newest retained.
        assert!(cache.get("peer-0", &fp, t0 + 40).is_none());
        assert!(cache.get("peer-3", &fp, t0 + 40).is_none());
        let newest = cache
            .get(&format!("peer-{}", MAX_ADAPTIVE_ROUTE_RECORDS + 3), &fp, t0 + 40)
            .expect("newest record must exist");
        assert_eq!(newest.route, AdaptiveRoute::RelayOnly);
        // Round-trip JSON persistence
        let decoded = AdaptiveRouteCache::from_json(&cache.to_json());
        assert_eq!(decoded, cache);
        // Expired after 24h TTL
        let expired_time = t0 + MAX_ADAPTIVE_ROUTE_RECORDS as u64 + ADAPTIVE_ROUTE_TTL_SECS + 10;
        assert!(
            decoded
                .get(
                    &format!("peer-{}", MAX_ADAPTIVE_ROUTE_RECORDS + 3),
                    &fp,
                    expired_time,
                )
                .is_none()
        );
    }

    #[test]
    fn adaptive_plan_three_modes_and_force_relay_guardrail() {
        use crate::client::adaptive_connect::{
            plan_mobile_connect, AdaptiveConnectMode, AdaptiveRouteCache, COLD_RELAY_FIRST_MS,
            FAST_DIRECT_WINDOW_MS, RELAY_ONLY_PROBE_COOLDOWN_SECS,
        };
        let wifi_fp = route().to_key_string().unwrap();
        let cell_fp = LocalNetworkFingerprint {
            interface_index: 2,
            ..route()
        }
        .to_key_string()
        .unwrap();
        let t0 = 1_700_000_000u64;
        let mut cache = AdaptiveRouteCache::default();

        // 1. Cold start -> 150ms relay-first + schedule Phase 1 probe.
        let cold = plan_mobile_connect(false, cache.get("mac1", &wifi_fp, t0), BASE, t0, true);
        assert_eq!(cold.mode, AdaptiveConnectMode::ColdRelayFirst);
        assert!(!cold.skip_direct_prep);
        assert_eq!(cold.relay_delay_ms, COLD_RELAY_FIRST_MS);
        assert!(cold.should_schedule_bg_p2p_probe);

        // 2. Known RelayOnly within cooldown -> 0ms direct relay fast path, NO bg probe.
        cache.record_relay_only("mac1", &wifi_fp, Some(38), None, t0);
        let fast = plan_mobile_connect(
            false,
            cache.get("mac1", &wifi_fp, t0 + 60),
            BASE,
            t0 + 60,
            true,
        );
        assert_eq!(fast.mode, AdaptiveConnectMode::KnownRelayFastPath);
        assert!(fast.skip_direct_prep);
        assert_eq!(fast.relay_delay_ms, 0);
        assert!(!fast.should_schedule_bg_p2p_probe);

        // 2b. Cooldown expired on same network -> still 0ms fast path, allows gentle re-probe.
        let after_cd = t0 + RELAY_ONLY_PROBE_COOLDOWN_SECS + 1;
        let fast_reprobe = plan_mobile_connect(
            false,
            cache.get("mac1", &wifi_fp, after_cd),
            BASE,
            after_cd,
            true,
        );
        assert_eq!(fast_reprobe.mode, AdaptiveConnectMode::KnownRelayFastPath);
        assert!(fast_reprobe.skip_direct_prep);
        assert!(fast_reprobe.should_schedule_bg_p2p_probe);

        // 2c. Network switch (Wi-Fi -> 5G) invalidates RelayOnly cooldown immediately!
        let switched = plan_mobile_connect(
            false,
            cache.get("mac1", &cell_fp, t0 + 60),
            BASE,
            t0 + 60,
            true,
        );
        assert_eq!(switched.mode, AdaptiveConnectMode::ColdRelayFirst);
        assert!(!switched.skip_direct_prep);
        assert_eq!(switched.relay_delay_ms, COLD_RELAY_FIRST_MS);
        assert!(switched.should_schedule_bg_p2p_probe);

        // 3. Known Direct -> 1200ms P2P race window for WebRTC ICE + DTLS.
        cache.record_direct("mac1", &wifi_fp, Some(12), Some(38), t0 + 100);
        let direct = plan_mobile_connect(
            false,
            cache.get("mac1", &wifi_fp, t0 + 120),
            BASE,
            t0 + 120,
            true,
        );
        assert_eq!(direct.mode, AdaptiveConnectMode::KnownDirect);
        assert!(!direct.skip_direct_prep);
        assert_eq!(direct.relay_delay_ms, FAST_DIRECT_WINDOW_MS);

        // 4. Explicit force_relay guardrail -> 0ms forced relay, NEVER schedules probe.
        let forced = plan_mobile_connect(
            true,
            cache.get("mac1", &wifi_fp, t0 + 120),
            BASE,
            t0 + 120,
            true,
        );
        assert_eq!(forced.mode, AdaptiveConnectMode::ForcedRelay);
        assert!(forced.skip_direct_prep);
        assert_eq!(forced.relay_delay_ms, 0);
        assert!(!forced.should_schedule_bg_p2p_probe);

        // 5. Unverified/empty network fingerprint -> never claims fast path or schedules probe.
        let unverified = plan_mobile_connect(false, None, BASE, t0, false);
        assert_eq!(unverified.mode, AdaptiveConnectMode::ColdRelayFirst);
        assert_eq!(unverified.relay_delay_ms, COLD_RELAY_FIRST_MS);
        assert!(!unverified.should_schedule_bg_p2p_probe);
    }

    #[test]
    fn agile_mobile_retry_backoff_tables() {
        use crate::client::adaptive_connect::{
            mobile_punch_hole_attempt_timeout_ms, mobile_request_relay_attempt_timeout_ms,
        };
        assert_eq!(mobile_punch_hole_attempt_timeout_ms(1), 800);
        assert_eq!(mobile_punch_hole_attempt_timeout_ms(2), 1_500);
        assert_eq!(mobile_punch_hole_attempt_timeout_ms(3), 3_000);
        assert_eq!(mobile_request_relay_attempt_timeout_ms(1, 18_000), 2_000);
        assert_eq!(mobile_request_relay_attempt_timeout_ms(2, 18_000), 4_000);
        assert_eq!(mobile_request_relay_attempt_timeout_ms(3, 18_000), 18_000);
        assert_eq!(mobile_request_relay_attempt_timeout_ms(1, 1_000), 1_000);
    }

    #[test]
    fn p2p_rtt_quality_gate_rejects_slower_p2p_and_probe_guardrails() {
        use crate::client::adaptive_connect::{
            passes_p2p_rtt_quality_gate, BackgroundProbeGuard,
        };
        // Good relay (45ms) rejects slow cross-ISP P2P (120ms, or 61ms > 45+15).
        assert!(!passes_p2p_rtt_quality_gate(120, Some(45)));
        assert!(!passes_p2p_rtt_quality_gate(61, Some(45)));
        // Accepts P2P within margin (<= 45 + 15 = 60ms) or faster (12ms).
        assert!(passes_p2p_rtt_quality_gate(60, Some(45)));
        assert!(passes_p2p_rtt_quality_gate(12, Some(45)));
        assert!(!passes_p2p_rtt_quality_gate(0, Some(45)));
        // Missing/zero live relay TestDelay RTT fails closed (no apples-to-oranges guess).
        assert!(!passes_p2p_rtt_quality_gate(40, None));
        assert!(!passes_p2p_rtt_quality_gate(40, Some(0)));
        assert!(!passes_p2p_rtt_quality_gate(300, None));

        let base_guard = BackgroundProbeGuard {
            is_default_conn: true,
            force_relay: false,
            auto_login_eligible: true,
            has_active_file_jobs: false,
            has_active_voice_call: false,
            plan_allows_probe: true,
            connected_direct: false,
            has_verified_network: true,
        };
        assert!(base_guard.can_probe());
        assert!(base_guard.can_upgrade(true));
        assert!(!base_guard.can_upgrade(false));
        assert!(!BackgroundProbeGuard { force_relay: true, ..base_guard }.can_probe());
        assert!(!BackgroundProbeGuard { auto_login_eligible: false, ..base_guard }.can_probe());
        assert!(!BackgroundProbeGuard { has_active_file_jobs: true, ..base_guard }.can_probe());
        assert!(!BackgroundProbeGuard { has_active_voice_call: true, ..base_guard }.can_probe());
        assert!(!BackgroundProbeGuard { is_default_conn: false, ..base_guard }.can_probe());
        assert!(!BackgroundProbeGuard { connected_direct: true, ..base_guard }.can_probe());
    }

    #[test]
    fn wss_443_fallback_eligibility_and_weak_network_turn_gate() {
        use crate::client::adaptive_connect::{
            should_activate_turn_udp, should_fallback_to_wss_after_signaling_failure,
            should_run_native_rendezvous_key_exchange, wss_443_fallback_url, RelayHealthMonitor,
        };
        // Custom domain eligible for WSS-443 fallback
        assert_eq!(
            wss_443_fallback_url("desk.example.com:21116", false, "", false, false).as_deref(),
            Some("wss://desk.example.com/ws/id")
        );
        assert_eq!(
            wss_443_fallback_url("desk.example.com:21117", true, "", false, false).as_deref(),
            Some("wss://desk.example.com/ws/relay")
        );
        // Raw IP, IPv6, localhost, explicit opt-out, proxy, already-ws are NOT eligible
        assert_eq!(wss_443_fallback_url("1.2.3.4:21116", false, "", false, false), None);
        assert_eq!(wss_443_fallback_url("[::1]:21116", false, "", false, false), None);
        assert_eq!(wss_443_fallback_url("localhost:21116", false, "", false, false), None);
        assert_eq!(wss_443_fallback_url("desk.example.com:21116", false, "N", false, false), None);
        assert_eq!(wss_443_fallback_url("desk.example.com:21116", false, "", true, false), None);
        assert_eq!(wss_443_fallback_url("desk.example.com:21116", false, "", false, true), None);
        assert_eq!(
            wss_443_fallback_url("wss://desk.example.com/ws/id", false, "", false, false),
            None
        );

        // Automatic WSS-443 socket MUST skip native key_exchange even while global use_ws() is false.
        assert!(should_run_native_rendezvous_key_exchange(false, false));
        assert!(!should_run_native_rendezvous_key_exchange(false, true));
        assert!(!should_run_native_rendezvous_key_exchange(true, false));
        assert!(!should_run_native_rendezvous_key_exchange(true, true));

        // Middlebox TCP SYN accept + drop/EOF fails over to WSS-443 once without mutating global config.
        assert!(!should_fallback_to_wss_after_signaling_failure(true, false, false, 1));
        assert!(should_fallback_to_wss_after_signaling_failure(true, false, true, 1));
        assert!(should_fallback_to_wss_after_signaling_failure(true, false, false, 2));
        assert!(!should_fallback_to_wss_after_signaling_failure(true, true, true, 3));
        assert!(!should_fallback_to_wss_after_signaling_failure(false, false, true, 3));

        // Weak-network TURN gate: off by default on good networks; arms after 3 consecutive high RTTs or stall
        assert!(!should_activate_turn_udp(true, false, false));
        assert!(!should_activate_turn_udp(false, true, true));
        let mut health = RelayHealthMonitor::default();
        assert!(!health.observe_rtt(45));
        assert!(!health.observe_rtt(260));
        assert!(!health.observe_rtt(280));
        assert!(!health.observe_rtt(90)); // resets streak
        assert!(!health.turn_armed);
        assert!(!health.observe_rtt(300));
        assert!(!health.observe_rtt(310));
        assert!(health.observe_rtt(290)); // 3rd consecutive >= 250ms arms TURN
        assert!(health.turn_armed);
        assert!(should_activate_turn_udp(true, health.turn_armed, false));
        assert!(!should_activate_turn_udp(false, health.turn_armed, false));

        let mut stall_health = RelayHealthMonitor::default();
        assert!(stall_health.observe_relay_stall());
        assert!(should_activate_turn_udp(true, stall_health.turn_armed, false));
    }

    #[test]
    fn foreign_server_probe_credentials_strip_suffix_and_clear_home_token() {
        use crate::client::adaptive_connect::resolve_probe_peer_credentials;
        // Resolved other_server tuple mirrors Client::_start: clean peer_id, foreign key, empty token.
        let other = (
            "987654321".to_owned(),
            "foreign.example.com".to_owned(),
            "foreign_pub_key".to_owned(),
        );
        let (peer, key, token) = resolve_probe_peer_credentials(
            "987654321@foreign.example.com",
            "home_key",
            "secret_home_token",
            Some(&other),
        );
        assert_eq!(peer, "987654321");
        assert_eq!(key, "foreign_pub_key");
        assert_eq!(token, "");

        // Defense-in-depth when other_server is None but peer contains `@server?key=...`:
        let (peer2, key2, token2) = resolve_probe_peer_credentials(
            "123456/r@other.example.com?key=k_other&foo=bar",
            "home_key",
            "secret_home_token",
            None,
        );
        assert_eq!(peer2, "123456");
        assert_eq!(key2, "k_other");
        assert_eq!(token2, "");

        // Public server uses built-in RS_PUB_KEY and clears home token.
        let (peer3, key3, token3) = resolve_probe_peer_credentials(
            "111222@public",
            "home_key",
            "secret_home_token",
            None,
        );
        assert_eq!(peer3, "111222");
        assert_eq!(key3, hbb_common::config::RS_PUB_KEY);
        assert_eq!(token3, "");

        // Home server peer preserves home key and token.
        let (peer4, key4, token4) =
            resolve_probe_peer_credentials("555666", "home_key", "home_token", None);
        assert_eq!(peer4, "555666");
        assert_eq!(key4, "home_key");
        assert_eq!(token4, "home_token");
    }

    #[test]
    fn mobile_direct_punch_timeout_bounds_tcp_when_relay_available() {
        use crate::client::adaptive_connect::{
            mobile_direct_attempt_timeout_ms, COLD_RELAY_FIRST_MS, FAST_DIRECT_WINDOW_MS,
        };
        assert_eq!(
            mobile_direct_attempt_timeout_ms(4_500, COLD_RELAY_FIRST_MS, true),
            150
        );
        assert_eq!(
            mobile_direct_attempt_timeout_ms(4_500, FAST_DIRECT_WINDOW_MS, true),
            1_200
        );
        assert_eq!(
            mobile_direct_attempt_timeout_ms(1_000, FAST_DIRECT_WINDOW_MS, true),
            1_000
        );
        assert_eq!(
            mobile_direct_attempt_timeout_ms(18_000, COLD_RELAY_FIRST_MS, false),
            18_000
        );
        assert_eq!(mobile_direct_attempt_timeout_ms(100, FAST_DIRECT_WINDOW_MS, true), 100);
    }

    #[test]
    fn relay_only_probe_cooldown_uses_capped_backoff_and_resets_on_direct() {
        use crate::client::adaptive_connect::{
            plan_mobile_connect, relay_only_probe_cooldown_secs, AdaptiveConnectMode,
            AdaptiveRouteCache, RELAY_ONLY_PROBE_COOLDOWN_MAX_SECS,
            RELAY_ONLY_PROBE_COOLDOWN_SECS,
        };

        assert_eq!(RELAY_ONLY_PROBE_COOLDOWN_SECS, 15 * 60);
        assert_eq!(RELAY_ONLY_PROBE_COOLDOWN_MAX_SECS, 60 * 60);
        assert_eq!(relay_only_probe_cooldown_secs(1), 15 * 60);
        assert_eq!(relay_only_probe_cooldown_secs(2), 30 * 60);
        assert_eq!(relay_only_probe_cooldown_secs(3), 60 * 60);
        assert_eq!(relay_only_probe_cooldown_secs(10), 60 * 60);

        let fp = route().to_key_string().unwrap();
        let t0 = 1_700_000_000u64;
        let mut cache = AdaptiveRouteCache::default();

        // 1st failed probe -> 15m cooldown (not 6h!)
        cache.record_relay_only("mac1", &fp, Some(48), None, t0);
        let r1 = cache.get("mac1", &fp, t0).unwrap();
        assert_eq!(r1.consecutive_relay_only_probes, 1);
        assert_eq!(r1.probe_cooldown_until_secs, t0 + 15 * 60);
        assert!(
            !plan_mobile_connect(false, cache.get("mac1", &fp, t0 + 14 * 60), BASE, t0 + 14 * 60, true)
                .should_schedule_bg_p2p_probe
        );
        assert!(
            plan_mobile_connect(false, cache.get("mac1", &fp, t0 + 15 * 60 + 1), BASE, t0 + 15 * 60 + 1, true)
                .should_schedule_bg_p2p_probe
        );

        // 2nd consecutive failed probe -> 30m cooldown
        let t1 = t0 + 15 * 60 + 1;
        cache.record_relay_only("mac1", &fp, Some(48), None, t1);
        let r2 = cache.get("mac1", &fp, t1).unwrap();
        assert_eq!(r2.consecutive_relay_only_probes, 2);
        assert_eq!(r2.probe_cooldown_until_secs, t1 + 30 * 60);

        // 3rd & 4th consecutive failed probes -> capped at 60m
        let t2 = t1 + 30 * 60 + 1;
        cache.record_relay_only("mac1", &fp, Some(48), None, t2);
        let r3 = cache.get("mac1", &fp, t2).unwrap();
        assert_eq!(r3.consecutive_relay_only_probes, 3);
        assert_eq!(r3.probe_cooldown_until_secs, t2 + 60 * 60);

        let t3 = t2 + 60 * 60 + 1;
        cache.record_relay_only("mac1", &fp, Some(48), None, t3);
        let r4 = cache.get("mac1", &fp, t3).unwrap();
        assert_eq!(r4.consecutive_relay_only_probes, 4);
        assert_eq!(r4.probe_cooldown_until_secs, t3 + 60 * 60);

        // Direct success resets consecutive failure counter so next single failure starts at 15m.
        let t4 = t3 + 10;
        cache.record_direct("mac1", &fp, Some(18), Some(48), t4);
        let rd = cache.get("mac1", &fp, t4).unwrap();
        assert_eq!(rd.consecutive_relay_only_probes, 0);
        let plan_direct = plan_mobile_connect(false, Some(rd), BASE, t4, true);
        assert_eq!(plan_direct.mode, AdaptiveConnectMode::KnownDirect);
        assert_eq!(plan_direct.relay_delay_ms, 1_200);

        let t5 = t4 + 60;
        cache.record_relay_only("mac1", &fp, Some(48), None, t5);
        let r_reset = cache.get("mac1", &fp, t5).unwrap();
        assert_eq!(r_reset.consecutive_relay_only_probes, 1);
        assert_eq!(r_reset.probe_cooldown_until_secs, t5 + 15 * 60);

        // Legacy JSON without `consecutive_relay_only_probes` deserializes cleanly.
        let legacy_json = format!(
            r#"{{"records":[{{"peer":"legacy","network_fp":"{fp}","route":"RelayOnly","relay_rtt_ms":40,"direct_rtt_ms":null,"updated_epoch_secs":{t0},"probe_cooldown_until_secs":{}}}]}}"#,
            t0 + 900
        );
        let legacy_cache = AdaptiveRouteCache::from_json(&legacy_json);
        let rec = legacy_cache.get("legacy", &fp, t0).unwrap();
        assert_eq!(rec.consecutive_relay_only_probes, 0);
    }

    #[test]
    fn transient_recovery_relay_restores_policy_on_subsequent_non_relay_reconnect() {
        use crate::client::LoginConfigHandler;
        let mut lc = LoginConfigHandler::default();
        lc.peer_relay = false;
        lc.policy_relay = false;
        lc.force_relay = false;
        lc.transient_recovery_relay = true;

        // First-frame 9s recovery round uses relay without setting persisted peer_relay.
        lc.apply_reconnect_relay_policy(true);
        assert!(lc.force_relay);
        assert!(lc.policy_relay);
        assert!(!lc.peer_relay);
        assert!(!lc.transient_recovery_relay);

        // User Retry / subsequent ordinary reconnect restores policy from peer_relay (false).
        lc.apply_reconnect_relay_policy(false);
        assert!(!lc.peer_relay);
        if !hbb_common::config::Config::is_proxy() {
            assert!(!lc.policy_relay);
            if !hbb_common::config::use_ws() {
                assert!(!lc.force_relay);
            }
        }

        // Explicit user "Connect via relay" sets persisted peer_relay and stays relay on retry.
        lc.apply_reconnect_relay_policy(true);
        assert!(lc.peer_relay);
        assert!(lc.policy_relay);
        assert!(lc.force_relay);
        lc.apply_reconnect_relay_policy(false);
        assert!(lc.peer_relay);
        assert!(lc.policy_relay);
        assert!(lc.force_relay);
    }

    #[test]
    fn round_auth_proof_fails_closed_for_click_only_legacy_and_interactive_hosts() {
        use crate::client::adaptive_connect::{
            BackgroundProbeContext, ConnectStageTelemetry, MobileAdaptiveSessionState,
            RoundAuthProof,
        };
        // Direct saved-password login on host >= 1.2.0 with zero login errors -> eligible.
        let mut ok = RoundAuthProof::default();
        ok.mark_auto_password_sent(true);
        ok.mark_peer_info("1.4.2");
        assert!(ok.is_silent_upgrade_eligible());

        // Click-only host sends LOGIN_MSG_NO_PASSWORD_ACCESS before click Accept -> blocked!
        let mut click_only = RoundAuthProof::default();
        click_only.mark_auto_password_sent(true);
        click_only.mark_login_error();
        click_only.mark_peer_info("1.4.2");
        assert!(!click_only.is_silent_upgrade_eligible());

        // Legacy host < 1.2.0 does not emit LOGIN_MSG_NO_PASSWORD_ACCESS -> fail closed!
        let mut legacy = RoundAuthProof::default();
        legacy.mark_auto_password_sent(true);
        legacy.mark_peer_info("1.1.9");
        assert!(!legacy.is_silent_upgrade_eligible());

        // Manual UI password or 2FA login -> blocked!
        let mut interactive = RoundAuthProof::default();
        interactive.mark_auto_password_sent(true);
        interactive.mark_interactive_auth();
        interactive.mark_peer_info("1.4.2");
        assert!(!interactive.is_silent_upgrade_eligible());

        // Probe must defer until a live TestDelay RTT sample arrives (ignores connect_relay_rtt_ms).
        let mut session = MobileAdaptiveSessionState::default();
        session.telemetry = Some(ConnectStageTelemetry {
            round: 2,
            prep_ms: 10,
            signaling_ms: 80,
            transport_ms: 60,
            auth_ms: Some(40),
            first_frame_ms: None,
            mode: "cold_relay_first",
            transport: "Relay",
            direct: false,
            should_schedule_bg_p2p_probe: true,
            network_fp: Some("fp1".to_owned()),
            connect_relay_rtt_ms: Some(1), // keyless local send must NOT be used!
            relay_server: None,
        });
        session.auth_proof = ok;
        session.probe_context = Some(BackgroundProbeContext {
            cache_peer: "p1".to_owned(),
            peer: "p1".to_owned(),
            key: String::new(),
            token: String::new(),
            other_server: None,
            rendezvous_server: "rs:21116".to_owned(),
            network_fp: "fp1".to_owned(),
            round: 2,
        });
        let t0 = hbb_common::tokio::time::Instant::now();
        session.first_frame_at = Some(t0);
        let t_stabilized = t0 + Duration::from_secs(2);
        assert_eq!(session.effective_relay_rtt_ms(), None);
        assert!(!session.ready_to_start_probe_at(t_stabilized));
        session.latest_relay_rtt_ms = Some(42);
        assert_eq!(session.effective_relay_rtt_ms(), Some(42));
        assert!(!session.ready_to_start_probe_at(t0));
        assert!(session.ready_to_start_probe_at(t_stabilized));
    }

    #[test]
    fn mobile_ice_turn_stripping_and_crash_backup_recovery() {
        use crate::client::adaptive_connect::{
            contains_turn_ice_server, recover_ice_servers_from_backup_if_needed,
            strip_turn_ice_servers, IceServersBackup,
        };
        let mixed =
            "stun:uu.kapi.work:21116,turn:u:p@turn.kapi.work:3478?transport=udp,TURNS:u:p@turn.kapi.work:5349;stun:stun.hitv.com:3478";
        assert!(contains_turn_ice_server(mixed));
        let stripped = strip_turn_ice_servers(mixed);
        assert!(!contains_turn_ice_server(&stripped));
        assert_eq!(stripped, "stun:uu.kapi.work:21116,stun:stun.hitv.com:3478");

        // TURN-only config falls back to domestic STUN so direct ICE stays functional without TURN.
        let turn_only = "turn:u:p@turn.kapi.work:3478";
        let stripped_fallback = strip_turn_ice_servers(turn_only);
        assert!(!contains_turn_ice_server(&stripped_fallback));
        assert_eq!(stripped_fallback, crate::common::DOMESTIC_ICE_SERVERS);

        // Crash recovery restores full TURN list when current still equals temporary STUN-only.
        let backup = serde_json::to_string(&IceServersBackup {
            full: mixed.to_owned(),
            temp_stun_only: stripped.clone(),
        })
        .unwrap();
        assert_eq!(
            recover_ice_servers_from_backup_if_needed(&stripped, &backup),
            (mixed.to_owned(), true)
        );
        // Manual offline user edit is preserved instead of overwritten by stale backup.
        assert_eq!(
            recover_ice_servers_from_backup_if_needed("stun:user.custom:3478", &backup),
            ("stun:user.custom:3478".to_owned(), true)
        );
        assert_eq!(
            recover_ice_servers_from_backup_if_needed(mixed, ""),
            (mixed.to_owned(), false)
        );
    }

    #[test]
    fn unicode_ice_entries_never_panic_and_concurrent_or_managed_turn_is_safe() {
        use crate::client::adaptive_connect::{
            contains_turn_ice_server, is_turn_ice_entry, should_restore_ice_servers_on_drop,
            should_skip_webrtc_due_to_locked_turn, strip_turn_ice_servers,
        };
        // Multi-byte UTF-8 right at byte index 5/6 (e.g. "stun:例子...") MUST NOT panic!
        let unicode_mixed =
            "stun:例子.example:3478,turn:turn.kapi.work:3478,TURNS:例子.cn:5349,例:bad,turns:ok.example:5349";
        assert!(!is_turn_ice_entry("stun:例子.example:3478"));
        assert!(!is_turn_ice_entry("例:bad"));
        assert!(is_turn_ice_entry("turn:turn.kapi.work:3478"));
        assert!(is_turn_ice_entry("TURNS:例子.cn:5349"));
        assert!(contains_turn_ice_server(unicode_mixed));
        let filtered = strip_turn_ice_servers(unicode_mixed);
        assert!(!contains_turn_ice_server(&filtered));
        assert_eq!(filtered, "stun:例子.example:3478,例:bad");

        // Drop guard restores ONLY if no serialized ICE/bulk write bumped the generation
        // AND OPTION_ICE_SERVERS still matches written_filtered.
        assert!(should_restore_ice_servers_on_drop(&filtered, &filtered, 7, 7));
        // Even if the user explicitly removed TURN and saved the EXACT same STUN-only string,
        // the bumped write generation prevents drop from restoring TURN.
        assert!(!should_restore_ice_servers_on_drop(
            &filtered, &filtered, 8, 7
        ));
        assert!(!should_restore_ice_servers_on_drop(
            "stun:user.edited:3478,turn:new.turn:3478",
            &filtered,
            7,
            7
        ));

        // Managed OVERWRITE_SETTINGS locking TURN skips WebRTC when allow_turn == false,
        // and allows WebRTC when weak-network allow_turn == true.
        let managed_turn = "stun:uu.kapi.work:21116,turn:managed@turn.kapi.work:3478";
        assert!(should_skip_webrtc_due_to_locked_turn(false, managed_turn));
        assert!(!should_skip_webrtc_due_to_locked_turn(true, managed_turn));
        assert!(!should_skip_webrtc_due_to_locked_turn(false, &filtered));
    }

    #[test]
    fn key_exchange_auth_errors_block_wss_failover_and_relay_data_and_udp_budget_guards() {
        use crate::client::adaptive_connect::{
            mobile_udp_nat_connect_total_budget_ms, should_failover_relay_data_to_wss,
            should_failover_to_wss_on_key_exchange_error,
        };
        use crate::ui_session_interface::ConnectionRoundState;

        // Auth/cryptographic errors from key_exchange MUST NOT fail over to WSS-443.
        for msg in [
            "Signature mismatch in key exchange",
            "Handshake failed: invalid key exchange message",
            "Wrong their public length in key exchange",
            "Handshake failed: invalid public key from rendezvous server",
            "Missing or invalid signed key exchange parameters",
            "Key exchange version or public key does not match its signature",
        ] {
            let err = hbb_common::anyhow::anyhow!(msg);
            assert!(
                !should_failover_to_wss_on_key_exchange_error(&err),
                "auth error must not failover to WSS: {msg}"
            );
        }
        // Transport/middlebox errors MAY fail over to WSS-443.
        for msg in [
            "rendezvous key exchange timed out",
            "the rendezvous server did not complete the key exchange",
            "connection reset by peer",
            "unexpected end of file",
        ] {
            let err = hbb_common::anyhow::anyhow!(msg);
            assert!(
                should_failover_to_wss_on_key_exchange_error(&err),
                "transport error should allow WSS failover: {msg}"
            );
        }

        // Native TCP Relay (`hbbr:21117`) SYN-then-drop fails over to /ws/relay; E2E MITM /
        // already-WSS / raw IP / opt-out do NOT.
        assert!(should_failover_relay_data_to_wss(
            "Relay",
            "desk.example.com:21117",
            "",
            false,
            false,
            "relay secure_connection timed out"
        ));
        assert!(should_failover_relay_data_to_wss(
            "Relay",
            "desk.example.com:21117",
            "",
            false,
            false,
            "Reset by the peer"
        ));
        assert!(!should_failover_relay_data_to_wss(
            "Relay",
            "desk.example.com:21117",
            "",
            false,
            false,
            "WebRTC handshake id mismatch (possible MITM)"
        ));
        assert!(!should_failover_relay_data_to_wss(
            "WSS-443",
            "desk.example.com:21117",
            "",
            false,
            false,
            "Reset by the peer"
        ));
        assert!(!should_failover_relay_data_to_wss(
            "Relay",
            "1.2.3.4:21117",
            "",
            false,
            false,
            "Reset by the peer"
        ));
        assert!(!should_failover_relay_data_to_wss(
            "Relay",
            "desk.example.com:21117",
            "N",
            false,
            false,
            "Reset by the peer"
        ));

        // Mobile UDP punch_udp + KCP total budget honors adaptive 150ms/600ms window.
        assert_eq!(mobile_udp_nat_connect_total_budget_ms(150, true), Some(150));
        assert_eq!(mobile_udp_nat_connect_total_budget_ms(600, true), Some(600));
        assert_eq!(mobile_udp_nat_connect_total_budget_ms(4500, false), None);

        // Shared ConnectionRoundState invalidates older probe round immediately on reconnect.
        let mut crs = ConnectionRoundState::default();
        let r1 = crs.new_round();
        assert!(crs.set_connected(r1));
        assert!(crs.is_connected());
        assert_eq!(crs.current_round(), r1);
        let r2 = crs.new_round();
        assert_ne!(r2, r1);
        assert!(!crs.is_connected());
        assert_eq!(crs.current_round(), r2);
        assert!(!crs.is_closed());
        crs.mark_closed();
        assert!(crs.is_closed());
    }
}

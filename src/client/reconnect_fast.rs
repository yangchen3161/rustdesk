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
        delay_at_release, is_verified_physical_interface, monotonic_timestamp, Duration, Ipv4Addr,
        Ipv6Addr, LocalNetworkFingerprint, MobileReconnectState,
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

    type Work = Box<dyn FnOnce(&Mutex<MobileReconnectState>) + Send>;

    // The watchdog hook is synchronous. Queue its probe before the next attempt's
    // probe, even when the watchdog's Tokio runtime exits immediately afterwards.
    fn enqueue(work: impl FnOnce(&Mutex<MobileReconnectState>) + Send + 'static) -> bool {
        static QUEUE: OnceLock<Option<mpsc::Sender<Work>>> = OnceLock::new();
        let queue = QUEUE.get_or_init(|| {
            let (tx, rx) = mpsc::channel::<Work>();
            let worker = thread::Builder::new()
                .name("mobile-reconnect".into())
                .spawn(move || {
                    let tracker = Mutex::new(MobileReconnectState::default());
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
            peer: format!("{peer}/{session_id}"),
            round,
        };
        SESSION.scope(session.clone(), io).await;
        let now = sleep_aware_now();
        enqueue(move |tracker| {
            let (fp, now) = observation(fingerprint(), now);
            if tracker
                .lock()
                .unwrap()
                .disconnect(&session.peer, session.round, fp, now)
            {
                crate::common::clear_network_caches_for_connect(true);
            }
        });
    }

    pub(crate) fn on_cache_reset_requested() {
        let session = SESSION.try_with(Clone::clone).ok();
        let now = sleep_aware_now();
        if !enqueue(move |tracker| {
            let (fp, now) = observation(fingerprint(), now);
            let owner = session.as_ref().map(|s| (s.peer.as_str(), s.round));
            if tracker.lock().unwrap().request_cache_reset(owner, fp, now) {
                crate::common::clear_network_caches_for_connect(true);
            }
        }) {
            crate::common::clear_network_caches_for_connect(true);
        }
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
        prepared_ms: u64,
        armed_at: Option<Duration>,
    }

    impl Attempt {
        pub(crate) async fn prepare(base: u64) -> Option<Self> {
            let session = SESSION.try_with(Clone::clone).ok()?;
            let (tx, rx) = oneshot::channel();
            if !enqueue(move |tracker| {
                let (fp, now) = observation(fingerprint(), sleep_aware_now());
                let (prepared_ms, armed_at, clear) =
                    tracker
                        .lock()
                        .unwrap()
                        .prepare(&session.peer, base, fp, now);
                if clear {
                    crate::common::clear_network_caches_for_connect(true);
                }
                let _ = tx.send(Self {
                    session,
                    fp,
                    prepared_ms,
                    armed_at,
                });
            }) {
                return None;
            }
            rx.await.ok()
        }

        pub(crate) async fn relay_delay_for_race(
            &self,
            prepared_delay_ms: u64,
            base_delay_ms: u64,
        ) -> u64 {
            if prepared_delay_ms >= base_delay_ms {
                return base_delay_ms;
            }
            let Some(armed_at) = self.armed_at else {
                return base_delay_ms;
            };
            let original = self.fp;
            let (tx, rx) = oneshot::channel();
            if !enqueue(move |tracker| {
                let (fp, now) = observation(fingerprint(), sleep_aware_now());
                let (delay, clear) = tracker.lock().unwrap().verify_race(
                    original,
                    fp,
                    armed_at,
                    now,
                    prepared_delay_ms,
                    base_delay_ms,
                );
                if clear {
                    crate::common::clear_network_caches_for_connect(true);
                }
                let _ = tx.send(delay);
            }) {
                return base_delay_ms;
            }
            match rx.await {
                Ok(delay) if delay < base_delay_ms => {
                    delay_at_release(delay, base_delay_ms, armed_at, sleep_aware_now())
                }
                _ => base_delay_ms,
            }
        }

        pub(crate) fn record_connected(self, direct: bool) {
            let now = sleep_aware_now();
            enqueue(move |tracker| {
                let (fp, now) = observation(fingerprint(), now);
                let clear = tracker.lock().unwrap().record_connected(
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
}

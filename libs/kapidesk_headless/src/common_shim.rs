//! Minimal pure-headless helpers required by `rendezvous_mediator.rs` and
//! `kcp_stream.rs`, keeping zero AppKit/Cocoa/Flutter/media linkage.

use bytes::Bytes;
use hbb_common::{
    anyhow::{anyhow, bail, Context},
    base64::{
        engine::general_purpose::{STANDARD as BASE64, URL_SAFE, URL_SAFE_NO_PAD},
        Engine as _,
    },
    config::{self, use_ws, Config, CONNECT_TIMEOUT, READ_TIMEOUT},
    log,
    protobuf::Message as _,
    rendezvous_proto::*,
    sodiumoxide::crypto::{box_, secretbox, sign},
    timeout,
    tokio::{
        self,
        net::UdpSocket,
        time::{Duration, Instant, Interval},
    },
    ResultType, Stream,
};
use serde_json::Value;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};

pub const VERSION: &str = "1.5.3";
pub const DEFAULT_KEEP_ALIVE: i32 = 60_000;
pub const TIMER_OUT: Duration = Duration::from_secs(1);

pub const DOMESTIC_ICE_SERVERS: &str =
    "stun:uu.kapi.work:21116,stun:stun.chat.bilibili.com:3478,stun:stun.douyucdn.cn:18000,stun:stun.hitv.com:3478";
const LEGACY_AUTO_ICE_SERVERS: &str =
    "stun:stun.miwifi.com:3478,stun:stun.chat.bilibili.com:3478,stun:stun.cloudflare.com:3478,stun:stun.l.google.com:19302";

lazy_static::lazy_static! {
    static ref PUBLIC_IPV6_ADDR: Mutex<(Option<SocketAddr>, Option<std::time::Instant>)> =
        Mutex::new((None, None));
}

pub struct ThrottledInterval {
    inner: Interval,
}

impl ThrottledInterval {
    pub fn new(inner: Interval) -> Self {
        Self { inner }
    }

    pub async fn tick(&mut self) -> Instant {
        self.inner.tick().await
    }
}

#[inline]
pub fn rustdesk_interval(i: Interval) -> ThrottledInterval {
    ThrottledInterval::new(i)
}

#[inline]
pub fn check_port<T: std::string::ToString>(host: T, port: i32) -> String {
    hbb_common::socket_client::check_port(host, port)
}

#[inline]
pub fn increase_port<T: std::string::ToString>(host: T, offset: i32) -> String {
    hbb_common::socket_client::increase_port(host, offset)
}

pub fn check_relay_uuid(uuid: &str) -> ResultType<()> {
    if uuid.is_empty()
        || uuid.len() > 128
        || !uuid
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
    {
        bail!("invalid relay uuid (length {})", uuid.len());
    }
    Ok(())
}

const CUSTOM_CLIENT_PK_B64: &str = "5Qbwsde3unUcJBtrx9ZkvUmwFNoExHzpryHuPUdqlWM=";

fn read_custom_client_advanced_settings(
    settings: Value,
    map_display_settings: &HashMap<String, &&str>,
    map_local_settings: &HashMap<String, &&str>,
    map_settings: &HashMap<String, &&str>,
    map_buildin_settings: &HashMap<String, &&str>,
    is_override: bool,
) {
    let mut display_settings = if is_override {
        config::OVERWRITE_DISPLAY_SETTINGS.write().unwrap()
    } else {
        config::DEFAULT_DISPLAY_SETTINGS.write().unwrap()
    };
    let mut local_settings = if is_override {
        config::OVERWRITE_LOCAL_SETTINGS.write().unwrap()
    } else {
        config::DEFAULT_LOCAL_SETTINGS.write().unwrap()
    };
    let mut server_settings = if is_override {
        config::OVERWRITE_SETTINGS.write().unwrap()
    } else {
        config::DEFAULT_SETTINGS.write().unwrap()
    };
    let mut buildin_settings = config::BUILTIN_SETTINGS.write().unwrap();

    if let Some(settings) = settings.as_object() {
        for (k, v) in settings {
            let Some(v) = v.as_str() else {
                continue;
            };
            if let Some(k2) = map_display_settings.get(k) {
                display_settings.insert(k2.to_string(), v.to_owned());
            } else if let Some(k2) = map_local_settings.get(k) {
                local_settings.insert(k2.to_string(), v.to_owned());
            } else if let Some(k2) = map_settings.get(k) {
                server_settings.insert(k2.to_string(), v.to_owned());
            } else if let Some(k2) = map_buildin_settings.get(k) {
                buildin_settings.insert(k2.to_string(), v.to_owned());
            } else {
                let k2 = k.replace('_', "-");
                let k = k2.replace('-', "_");
                display_settings.insert(k.clone(), v.to_owned());
                display_settings.insert(k2.clone(), v.to_owned());
                local_settings.insert(k.clone(), v.to_owned());
                local_settings.insert(k2.clone(), v.to_owned());
                server_settings.insert(k.clone(), v.to_owned());
                server_settings.insert(k2.clone(), v.to_owned());
                buildin_settings.insert(k.clone(), v.to_owned());
                buildin_settings.insert(k2.clone(), v.to_owned());
            }
        }
    }
}

/// Verifies an Ed25519-signed base64 `custom.txt` payload against `pk_b64` and
/// applies `app-name`, `default-settings`, `override-settings`, and `HARD_SETTINGS`
/// (exact parity with `src/common.rs::read_custom_client`).
pub fn read_custom_client_with_key(encoded: &str, pk_b64: &str) -> bool {
    let Ok(raw) = BASE64
        .decode(encoded)
        .or_else(|_| URL_SAFE.decode(encoded))
        .or_else(|_| URL_SAFE_NO_PAD.decode(encoded))
    else {
        log::error!("Failed to decode custom client config");
        return false;
    };
    let Some(pk) = get_rs_pk(pk_b64) else {
        log::error!("Failed to parse public key of custom client");
        return false;
    };
    let Ok(verified) = sign::verify(&raw, &pk) else {
        log::error!("Failed to verify Ed25519 signature of custom client config");
        return false;
    };
    let Ok(mut data) = serde_json::from_slice::<HashMap<String, Value>>(&verified) else {
        log::error!("Failed to parse custom client config JSON");
        return false;
    };

    if let Some(app_name) = data.remove("app-name") {
        if let Some(app_name) = app_name.as_str() {
            *config::APP_NAME.write().unwrap() = app_name.to_owned();
        }
    }

    let mut map_display_settings = HashMap::new();
    for s in base::config::keys::KEYS_DISPLAY_SETTINGS {
        map_display_settings.insert(s.replace('_', "-"), s);
    }
    let mut map_local_settings = HashMap::new();
    for s in base::config::keys::KEYS_LOCAL_SETTINGS {
        map_local_settings.insert(s.replace('_', "-"), s);
    }
    let mut map_settings = HashMap::new();
    for s in base::config::keys::KEYS_SETTINGS {
        map_settings.insert(s.replace('_', "-"), s);
    }
    let mut buildin_settings = HashMap::new();
    for s in base::config::keys::KEYS_BUILDIN_SETTINGS {
        buildin_settings.insert(s.replace('_', "-"), s);
    }
    if let Some(default_settings) = data.remove("default-settings") {
        read_custom_client_advanced_settings(
            default_settings,
            &map_display_settings,
            &map_local_settings,
            &map_settings,
            &buildin_settings,
            false,
        );
    }
    if let Some(overwrite_settings) = data.remove("override-settings") {
        read_custom_client_advanced_settings(
            overwrite_settings,
            &map_display_settings,
            &map_local_settings,
            &map_settings,
            &buildin_settings,
            true,
        );
    }
    for (k, v) in data {
        if let Some(v) = v.as_str() {
            config::HARD_SETTINGS
                .write()
                .unwrap()
                .insert(k, v.to_owned());
        }
    }
    true
}

/// Loads `Contents/Resources/custom.txt` (matching `src/common.rs::load_custom_client`)
/// so custom-branded enterprise/KapiDesk clients apply verified Ed25519-signed
/// rendezvous server, relay server, key, and options on startup.
pub fn load_custom_client() {
    #[cfg(debug_assertions)]
    if let Ok(data) = std::fs::read_to_string("./custom.txt") {
        read_custom_client_with_key(data.trim(), CUSTOM_CLIENT_PK_B64);
        return;
    }
    let Some(dir) = std::env::current_exe()
        .ok()
        .and_then(|x| x.parent().map(|p| p.to_path_buf()))
    else {
        return;
    };
    #[cfg(target_os = "macos")]
    let path = dir.join("../Resources/custom.txt");
    #[cfg(not(target_os = "macos"))]
    let path = dir.join("custom.txt");
    if !path.is_file() {
        return;
    }
    let Ok(raw) = std::fs::read_to_string(&path) else {
        log::error!("Failed to read custom client config");
        return;
    };
    read_custom_client_with_key(raw.trim(), CUSTOM_CLIENT_PK_B64);
}

fn filter_configured_rendezvous_servers(raw: &str) -> Vec<String> {
    let mut out = Vec::new();
    for part in raw.split(',') {
        let host = part.trim();
        if host.is_empty() || is_public(host) {
            continue;
        }
        if !out.iter().any(|existing| existing == host) {
            out.push(host.to_owned());
        }
    }
    out
}

fn is_explicit_public_rendezvous_server(raw: &str) -> bool {
    let trimmed = raw.trim();
    !trimmed.is_empty() && trimmed.split(',').any(|host| is_public(host.trim()))
}

fn raw_explicit_rendezvous_server() -> String {
    if let Ok(exe) = config::EXE_RENDEZVOUS_SERVER.read() {
        if !exe.trim().is_empty() {
            return exe.trim().to_owned();
        }
    }
    let custom = Config::get_option("custom-rendezvous-server");
    if !custom.trim().is_empty() {
        return custom.trim().to_owned();
    }
    if let Ok(prod) = config::PROD_RENDEZVOUS_SERVER.read() {
        if !prod.trim().is_empty() {
            return prod.trim().to_owned();
        }
    }
    String::new()
}

pub fn configured_rendezvous_servers() -> Vec<String> {
    let raw = raw_explicit_rendezvous_server();
    filter_configured_rendezvous_servers(&raw)
}

pub fn configured_rendezvous_server() -> String {
    configured_rendezvous_servers()
        .into_iter()
        .next()
        .unwrap_or_default()
}

pub fn ensure_domestic_ice_servers() {
    if configured_rendezvous_servers().is_empty() {
        return;
    }
    let current = Config::get_option(base::config::keys::OPTION_ICE_SERVERS);
    let trimmed = current.trim();
    if trimmed.is_empty() || trimmed == LEGACY_AUTO_ICE_SERVERS {
        Config::set_option(
            base::config::keys::OPTION_ICE_SERVERS.to_owned(),
            DOMESTIC_ICE_SERVERS.to_owned(),
        );
    }
}

pub fn is_udp_disabled() -> bool {
    config::option2bool(
        base::config::keys::OPTION_DISABLE_UDP,
        &Config::get_option(base::config::keys::OPTION_DISABLE_UDP),
    )
}

pub fn using_public_server() -> bool {
    is_explicit_public_rendezvous_server(&raw_explicit_rendezvous_server())
}

pub fn get_kcp_cc_enabled() -> bool {
    true
}

pub async fn get_key(_sync: bool) -> String {
    Config::get_option("key")
}

pub fn pk_to_fingerprint(pk: Vec<u8>) -> String {
    let s: String = pk.iter().map(|u| format!("{:02x}", u)).collect();
    s.chars()
        .enumerate()
        .map(|(i, c)| {
            if i > 0 && i % 4 == 0 {
                format!(" {}", c)
            } else {
                format!("{}", c)
            }
        })
        .collect()
}

fn get_pk(pk: &[u8]) -> Option<[u8; 32]> {
    if pk.len() == 32 {
        let mut tmp = [0u8; 32];
        tmp.copy_from_slice(pk);
        Some(tmp)
    } else {
        None
    }
}

fn get_rs_pk(str_base64: &str) -> Option<sign::PublicKey> {
    BASE64
        .decode(str_base64)
        .ok()
        .and_then(|pk| get_pk(&pk))
        .map(sign::PublicKey)
}

fn create_symmetric_key_msg(their_pk_b: [u8; 32]) -> (Bytes, Bytes, secretbox::Key) {
    let their_pk_b = box_::PublicKey(their_pk_b);
    let (our_pk_b, our_sk_b) = box_::gen_keypair();
    let key = secretbox::gen_key();
    let nonce = box_::Nonce([0u8; box_::NONCEBYTES]);
    let sealed_key = box_::seal(&key.0, &nonce, &their_pk_b, &our_sk_b);
    (Bytes::from(our_pk_b.0.to_vec()), Bytes::from(sealed_key), key)
}

async fn key_exchange(conn: &mut Stream, key: &str, log_on_success: bool) -> ResultType<bool> {
    let Some(rs_pk) = get_rs_pk(key) else {
        bail!("Handshake failed: invalid public key from rendezvous server");
    };
    if let Some(Ok(bytes)) = timeout(READ_TIMEOUT, conn.next()).await? {
        if let Ok(msg_in) = RendezvousMessage::parse_from_bytes(&bytes) {
            if let Some(rendezvous_message::Union::KeyExchange(ex)) = msg_in.union {
                if ex.keys.len() != 1 {
                    bail!("Handshake failed: invalid key exchange message");
                }
                let their_pk_b = sign::verify(&ex.keys[0], &rs_pk)
                    .map_err(|_| anyhow!("Signature mismatch in key exchange"))?;
                let their_pk_b =
                    get_pk(&their_pk_b).context("Wrong their public length in key exchange")?;
                if their_pk_b[31] & 0x80 != 0 || !ex.signed_params.is_empty() {
                    let params = sign::verify(&ex.signed_params, &rs_pk)
                        .ok()
                        .and_then(|signed| {
                            let params = signed.strip_prefix(hbb_common::tcp::KX_PARAMS_DOMAIN)?;
                            KxParams::parse_from_bytes(params).ok()
                        })
                        .ok_or_else(|| {
                            anyhow!("Missing or invalid signed key exchange parameters")
                        })?;
                    if params.pk[..] != their_pk_b[..] || params.version != ex.version {
                        bail!("Key exchange version or public key does not match its signature");
                    }
                }
                let (asymmetric_value, symmetric_value, key) = create_symmetric_key_msg(their_pk_b);
                let picked = hbb_common::tcp::kx_version_for(ex.version);
                let mut msg_out = RendezvousMessage::new();
                msg_out.set_key_exchange(KeyExchange {
                    keys: vec![asymmetric_value.clone(), symmetric_value],
                    version: picked,
                    ..Default::default()
                });
                timeout(CONNECT_TIMEOUT, conn.send(&msg_out)).await??;
                conn.set_negotiated_key(
                    key,
                    true,
                    &hbb_common::tcp::KxTranscript {
                        initiator_pk: &asymmetric_value,
                        responder_pk: &their_pk_b,
                        advertised: ex.version,
                        picked,
                    },
                )?;
                if log_on_success {
                    log::info!("Connection secured");
                }
                return Ok(true);
            }
        }
    }
    Ok(false)
}

pub async fn secure_tcp(conn: &mut Stream, key: &str) -> ResultType<()> {
    if use_ws() {
        return Ok(());
    }
    key_exchange(conn, key, true).await.map(|_| ())
}

pub async fn secure_tcp_required(conn: &mut Stream, key: &str) -> ResultType<()> {
    if use_ws() {
        return Ok(());
    }
    if key_exchange(conn, key, true).await? {
        Ok(())
    } else {
        bail!("the rendezvous server did not complete the key exchange");
    }
}

pub fn test_nat_type() {
    if configured_rendezvous_servers().is_empty() {
        return;
    }
    std::thread::spawn(|| {
        let Ok(rt) = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
        else {
            return;
        };
        let _ = rt.block_on(async {
            let server = configured_rendezvous_server();
            if server.is_empty() {
                return;
            }
            let host1 = check_port(&server, config::RENDEZVOUS_PORT);
            let host2 = increase_port(&host1, -1);
            let probe = |h: String| async move {
                let mut stream = hbb_common::socket_client::connect_tcp(h, 5000).await.ok()?;
                let mut msg = RendezvousMessage::new();
                msg.set_test_nat_request(TestNatRequest {
                    serial: Config::get_serial(),
                    ..Default::default()
                });
                stream.send(&msg).await.ok()?;
                let bytes = timeout(5000, stream.next()).await.ok()??.ok()?;
                let resp = RendezvousMessage::parse_from_bytes(&bytes).ok()?;
                if let Some(rendezvous_message::Union::TestNatResponse(tnr)) = resp.union {
                    return Some(tnr.port);
                }
                None
            };
            if let (Some(p1), Some(p2)) = (probe(host1).await, probe(host2).await) {
                if p1 > 0 && p2 > 0 {
                    let nat = if p1 == p2 {
                        NatType::ASYMMETRIC
                    } else {
                        NatType::SYMMETRIC
                    };
                    Config::set_nat_type(nat as i32);
                }
            }
        });
    });
}

pub fn is_public(url: &str) -> bool {
    let parsed = url::Url::parse(url)
        .ok()
        .filter(|parsed| parsed.has_host())
        .or_else(|| url::Url::parse(&format!("http://{url}")).ok());
    let Some(host) = parsed.as_ref().and_then(url::Url::host_str) else {
        return false;
    };
    let host = host.strip_suffix('.').unwrap_or(host);
    host == "rustdesk.com" || host.ends_with(".rustdesk.com")
}

pub fn get_api_server(api: String, custom: String) -> String {
    if Config::no_register_device() {
        return String::new();
    }
    let api_trimmed = api.trim();
    let mut res = if !api_trimmed.is_empty() {
        if is_public(api_trimmed) {
            String::new()
        } else {
            api_trimmed.to_owned()
        }
    } else {
        let raw = if !custom.trim().is_empty() {
            filter_configured_rendezvous_servers(&custom)
                .into_iter()
                .next()
                .unwrap_or_default()
        } else {
            configured_rendezvous_server()
        };
        let stripped = raw
            .trim()
            .strip_prefix("wss://")
            .or_else(|| raw.trim().strip_prefix("ws://"))
            .or_else(|| raw.trim().strip_prefix("https://"))
            .or_else(|| raw.trim().strip_prefix("http://"))
            .unwrap_or_else(|| raw.trim());
        let s0 = stripped.split('/').next().unwrap_or("").trim();
        if s0.is_empty() || is_public(s0) {
            String::new()
        } else {
            let s = increase_port(s0, -2);
            if s == s0 {
                let bracketed = if hbb_common::is_ipv6_str(&s) && !s.starts_with('[') {
                    format!("[{s}]")
                } else {
                    s
                };
                format!("http://{bracketed}:21114")
            } else {
                format!("http://{s}")
            }
        }
    };
    while res.ends_with('/') {
        res.pop();
    }
    if res.starts_with("https")
        && res.ends_with(":21114")
        && Config::get_option(base::config::keys::OPTION_ALLOW_HTTPS_21114) != "Y"
    {
        res = res.replace(":21114", "");
    }
    res
}

pub fn test_rendezvous_server() {
    if !config::option2bool("stop-service", &Config::get_option("stop-service")) {
        crate::rendezvous_mediator::RendezvousMediator::restart();
    }
}

pub async fn test_ipv6() -> Option<tokio::task::JoinHandle<()>> {
    None
}

pub async fn get_ipv6_socket() -> Option<(Arc<UdpSocket>, bytes::Bytes)> {
    let addr = PUBLIC_IPV6_ADDR.lock().unwrap().0?;
    let socket = UdpSocket::bind(addr).await.ok()?;
    let local_addr_v6 = socket.local_addr().ok()?;
    Some((
        Arc::new(socket),
        hbb_common::AddrMangle::encode(local_addr_v6).into(),
    ))
}

// Exact wire-protocol magic bytes matching `src/common.rs:3166-3167`.
const PUNCH_PROBE: [u8; 4] = *b"RDP?";
const PUNCH_ACK: [u8; 4] = *b"RDP!";

fn punch_packet(tag: &[u8; 4], tid: u64) -> [u8; 12] {
    let mut buf = [0u8; 12];
    buf[..4].copy_from_slice(tag);
    buf[4..].copy_from_slice(&tid.to_le_bytes());
    buf
}

fn punch_tid(pkt: &[u8], tag: &[u8; 4]) -> Option<u64> {
    if pkt.len() == 12 && &pkt[..4] == tag {
        Some(u64::from_le_bytes(pkt[4..12].try_into().ok()?))
    } else {
        None
    }
}

pub async fn punch_udp(
    socket: Arc<UdpSocket>,
    listen: bool,
) -> ResultType<Option<bytes::BytesMut>> {
    let tid = ((hbb_common::time_based_rand() as u64) << 32) | hbb_common::time_based_rand() as u64;
    let probe = punch_packet(&PUNCH_PROBE, tid);
    let mut data = [0u8; 1500];
    while socket.try_recv(&mut data).is_ok() {}

    let mut retry_interval = Duration::from_millis(20);
    const MAX_INTERVAL: Duration = Duration::from_millis(200);
    const MAX_TIME: Duration = Duration::from_secs(3);
    socket.send(&probe).await.ok();
    let deadline = Instant::now() + MAX_TIME;
    let mut next_probe = Instant::now() + retry_interval;

    loop {
        tokio::select! {
            _ = tokio::time::sleep_until(deadline) => {
                bail!("UDP punch timed out");
            }
            _ = tokio::time::sleep_until(next_probe) => {
                socket.send(&probe).await.ok();
                retry_interval = std::cmp::min(retry_interval.mul_f64(1.5), MAX_INTERVAL);
                next_probe = Instant::now() + retry_interval;
            }
            res = socket.recv(&mut data) => match res {
                Err(_) => hbb_common::sleep(0.01).await,
                Ok(n) => {
                    let ack = punch_tid(&data[..n], &PUNCH_ACK);
                    if ack == Some(tid) {
                        if !listen {
                            return Ok(None);
                        }
                    } else if let Some(peer_tid) = punch_tid(&data[..n], &PUNCH_PROBE) {
                        socket.send(&punch_packet(&PUNCH_ACK, peer_tid)).await.ok();
                    } else if ack.is_none() && n > 0 {
                        return Ok(Some(bytes::BytesMut::from(&data[..n])));
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static CONFIG_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn punch_magic_bytes_match_rustdesk_wire_protocol() {
        let p = punch_packet(&PUNCH_PROBE, 0x0102030405060708);
        assert_eq!(&p[..4], b"RDP?");
        assert_eq!(punch_tid(&p, &PUNCH_PROBE), Some(0x0102030405060708));
        let a = punch_packet(&PUNCH_ACK, 0x0102030405060708);
        assert_eq!(&a[..4], b"RDP!");
        assert_eq!(punch_tid(&a, &PUNCH_ACK), Some(0x0102030405060708));
    }

    #[test]
    fn custom_client_requires_valid_ed25519_signature_and_applies_settings() {
        let _guard = CONFIG_TEST_LOCK.lock().unwrap();
        let _ = hbb_common::sodiumoxide::init();
        let (pk, sk) = sign::gen_keypair();
        let pk_b64 = BASE64.encode(&pk.0);

        // Unsigned base64 JSON must be rejected (fail-closed)
        let unsigned = BASE64.encode(br#"{"custom-rendezvous-server":"evil.example.com"}"#);
        assert!(!read_custom_client_with_key(&unsigned, &pk_b64));

        // Valid Ed25519-signed custom.txt must populate HARD_SETTINGS & default/override settings
        let payload = serde_json::json!({
            "custom-rendezvous-server": "rs.kapi.internal",
            "relay-server": "relay.kapi.internal",
            "default-settings": {
                "direct-server": "Y"
            },
            "override-settings": {
                "allow-websocket": "Y"
            }
        });
        let signed = sign::sign(&serde_json::to_vec(&payload).unwrap(), &sk);
        let encoded = BASE64.encode(&signed);
        assert!(read_custom_client_with_key(&encoded, &pk_b64));
        assert_eq!(
            config::HARD_SETTINGS
                .read()
                .unwrap()
                .get("custom-rendezvous-server")
                .map(String::as_str),
            Some("rs.kapi.internal")
        );
        assert_eq!(
            config::HARD_SETTINGS
                .read()
                .unwrap()
                .get("relay-server")
                .map(String::as_str),
            Some("relay.kapi.internal")
        );
        assert_eq!(
            config::DEFAULT_SETTINGS
                .read()
                .unwrap()
                .get("direct-server")
                .map(String::as_str),
            Some("Y")
        );
        assert_eq!(
            config::OVERWRITE_SETTINGS
                .read()
                .unwrap()
                .get("allow-websocket")
                .map(String::as_str),
            Some("Y")
        );
        // Clean up test keys from global maps so other tests stay isolated
        config::HARD_SETTINGS
            .write()
            .unwrap()
            .remove("custom-rendezvous-server");
        config::HARD_SETTINGS
            .write()
            .unwrap()
            .remove("relay-server");
    }

    #[test]
    fn get_api_server_matches_main_crate_port_scheme_and_ipv6_rules() {
        // Explicit https API with default :21114 strips :21114 and trailing slashes
        assert_eq!(
            get_api_server(
                "https://kapidesk-api.kapi.work:21114///".to_owned(),
                "".to_owned()
            ),
            "https://kapidesk-api.kapi.work"
        );
        // Custom port subtracts 2 (31116 -> 31114) and strips ws/wss schemes + path
        assert_eq!(
            get_api_server("".to_owned(), "wss://rs.kapi.work:31116/ws".to_owned()),
            "http://rs.kapi.work:31114"
        );
        // Bare hostname gets :21114
        assert_eq!(
            get_api_server("".to_owned(), "uu.kapi.work".to_owned()),
            "http://uu.kapi.work:21114"
        );
        // Bare IPv6 gets bracketed
        assert_eq!(
            get_api_server("".to_owned(), "2001:db8::1".to_owned()),
            "http://[2001:db8::1]:21114"
        );
        // Public rustdesk.com returns empty string
        assert_eq!(
            get_api_server("".to_owned(), "rs-ny.rustdesk.com".to_owned()),
            ""
        );
        assert_eq!(
            get_api_server("https://admin.rustdesk.com".to_owned(), "".to_owned()),
            ""
        );
        assert_eq!(
            get_api_server("".to_owned(), "rs-ny.rustdesk.com, uu.kapi.work".to_owned()),
            "http://uu.kapi.work:21114"
        );
        assert_eq!(get_api_server("".to_owned(), "".to_owned()), "");
    }

    #[test]
    fn headless_unconfigured_state_blocks_public_fallback() {
        assert!(filter_configured_rendezvous_servers("").is_empty());
        assert!(filter_configured_rendezvous_servers("rs-ny.rustdesk.com").is_empty());
        assert_eq!(
            filter_configured_rendezvous_servers("rs-ny.rustdesk.com, uu.kapi.work, uu.kapi.work"),
            vec!["uu.kapi.work".to_owned()]
        );
        assert!(!is_explicit_public_rendezvous_server(""));
        assert!(!is_explicit_public_rendezvous_server("uu.kapi.work"));
        assert!(is_explicit_public_rendezvous_server("rs-ny.rustdesk.com"));
        assert!(is_explicit_public_rendezvous_server(
            "uu.kapi.work, rustdesk.com:21116"
        ));
    }
}

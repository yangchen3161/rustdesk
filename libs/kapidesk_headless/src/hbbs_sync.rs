//! Pure-headless `/api/sysinfo`, `/api/heartbeat`, and `/api/switch-grant`
//! reporting for `kapidesk-agent`.
//!
//! Keeps idle Macs visible in `kapidesk-api` (reporting OS, hostname, username,
//! version, and 15s heartbeat) without linking AppKit, Cocoa, or Foundation.

use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc::{self, SyncSender},
        Arc, OnceLock,
    },
    time::{Duration, Instant},
};

use base::config::keys;
use hbb_common::{
    base64::{engine::general_purpose::STANDARD as BASE64, Engine as _},
    config::{self, Config, LocalConfig},
    log,
    sodiumoxide::crypto::{hash::sha256, sign},
    tokio::{self, sync::Notify, time::interval_at},
};
use serde_json::{json, Value};

const TIME_HEARTBEAT: Duration = Duration::from_secs(15);
const UPLOAD_SYSINFO_RETRY_TIMEOUT: Duration = Duration::from_secs(120);
const HTTP_TIMEOUT: Duration = Duration::from_secs(10);

static STARTED: AtomicBool = AtomicBool::new(false);
static WAKE_NOTIFY: OnceLock<Arc<Notify>> = OnceLock::new();
static RESET_CLIENT: AtomicBool = AtomicBool::new(false);

fn wake_notify() -> &'static Arc<Notify> {
    WAKE_NOTIFY.get_or_init(|| Arc::new(Notify::new()))
}

/// Immediately wakes the `/api/heartbeat` loop and resets the pooled HTTP client
/// so stale sockets from before sleep or network/VPN changes are discarded.
pub fn trigger_immediate_reconnect() {
    RESET_CLIENT.store(true, Ordering::Release);
    wake_notify().notify_one();
}

fn spawn_strategy_timestamp_persister() -> SyncSender<i64> {
    let (tx, rx) = mpsc::sync_channel::<i64>(1);
    let _ = std::thread::Builder::new()
        .name("kapidesk-hbbs-ts-save".to_owned())
        .spawn(move || {
            while let Ok(ts) = rx.recv() {
                if !crate::disk_log::is_disk_shedding() {
                    LocalConfig::set_option("strategy_timestamp".to_owned(), ts.to_string());
                }
            }
        });
    tx
}

pub fn start() {
    if STARTED
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    let _ = wake_notify();
    std::thread::Builder::new()
        .name("kapidesk-headless-hbbs-sync".to_owned())
        .spawn(|| {
            crate::power::elevate_current_thread_qos();
            let Ok(rt) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                log::warn!("[hbbs-sync] failed to build runtime");
                return;
            };
            rt.block_on(run_loop());
        })
        .ok();
}

fn api_base_url() -> String {
    let url = crate::common_shim::get_api_server(
        Config::get_option("api-server"),
        Config::get_option("custom-rendezvous-server"),
    );
    if url.is_empty() || crate::common_shim::is_public(&url) {
        return String::new();
    }
    url
}

fn heartbeat_url() -> String {
    let base = api_base_url();
    if base.is_empty() {
        return String::new();
    }
    format!("{base}/api/heartbeat")
}

fn read_hostname() -> String {
    let mut buf = [0u8; 256];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len()) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        if let Ok(s) = std::str::from_utf8(&buf[..len]) {
            let trimmed = s.trim().trim_end_matches(".local");
            if !trimmed.is_empty() {
                return trimmed.to_owned();
            }
        }
    }
    "unknown".to_owned()
}

fn build_sysinfo_payload(id: &str, username: &str) -> Value {
    let hostname_opt = Config::get_option(keys::OPTION_PRESET_DEVICE_NAME);
    let hostname = if hostname_opt.is_empty() {
        read_hostname()
    } else {
        hostname_opt
    };
    let dev_user = Config::get_option(keys::OPTION_PRESET_DEVICE_USERNAME);
    let effective_user = if dev_user.is_empty() {
        username.to_owned()
    } else {
        dev_user
    };
    let mut v = json!({
        "id": id,
        "uuid": BASE64.encode(hbb_common::get_uuid()),
        "hostname": hostname,
        "username": effective_user,
        "os": format!("macOS / {}", std::env::consts::ARCH),
        "version": crate::common_shim::VERSION,
    });
    for (opt_key, field) in [
        (keys::OPTION_PRESET_ADDRESS_BOOK_NAME, keys::OPTION_PRESET_ADDRESS_BOOK_NAME),
        (keys::OPTION_PRESET_ADDRESS_BOOK_TAG, keys::OPTION_PRESET_ADDRESS_BOOK_TAG),
        (keys::OPTION_PRESET_ADDRESS_BOOK_ALIAS, keys::OPTION_PRESET_ADDRESS_BOOK_ALIAS),
        (keys::OPTION_PRESET_ADDRESS_BOOK_NOTE, keys::OPTION_PRESET_ADDRESS_BOOK_NOTE),
        (keys::OPTION_PRESET_NOTE, keys::OPTION_PRESET_NOTE),
    ] {
        let val = Config::get_option(opt_key);
        if !val.is_empty() {
            v[field] = json!(val);
        }
    }
    v
}

type ProxyKey = Option<(String, String, String)>;

fn current_proxy_key() -> ProxyKey {
    Config::get_socks().and_then(|s| {
        if s.proxy.is_empty() {
            None
        } else {
            Some((s.proxy, s.username, s.password))
        }
    })
}

fn build_http_client(proxy_key: &ProxyKey) -> Result<reqwest::Client, reqwest::Error> {
    let mut builder = reqwest::Client::builder()
        .timeout(HTTP_TIMEOUT)
        .connect_timeout(Duration::from_secs(5))
        .use_rustls_tls();
    if let Some((proxy, username, password)) = proxy_key {
        let proxy_url = if proxy.contains("://") {
            proxy.clone()
        } else {
            format!("socks5h://{proxy}")
        };
        if let Ok(mut p) = reqwest::Proxy::all(&proxy_url) {
            if !username.is_empty() {
                p = p.basic_auth(username, password);
            }
            builder = builder.proxy(p);
        }
    }
    builder.build()
}

async fn post_json(client: &reqwest::Client, url: &str, body: String) -> Option<String> {
    let resp = client
        .post(url)
        .header("Content-Type", "application/json")
        .body(body)
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    resp.text().await.ok()
}

fn switch_code_verifier(switch_code: &str) -> String {
    let prefix = b"switch-grant-verifier\0";
    let mut msg = Vec::with_capacity(prefix.len() + switch_code.len());
    msg.extend_from_slice(prefix);
    msg.extend_from_slice(switch_code.as_bytes());
    BASE64.encode(sha256::hash(&msg).0)
}

fn switch_grant_signed_msg(id: &str, switch_code_verifier: &str, timestamp: &str) -> Vec<u8> {
    let mut msg =
        Vec::with_capacity(13 + id.len() + 1 + switch_code_verifier.len() + 1 + timestamp.len());
    msg.extend_from_slice(b"switch-grant\0");
    msg.extend_from_slice(id.as_bytes());
    msg.push(0);
    msg.extend_from_slice(switch_code_verifier.as_bytes());
    msg.push(0);
    msg.extend_from_slice(timestamp.as_bytes());
    msg
}

/// Fire-and-forget `/api/switch-grant` registration matching `src/hbbs_http/sync.rs:410`.
pub fn register_switch_grant(switch_uuid: String) {
    tokio::spawn(async move {
        let api_server = api_base_url();
        if api_server.is_empty() {
            return;
        }
        let switch_code = BASE64.encode(sha256::hash(switch_uuid.as_bytes()).0);
        let verifier = switch_code_verifier(&switch_code);
        let id = Config::get_id();
        let kp = Config::get_key_pair();
        let Some(sk) = sign::SecretKey::from_slice(&kp.0) else {
            log::error!("[hbbs-sync] failed to register switch grant: no device key");
            return;
        };
        let Ok(client) = build_http_client(&current_proxy_key()) else {
            return;
        };
        let url = format!("{api_server}/api/switch-grant");
        let mut timestamp = (hbb_common::get_time() / 1000).to_string();
        for attempt in 0..2 {
            let signature = sign::sign_detached(
                &switch_grant_signed_msg(&id, &verifier, &timestamp),
                &sk,
            );
            let body = json!({
                "id": &id,
                "switch_code_verifier": &verifier,
                "timestamp": &timestamp,
                "signature": BASE64.encode(signature.to_bytes()),
            })
            .to_string();
            let Some(resp_text) = post_json(&client, &url, body).await else {
                return;
            };
            let Ok(response) = serde_json::from_str::<Value>(&resp_text) else {
                return;
            };
            if response.get("accepted").and_then(Value::as_bool) == Some(true) {
                return;
            }
            let Some(server_time) = response["server_time"].as_i64() else {
                return;
            };
            if attempt == 0 {
                timestamp = server_time.to_string();
            }
        }
    });
}

async fn run_loop() {
    let mut tick = interval_at(
        tokio::time::Instant::now() + Duration::from_secs(3),
        TIME_HEARTBEAT,
    );
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);

    let mut uploaded = false;
    let mut last_url = String::new();
    let mut last_id = String::new();
    let mut last_username = String::new();
    let mut last_upload_attempt: Option<Instant> = None;
    let mut cached_proxy: ProxyKey = None;
    let mut cached_client: Option<reqwest::Client> = None;
    let mut last_strategy_ts: i64 = LocalConfig::get_option("strategy_timestamp")
        .parse::<i64>()
        .unwrap_or(0);
    let ts_persister = spawn_strategy_timestamp_persister();
    let notify = wake_notify().clone();

    loop {
        tokio::select! {
            _ = tick.tick() => {}
            _ = notify.notified() => {}
        }
        if RESET_CLIENT.swap(false, Ordering::AcqRel) {
            cached_client = None;
            last_upload_attempt = None;
        }
        if config::option2bool("stop-service", &Config::get_option("stop-service")) {
            continue;
        }
        let url = heartbeat_url();
        let id = Config::get_id();
        if url.is_empty() || id.is_empty() {
            continue;
        }
        let proxy_key = current_proxy_key();
        if cached_client.is_none() || proxy_key != cached_proxy {
            match build_http_client(&proxy_key) {
                Ok(c) => {
                    cached_client = Some(c);
                    cached_proxy = proxy_key;
                }
                Err(_) => continue,
            }
        }
        let Some(client) = cached_client.as_ref() else {
            continue;
        };

        let username = crate::power::console_user_cached(Duration::from_secs(60))
            .map(|u| u.username)
            .unwrap_or_default();
        if uploaded && (url != last_url || id != last_id || username != last_username) {
            uploaded = false;
            last_upload_attempt = None;
        }

        let retry_ready = last_upload_attempt
            .map(|t| t.elapsed() >= UPLOAD_SYSINFO_RETRY_TIMEOUT)
            .unwrap_or(true);
        if !uploaded && retry_ready {
            let sysinfo_url = url.replace("/api/heartbeat", "/api/sysinfo");
            let payload = build_sysinfo_payload(&id, &username);
            last_upload_attempt = Some(Instant::now());
            if let Some(body) = post_json(client, &sysinfo_url, payload.to_string()).await {
                if body.trim() == "SYSINFO_UPDATED" {
                    uploaded = true;
                    last_url = url.clone();
                    last_id = id.clone();
                    last_username = username.clone();
                    log::info!("[hbbs-sync] headless sysinfo updated for id={id}");
                } else if body.trim() == "ID_NOT_FOUND" {
                    last_upload_attempt = None;
                }
            }
        }

        let modified_at = last_strategy_ts;
        let hb_payload = json!({
            "id": id,
            "uuid": BASE64.encode(hbb_common::get_uuid()),
            "ver": hbb_common::get_version_number(crate::common_shim::VERSION),
            "modified_at": modified_at,
        });
        if let Some(body) = post_json(client, &url, hb_payload.to_string()).await {
            if let Ok(mut rsp) = serde_json::from_str::<HashMap<String, Value>>(&body) {
                if rsp.remove("sysinfo").is_some() {
                    uploaded = false;
                    last_upload_attempt = None;
                }
                // Only advance `strategy_timestamp` if no unapplied strategy payload was returned.
                let has_strategy = rsp.contains_key("strategy");
                if !has_strategy {
                    if let Some(rsp_mod) = rsp.remove("modified_at").and_then(|v| v.as_i64()) {
                        if rsp_mod != last_strategy_ts {
                            last_strategy_ts = rsp_mod;
                            if !crate::disk_log::is_disk_shedding() {
                                let _ = ts_persister.try_send(rsp_mod);
                            }
                        }
                    }
                }
            }
        }
    }
}

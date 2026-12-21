//! Pure-Rust trusted-device 2FA grant storage & management for `kapidesk-agent`.
//!
//! Keeps exact wire, encryption (`"00"` + base64 Original + `symmetric_crypt`),
//! scope digest, and JSON schema (`{"devices": [{"record_id": [...], ...}]}`)
//! parity with `src/trusted_devices/` without pulling in UI or media crates.

use std::{
    collections::{HashMap, HashSet},
    io::ErrorKind,
    path::Path,
    sync::{Mutex, MutexGuard},
};

use base::config::keys;
use hbb_common::{
    anyhow::{anyhow, Context},
    bail,
    config::{self, Config, Config2},
    get_time, log,
    password_security::{decrypt_str_or_original, symmetric_crypt},
    sodiumoxide::{base64, crypto::hash::sha256, randombytes, utils},
    ResultType,
};
use serde_derive::{Deserialize, Serialize};

pub const TOKEN_BYTES: usize = 32;
pub const MAX_RECORDS: usize = 128;
pub const DEFAULT_DAYS: u32 = 90;
pub const NEVER_EXPIRE: u32 = 0;
pub const DAY_MILLIS: i64 = 24 * 60 * 60 * 1000;
const ENCRYPTION_VERSION: &str = "00";
const AUTH_OPTIONS: [&str; 2] = ["2fa", keys::OPTION_ENABLE_TRUSTED_DEVICES];

static GRANTS_LOCK: Mutex<()> = Mutex::new(());
static CACHED_TRUSTED_STORES: Mutex<
    Option<(Option<serde_json::Value>, Option<serde_json::Value>)>,
> = Mutex::new(None);

fn extract_trusted_stores(
    cfg2: &Config2,
) -> Option<(Option<serde_json::Value>, Option<serde_json::Value>)> {
    let val = serde_json::to_value(cfg2).ok()?;
    let obj = val.as_object()?;
    let legacy = obj
        .get("trusted_devices")
        .filter(|v| v.as_str() != Some(""))
        .cloned();
    let v2 = obj.get("trusted_devices_v2").cloned();
    Some((legacy, v2))
}

fn cache_trusted_stores_from_config2(cfg2: &Config2) {
    if let Some(pair) = extract_trusted_stores(cfg2) {
        if let Ok(mut guard) = CACHED_TRUSTED_STORES.lock() {
            *guard = Some(pair);
        }
    }
}

fn cache_trusted_stores_v2_only(encoded_v2: &str) {
    // Mirrors `Config2::set_trusted_devices_v2`, which clears legacy `trusted_devices`
    // and stores `trusted_devices_v2` as `Some(String)` iff non-empty.
    if let Ok(mut guard) = CACHED_TRUSTED_STORES.lock() {
        let v2 = (!encoded_v2.is_empty()).then(|| serde_json::Value::String(encoded_v2.to_owned()));
        *guard = Some((None, v2));
    }
}

fn overlay_cached_trusted_stores(cfg2: Config2) -> Config2 {
    let cached = CACHED_TRUSTED_STORES.lock().ok().and_then(|g| g.clone());
    let Some((legacy, v2)) = cached else {
        return cfg2;
    };
    let Ok(mut val) = serde_json::to_value(&cfg2) else {
        return cfg2;
    };
    if let Some(obj) = val.as_object_mut() {
        match legacy {
            Some(v) => {
                obj.insert("trusted_devices".to_string(), v);
            }
            None => {
                obj.remove("trusted_devices");
            }
        }
        match v2 {
            Some(v) => {
                obj.insert("trusted_devices_v2".to_string(), v);
            }
            None => {
                obj.remove("trusted_devices_v2");
            }
        }
    }
    serde_json::from_value(val).unwrap_or(cfg2)
}

/// Returns a `Config2` snapshot suitable for root-sync or `--media-worker` handoff
/// without ever clobbering disk-persisted `trusted_devices`/`trusted_devices_v2`
/// when skipping disk reads or if disk read fails.
///
/// When `allow_disk_read` is `true`, acquires `GRANTS_LOCK` around
/// `Config2::get_for_sync()` + cache update (strictly preserving acyclic lock
/// order `GRANTS_LOCK -> CONFIG2 -> CACHED_TRUSTED_STORES`) so concurrent
/// `GrantsStorage::write()` / `sync_config_locked()` can never be overwritten by
/// a stale pre-write read, and reads the small read-only `RustDesk2.toml` even
/// during `< 100 MiB` low-disk shedding so `--media-worker` enrollments are
/// never wiped by an older in-memory cache.
pub fn snapshot_config2_for_sync(allow_disk_read: bool) -> Config2 {
    if allow_disk_read {
        if let Ok(_storage) = GrantsStorage::lock() {
            if let Ok(cfg2) = Config2::get_for_sync() {
                cache_trusted_stores_from_config2(&cfg2);
                return cfg2;
            }
        }
    }
    overlay_cached_trusted_stores(Config2::get())
}

/// Atomically applies `(Config, Config2)` and `sync_trusted_devices()` under
/// `GRANTS_LOCK` so concurrent `trusted_devices_store::initialize()` / management
/// calls can never observe a torn config vs grants scope.
pub fn sync_config_locked(cfg: Config, cfg2: Config2) -> ResultType<()> {
    let _storage = GrantsStorage::lock()?;
    Config::set(cfg);
    Config2::set(cfg2.clone());
    cfg2.sync_trusted_devices()?;
    cache_trusted_stores_from_config2(&cfg2);
    Ok(())
}

#[derive(Clone, Serialize, Deserialize)]
pub enum Request {
    List,
    Clear,
    Remove(Vec<[u8; TOKEN_BYTES]>),
    Renew(Vec<[u8; TOKEN_BYTES]>),
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq, Debug)]
pub enum Response {
    Done,
    Devices(String),
}

#[derive(Clone, Default, Serialize, Deserialize, PartialEq, Eq, Debug)]
pub struct DeviceInfo {
    pub time: i64,
    #[serde(default)]
    pub expires_at: Option<i64>,
    pub id: String,
    pub name: String,
    pub platform: String,
}

#[derive(Serialize, Deserialize)]
struct Record {
    verifier: [u8; TOKEN_BYTES],
    info: DeviceInfo,
    #[serde(default)]
    legacy: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    origin: Option<[u8; TOKEN_BYTES]>,
}

impl Record {
    fn id(&self) -> [u8; TOKEN_BYTES] {
        sha256::hash(&self.origin.unwrap_or(self.verifier)).0
    }

    fn current(&self, now: i64) -> bool {
        now >= self.info.time
            && self
                .info
                .expires_at
                .is_some_and(|expiry| expiry == 0 || now < expiry)
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Grants {
    scope: Option<[u8; TOKEN_BYTES]>,
    generation: [u8; TOKEN_BYTES],
    records: Vec<Record>,
}

impl Grants {
    fn matches_scope(&self, scope: &[u8; TOKEN_BYTES]) -> bool {
        self.scope
            .as_ref()
            .is_some_and(|stored| utils::memcmp(stored, scope))
    }

    fn revoke(&mut self, scope: Option<[u8; TOKEN_BYTES]>) -> ResultType<()> {
        let generation = random_token()?;
        self.records.clear();
        self.generation = generation;
        self.scope = scope;
        Ok(())
    }

    fn cleanup(&mut self, now: i64) -> bool {
        let previous = self.records.len();
        self.records.retain(|record| record.current(now));
        self.records.sort_by_key(|record| record.info.time);
        let mut excess = self
            .records
            .iter()
            .filter(|record| !record.legacy)
            .count()
            .saturating_sub(MAX_RECORDS);
        self.records.retain(|record| {
            if !record.legacy && excess > 0 {
                excess -= 1;
                return false;
            }
            true
        });
        previous != self.records.len()
    }
}

#[derive(Deserialize)]
struct LegacyDevice {
    hwid: Vec<u8>,
    #[serde(flatten)]
    info: DeviceInfo,
}

#[derive(Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
struct PasswordFields {
    password: String,
    salt: String,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct OptionsFields {
    options: HashMap<String, String>,
}

struct Snapshot {
    scope: [u8; TOKEN_BYTES],
    totp: String,
    enabled: bool,
    validity_days: u32,
}

struct GrantsStorage {
    _lock: MutexGuard<'static, ()>,
}

impl GrantsStorage {
    fn lock() -> ResultType<Self> {
        Ok(Self {
            _lock: GRANTS_LOCK
                .lock()
                .map_err(|_| anyhow!("Trusted-device storage lock is poisoned"))?,
        })
    }

    fn exists(&self) -> ResultType<bool> {
        Ok(Config2::has_trusted_devices_v2()?
            || !Config2::get_trusted_device_stores()?.1.is_empty())
    }

    fn read(&self) -> ResultType<Grants> {
        let (value, legacy) = Config2::get_trusted_device_stores()?;
        let mut grants = match decode_grants(&value) {
            Ok(grants) => grants,
            Err(error) => {
                log::warn!("Revoking unreadable trusted-device grants: {error}");
                Config2::set_trusted_devices_v2(String::new())?;
                cache_trusted_stores_v2_only("");
                return Ok(Grants::default());
            }
        };
        if !legacy.is_empty() {
            import_legacy(&mut grants, &legacy, value.is_empty())?;
            self.write(&grants)?;
        }
        Ok(grants)
    }

    fn write(&self, grants: &Grants) -> ResultType<()> {
        let ciphertext = symmetric_crypt(&serde_json::to_vec(grants)?, true)
            .map_err(|_| anyhow!("Could not encrypt trusted-device grants"))?;
        let encoded = format!(
            "{ENCRYPTION_VERSION}{}",
            base64::encode(&ciphertext, base64::Variant::Original)
        );
        Config2::set_trusted_devices_v2(encoded.clone())?;
        cache_trusted_stores_v2_only(&encoded);
        Ok(())
    }
}

fn decode_grants(value: &str) -> ResultType<Grants> {
    if value.is_empty() {
        return Ok(Grants::default());
    }
    let ciphertext = value
        .strip_prefix(ENCRYPTION_VERSION)
        .ok_or_else(|| anyhow!("Invalid encrypted trusted-device grants"))?;
    let ciphertext = base64::decode(ciphertext, base64::Variant::Original)
        .map_err(|_| anyhow!("Invalid encrypted trusted-device grants"))?;
    let plaintext = symmetric_crypt(&ciphertext, false)
        .map_err(|_| anyhow!("Could not decrypt trusted-device grants"))?;
    serde_json::from_slice(&plaintext).map_err(|_| anyhow!("Invalid trusted-device grants"))
}

fn random_token() -> ResultType<[u8; TOKEN_BYTES]> {
    hbb_common::sodiumoxide::init()
        .map_err(|_| anyhow!("Could not initialize secure random generation"))?;
    let mut token = [0; TOKEN_BYTES];
    randombytes::randombytes_into(&mut token);
    Ok(token)
}

fn days(options: &HashMap<String, String>) -> u32 {
    match options
        .get(keys::OPTION_TRUSTED_DEVICE_EXPIRATION)
        .map(String::as_str)
    {
        None | Some("") | Some("90") => DEFAULT_DAYS,
        Some("1") => 1,
        Some("7") => 7,
        Some("30") => 30,
        Some("0") => NEVER_EXPIRE,
        _ => DEFAULT_DAYS,
    }
}

fn expires_at(time: i64, validity_days: u32) -> i64 {
    if validity_days == NEVER_EXPIRE {
        return 0;
    }
    time.saturating_add(i64::from(validity_days) * DAY_MILLIS)
}

fn update_expiration(grants: &mut Grants, validity_days: u32, now: i64) -> bool {
    let mut changed = grants.cleanup(now);
    let expiry = expires_at(now, validity_days);
    for record in &mut grants.records {
        let Some(previous) = record.info.expires_at else {
            continue;
        };
        let next = if expiry == 0 || previous == 0 {
            expiry
        } else {
            previous.min(expiry)
        };
        if next != previous {
            record.info.expires_at = Some(next);
            changed = true;
        }
    }
    changed
}

fn read_toml<T: serde::de::DeserializeOwned + Default>(path: &Path) -> ResultType<T> {
    match std::fs::read_to_string(path) {
        Ok(data) => {
            hbb_common::toml::from_str(&data).context("Read trusted-device authentication settings")
        }
        Err(error) if error.kind() == ErrorKind::NotFound => Ok(T::default()),
        Err(error) => Err(error).context("Open trusted-device authentication settings"),
    }
}

fn effective_options(options: HashMap<String, String>) -> HashMap<String, String> {
    let mut effective = config::DEFAULT_SETTINGS.read().unwrap().clone();
    effective.extend(options);
    effective.extend(config::OVERWRITE_SETTINGS.read().unwrap().clone());
    effective
}

fn normalize_password(mut password: PasswordFields, on_disk: bool) -> (Option<[u8; 32]>, String) {
    if on_disk && password.password.starts_with("00") {
        let (plain, decrypted, _) = decrypt_str_or_original(&password.password, "00");
        if decrypted {
            password.password = plain;
        }
    }
    if !password.password.is_empty() {
        if !config::local_permanent_password_storage_is_usable_for_auth(
            &password.password,
            &password.salt,
        ) {
            return (None, password.salt);
        }
        let h1 = config::decode_permanent_password_h1_from_storage(&password.password)
            .unwrap_or_else(|| {
                config::compute_permanent_password_h1(&password.password, &password.salt)
            });
        return (Some(h1), password.salt);
    }
    let (preset, salt) = Config::get_preset_password_storage_and_salt();
    if !config::preset_permanent_password_storage_is_usable_for_auth(&preset, &salt) {
        return (None, password.salt);
    }
    if salt.is_empty() {
        (
            Some(config::compute_permanent_password_h1(
                &preset,
                &password.salt,
            )),
            password.salt,
        )
    } else {
        (
            config::decode_preset_password_h1_from_storage(&preset),
            salt,
        )
    }
}

fn build_snapshot(
    password: PasswordFields,
    options: HashMap<String, String>,
    on_disk: bool,
) -> ResultType<Snapshot> {
    let (h1, salt) = normalize_password(password, on_disk);
    let totp = options.get("2fa").cloned().unwrap_or_default();
    let enabled = config::option2bool(
        keys::OPTION_ENABLE_TRUSTED_DEVICES,
        options
            .get(keys::OPTION_ENABLE_TRUSTED_DEVICES)
            .map(String::as_str)
            .unwrap_or_default(),
    );
    let validity_days = days(&options);
    let scope = sha256::hash(&serde_json::to_vec(&(&h1, &salt, &totp, enabled))?).0;
    Ok(Snapshot {
        scope,
        totp,
        enabled,
        validity_days,
    })
}

fn snapshot() -> ResultType<Snapshot> {
    let pw_fields: PasswordFields = serde_json::from_value(serde_json::to_value(Config::get())?)?;
    let current = build_snapshot(pw_fields, Config::get_options(), false)?;
    // Validate against on-disk config when readable (gracefully tolerating
    // unsynced/empty files only if identical; matches `src/trusted_devices/config.rs`).
    let stored_options: OptionsFields = read_toml(&Config2::file())?;
    let stored = build_snapshot(
        read_toml(&Config::file())?,
        effective_options(stored_options.options),
        true,
    )?;
    if !utils::memcmp(&current.scope, &stored.scope)
        || current.validity_days != stored.validity_days
    {
        bail!(
            "Trusted-device authentication settings are out of sync; reconnect after configuration sync"
        );
    }
    Ok(current)
}

fn import_legacy(grants: &mut Grants, value: &str, first_store: bool) -> ResultType<()> {
    let settings = snapshot()?;
    if first_store {
        grants.revoke(Some(settings.scope))?;
    }
    if !grants.matches_scope(&settings.scope) {
        return Ok(());
    }
    let (plaintext, decrypted, _) = decrypt_str_or_original(value, "00");
    if !decrypted {
        bail!("Could not decrypt legacy trusted devices");
    }
    let devices: Vec<LegacyDevice> =
        serde_json::from_str(&plaintext).map_err(|_| anyhow!("Invalid legacy trusted devices"))?;
    let now = get_time();
    for device in devices {
        if device.hwid.is_empty() {
            continue;
        }
        let verifier = sha256::hash(&serde_json::to_vec(&(
            &device.hwid,
            &device.info.id,
            &device.info.name,
            &device.info.platform,
        ))?)
        .0;
        let mut info = device.info;
        info.expires_at = Some(
            info.expires_at
                .unwrap_or_else(|| expires_at(info.time, DEFAULT_DAYS)),
        );
        let record = Record {
            verifier,
            info,
            legacy: true,
            origin: None,
        };
        if record.current(now) && !grants.records.iter().any(|old| old.id() == record.id()) {
            grants.records.push(record);
        }
    }
    update_expiration(grants, settings.validity_days, now);
    Ok(())
}

fn load_grants(storage: &GrantsStorage, scope: &[u8; TOKEN_BYTES]) -> ResultType<Grants> {
    let mut grants = storage.read()?;
    if !storage.exists()? {
        grants.revoke(Some(*scope))?;
        storage.write(&grants)?;
    } else if !grants.matches_scope(scope) {
        bail!("Trusted-device grants are out of sync; restart the host to synchronize");
    }
    if grants.cleanup(get_time()) {
        storage.write(&grants)?;
    }
    Ok(grants)
}

#[derive(Serialize)]
struct ListedDevice<'a> {
    record_id: [u8; TOKEN_BYTES],
    #[serde(flatten)]
    info: &'a DeviceInfo,
}

pub fn list_devices() -> ResultType<String> {
    let storage = GrantsStorage::lock()?;
    if !storage.exists()? {
        return Ok(serde_json::json!({ "devices": [] }).to_string());
    }
    let current = snapshot()?;
    let grants = load_grants(&storage, &current.scope)?;
    let now = get_time();
    let mut seen = HashSet::new();
    let devices: Vec<_> = grants
        .records
        .iter()
        .filter(|record| record.current(now) && seen.insert(record.id()))
        .map(|record| ListedDevice {
            record_id: record.id(),
            info: &record.info,
        })
        .collect();
    Ok(serde_json::json!({ "devices": devices }).to_string())
}

pub fn clear() -> ResultType<()> {
    let storage = GrantsStorage::lock()?;
    if !storage.exists()? {
        return Ok(());
    }
    let scope = snapshot().ok().map(|s| s.scope);
    let mut grants = Grants::default();
    grants.revoke(scope)?;
    storage.write(&grants)
}

pub fn remove(record_ids: &[[u8; TOKEN_BYTES]]) -> ResultType<()> {
    let storage = GrantsStorage::lock()?;
    let mut grants = storage.read()?;
    let previous = grants.records.len();
    grants
        .records
        .retain(|record| !record_ids.contains(&record.id()));
    if grants.records.len() != previous {
        storage.write(&grants)?;
    }
    Ok(())
}

pub fn renew(record_ids: &[[u8; TOKEN_BYTES]]) -> ResultType<()> {
    if record_ids.is_empty() {
        bail!("Select at least one trusted device");
    }
    let storage = GrantsStorage::lock()?;
    let settings = snapshot()?;
    if !settings.enabled || settings.totp.is_empty() {
        bail!("Trusted devices require two-factor authentication to be enabled");
    }
    if settings.validity_days == NEVER_EXPIRE {
        bail!("Trusted devices are configured to never expire");
    }
    let mut grants = load_grants(&storage, &settings.scope)?;
    let now = get_time();
    for record_id in record_ids {
        if !grants
            .records
            .iter()
            .any(|record| record.id() == *record_id && record.current(now))
        {
            bail!("Trusted device expired or was revoked; refresh the list");
        }
    }
    let next_exp = expires_at(now, settings.validity_days);
    for record in &mut grants.records {
        if record_ids.contains(&record.id()) {
            record.info.expires_at = Some(next_exp);
        }
    }
    storage.write(&grants)
}

pub fn handle(request: Request) -> ResultType<Response> {
    match request {
        Request::Clear => clear()?,
        Request::List => return list_devices().map(Response::Devices),
        Request::Remove(ids) => remove(&ids)?,
        Request::Renew(ids) => renew(&ids)?,
    }
    Ok(Response::Done)
}

pub fn initialize() -> ResultType<()> {
    if !Config2::file().try_exists()? {
        return Ok(());
    }
    let storage = GrantsStorage::lock()?;
    if !storage.exists()? {
        return Ok(());
    }
    let mut grants = storage.read()?;
    let current = snapshot()?;
    let scope_changed = !grants.matches_scope(&current.scope);
    if scope_changed {
        grants.revoke(Some(current.scope))?;
    }
    if update_expiration(&mut grants, current.validity_days, get_time()) || scope_changed {
        storage.write(&grants)?;
    }
    Ok(())
}

pub fn apply_auth_change<T>(affected: bool, apply: impl FnOnce() -> ResultType<T>) -> ResultType<T> {
    if !affected {
        return apply();
    }
    let storage = GrantsStorage::lock()?;
    if !storage.exists()? {
        return apply();
    }
    let mut grants = Grants::default();
    grants.revoke(None)?;
    storage.write(&grants)?;
    let result = apply()?;
    let next_scope = snapshot().ok().map(|s| s.scope);
    grants.revoke(next_scope)?;
    storage.write(&grants)?;
    Ok(result)
}

pub fn apply_options_update(options: HashMap<String, String>) -> ResultType<()> {
    let old = Config::get_options();
    let new_eff = effective_options(options.clone());
    let auth_changed = AUTH_OPTIONS
        .iter()
        .any(|key| old.get(*key) != new_eff.get(*key));
    if auth_changed {
        return apply_auth_change(true, || {
            Config::set_options(options);
            Ok(())
        });
    }
    if days(&old) == days(&new_eff) {
        Config::set_options(options);
        return Ok(());
    }
    let storage = GrantsStorage::lock()?;
    if storage.exists()? {
        if let Ok(settings) = snapshot() {
            let mut grants = storage.read()?;
            if grants.matches_scope(&settings.scope) {
                update_expiration(&mut grants, days(&new_eff), get_time());
                storage.write(&grants)?;
            }
        }
    }
    Config::set_options(options);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn list_remove_renew_clear_roundtrip_matches_rustdesk_schema() {
        let _ = hbb_common::sodiumoxide::init();
        let prev_app = hbb_common::config::APP_NAME.read().unwrap().clone();
        let unique_app = format!("KapiTDTest{}", uuid::Uuid::new_v4().simple());
        *hbb_common::config::APP_NAME.write().unwrap() = unique_app;
        let cfg_dir = Config::file().parent().map(|p| p.to_path_buf());

        let mut opts = HashMap::new();
        opts.insert("2fa".to_owned(), "JBSWY3DPEHPK3PXP".to_owned());
        opts.insert(
            keys::OPTION_ENABLE_TRUSTED_DEVICES.to_owned(),
            "Y".to_owned(),
        );
        opts.insert(
            keys::OPTION_TRUSTED_DEVICE_EXPIRATION.to_owned(),
            "30".to_owned(),
        );
        Config::set_options(opts);
        assert!(Config::set_permanent_password("TestPass123!"));

        let snap = snapshot().expect("snapshot should succeed");
        let now = get_time();
        let rec1 = Record {
            verifier: [0x11; TOKEN_BYTES],
            info: DeviceInfo {
                time: now - 1000,
                expires_at: Some(now + 10_000),
                id: "peer-1".to_owned(),
                name: "MacBook".to_owned(),
                platform: "macOS".to_owned(),
            },
            legacy: false,
            origin: None,
        };
        let rec2 = Record {
            verifier: [0x22; TOKEN_BYTES],
            info: DeviceInfo {
                time: now - 500,
                expires_at: Some(now + 10_000),
                id: "peer-2".to_owned(),
                name: "iPhone".to_owned(),
                platform: "iOS".to_owned(),
            },
            legacy: false,
            origin: None,
        };
        let id1 = rec1.id();
        let id2 = rec2.id();
        {
            let storage = GrantsStorage::lock().unwrap();
            let grants = Grants {
                scope: Some(snap.scope),
                generation: [0xAA; TOKEN_BYTES],
                records: vec![rec1, rec2],
            };
            storage.write(&grants).unwrap();
        }

        // 1. List must return `{"devices": [...]}` object (NOT a bare array "[]")
        let Response::Devices(listed_json) = handle(Request::List).unwrap() else {
            panic!("expected Devices response");
        };
        let parsed: serde_json::Value = serde_json::from_str(&listed_json).unwrap();
        let arr = parsed
            .get("devices")
            .and_then(|v| v.as_array())
            .expect("must have top-level `devices` array");
        assert_eq!(arr.len(), 2);

        // 2. Remove(id1) must genuinely delete rec1 on disk while retaining rec2
        assert_eq!(handle(Request::Remove(vec![id1])).unwrap(), Response::Done);
        let Response::Devices(after_remove) = handle(Request::List).unwrap() else {
            panic!("expected Devices response");
        };
        let parsed2: serde_json::Value = serde_json::from_str(&after_remove).unwrap();
        let arr2 = parsed2["devices"].as_array().unwrap();
        assert_eq!(arr2.len(), 1);
        assert_eq!(arr2[0]["id"].as_str(), Some("peer-2"));

        // 3. Renew(id2) must extend expires_at based on 30-day policy
        let prev_exp = arr2[0]["expires_at"].as_i64().unwrap();
        assert_eq!(handle(Request::Renew(vec![id2])).unwrap(), Response::Done);
        let Response::Devices(after_renew) = handle(Request::List).unwrap() else {
            panic!("expected Devices response");
        };
        let parsed3: serde_json::Value = serde_json::from_str(&after_renew).unwrap();
        let new_exp = parsed3["devices"][0]["expires_at"].as_i64().unwrap();
        assert!(new_exp > prev_exp + 20 * DAY_MILLIS);

        // 4. Clear must revoke all remaining grants
        assert_eq!(handle(Request::Clear).unwrap(), Response::Done);
        let Response::Devices(after_clear) = handle(Request::List).unwrap() else {
            panic!("expected Devices response");
        };
        let parsed4: serde_json::Value = serde_json::from_str(&after_clear).unwrap();
        assert_eq!(parsed4["devices"].as_array().unwrap().len(), 0);

        // 5. Non-disk-refresh / disk-shedding snapshots must retain last cached trusted_devices_v2
        // even after an in-memory Config2::set() clears Config2::get()'s private trusted fields.
        let disk_snap = snapshot_config2_for_sync(true);
        let (_, disk_v2) = extract_trusted_stores(&disk_snap).unwrap();
        assert!(disk_v2.is_some());

        // Simulate UI `SetConfig` overwriting in-memory CONFIG2 with empty trusted_devices_v2
        // (Config2::store keeps disk grants intact, but Config2::get() now returns None).
        let mut ui_cfg2 = Config2::default();
        ui_cfg2.options = disk_snap.options.clone();
        Config2::set(ui_cfg2);
        let raw_mem = Config2::get();
        assert!(extract_trusted_stores(&raw_mem).unwrap().1.is_none());

        let mem_snap = snapshot_config2_for_sync(false);
        assert_eq!(extract_trusted_stores(&mem_snap).unwrap().1, disk_v2);
        // Even under low-disk shedding (< 100 MiB), allow_disk_read=true still reads
        // authoritative on-disk grants (read-only 2 KB file) so --media-worker enrollments
        // are never wiped by an older cache.
        crate::disk_log::set_disk_shedding_for_test(true);
        let shed_snap = snapshot_config2_for_sync(true);
        crate::disk_log::set_disk_shedding_for_test(false);
        assert_eq!(extract_trusted_stores(&shed_snap).unwrap().1, disk_v2);

        *hbb_common::config::APP_NAME.write().unwrap() = prev_app;
        if let Some(dir) = cfg_dir {
            let _ = std::fs::remove_dir_all(&dir);
        }
    }
}

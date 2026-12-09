#[cfg(any(test, not(target_os = "ios")))]
use hbb_common::{
    config::Config,
    password_security::{self as password, ApproveMode},
    sodiumoxide::{
        crypto::sign::ed25519::{self, PublicKey, Signature},
        randombytes,
    },
};
use hbb_common::{
    log,
    serde_derive::{Deserialize, Serialize},
    sodiumoxide::base64,
};
use sha2::{Digest, Sha256};
#[cfg(any(test, not(target_os = "ios")))]
use std::{
    collections::HashMap,
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};
use std::time::Duration;

pub const OPTION_KAPI_ACCOUNT_TRUST: &str = "kapi-account-trust";
pub const OPTION_ALLOW_SAME_ACCOUNT_CONNECT: &str = "allow-same-account-connect";
pub const OPTION_ALLOW_SHARED_ACCOUNT_CONNECT: &str = "allow-shared-account-connect";

#[cfg(any(test, not(target_os = "ios")))]
pub const TICKET_ISSUER: &str = "kapidesk-api";
#[cfg(any(test, not(target_os = "ios")))]
pub const TICKET_VERSION: u32 = 1;
#[cfg(any(test, not(target_os = "ios")))]
pub const TICKET_SCOPE_OWNER: &str = "owner";
#[cfg(any(test, not(target_os = "ios")))]
pub const TICKET_SCOPE_SHARED: &str = "shared";

#[cfg(any(test, not(target_os = "ios")))]
const TICKET_SIGNING_DOMAIN: &[u8] = b"kapidesk-ticket-v1\n";
const CHALLENGE_HASH_DOMAIN: &[u8] = b"kapidesk-ticket-ch-v1\n";
#[cfg(any(test, not(target_os = "ios")))]
const MAX_CLOCK_SKEW_SECS: i64 = 30;
#[cfg(any(test, not(target_os = "ios")))]
const MAX_TICKET_LIFETIME_SECS: i64 = 120;
#[cfg(any(test, not(target_os = "ios")))]
const REPLAY_CACHE_GRACE_SECS: i64 = 60;
#[cfg(any(test, not(target_os = "ios")))]
const REPLAY_CACHE_MAX_ENTRIES: usize = 4096;

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TrustPublicKey {
    pub kid: String,
    pub alg: String,
    pub public_key: String,
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct AccountTrustBinding {
    #[serde(default = "default_issuer")]
    pub issuer: String,
    pub owner_user_id: String,
    #[serde(default)]
    pub username: String,
    #[serde(default)]
    pub keys: Vec<TrustPublicKey>,
}

#[cfg(any(test, not(target_os = "ios")))]
fn default_issuer() -> String {
    TICKET_ISSUER.to_owned()
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, Deserialize, PartialEq, Eq)]
pub struct TicketClaims {
    pub v: u32,
    pub kid: String,
    pub jti: String,
    pub iss: String,
    pub scope: String,
    pub owner: String,
    pub actor: String,
    #[serde(default)]
    pub actor_username: String,
    #[serde(default)]
    pub actor_name: String,
    #[serde(default)]
    pub src: String,
    pub dst: String,
    pub ch: String,
    #[serde(default)]
    pub share_id: String,
    pub iat: i64,
    pub exp: i64,
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VerifiedConnectTicket {
    pub scope: String,
    pub owner_user_id: String,
    pub actor_user_id: String,
    pub actor_username: String,
    pub actor_name: String,
    pub jti: String,
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TicketVerifyError {
    Disabled,
    Unbound,
    Format,
    UnsupportedVersion,
    IssuerMismatch,
    ScopeNotAllowed,
    TargetMismatch,
    OwnerMismatch,
    ActorMismatch,
    ChallengeMismatch,
    ExpiredOrNotYetValid,
    UnknownKey,
    BadSignature,
    Replayed,
}

#[cfg(any(test, not(target_os = "ios")))]
impl std::fmt::Display for TicketVerifyError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{:?}", self)
    }
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Default)]
pub struct ReplayCache {
    seen: Mutex<HashMap<String, i64>>,
}

#[cfg(any(test, not(target_os = "ios")))]
impl ReplayCache {
    pub fn check_and_insert(&self, jti: &str, exp: i64, now_secs: i64) -> bool {
        let mut guard = self.seen.lock().unwrap();
        let cutoff = now_secs - REPLAY_CACHE_GRACE_SECS;
        if guard.len() >= REPLAY_CACHE_MAX_ENTRIES {
            guard.retain(|_, v| *v > cutoff);
        }
        if let Some(&prev_exp) = guard.get(jti) {
            if prev_exp > cutoff {
                return false;
            }
        }
        if guard.len() >= REPLAY_CACHE_MAX_ENTRIES {
            // Evict oldest entry to keep bounded memory even under flood.
            if let Some(oldest_key) = guard
                .iter()
                .min_by_key(|(_, v)| **v)
                .map(|(k, _)| k.clone())
            {
                guard.remove(&oldest_key);
            }
        }
        guard.insert(jti.to_owned(), exp);
        true
    }
}

#[cfg(any(test, not(target_os = "ios")))]
lazy_static::lazy_static! {
    static ref GLOBAL_REPLAY_CACHE: ReplayCache = ReplayCache::default();
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn generate_ticket_nonce() -> String {
    let bytes = randombytes::randombytes(16);
    base64::encode(&bytes, base64::Variant::UrlSafeNoPadding)
}

/// Computes the canonical domain-separated handshake binding digest shared
/// between KapiDesk client and host. Always returns a 43-char base64url string.
pub fn compute_challenge_hash(salt: &str, challenge: &str, nonce: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(CHALLENGE_HASH_DOMAIN);
    for part in [salt.as_bytes(), challenge.as_bytes(), nonce.as_bytes()] {
        hasher.update((part.len() as u32).to_be_bytes());
        hasher.update(part);
    }
    let digest = hasher.finalize();
    base64::encode(&digest[..], base64::Variant::UrlSafeNoPadding)
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn allow_same_account_connect_enabled() -> bool {
    Config::get_option(OPTION_ALLOW_SAME_ACCOUNT_CONNECT) != "N"
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn allow_shared_account_connect_enabled() -> bool {
    Config::get_option(OPTION_ALLOW_SHARED_ACCOUNT_CONNECT) != "N"
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn load_trust_binding_from_config() -> Option<AccountTrustBinding> {
    let raw = Config::get_option(OPTION_KAPI_ACCOUNT_TRUST);
    parse_trust_binding(&raw)
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn parse_trust_binding(raw: &str) -> Option<AccountTrustBinding> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let binding: AccountTrustBinding = serde_json::from_str(trimmed).ok()?;
    if binding.owner_user_id.trim().is_empty() || binding.issuer.trim().is_empty() {
        return None;
    }
    let has_valid_key = binding.keys.iter().any(|k| decode_ed25519_pubkey(k).is_some());
    if !has_valid_key {
        return None;
    }
    Some(binding)
}

#[cfg(any(test, not(target_os = "ios")))]
fn decode_ed25519_pubkey(key: &TrustPublicKey) -> Option<PublicKey> {
    if key.kid.trim().is_empty() || key.alg != "Ed25519" {
        return None;
    }
    let raw = base64::decode(key.public_key.as_bytes(), base64::Variant::UrlSafeNoPadding).ok()?;
    if raw.len() != ed25519::PUBLICKEYBYTES {
        return None;
    }
    let mut arr = [0u8; ed25519::PUBLICKEYBYTES];
    arr.copy_from_slice(&raw);
    Some(PublicKey(arr))
}

#[cfg(any(test, not(target_os = "ios")))]
fn host_supports_account_ticket_with(
    approve_mode: ApproveMode,
    allow_same: bool,
    allow_shared: bool,
    has_binding: bool,
) -> bool {
    // Explicit "Accept sessions via click" mode forbids any unattended bypass.
    if approve_mode == ApproveMode::Click {
        return false;
    }
    if !allow_same && !allow_shared {
        return false;
    }
    has_binding
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn host_supports_account_ticket() -> bool {
    host_supports_account_ticket_with(
        password::approve_mode(),
        allow_same_account_connect_enabled(),
        allow_shared_account_connect_enabled(),
        load_trust_binding_from_config().is_some(),
    )
}

#[cfg(any(test, not(target_os = "ios")))]
#[allow(clippy::too_many_arguments)]
fn verify_ticket_with_policy(
    approve_mode: ApproveMode,
    allow_owner: bool,
    allow_shared: bool,
    binding: Option<&AccountTrustBinding>,
    ticket: &str,
    expected_dst_peer_id: &str,
    expected_challenge_hash: &str,
    now_secs: i64,
    replay_cache: &ReplayCache,
) -> Result<VerifiedConnectTicket, TicketVerifyError> {
    if approve_mode == ApproveMode::Click || (!allow_owner && !allow_shared) {
        return Err(TicketVerifyError::Disabled);
    }
    let binding = binding.ok_or(TicketVerifyError::Unbound)?;
    verify_ticket(
        ticket,
        binding,
        allow_owner,
        allow_shared,
        expected_dst_peer_id,
        expected_challenge_hash,
        now_secs,
        replay_cache,
    )
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn verify_ticket_from_config(
    ticket: &str,
    expected_dst_peer_id: &str,
    expected_challenge_hash: &str,
) -> Result<VerifiedConnectTicket, TicketVerifyError> {
    let binding = load_trust_binding_from_config();
    verify_ticket_with_policy(
        password::approve_mode(),
        allow_same_account_connect_enabled(),
        allow_shared_account_connect_enabled(),
        binding.as_ref(),
        ticket,
        expected_dst_peer_id,
        expected_challenge_hash,
        now_unix_secs(),
        &GLOBAL_REPLAY_CACHE,
    )
}

#[cfg(any(test, not(target_os = "ios")))]
#[allow(clippy::too_many_arguments)]
pub fn verify_ticket(
    ticket: &str,
    binding: &AccountTrustBinding,
    allow_owner: bool,
    allow_shared: bool,
    expected_dst_peer_id: &str,
    expected_challenge_hash: &str,
    now_secs: i64,
    replay_cache: &ReplayCache,
) -> Result<VerifiedConnectTicket, TicketVerifyError> {
    let mut parts = ticket.split('.');
    let ver_prefix = parts.next().ok_or(TicketVerifyError::Format)?;
    let payload_b64 = parts.next().ok_or(TicketVerifyError::Format)?;
    let sig_b64 = parts.next().ok_or(TicketVerifyError::Format)?;
    if parts.next().is_some() || ver_prefix != "v1" || payload_b64.is_empty() || sig_b64.is_empty()
    {
        return Err(TicketVerifyError::Format);
    }

    let payload_bytes =
        base64::decode(payload_b64.as_bytes(), base64::Variant::UrlSafeNoPadding)
            .map_err(|_| TicketVerifyError::Format)?;
    let sig_bytes = base64::decode(sig_b64.as_bytes(), base64::Variant::UrlSafeNoPadding)
        .map_err(|_| TicketVerifyError::Format)?;
    let signature = Signature::from_bytes(&sig_bytes).map_err(|_| TicketVerifyError::Format)?;

    let claims: TicketClaims =
        serde_json::from_slice(&payload_bytes).map_err(|_| TicketVerifyError::Format)?;

    if claims.v != TICKET_VERSION {
        return Err(TicketVerifyError::UnsupportedVersion);
    }
    if claims.iss != binding.issuer || claims.jti.trim().is_empty() {
        return Err(TicketVerifyError::IssuerMismatch);
    }

    let pubkey = binding
        .keys
        .iter()
        .find(|k| k.kid == claims.kid)
        .and_then(decode_ed25519_pubkey)
        .ok_or(TicketVerifyError::UnknownKey)?;

    let mut signed_input = Vec::with_capacity(TICKET_SIGNING_DOMAIN.len() + payload_b64.len());
    signed_input.extend_from_slice(TICKET_SIGNING_DOMAIN);
    signed_input.extend_from_slice(payload_b64.as_bytes());
    if !ed25519::verify_detached(&signature, &signed_input, &pubkey) {
        return Err(TicketVerifyError::BadSignature);
    }

    if claims.exp <= now_secs
        || claims.iat > now_secs + MAX_CLOCK_SKEW_SECS
        || claims.exp <= claims.iat
        || claims.exp.saturating_sub(claims.iat) > MAX_TICKET_LIFETIME_SECS
    {
        return Err(TicketVerifyError::ExpiredOrNotYetValid);
    }

    if claims.dst.trim().is_empty() || claims.dst.trim() != expected_dst_peer_id.trim() {
        return Err(TicketVerifyError::TargetMismatch);
    }
    if claims.ch.is_empty() || claims.ch != expected_challenge_hash {
        return Err(TicketVerifyError::ChallengeMismatch);
    }
    if claims.owner != binding.owner_user_id {
        return Err(TicketVerifyError::OwnerMismatch);
    }

    match claims.scope.as_str() {
        TICKET_SCOPE_OWNER => {
            if !allow_owner {
                return Err(TicketVerifyError::ScopeNotAllowed);
            }
            if claims.actor != binding.owner_user_id {
                return Err(TicketVerifyError::ActorMismatch);
            }
        }
        TICKET_SCOPE_SHARED => {
            if !allow_shared {
                return Err(TicketVerifyError::ScopeNotAllowed);
            }
            if claims.actor.trim().is_empty() {
                return Err(TicketVerifyError::ActorMismatch);
            }
        }
        _ => return Err(TicketVerifyError::ScopeNotAllowed),
    }

    if !replay_cache.check_and_insert(&claims.jti, claims.exp, now_secs) {
        return Err(TicketVerifyError::Replayed);
    }

    Ok(VerifiedConnectTicket {
        scope: claims.scope,
        owner_user_id: claims.owner,
        actor_user_id: claims.actor,
        actor_username: claims.actor_username,
        actor_name: claims.actor_name,
        jti: claims.jti,
    })
}

#[derive(Serialize)]
struct ConnectTicketRequest<'a> {
    target_peer_id: &'a str,
    source_peer_id: &'a str,
    challenge_hash: &'a str,
}

#[derive(Deserialize)]
struct ConnectTicketResponse {
    ticket: Option<String>,
}

/// Requests a short-lived Ed25519 connect ticket from kapidesk-api using the
/// standard RustDesk HTTP + TLS negotiation + TCP proxy fallback pipeline.
/// Returns `None` on unauthorized/forbidden/network errors or timeout so callers
/// can transparently fall back to saved-password or password-prompt auth.
pub async fn fetch_connect_ticket(
    api_server: &str,
    access_token: &str,
    target_peer_id: &str,
    source_peer_id: &str,
    challenge_hash: &str,
) -> Option<String> {
    let base = api_server.trim().trim_end_matches('/');
    let token = access_token.trim();
    if base.is_empty()
        || (!base.starts_with("https://") && !base.starts_with("http://"))
        || token.is_empty()
        || token.contains(['\r', '\n'])
        || target_peer_id.trim().is_empty()
        || challenge_hash.trim().is_empty()
    {
        return None;
    }
    let url = format!("{base}/api/connect-ticket");
    let body_str = hbb_common::serde_json::to_string(&ConnectTicketRequest {
        target_peer_id: target_peer_id.trim(),
        source_peer_id: source_peer_id.trim(),
        challenge_hash: challenge_hash.trim(),
    })
    .ok()?;
    let header = format!("Authorization: Bearer {token}");
    let (status, resp_body) = match hbb_common::tokio::time::timeout(
        Duration::from_millis(3500),
        crate::common::post_request_with_status(url, body_str, &header),
    )
    .await
    {
        Ok(Ok(res)) => res,
        Ok(Err(err)) => {
            log::debug!("fetch_connect_ticket request failed: {}", err);
            return None;
        }
        Err(_) => {
            log::debug!("fetch_connect_ticket timed out for target={}", target_peer_id);
            return None;
        }
    };
    if !(200..300).contains(&status) {
        log::debug!(
            "fetch_connect_ticket declined: status={} target={}",
            status,
            target_peer_id
        );
        return None;
    }
    let body: ConnectTicketResponse = hbb_common::serde_json::from_str(&resp_body).ok()?;
    body.ticket.filter(|t| !t.trim().is_empty())
}

#[cfg(any(test, feature = "flutter"))]
fn deserialize_or_default<'de, D, T>(deserializer: D) -> Result<T, D::Error>
where
    D: serde::Deserializer<'de>,
    T: Default + serde::de::DeserializeOwned,
{
    let val = <hbb_common::serde_json::Value as serde::Deserialize>::deserialize(deserializer)?;
    Ok(hbb_common::serde_json::from_value(val).unwrap_or_default())
}

#[cfg(any(test, feature = "flutter"))]
#[derive(Debug, Default, Serialize, Deserialize)]
struct AbCachePeer {
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    id: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    hash: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    username: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    hostname: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    platform: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    alias: String,
    #[serde(default, deserialize_with = "deserialize_or_default")]
    tags: Vec<String>,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "std::ops::Not::not"
    )]
    owned_by_me: bool,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    passwordless_scope: String,
}

#[cfg(any(test, feature = "flutter"))]
#[derive(Debug, Default, Serialize, Deserialize)]
struct AbCacheEntry {
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    guid: String,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    name: String,
    #[serde(default, deserialize_with = "deserialize_or_default")]
    peers: Vec<AbCachePeer>,
    #[serde(default, deserialize_with = "deserialize_or_default")]
    tags: Vec<String>,
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    tag_colors: String,
}

#[cfg(any(test, feature = "flutter"))]
#[derive(Debug, Default, Serialize, Deserialize)]
struct AbCache {
    #[serde(
        default,
        deserialize_with = "deserialize_or_default",
        skip_serializing_if = "String::is_empty"
    )]
    access_token: String,
    #[serde(default, deserialize_with = "deserialize_or_default")]
    ab_entries: Vec<AbCacheEntry>,
}

#[cfg(any(test, feature = "flutter"))]
fn normalize_ab_cache_json(raw: &str) -> Option<String> {
    let ab: AbCache = hbb_common::serde_json::from_str(raw).ok()?;
    hbb_common::serde_json::to_string(&ab).ok()
}

/// Loads the encrypted/compressed address-book cache written by `config::Ab::store`
/// while preserving KapiDesk passwordless metadata (`owned_by_me`, `passwordless_scope`)
/// without modifying the upstream `libs/hbb_common` submodule.
#[cfg(any(test, feature = "flutter"))]
pub fn load_ab_cache_json() -> String {
    use std::io::Read;

    let filename = format!(
        "{}_ab",
        hbb_common::config::APP_NAME.read().unwrap().clone()
    );
    let path = hbb_common::config::Config::path(filename);
    if let Ok(mut file) = std::fs::File::open(path) {
        let mut data = Vec::new();
        if file.read_to_end(&mut data).is_ok() {
            if let Ok(decrypted) = hbb_common::password_security::symmetric_crypt(&data, false) {
                let decompressed = hbb_common::compress::decompress(&decrypted);
                if let Some(json) = normalize_ab_cache_json(&String::from_utf8_lossy(&decompressed))
                {
                    return json;
                }
            }
        }
    }
    hbb_common::config::Ab::remove();
    hbb_common::serde_json::to_string(&AbCache::default()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use hbb_common::serde_json::json;

    fn sign_test_ticket(
        sk: &ed25519::SecretKey,
        kid: &str,
        scope: &str,
        owner: &str,
        actor: &str,
        dst: &str,
        ch: &str,
        jti: &str,
        iat: i64,
        exp: i64,
    ) -> String {
        let payload = json!({
            "v": 1,
            "kid": kid,
            "jti": jti,
            "iss": TICKET_ISSUER,
            "scope": scope,
            "owner": owner,
            "actor": actor,
            "actor_username": "alice",
            "actor_name": "Alice",
            "src": "111222333",
            "dst": dst,
            "ch": ch,
            "iat": iat,
            "exp": exp,
        });
        let raw = hbb_common::serde_json::to_vec(&payload).unwrap();
        let payload_b64 = base64::encode(&raw, base64::Variant::UrlSafeNoPadding);
        let mut signing_input = Vec::new();
        signing_input.extend_from_slice(TICKET_SIGNING_DOMAIN);
        signing_input.extend_from_slice(payload_b64.as_bytes());
        let sig = ed25519::sign_detached(&signing_input, sk);
        let sig_b64 = base64::encode(sig.as_ref(), base64::Variant::UrlSafeNoPadding);
        format!("v1.{payload_b64}.{sig_b64}")
    }

    fn make_binding(pk: &PublicKey, kid: &str, owner: &str) -> AccountTrustBinding {
        AccountTrustBinding {
            issuer: TICKET_ISSUER.to_owned(),
            owner_user_id: owner.to_owned(),
            username: "alice".to_owned(),
            keys: vec![TrustPublicKey {
                kid: kid.to_owned(),
                alg: "Ed25519".to_owned(),
                public_key: base64::encode(pk.as_ref(), base64::Variant::UrlSafeNoPadding),
            }],
        }
    }

    #[test]
    fn verifies_go_kapidesk_api_golden_vector() {
        // Generated directly by Go crypto/ed25519 in kapidesk-api using seed 0x5a*32.
        let binding = AccountTrustBinding {
            issuer: TICKET_ISSUER.to_owned(),
            owner_user_id: "user-alice-1".to_owned(),
            username: "alice".to_owned(),
            keys: vec![TrustPublicKey {
                kid: "790901b82a89fe50".to_owned(),
                alg: "Ed25519".to_owned(),
                public_key: "DXVQdU4IAKXSN-71gmA1dmubPloVhoqUCrKJlYeI47A".to_owned(),
            }],
        };
        let ticket = "v1.eyJhY3RvciI6InVzZXItYWxpY2UtMSIsImFjdG9yX25hbWUiOiJBbGljZSIsImFjdG9yX3VzZXJuYW1lIjoiYWxpY2UiLCJjaCI6InUwTjVzOGNZM1A0YThsMms5bTFuMHEycjNzNHQ1dTZ2N3c4eDl5MHoxYTIiLCJkc3QiOiIzNjA5MzQzNTQiLCJleHAiOjE3OTY4MTYwNjAsImlhdCI6MTc5NjgxNjAwMCwiaXNzIjoia2FwaWRlc2stYXBpIiwianRpIjoiZ29sZGVuLWp0aS0wMDEiLCJraWQiOiI3OTA5MDFiODJhODlmZTUwIiwib3duZXIiOiJ1c2VyLWFsaWNlLTEiLCJzY29wZSI6Im93bmVyIiwic3JjIjoiMTExMjIyMzMzIiwidiI6MX0.VuehkfT-sxDQfxyG-Hjgms8K7L5pgkgy4fakoWWNTfQw7kMBJNUSZl6dbC8I6NVqSHj6iVMdI4tFLUi9O7tmBw";
        let replay = ReplayCache::default();
        let verified = verify_ticket(
            ticket,
            &binding,
            true,
            true,
            "360934354",
            "u0N5s8cY3P4a8l2k9m1n0q2r3s4t5u6v7w8x9y0z1a2",
            1796816030,
            &replay,
        )
        .expect("Go golden vector must verify in Rust");
        assert_eq!(verified.scope, TICKET_SCOPE_OWNER);
        assert_eq!(verified.actor_username, "alice");
        assert_eq!(verified.jti, "golden-jti-001");

        // Exact replay must fail.
        assert_eq!(
            verify_ticket(
                ticket,
                &binding,
                true,
                true,
                "360934354",
                "u0N5s8cY3P4a8l2k9m1n0q2r3s4t5u6v7w8x9y0z1a2",
                1796816031,
                &replay,
            ),
            Err(TicketVerifyError::Replayed)
        );
    }

    #[test]
    fn enforces_scope_binding_expiry_challenge_and_signature() {
        let (pk, sk) = ed25519::gen_keypair();
        let binding = make_binding(&pk, "kid-1", "u-alice");
        let ch = compute_challenge_hash("salt-1", "chal-1", "nonce-1");
        assert_eq!(ch.len(), 43);
        assert_ne!(ch, compute_challenge_hash("salt-1", "chal-1", "nonce-2"));

        let now = 1_800_000_000;
        let replay = ReplayCache::default();

        // Owner ticket accepted, disabled when allow_owner=false
        let owner_tok = sign_test_ticket(
            &sk, "kid-1", "owner", "u-alice", "u-alice", "360934354", &ch, "jti-1", now, now + 60,
        );
        assert_eq!(
            verify_ticket(&owner_tok, &binding, false, true, "360934354", &ch, now + 5, &replay),
            Err(TicketVerifyError::ScopeNotAllowed)
        );
        assert!(verify_ticket(&owner_tok, &binding, true, false, "360934354", &ch, now + 5, &replay).is_ok());

        // Shared ticket accepted when allow_shared=true, rejected when allow_shared=false
        let shared_tok = sign_test_ticket(
            &sk, "kid-1", "shared", "u-alice", "u-bob", "360934354", &ch, "jti-2", now, now + 60,
        );
        assert_eq!(
            verify_ticket(&shared_tok, &binding, true, false, "360934354", &ch, now + 5, &replay),
            Err(TicketVerifyError::ScopeNotAllowed)
        );
        let shared_ok = verify_ticket(&shared_tok, &binding, false, true, "360934354", &ch, now + 5, &replay)
            .expect("shared ticket should verify");
        assert_eq!(shared_ok.scope, TICKET_SCOPE_SHARED);

        // Wrong target peer, wrong challenge, wrong owner, expired, oversized TTL, tampered sig
        let tok3 = sign_test_ticket(
            &sk, "kid-1", "owner", "u-alice", "u-alice", "360934354", &ch, "jti-3", now, now + 60,
        );
        assert_eq!(
            verify_ticket(&tok3, &binding, true, true, "999999999", &ch, now + 5, &replay),
            Err(TicketVerifyError::TargetMismatch)
        );
        assert_eq!(
            verify_ticket(&tok3, &binding, true, true, "360934354", "other-ch", now + 5, &replay),
            Err(TicketVerifyError::ChallengeMismatch)
        );
        assert_eq!(
            verify_ticket(&tok3, &binding, true, true, "360934354", &ch, now + 60, &replay),
            Err(TicketVerifyError::ExpiredOrNotYetValid)
        );
        let long_tok = sign_test_ticket(
            &sk, "kid-1", "owner", "u-alice", "u-alice", "360934354", &ch, "jti-4", now, now + 300,
        );
        assert_eq!(
            verify_ticket(&long_tok, &binding, true, true, "360934354", &ch, now + 5, &replay),
            Err(TicketVerifyError::ExpiredOrNotYetValid)
        );
        let wrong_owner = sign_test_ticket(
            &sk, "kid-1", "owner", "u-eve", "u-eve", "360934354", &ch, "jti-5", now, now + 60,
        );
        assert_eq!(
            verify_ticket(&wrong_owner, &binding, true, true, "360934354", &ch, now + 5, &replay),
            Err(TicketVerifyError::OwnerMismatch)
        );
        let mut parts: Vec<&str> = tok3.split('.').collect();
        let mut sig_bytes =
            base64::decode(parts[2].as_bytes(), base64::Variant::UrlSafeNoPadding).unwrap();
        sig_bytes[0] ^= 0x01;
        let bad_sig_b64 = base64::encode(&sig_bytes, base64::Variant::UrlSafeNoPadding);
        parts[2] = &bad_sig_b64;
        let tampered = parts.join(".");
        assert_eq!(
            verify_ticket(&tampered, &binding, true, true, "360934354", &ch, now + 5, &replay),
            Err(TicketVerifyError::BadSignature)
        );
    }

    #[test]
    fn click_only_approve_mode_disables_account_ticket_advertising_and_verification() {
        let (pk, sk) = ed25519::gen_keypair();
        let binding = make_binding(&pk, "kid-1", "u-alice");
        let ch = compute_challenge_hash("salt-1", "chal-1", "nonce-1");
        let now = 1_800_000_000;
        let tok = sign_test_ticket(
            &sk, "kid-1", "owner", "u-alice", "u-alice", "360934354", &ch, "jti-click", now,
            now + 60,
        );
        let replay = ReplayCache::default();

        assert!(!host_supports_account_ticket_with(
            ApproveMode::Click,
            true,
            true,
            true
        ));
        assert!(host_supports_account_ticket_with(
            ApproveMode::Both,
            true,
            true,
            true
        ));
        assert!(host_supports_account_ticket_with(
            ApproveMode::Password,
            true,
            false,
            true
        ));
        assert_eq!(
            verify_ticket_with_policy(
                ApproveMode::Click,
                true,
                true,
                Some(&binding),
                &tok,
                "360934354",
                &ch,
                now + 5,
                &replay,
            ),
            Err(TicketVerifyError::Disabled)
        );
        // Same ticket succeeds under ApproveMode::Both and ApproveMode::Password.
        assert!(verify_ticket_with_policy(
            ApproveMode::Both,
            true,
            true,
            Some(&binding),
            &tok,
            "360934354",
            &ch,
            now + 5,
            &replay,
        )
        .is_ok());
    }

    #[test]
    fn ab_cache_round_trip_preserves_passwordless_metadata_and_handles_legacy() {
        let raw = r#"{
            "access_token": "tok-1",
            "ab_entries": [{
                "guid": "personal",
                "name": "My address book",
                "peers": [
                    {"id": "360934354", "hostname": "MyMac", "owned_by_me": true, "passwordless_scope": "owner"},
                    {"id": "111222333", "hostname": "LegacyPeer", "owned_by_me": null, "tags": null}
                ]
            }]
        }"#;
        let normalized = normalize_ab_cache_json(raw).expect("normalize AbCache JSON");
        let parsed: hbb_common::serde_json::Value =
            hbb_common::serde_json::from_str(&normalized).expect("parse normalized JSON");
        let peers = parsed["ab_entries"][0]["peers"].as_array().unwrap();
        assert_eq!(peers.len(), 2);
        assert_eq!(peers[0]["id"], "360934354");
        assert_eq!(peers[0]["owned_by_me"], true);
        assert_eq!(peers[0]["passwordless_scope"], "owner");
        assert_eq!(peers[1]["id"], "111222333");
        assert!(peers[1].get("owned_by_me").is_none());
        assert!(peers[1].get("passwordless_scope").is_none());

        // Verify symmetric_crypt + compress round-trip matches config::Ab::store layout.
        let compressed = hbb_common::compress::compress(raw.as_bytes());
        let encrypted =
            hbb_common::password_security::symmetric_crypt(&compressed, true).expect("encrypt");
        let decrypted =
            hbb_common::password_security::symmetric_crypt(&encrypted, false).expect("decrypt");
        let decompressed = hbb_common::compress::decompress(&decrypted);
        let decoded = normalize_ab_cache_json(&String::from_utf8_lossy(&decompressed))
            .expect("decode encrypted payload");
        assert_eq!(decoded, normalized);
    }
}

#![cfg_attr(target_os = "ios", allow(dead_code))]

use hbb_common::serde_derive::{Deserialize, Serialize};
#[cfg(any(test, not(target_os = "ios")))]
use serde_json::json;

#[cfg(any(test, not(target_os = "ios")))]
use hbb_common::{config::Config, lazy_static, log};

pub const KAPI_TAKEN_OVER_PREFIX: &str = "__kapi_taken_over__:";
pub const KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX: &str = "__kapi_occupied_owner_confirm__:";
pub const KAPI_OCCUPIED_BY_OTHER_PREFIX: &str = "__kapi_occupied_by_other__:";
pub const KAPI_PEER_JOINED_PREFIX: &str = "__kapi_peer_joined__:";
pub const SESSION_COMMON_KEY_KAPI_FORCE_TAKEOVER: &str = "kapi_force_takeover";
pub const SESSION_COMMON_KEY_KAPI_JOIN_MODE: &str = "kapi_join_mode";
pub const KAPI_JOIN_MODE_TAKEOVER: &str = "takeover";
pub const KAPI_JOIN_MODE_CO_CONNECT: &str = "co_connect";
pub const KAPI_JOIN_MODE_VIEW_ONLY: &str = "view_only";

#[cfg(not(target_os = "ios"))]
pub const ACTIVE_SESSION_HEARTBEAT_SECS: u64 = 20;
#[cfg(not(target_os = "ios"))]
pub const ACTIVE_SESSION_POLL_SECS: u64 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum JoinMode {
    #[default]
    Takeover,
    CoConnect,
    ViewOnly,
}

impl JoinMode {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            KAPI_JOIN_MODE_CO_CONNECT => Self::CoConnect,
            KAPI_JOIN_MODE_VIEW_ONLY => Self::ViewOnly,
            _ => Self::Takeover,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Takeover => KAPI_JOIN_MODE_TAKEOVER,
            Self::CoConnect => KAPI_JOIN_MODE_CO_CONNECT,
            Self::ViewOnly => KAPI_JOIN_MODE_VIEW_ONLY,
        }
    }

    pub fn is_co_connect(self) -> bool {
        matches!(self, Self::CoConnect | Self::ViewOnly)
    }

    pub fn is_view_only(self) -> bool {
        matches!(self, Self::ViewOnly)
    }
}

#[cfg(any(test, not(target_os = "ios")))]
lazy_static::lazy_static! {
    static ref PROCESS_BOOT_ID: String = uuid::Uuid::new_v4().simple().to_string()[..12].to_owned();
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TakenOverPayload {
    pub by_name: String,
    pub by_platform: String,
    pub by_owner: bool,
    #[serde(default = "default_true")]
    pub same_account: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OccupiedOwnerConfirmPayload {
    pub actor_name: String,
    pub actor_username: String,
    pub controller_name: String,
    pub controller_platform: String,
    pub privacy_active: bool,
    pub is_legacy: bool,
    #[serde(default)]
    pub same_account: bool,
    #[serde(default)]
    pub session_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OccupiedByOtherPayload {
    pub actor_name: String,
    pub actor_username: String,
    pub is_owner_controlled: bool,
    pub privacy_active: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PeerJoinedPayload {
    pub by_name: String,
    pub by_platform: String,
    #[serde(default)]
    pub by_actor_name: String,
    #[serde(default)]
    pub by_owner: bool,
    #[serde(default)]
    pub same_account: bool,
    #[serde(default)]
    pub view_only: bool,
    #[serde(default)]
    pub active_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveRemoteSnapshot {
    pub conn_id: i32,
    pub actor_user_id: Option<String>,
    pub actor_username: String,
    pub actor_name: String,
    pub actor_scope: Option<String>,
    pub controller_peer_id: String,
    pub controller_name: String,
    pub controller_platform: String,
    pub is_same_session: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TakeoverDecision {
    /// No conflicting older remote session exists.
    AllowNormal,
    /// Proceed and atomically displace the listed older remote connections.
    AllowTakeover {
        displaced_conn_ids: Vec<i32>,
        by_owner: bool,
    },
    /// Join alongside existing live remote session(s) without displacing unrelated peers.
    /// When a same-device reconnect occurs while another device is co-connected,
    /// `replaced_same_device_ids` lists only this device's own stale socket(s) to replace
    /// cleanly without spamming other peers (`notify_peers = false`).
    AllowCoConnect {
        share_privacy: bool,
        replaced_same_device_ids: Vec<i32>,
        notify_peers: bool,
    },
    /// A strictly newer remote connection already superseded this handshake.
    SupersededByNewer,
    /// Incoming controller must explicitly choose Takeover / CoConnect / ViewOnly
    /// before joining an already-controlled host.
    RequireOwnerConfirm {
        occupant: ActiveRemoteSnapshot,
        privacy_active: bool,
        same_account: bool,
        session_count: usize,
    },
    /// Incoming shared user cannot displace or join onto another user's or legacy session.
    RejectOccupiedByOther {
        occupant: ActiveRemoteSnapshot,
        privacy_active: bool,
    },
}

const MAX_DISPLAY_FIELD_CHARS: usize = 128;

fn sanitize_display_field(raw: &str) -> String {
    raw.trim().chars().take(MAX_DISPLAY_FIELD_CHARS).collect()
}

pub fn format_taken_over_close_reason(by_name: &str, by_platform: &str, by_owner: bool) -> String {
    format_taken_over_close_reason_with_scope(by_name, by_platform, by_owner, true)
}

pub fn format_taken_over_close_reason_with_scope(
    by_name: &str,
    by_platform: &str,
    by_owner: bool,
    same_account: bool,
) -> String {
    let payload = TakenOverPayload {
        by_name: sanitize_display_field(by_name),
        by_platform: sanitize_display_field(by_platform),
        by_owner,
        same_account,
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_TAKEN_OVER_PREFIX}{encoded}")
}

pub fn strip_taken_over_close_reason(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_TAKEN_OVER_PREFIX)
}

pub fn format_occupied_owner_confirm(
    occupant: &ActiveRemoteSnapshot,
    privacy_active: bool,
) -> String {
    format_occupied_owner_confirm_with_context(occupant, privacy_active, false, 1)
}

pub fn format_occupied_owner_confirm_with_context(
    occupant: &ActiveRemoteSnapshot,
    privacy_active: bool,
    same_account: bool,
    session_count: usize,
) -> String {
    let payload = OccupiedOwnerConfirmPayload {
        actor_name: sanitize_display_field(&occupant.actor_name),
        actor_username: sanitize_display_field(&occupant.actor_username),
        controller_name: sanitize_display_field(&occupant.controller_name),
        controller_platform: sanitize_display_field(&occupant.controller_platform),
        privacy_active,
        is_legacy: occupant.actor_user_id.is_none(),
        same_account,
        session_count: session_count.max(1),
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX}{encoded}")
}

pub fn strip_occupied_owner_confirm(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX)
}

pub fn format_occupied_by_other(occupant: &ActiveRemoteSnapshot, privacy_active: bool) -> String {
    let payload = OccupiedByOtherPayload {
        actor_name: sanitize_display_field(&occupant.actor_name),
        actor_username: sanitize_display_field(&occupant.actor_username),
        is_owner_controlled: occupant.actor_scope.as_deref() == Some("owner"),
        privacy_active,
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_OCCUPIED_BY_OTHER_PREFIX}{encoded}")
}

pub fn strip_occupied_by_other(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_OCCUPIED_BY_OTHER_PREFIX)
}

pub fn format_peer_joined_details(
    by_name: &str,
    by_platform: &str,
    by_actor_name: &str,
    by_owner: bool,
    same_account: bool,
    view_only: bool,
    active_count: usize,
) -> String {
    let payload = PeerJoinedPayload {
        by_name: sanitize_display_field(by_name),
        by_platform: sanitize_display_field(by_platform),
        by_actor_name: sanitize_display_field(by_actor_name),
        by_owner,
        same_account,
        view_only,
        active_count: active_count.max(1),
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_PEER_JOINED_PREFIX}{encoded}")
}

pub fn strip_peer_joined_details(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_PEER_JOINED_PREFIX)
}

/// Evaluates whether an authenticated KapiDesk remote connection (`incoming_conn_id`,
/// verified `incoming_actor_id`, verified `incoming_scope`) can connect normally,
/// auto-resume its own stale socket, co-connect alongside live sessions,
/// force-take over, or must prompt/reject when another device or user is controlling the host.
pub fn evaluate_remote_takeover(
    incoming_conn_id: i32,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_force_takeover: bool,
    live_remotes: &[ActiveRemoteSnapshot],
    privacy_active: bool,
) -> TakeoverDecision {
    evaluate_remote_takeover_for_peer(
        incoming_conn_id,
        incoming_actor_id,
        incoming_scope,
        "",
        incoming_force_takeover,
        JoinMode::Takeover,
        live_remotes,
        privacy_active,
    )
}

pub fn evaluate_remote_takeover_with_mode(
    incoming_conn_id: i32,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_force_takeover: bool,
    join_mode: JoinMode,
    live_remotes: &[ActiveRemoteSnapshot],
    privacy_active: bool,
) -> TakeoverDecision {
    evaluate_remote_takeover_for_peer(
        incoming_conn_id,
        incoming_actor_id,
        incoming_scope,
        "",
        incoming_force_takeover,
        join_mode,
        live_remotes,
        privacy_active,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn evaluate_remote_takeover_for_peer(
    incoming_conn_id: i32,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_controller_peer_id: &str,
    incoming_force_takeover: bool,
    join_mode: JoinMode,
    live_remotes: &[ActiveRemoteSnapshot],
    privacy_active: bool,
) -> TakeoverDecision {
    if live_remotes.is_empty() {
        return TakeoverDecision::AllowNormal;
    }

    let mut same_actor_ids = Vec::new();
    let mut others: Vec<&ActiveRemoteSnapshot> = Vec::new();
    for c in live_remotes {
        if c.actor_user_id.as_deref() == Some(incoming_actor_id) {
            same_actor_ids.push(c.conn_id);
        } else {
            others.push(c);
        }
    }

    let incoming_peer = incoming_controller_peer_id.trim();
    let is_same_device_conn = |c: &ActiveRemoteSnapshot| -> bool {
        c.actor_user_id.as_deref() == Some(incoming_actor_id)
            && (c.is_same_session
                || (!incoming_peer.is_empty()
                    && !c.controller_peer_id.trim().is_empty()
                    && c.controller_peer_id.trim() == incoming_peer))
    };
    let my_stale_conns: Vec<&ActiveRemoteSnapshot> = live_remotes
        .iter()
        .filter(|c| is_same_device_conn(c))
        .collect();
    let my_stale_ids: Vec<i32> = my_stale_conns.iter().map(|c| c.conn_id).collect();

    // If this exact same authenticated device is reconnecting while its own prior socket is
    // still registered (whether alone or alongside co-connected peers), enforce monotonicity
    // against our own sockets and replace ONLY our own stale socket(s) without prompting or
    // spamming other live peers with duplicate KapiPeerJoined banners.
    if !incoming_force_takeover && !my_stale_ids.is_empty() {
        if my_stale_conns.iter().any(|c| c.conn_id > incoming_conn_id) {
            return TakeoverDecision::SupersededByNewer;
        }
        if my_stale_ids.len() == live_remotes.len() {
            return TakeoverDecision::AllowTakeover {
                displaced_conn_ids: my_stale_ids,
                by_owner: false,
            };
        }
        return TakeoverDecision::AllowCoConnect {
            share_privacy: privacy_active,
            replaced_same_device_ids: my_stale_ids,
            notify_peers: false,
        };
    }

    if others.is_empty() {
        if join_mode.is_co_connect() {
            return TakeoverDecision::AllowCoConnect {
                share_privacy: privacy_active,
                replaced_same_device_ids: Vec::new(),
                notify_peers: true,
            };
        }
        if incoming_force_takeover {
            // Monotonicity guard prevents an older racing takeover handshake from
            // displacing a strictly newer same-account connection.
            if live_remotes.iter().any(|c| {
                c.conn_id > incoming_conn_id
                    && c.actor_user_id.as_deref() == Some(incoming_actor_id)
            }) {
                return TakeoverDecision::SupersededByNewer;
            }
            return TakeoverDecision::AllowTakeover {
                displaced_conn_ids: same_actor_ids,
                by_owner: false,
            };
        }
        // Another device of the same account is actively controlling the host and
        // the incoming controller has not yet chosen Takeover / CoConnect / ViewOnly.
        let primary_occupant = live_remotes
            .iter()
            .filter(|c| !is_same_device_conn(c))
            .max_by_key(|c| c.conn_id)
            .or_else(|| live_remotes.iter().max_by_key(|c| c.conn_id))
            .cloned()
            .unwrap_or_else(|| live_remotes[0].clone());
        return TakeoverDecision::RequireOwnerConfirm {
            occupant: primary_occupant,
            privacy_active,
            same_account: true,
            session_count: live_remotes.len(),
        };
    }

    let primary_occupant = others
        .iter()
        .max_by_key(|c| c.conn_id)
        .map(|c| (*c).clone())
        .unwrap_or_else(|| live_remotes[0].clone());

    if incoming_scope == crate::kapi_account_trust::TICKET_SCOPE_OWNER {
        if join_mode.is_co_connect() {
            return TakeoverDecision::AllowCoConnect {
                share_privacy: privacy_active,
                replaced_same_device_ids: Vec::new(),
                notify_peers: true,
            };
        }
        if incoming_force_takeover {
            let all_live_ids = live_remotes.iter().map(|c| c.conn_id).collect();
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: all_live_ids,
                by_owner: true,
            }
        } else {
            TakeoverDecision::RequireOwnerConfirm {
                occupant: primary_occupant,
                privacy_active,
                same_account: false,
                session_count: live_remotes.len(),
            }
        }
    } else {
        TakeoverDecision::RejectOccupiedByOther {
            occupant: primary_occupant,
            privacy_active,
        }
    }
}

/// Evaluates whether an authenticated password / trusted-device / host-authorized remote
/// connection can connect normally, auto-resume its own dropped session, co-connect
/// alongside live sessions (notifying them), force-take over, or must prompt/reject.
///
/// Security invariant: an unverified password-only peer (not physically accepted at the host
/// via CM Authorize / SwitchSides) can NEVER displace, co-connect into, or inherit an active
/// Ed25519-verified `owner` session (prevents shared colleagues dropping their ticket to
/// bypass `RejectOccupiedByOther`, lift Privacy Guard, or hijack an owner auto-unlocked Mac).
pub fn evaluate_password_remote_join(
    incoming_conn_id: i32,
    incoming_force_takeover: bool,
    join_mode: JoinMode,
    from_host_authorize_or_switch: bool,
    live_remotes: &[ActiveRemoteSnapshot],
    privacy_active: bool,
) -> TakeoverDecision {
    if live_remotes.is_empty() {
        return TakeoverDecision::AllowNormal;
    }

    let my_stale_conns: Vec<&ActiveRemoteSnapshot> = live_remotes
        .iter()
        .filter(|c| c.is_same_session && c.actor_user_id.is_none())
        .collect();
    let my_stale_ids: Vec<i32> = my_stale_conns.iter().map(|c| c.conn_id).collect();

    // Monotonicity guard for racing same-session reconnects.
    if !my_stale_ids.is_empty() && my_stale_conns.iter().any(|c| c.conn_id > incoming_conn_id) {
        return TakeoverDecision::SupersededByNewer;
    }

    // Physical host user explicitly clicked Accept in CM (or SwitchSides): join alongside
    // existing non-privacy sessions and notify live controllers without kicking them.
    if from_host_authorize_or_switch {
        return TakeoverDecision::AllowCoConnect {
            share_privacy: false,
            replaced_same_device_ids: my_stale_ids.clone(),
            notify_peers: my_stale_ids.is_empty(),
        };
    }

    // Fail-closed security boundary: never let a password-only peer displace, co-connect into,
    // or inspect occupancy details of a verified `owner` Ed25519 session.
    if let Some(owner_occ) = live_remotes
        .iter()
        .filter(|c| {
            c.actor_scope.as_deref() == Some(crate::kapi_account_trust::TICKET_SCOPE_OWNER)
        })
        .max_by_key(|c| c.conn_id)
    {
        return TakeoverDecision::RejectOccupiedByOther {
            occupant: owner_occ.clone(),
            privacy_active,
        };
    }

    // Same-session reconnect (alone or alongside other co-connected password sessions).
    if !incoming_force_takeover && !my_stale_ids.is_empty() {
        if my_stale_ids.len() == live_remotes.len() {
            return TakeoverDecision::AllowTakeover {
                displaced_conn_ids: my_stale_ids,
                by_owner: false,
            };
        }
        return TakeoverDecision::AllowCoConnect {
            share_privacy: privacy_active,
            replaced_same_device_ids: my_stale_ids,
            notify_peers: false,
        };
    }

    if join_mode.is_co_connect() {
        return TakeoverDecision::AllowCoConnect {
            share_privacy: privacy_active,
            replaced_same_device_ids: Vec::new(),
            notify_peers: true,
        };
    }

    if incoming_force_takeover {
        let all_live_ids = live_remotes.iter().map(|c| c.conn_id).collect();
        return TakeoverDecision::AllowTakeover {
            displaced_conn_ids: all_live_ids,
            by_owner: false,
        };
    }

    let primary_occupant = live_remotes
        .iter()
        .filter(|c| !c.is_same_session)
        .max_by_key(|c| c.conn_id)
        .or_else(|| live_remotes.iter().max_by_key(|c| c.conn_id))
        .cloned()
        .unwrap_or_else(|| live_remotes[0].clone());
    TakeoverDecision::RequireOwnerConfirm {
        occupant: primary_occupant,
        privacy_active,
        same_account: false,
        session_count: live_remotes.len(),
    }
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn active_session_conn_key(conn_id: i32) -> String {
    format!("{}-{}", *PROCESS_BOOT_ID, conn_id)
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn parse_local_conn_id_from_key(conn_key: &str) -> Option<i32> {
    let prefix = format!("{}-", *PROCESS_BOOT_ID);
    conn_key.trim().strip_prefix(&prefix)?.parse::<i32>().ok()
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct RemoteDisconnectCommands {
    pub disconnect_all: bool,
    pub disconnect_conn_ids: Vec<i32>,
}

#[cfg(any(test, not(target_os = "ios")))]
impl RemoteDisconnectCommands {
    pub fn is_empty(&self) -> bool {
        !self.disconnect_all && self.disconnect_conn_ids.is_empty()
    }

    pub fn parse_from_json(v: &serde_json::Value) -> Self {
        let disconnect_all = v
            .get("disconnect_all")
            .and_then(|b| b.as_bool())
            .unwrap_or(false);
        let mut disconnect_conn_ids = Vec::new();
        if let Some(arr) = v.get("disconnect_conn_ids").and_then(|a| a.as_array()) {
            for item in arr {
                if let Some(raw) = item.as_str() {
                    if let Some(cid) = parse_local_conn_id_from_key(raw) {
                        if !disconnect_conn_ids.contains(&cid) {
                            disconnect_conn_ids.push(cid);
                        }
                    }
                }
            }
        }
        Self {
            disconnect_all,
            disconnect_conn_ids,
        }
    }
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone)]
pub struct ActiveSessionTelemetry {
    pub conn_id: i32,
    pub actor_user_id: String,
    pub actor_username: String,
    pub actor_name: String,
    pub actor_scope: String,
    pub controller_peer_id: String,
    pub controller_name: String,
    pub controller_platform: String,
    pub privacy_active: bool,
    pub co_connect: bool,
    pub view_only: bool,
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ActiveSessionReportOutcome {
    /// Skipped (public API server or missing local peer id / device uuid).
    Skipped,
    /// HTTP 2xx received; `updated` carries the parsed JSON `"updated"` boolean if present,
    /// and `commands` carries any pending remote disconnect orders from the device owner.
    Ok {
        updated: Option<bool>,
        commands: RemoteDisconnectCommands,
    },
    /// Transport failure or non-2xx HTTP status.
    Failed,
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn build_active_session_payload(
    target_peer_id: &str,
    device_uuid: &str,
    action: &str,
    info: &ActiveSessionTelemetry,
) -> serde_json::Value {
    // Enforce backend strict pairing invariant: actor_user_id and actor_scope must
    // either both be non-empty or both be empty (legacy password/click session).
    let (actor_user_id, actor_username, actor_name, actor_scope) =
        if !info.actor_user_id.trim().is_empty() && !info.actor_scope.trim().is_empty() {
            (
                info.actor_user_id.trim(),
                info.actor_username.trim(),
                info.actor_name.trim(),
                info.actor_scope.trim(),
            )
        } else {
            ("", "", "", "")
        };
    json!({
        "id": target_peer_id,
        "uuid": device_uuid,
        "target_peer_id": target_peer_id,
        "device_uuid": device_uuid,
        "conn_id": active_session_conn_key(info.conn_id),
        "action": action,
        "co_connect": info.co_connect,
        "actor_user_id": actor_user_id,
        "actor_username": actor_username,
        "actor_name": actor_name,
        "actor_scope": actor_scope,
        "controller_peer_id": info.controller_peer_id,
        "controller_name": info.controller_name,
        "controller_platform": info.controller_platform,
        "privacy_active": info.privacy_active,
        "view_only": info.view_only,
    })
}

#[cfg(not(target_os = "ios"))]
fn active_session_base_url() -> String {
    let url = crate::common::get_api_server(
        Config::get_option("api-server"),
        Config::get_option("custom-rendezvous-server"),
    );
    if url.is_empty() || crate::is_public(&url) {
        return String::new();
    }
    url.trim_end_matches('/').to_owned()
}

#[cfg(not(target_os = "ios"))]
fn active_session_url() -> String {
    let base = active_session_base_url();
    if base.is_empty() {
        return String::new();
    }
    format!("{base}/api/active-session")
}

/// Reports host-side active remote session state (`open`, `heartbeat`, or `close`)
/// to `kapidesk-api` using HTTP status checking.
#[cfg(not(target_os = "ios"))]
pub async fn report_active_session(
    action: &str,
    info: ActiveSessionTelemetry,
) -> ActiveSessionReportOutcome {
    let url = active_session_url();
    if url.is_empty() {
        return ActiveSessionReportOutcome::Skipped;
    }
    let target_peer_id = Config::get_id();
    let device_uuid = crate::encode64(hbb_common::get_uuid());
    if target_peer_id.is_empty() || device_uuid.is_empty() {
        return ActiveSessionReportOutcome::Skipped;
    }
    let body = build_active_session_payload(&target_peer_id, &device_uuid, action, &info)
        .to_string();
    match crate::post_request_with_status(url, body, "").await {
        Ok((status, resp)) if (200..300).contains(&status) => {
            let parsed = serde_json::from_str::<serde_json::Value>(&resp).ok();
            let updated = parsed
                .as_ref()
                .and_then(|v| v.get("updated").and_then(|u| u.as_bool()));
            let commands = parsed
                .as_ref()
                .map(RemoteDisconnectCommands::parse_from_json)
                .unwrap_or_default();
            ActiveSessionReportOutcome::Ok { updated, commands }
        }
        Ok((status, resp)) => {
            log::trace!("report_active_session({action}) HTTP {status}: {resp}");
            ActiveSessionReportOutcome::Failed
        }
        Err(err) => {
            log::trace!("report_active_session({action}) failed: {err:?}");
            ActiveSessionReportOutcome::Failed
        }
    }
}

/// Lightweight host-side poll for pending remote disconnect commands issued by
/// the device owner or controller UI (`POST /api/active-session/poll`).
#[cfg(not(target_os = "ios"))]
pub async fn poll_active_session_commands() -> Option<RemoteDisconnectCommands> {
    let base = active_session_base_url();
    if base.is_empty() {
        return None;
    }
    let target_peer_id = Config::get_id();
    let device_uuid = crate::encode64(hbb_common::get_uuid());
    if target_peer_id.is_empty() || device_uuid.is_empty() {
        return None;
    }
    let url = format!("{base}/api/active-session/poll");
    let body = json!({
        "id": target_peer_id,
        "uuid": device_uuid,
    })
    .to_string();
    match crate::post_request_with_status(url, body, "").await {
        Ok((status, resp)) if (200..300).contains(&status) => {
            let parsed = serde_json::from_str::<serde_json::Value>(&resp).ok()?;
            Some(RemoteDisconnectCommands::parse_from_json(&parsed))
        }
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn snap(
        conn_id: i32,
        actor: Option<&str>,
        scope: Option<&str>,
        ctrl_name: &str,
    ) -> ActiveRemoteSnapshot {
        ActiveRemoteSnapshot {
            conn_id,
            actor_user_id: actor.map(|s| s.to_owned()),
            actor_username: actor.unwrap_or("").to_owned(),
            actor_name: actor.unwrap_or("").to_owned(),
            actor_scope: scope.map(|s| s.to_owned()),
            controller_peer_id: format!("peer-{conn_id}"),
            controller_name: ctrl_name.to_owned(),
            controller_platform: "macOS".to_owned(),
            is_same_session: false,
        }
    }

    #[test]
    fn empty_remotes_allows_normal() {
        assert_eq!(
            evaluate_remote_takeover(10, "u_alice", "owner", false, &[], false),
            TakeoverDecision::AllowNormal
        );
    }

    #[test]
    fn same_actor_second_device_requires_confirm_while_same_device_auto_resumes() {
        let existing = vec![snap(5, Some("u_alice"), Some("owner"), "MacBook")];
        // Second device of same owner without explicit choice must prompt (not silently steal/co-connect).
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                10,
                "u_alice",
                "owner",
                "peer-iphone",
                false,
                JoinMode::Takeover,
                &existing,
                true,
            ),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: existing[0].clone(),
                privacy_active: true,
                same_account: true,
                session_count: 1,
            }
        );

        // Same device reconnecting (matching controller_peer_id) seamlessly replaces its own socket.
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                10,
                "u_alice",
                "owner",
                "peer-5",
                false,
                JoinMode::Takeover,
                &existing,
                true,
            ),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![5],
                by_owner: false,
            }
        );

        // Explicit force takeover from second device succeeds cleanly.
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                10,
                "u_alice",
                "owner",
                "peer-iphone",
                true,
                JoinMode::Takeover,
                &existing,
                true,
            ),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![5],
                by_owner: false,
            }
        );

        // Shared user's second device also requires confirmation before displacing their first device.
        let shared_existing = vec![snap(6, Some("u_bob"), Some("shared"), "Bob-Win")];
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                11,
                "u_bob",
                "shared",
                "peer-bob-phone",
                false,
                JoinMode::Takeover,
                &shared_existing,
                true,
            ),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: shared_existing[0].clone(),
                privacy_active: true,
                same_account: true,
                session_count: 1,
            }
        );
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                11,
                "u_bob",
                "shared",
                "peer-bob-phone",
                true,
                JoinMode::Takeover,
                &shared_existing,
                true,
            ),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![6],
                by_owner: false,
            }
        );
    }

    #[test]
    fn owner_vs_colleague_requires_confirm_then_force_takes_over() {
        let existing = vec![snap(7, Some("u_bob"), Some("shared"), "Bob-MBP")];
        assert_eq!(
            evaluate_remote_takeover(12, "u_alice", "owner", false, &existing, true),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: existing[0].clone(),
                privacy_active: true,
                same_account: false,
                session_count: 1,
            }
        );
        assert_eq!(
            evaluate_remote_takeover(13, "u_alice", "owner", true, &existing, true),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![7],
                by_owner: true,
            }
        );
    }

    #[test]
    fn owner_vs_legacy_password_session_requires_confirm_then_force_takes_over() {
        let existing = vec![snap(3, None, None, "Guest-PC")];
        assert_eq!(
            evaluate_remote_takeover(12, "u_alice", "owner", false, &existing, false),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: existing[0].clone(),
                privacy_active: false,
                same_account: false,
                session_count: 1,
            }
        );
        assert_eq!(
            evaluate_remote_takeover(13, "u_alice", "owner", true, &existing, false),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![3],
                by_owner: true,
            }
        );
    }

    #[test]
    fn shared_vs_other_rejects_even_with_force_flag() {
        let existing = vec![snap(4, Some("u_alice"), Some("owner"), "Alice-Mac")];
        assert_eq!(
            evaluate_remote_takeover(12, "u_bob", "shared", true, &existing, true),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: existing[0].clone(),
                privacy_active: true,
            }
        );
    }

    #[test]
    fn strictly_newer_same_actor_supersedes_older_takeover_handshake() {
        let existing = vec![snap(20, Some("u_alice"), Some("owner"), "iPhone")];
        assert_eq!(
            evaluate_remote_takeover(15, "u_alice", "owner", true, &existing, true),
            TakeoverDecision::SupersededByNewer
        );
        // Same device reconnecting out-of-order is also superseded instead of kicking newer self.
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                15,
                "u_alice",
                "owner",
                "peer-20",
                false,
                JoinMode::Takeover,
                &existing,
                true,
            ),
            TakeoverDecision::SupersededByNewer
        );
    }

    #[test]
    fn out_of_order_concurrent_handshakes_enforce_occupancy_regardless_of_conn_id() {
        // Shared colleague B (conn_id 10) vs Colleague C (conn_id 20 who finished auth first)
        let colleague_c = vec![snap(20, Some("u_carol"), Some("shared"), "Carol-Mac")];
        assert_eq!(
            evaluate_remote_takeover(10, "u_bob", "shared", false, &colleague_c, true),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: colleague_c[0].clone(),
                privacy_active: true,
            }
        );

        // Shared colleague B (conn_id 10) vs Owner A (conn_id 20 who finished auth first):
        // must get explicit RejectOccupiedByOther (not silent SupersededByNewer drop).
        let owner_a = vec![snap(20, Some("u_alice"), Some("owner"), "Alice-Mac")];
        assert_eq!(
            evaluate_remote_takeover(10, "u_bob", "shared", true, &owner_a, true),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: owner_a[0].clone(),
                privacy_active: true,
            }
        );

        // Owner A (conn_id 10, force=false) vs Colleague C (conn_id 20 who finished auth first):
        // must still prompt owner confirmation.
        assert_eq!(
            evaluate_remote_takeover(10, "u_alice", "owner", false, &colleague_c, false),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: colleague_c[0].clone(),
                privacy_active: false,
                same_account: false,
                session_count: 1,
            }
        );

        // Owner A (conn_id 10, force=true) vs Colleague C (conn_id 20):
        // must displace conn_id 20 cleanly.
        assert_eq!(
            evaluate_remote_takeover(10, "u_alice", "owner", true, &colleague_c, false),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![20],
                by_owner: true,
            }
        );
    }

    #[test]
    fn password_remote_join_blocks_verified_owner_and_prompts_other_password_peers() {
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::Takeover, false, &[], false),
            TakeoverDecision::AllowNormal
        );

        // Verified owner session: password-only peer MUST fail-closed (even with force or co-connect).
        let owner_existing = vec![snap(8, Some("u_alice"), Some("owner"), "Alice-Mac")];
        assert_eq!(
            evaluate_password_remote_join(10, true, JoinMode::Takeover, false, &owner_existing, true),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: owner_existing[0].clone(),
                privacy_active: true,
            }
        );
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::CoConnect, false, &owner_existing, true),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: owner_existing[0].clone(),
                privacy_active: true,
            }
        );
        // Host physical click-accept / SwitchSides joins alongside without kicking owner.
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::CoConnect, true, &owner_existing, false),
            TakeoverDecision::AllowCoConnect {
                share_privacy: false,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );

        // Non-owner password/legacy occupant: prompts by default, allows explicit takeover or co-connect.
        let legacy_existing = vec![snap(8, None, None, "Win-PC")];
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::Takeover, false, &legacy_existing, false),
            TakeoverDecision::RequireOwnerConfirm {
                occupant: legacy_existing[0].clone(),
                privacy_active: false,
                same_account: false,
                session_count: 1,
            }
        );
        assert_eq!(
            evaluate_password_remote_join(10, true, JoinMode::Takeover, false, &legacy_existing, true),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![8],
                by_owner: false,
            }
        );
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::CoConnect, false, &legacy_existing, true),
            TakeoverDecision::AllowCoConnect {
                share_privacy: true,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );
        assert_eq!(
            evaluate_password_remote_join(10, false, JoinMode::ViewOnly, false, &legacy_existing, false),
            TakeoverDecision::AllowCoConnect {
                share_privacy: false,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );

        // Exact same password session reconnecting auto-resumes cleanly (and rejects out-of-order older conn).
        let mut same_sess = snap(8, None, None, "Win-PC");
        same_sess.is_same_session = true;
        assert_eq!(
            evaluate_password_remote_join(12, false, JoinMode::Takeover, false, &[same_sess.clone()], false),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![8],
                by_owner: false,
            }
        );
        assert_eq!(
            evaluate_password_remote_join(5, false, JoinMode::Takeover, false, &[same_sess.clone()], false),
            TakeoverDecision::SupersededByNewer
        );
        // Same password session reconnecting while another peer is co-connected replaces only its own socket.
        let other_pw = snap(9, None, None, "Mac-Guest");
        assert_eq!(
            evaluate_password_remote_join(
                12,
                false,
                JoinMode::Takeover,
                false,
                &[same_sess, other_pw],
                false,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: false,
                replaced_same_device_ids: vec![8],
                notify_peers: false,
            }
        );
    }

    #[test]
    fn active_session_payload_matches_backend_contract_and_enforces_strict_pairing() {
        let info = ActiveSessionTelemetry {
            conn_id: 42,
            actor_user_id: "u_alice".to_owned(),
            actor_username: "alice".to_owned(),
            actor_name: "Alice".to_owned(),
            actor_scope: "owner".to_owned(),
            controller_peer_id: "123456789".to_owned(),
            controller_name: "MacBook Pro".to_owned(),
            controller_platform: "macOS".to_owned(),
            privacy_active: true,
            co_connect: true,
            view_only: false,
        };
        let payload = build_active_session_payload("987654321", "dev-uuid-1", "open", &info);
        assert_eq!(payload["id"], "987654321");
        assert_eq!(payload["uuid"], "dev-uuid-1");
        assert_eq!(payload["target_peer_id"], "987654321");
        assert_eq!(payload["device_uuid"], "dev-uuid-1");
        assert_eq!(payload["action"], "open");
        assert_eq!(payload["co_connect"], true);
        assert_eq!(payload["actor_user_id"], "u_alice");
        assert_eq!(payload["actor_scope"], "owner");
        assert_eq!(payload["privacy_active"], true);
        assert_eq!(payload["view_only"], false);

        // Unpaired actor_user_id without actor_scope must serialize both empty.
        let half = ActiveSessionTelemetry {
            actor_scope: String::new(),
            ..info
        };
        let legacy_payload =
            build_active_session_payload("987654321", "dev-uuid-1", "heartbeat", &half);
        assert_eq!(legacy_payload["actor_user_id"], "");
        assert_eq!(legacy_payload["actor_scope"], "");
    }

    #[test]
    fn co_connect_and_view_only_allow_same_actor_and_owner_multi_session() {
        let existing_owner = vec![snap(5, Some("u_alice"), Some("owner"), "MacBook")];
        assert_eq!(
            evaluate_remote_takeover_with_mode(
                10,
                "u_alice",
                "owner",
                false,
                JoinMode::CoConnect,
                &existing_owner,
                true,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: true,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );
        // Out-of-order conn_id in CoConnect from a different device still joins cleanly.
        assert_eq!(
            evaluate_remote_takeover_with_mode(
                3,
                "u_alice",
                "owner",
                false,
                JoinMode::ViewOnly,
                &existing_owner,
                false,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: false,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );
        // Same device reconnecting while another device is co-connected replaces only its own
        // stale socket and does NOT prompt or spam the other peer with KapiPeerJoined.
        let pair = vec![
            snap(5, Some("u_alice"), Some("owner"), "MacBook"),
            snap(6, Some("u_alice"), Some("owner"), "iPhone"),
        ];
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                15,
                "u_alice",
                "owner",
                "peer-5",
                false,
                JoinMode::Takeover,
                &pair,
                true,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: true,
                replaced_same_device_ids: vec![5],
                notify_peers: false,
            }
        );
        assert_eq!(
            evaluate_remote_takeover_for_peer(
                16,
                "u_alice",
                "owner",
                "peer-6",
                false,
                JoinMode::CoConnect,
                &pair,
                true,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: true,
                replaced_same_device_ids: vec![6],
                notify_peers: false,
            }
        );
        // Owner can co-connect alongside a colleague's session without kicking them.
        let existing_bob = vec![snap(7, Some("u_bob"), Some("shared"), "Bob-PC")];
        assert_eq!(
            evaluate_remote_takeover_with_mode(
                12,
                "u_alice",
                "owner",
                false,
                JoinMode::CoConnect,
                &existing_bob,
                true,
            ),
            TakeoverDecision::AllowCoConnect {
                share_privacy: true,
                replaced_same_device_ids: vec![],
                notify_peers: true,
            }
        );
        // Shared colleague still cannot co-connect onto owner's active session.
        assert_eq!(
            evaluate_remote_takeover_with_mode(
                12,
                "u_bob",
                "shared",
                false,
                JoinMode::ViewOnly,
                &existing_owner,
                true,
            ),
            TakeoverDecision::RejectOccupiedByOther {
                occupant: existing_owner[0].clone(),
                privacy_active: true,
            }
        );
    }

    #[test]
    fn remote_disconnect_commands_parse_local_boot_keys_only() {
        let local_key = active_session_conn_key(77);
        let v = json!({
            "disconnect_all": false,
            "disconnect_conn_ids": [local_key, "otherboot-88", "malformed"]
        });
        let cmds = RemoteDisconnectCommands::parse_from_json(&v);
        assert!(!cmds.disconnect_all);
        assert_eq!(cmds.disconnect_conn_ids, vec![77]);
    }

    #[test]
    fn wire_payloads_round_trip() {
        let raw = format_taken_over_close_reason("Alice iPhone", "iOS", false);
        let body = strip_taken_over_close_reason(&raw).unwrap();
        let parsed: TakenOverPayload = serde_json::from_str(body).unwrap();
        assert_eq!(parsed.by_name, "Alice iPhone");
        assert_eq!(parsed.by_platform, "iOS");
        assert!(!parsed.by_owner);

        let occ = snap(8, Some("u_bob"), Some("shared"), "Bob-Win");
        let confirm_raw = format_occupied_owner_confirm_with_context(&occ, true, true, 2);
        let confirm: OccupiedOwnerConfirmPayload =
            serde_json::from_str(strip_occupied_owner_confirm(&confirm_raw).unwrap()).unwrap();
        assert_eq!(confirm.actor_name, "u_bob");
        assert!(confirm.privacy_active);
        assert!(!confirm.is_legacy);
        assert!(confirm.same_account);
        assert_eq!(confirm.session_count, 2);

        let other_raw = format_occupied_by_other(&occ, false);
        let other: OccupiedByOtherPayload =
            serde_json::from_str(strip_occupied_by_other(&other_raw).unwrap()).unwrap();
        assert_eq!(other.actor_username, "u_bob");
        assert!(!other.is_owner_controlled);

        let joined_raw = format_peer_joined_details(
            "Alice iPhone",
            "iOS",
            "Alice",
            false,
            true,
            true,
            2,
        );
        let joined: PeerJoinedPayload =
            serde_json::from_str(strip_peer_joined_details(&joined_raw).unwrap()).unwrap();
        assert_eq!(joined.by_name, "Alice iPhone");
        assert_eq!(joined.by_platform, "iOS");
        assert_eq!(joined.by_actor_name, "Alice");
        assert!(joined.same_account);
        assert!(joined.view_only);
        assert_eq!(joined.active_count, 2);
    }
}

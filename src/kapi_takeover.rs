use hbb_common::serde_derive::{Deserialize, Serialize};
#[cfg(any(test, not(target_os = "ios")))]
use serde_json::json;

#[cfg(any(test, not(target_os = "ios")))]
use hbb_common::{config::Config, lazy_static, log};

pub const KAPI_TAKEN_OVER_PREFIX: &str = "__kapi_taken_over__:";
pub const KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX: &str = "__kapi_occupied_owner_confirm__:";
pub const KAPI_OCCUPIED_BY_OTHER_PREFIX: &str = "__kapi_occupied_by_other__:";
pub const SESSION_COMMON_KEY_KAPI_FORCE_TAKEOVER: &str = "kapi_force_takeover";

#[cfg(not(target_os = "ios"))]
pub const ACTIVE_SESSION_HEARTBEAT_SECS: u64 = 20;

#[cfg(any(test, not(target_os = "ios")))]
lazy_static::lazy_static! {
    static ref PROCESS_BOOT_ID: String = uuid::Uuid::new_v4().simple().to_string()[..12].to_owned();
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TakenOverPayload {
    pub by_name: String,
    pub by_platform: String,
    pub by_owner: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OccupiedOwnerConfirmPayload {
    pub actor_name: String,
    pub actor_username: String,
    pub controller_name: String,
    pub controller_platform: String,
    pub privacy_active: bool,
    pub is_legacy: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct OccupiedByOtherPayload {
    pub actor_name: String,
    pub actor_username: String,
    pub is_owner_controlled: bool,
    pub privacy_active: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveRemoteSnapshot {
    pub conn_id: i32,
    pub actor_user_id: Option<String>,
    pub actor_username: String,
    pub actor_name: String,
    pub actor_scope: Option<String>,
    pub controller_name: String,
    pub controller_platform: String,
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
    /// A strictly newer remote connection already superseded this handshake.
    SupersededByNewer,
    /// Incoming owner must explicitly confirm before taking over another user's or legacy session.
    RequireOwnerConfirm {
        occupant: ActiveRemoteSnapshot,
        privacy_active: bool,
    },
    /// Incoming shared user cannot displace another user's or legacy session.
    RejectOccupiedByOther {
        occupant: ActiveRemoteSnapshot,
        privacy_active: bool,
    },
}

pub fn format_taken_over_close_reason(by_name: &str, by_platform: &str, by_owner: bool) -> String {
    let payload = TakenOverPayload {
        by_name: by_name.trim().to_owned(),
        by_platform: by_platform.trim().to_owned(),
        by_owner,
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
    let payload = OccupiedOwnerConfirmPayload {
        actor_name: occupant.actor_name.clone(),
        actor_username: occupant.actor_username.clone(),
        controller_name: occupant.controller_name.clone(),
        controller_platform: occupant.controller_platform.clone(),
        privacy_active,
        is_legacy: occupant.actor_user_id.is_none(),
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX}{encoded}")
}

pub fn strip_occupied_owner_confirm(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_OCCUPIED_OWNER_CONFIRM_PREFIX)
}

pub fn format_occupied_by_other(occupant: &ActiveRemoteSnapshot, privacy_active: bool) -> String {
    let payload = OccupiedByOtherPayload {
        actor_name: occupant.actor_name.clone(),
        actor_username: occupant.actor_username.clone(),
        is_owner_controlled: occupant.actor_scope.as_deref() == Some("owner"),
        privacy_active,
    };
    let encoded = serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_owned());
    format!("{KAPI_OCCUPIED_BY_OTHER_PREFIX}{encoded}")
}

pub fn strip_occupied_by_other(raw: &str) -> Option<&str> {
    raw.strip_prefix(KAPI_OCCUPIED_BY_OTHER_PREFIX)
}

/// Evaluates whether an authenticated KapiDesk remote connection (`incoming_conn_id`,
/// verified `incoming_actor_id`, verified `incoming_scope`) can connect normally,
/// silently take over same-account sessions, force-take over as owner, or must
/// prompt/reject when another user is controlling the host.
pub fn evaluate_remote_takeover(
    incoming_conn_id: i32,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_force_takeover: bool,
    live_remotes: &[ActiveRemoteSnapshot],
    privacy_active: bool,
) -> TakeoverDecision {
    // Monotonicity guard: if a strictly newer remote connection of the SAME actor
    // has already registered, this older same-actor handshake is superseded.
    // (Do NOT fold different-actor owner sessions into SupersededByNewer, so a
    // shared colleague whose TCP accept preceded the owner still receives a clear
    // RejectOccupiedByOther instead of a silent drop.)
    if live_remotes.iter().any(|c| {
        c.conn_id > incoming_conn_id && c.actor_user_id.as_deref() == Some(incoming_actor_id)
    }) {
        return TakeoverDecision::SupersededByNewer;
    }

    if live_remotes.is_empty() {
        return TakeoverDecision::AllowNormal;
    }

    let mut same_actor_ids = Vec::new();
    let mut others: Vec<&ActiveRemoteSnapshot> = Vec::new();
    for c in live_remotes {
        if c.actor_user_id.as_deref() == Some(incoming_actor_id) {
            // Only older same-actor connections remain here because newer ones returned above.
            same_actor_ids.push(c.conn_id);
        } else {
            others.push(c);
        }
    }

    if others.is_empty() {
        return TakeoverDecision::AllowTakeover {
            displaced_conn_ids: same_actor_ids,
            by_owner: false,
        };
    }

    let primary_occupant = others
        .iter()
        .max_by_key(|c| c.conn_id)
        .map(|c| (*c).clone())
        .unwrap_or_else(|| live_remotes[0].clone());

    if incoming_scope == crate::kapi_account_trust::TICKET_SCOPE_OWNER {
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
            }
        }
    } else {
        TakeoverDecision::RejectOccupiedByOther {
            occupant: primary_occupant,
            privacy_active,
        }
    }
}

#[cfg(any(test, not(target_os = "ios")))]
pub fn active_session_conn_key(conn_id: i32) -> String {
    format!("{}-{}", *PROCESS_BOOT_ID, conn_id)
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
}

#[cfg(any(test, not(target_os = "ios")))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ActiveSessionReportOutcome {
    /// Skipped (public API server or missing local peer id / device uuid).
    Skipped,
    /// HTTP 2xx received; `updated` carries the parsed JSON `"updated"` boolean if present.
    Ok { updated: Option<bool> },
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
        "target_peer_id": target_peer_id,
        "device_uuid": device_uuid,
        "conn_id": active_session_conn_key(info.conn_id),
        "action": action,
        "actor_user_id": actor_user_id,
        "actor_username": actor_username,
        "actor_name": actor_name,
        "actor_scope": actor_scope,
        "controller_peer_id": info.controller_peer_id,
        "controller_name": info.controller_name,
        "controller_platform": info.controller_platform,
        "privacy_active": info.privacy_active,
    })
}

#[cfg(not(target_os = "ios"))]
fn active_session_url() -> String {
    let url = crate::common::get_api_server(
        Config::get_option("api-server"),
        Config::get_option("custom-rendezvous-server"),
    );
    if url.is_empty() || crate::is_public(&url) {
        return String::new();
    }
    format!("{}/api/active-session", url.trim_end_matches('/'))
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
            let updated = serde_json::from_str::<serde_json::Value>(&resp)
                .ok()
                .and_then(|v| v.get("updated").and_then(|u| u.as_bool()));
            ActiveSessionReportOutcome::Ok { updated }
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
            controller_name: ctrl_name.to_owned(),
            controller_platform: "macOS".to_owned(),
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
    fn same_actor_silently_takes_over_for_both_owner_and_shared() {
        let existing = vec![snap(5, Some("u_alice"), Some("owner"), "MacBook")];
        assert_eq!(
            evaluate_remote_takeover(10, "u_alice", "owner", false, &existing, true),
            TakeoverDecision::AllowTakeover {
                displaced_conn_ids: vec![5],
                by_owner: false,
            }
        );

        let shared_existing = vec![snap(6, Some("u_bob"), Some("shared"), "Bob-Win")];
        assert_eq!(
            evaluate_remote_takeover(11, "u_bob", "shared", false, &shared_existing, true),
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
    fn strictly_newer_same_actor_supersedes_older_handshake() {
        let existing = vec![snap(20, Some("u_alice"), Some("owner"), "iPhone")];
        assert_eq!(
            evaluate_remote_takeover(15, "u_alice", "owner", false, &existing, true),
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
        };
        let payload = build_active_session_payload("987654321", "dev-uuid-1", "open", &info);
        assert_eq!(payload["target_peer_id"], "987654321");
        assert_eq!(payload["device_uuid"], "dev-uuid-1");
        assert!(payload.get("id").is_none());
        assert!(payload.get("uuid").is_none());
        assert_eq!(payload["action"], "open");
        assert_eq!(payload["actor_user_id"], "u_alice");
        assert_eq!(payload["actor_scope"], "owner");
        assert_eq!(payload["privacy_active"], true);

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
    fn wire_payloads_round_trip() {
        let raw = format_taken_over_close_reason("Alice iPhone", "iOS", false);
        let body = strip_taken_over_close_reason(&raw).unwrap();
        let parsed: TakenOverPayload = serde_json::from_str(body).unwrap();
        assert_eq!(parsed.by_name, "Alice iPhone");
        assert_eq!(parsed.by_platform, "iOS");
        assert!(!parsed.by_owner);

        let occ = snap(8, Some("u_bob"), Some("shared"), "Bob-Win");
        let confirm_raw = format_occupied_owner_confirm(&occ, true);
        let confirm: OccupiedOwnerConfirmPayload =
            serde_json::from_str(strip_occupied_owner_confirm(&confirm_raw).unwrap()).unwrap();
        assert_eq!(confirm.actor_name, "u_bob");
        assert!(confirm.privacy_active);
        assert!(!confirm.is_legacy);

        let other_raw = format_occupied_by_other(&occ, false);
        let other: OccupiedByOtherPayload =
            serde_json::from_str(strip_occupied_by_other(&other_raw).unwrap()).unwrap();
        assert_eq!(other.actor_username, "u_bob");
        assert!(!other.is_owner_controlled);
    }
}

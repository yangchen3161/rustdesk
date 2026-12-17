use crate::ui_interface::get_option;
#[cfg(windows)]
use crate::{
    display_service,
    ipc::{connect, Data},
    platform::is_installed,
};
#[cfg(windows)]
use hbb_common::tokio;
use hbb_common::{anyhow::anyhow, bail, lazy_static, tokio::sync::oneshot, ResultType};
use serde_derive::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

#[cfg(windows)]
pub mod win_exclude_from_capture;
#[cfg(windows)]
mod win_input;
#[cfg(windows)]
pub mod win_mag;
#[cfg(windows)]
pub mod win_topmost_window;

#[cfg(target_os = "macos")]
pub mod macos;

#[cfg(windows)]
mod win_virtual_display;
#[cfg(windows)]
pub use win_virtual_display::restore_reg_connectivity;

pub const INVALID_PRIVACY_MODE_CONN_ID: i32 = 0;
pub const OCCUPIED: &'static str = "Privacy occupied by another one.";
pub const TURN_OFF_OTHER_ID: &'static str =
    "Failed to turn off privacy mode that belongs to someone else.";
pub const NO_PHYSICAL_DISPLAYS: &'static str = "no_need_privacy_mode_no_physical_displays_tip";

pub const PRIVACY_MODE_IMPL_WIN_MAG: &str = "privacy_mode_impl_mag";
pub const PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE: &str =
    "privacy_mode_impl_exclude_from_capture";
pub const PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY: &str = "privacy_mode_impl_virtual_display";

#[derive(Debug, Serialize, Deserialize, Clone)]
#[serde(tag = "t", content = "c")]
pub enum PrivacyModeState {
    OffSucceeded,
    OffByPeer,
    OffUnknown,
}

pub trait PrivacyMode: Sync + Send {
    fn is_async_privacy_mode(&self) -> bool;

    fn init(&self) -> ResultType<()>;
    fn clear(&mut self);
    fn turn_on_privacy(&mut self, conn_id: i32) -> ResultType<bool>;
    fn turn_off_privacy(&mut self, conn_id: i32, state: Option<PrivacyModeState>)
        -> ResultType<()>;

    fn pre_conn_id(&self) -> i32;

    /// Atomically transfers active privacy mode ownership from `old_conn_id` to
    /// `new_conn_id` during a verified same-session reconnect without lifting blackout.
    fn transfer_conn_id(&mut self, _old_conn_id: i32, _new_conn_id: i32) -> bool {
        false
    }

    fn get_impl_key(&self) -> &str;

    #[inline]
    fn check_on_conn_id(&self, conn_id: i32) -> ResultType<bool> {
        let pre_conn_id = self.pre_conn_id();
        if pre_conn_id == conn_id {
            return Ok(true);
        }
        if pre_conn_id != INVALID_PRIVACY_MODE_CONN_ID {
            bail!(OCCUPIED);
        }
        Ok(false)
    }

    /// `INVALID_PRIVACY_MODE_CONN_ID` deliberately bypasses the ownership check, meaning
    /// "turn it off whoever owns it": shutdown (`ipc::Data::Close`), `reset_all`, and
    /// `TurnOnGuard`, which undoes a half-finished turn-on however far it got. A caller
    /// acting for one connection must pass that connection's own id, or it can turn off
    /// privacy mode belonging to another.
    #[inline]
    fn check_off_conn_id(&self, conn_id: i32) -> ResultType<()> {
        let pre_conn_id = self.pre_conn_id();
        if pre_conn_id != INVALID_PRIVACY_MODE_CONN_ID
            && conn_id != INVALID_PRIVACY_MODE_CONN_ID
            && pre_conn_id != conn_id
        {
            bail!(TURN_OFF_OTHER_ID)
        }
        Ok(())
    }
}

lazy_static::lazy_static! {
    pub static ref DEFAULT_PRIVACY_MODE_IMPL: String = {
        #[cfg(windows)]
        {
            if win_exclude_from_capture::is_supported() {
                PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE
            } else {
                if display_service::is_privacy_mode_mag_supported() {
                    PRIVACY_MODE_IMPL_WIN_MAG
                } else {
                    if is_installed() {
                        PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY
                    } else {
                        ""
                    }
                }
            }.to_owned()
        }
        #[cfg(not(windows))]
        {
            #[cfg(target_os = "macos")]
            {
                macos::PRIVACY_MODE_IMPL.to_owned()
            }
            #[cfg(not(target_os = "macos"))]
            {
                "".to_owned()
            }
        }
    };

    static ref PRIVACY_MODE: Arc<Mutex<Option<Box<dyn PrivacyMode>>>> = {
        let mut cur_impl = get_option("privacy-mode-impl-key".to_owned());
        if !get_supported_privacy_mode_impl().iter().any(|(k, _)| k == &cur_impl) {
            cur_impl = DEFAULT_PRIVACY_MODE_IMPL.to_owned();
        }

        let privacy_mode = match PRIVACY_MODE_CREATOR.lock().unwrap().get(&(&cur_impl as &str)) {
            Some(creator) => Some(creator(&cur_impl)),
            None => None,
        };
        Arc::new(Mutex::new(privacy_mode))
    };

    /// Additional remote `conn_id`s sharing an active Privacy Mode shield (co-connect /
    /// view-only peers). Canonical lock order across the server:
    /// `PRIVACY_MODE -> AUTHED_CONNS -> PRIVACY_CO_OWNERS -> AUTO_UNLOCKED_CONN_IDS`.
    static ref PRIVACY_CO_OWNERS: Mutex<std::collections::HashSet<i32>> =
        Mutex::new(std::collections::HashSet::new());
}

pub type PrivacyModeCreator = fn(impl_key: &str) -> Box<dyn PrivacyMode>;
lazy_static::lazy_static! {
    static ref PRIVACY_MODE_CREATOR: Arc<Mutex<HashMap<&'static str, PrivacyModeCreator>>> = {
        #[cfg(not(windows))]
        let mut map: HashMap<&'static str, PrivacyModeCreator> = HashMap::new();
        #[cfg(target_os = "macos")]
        {
            map.insert(macos::PRIVACY_MODE_IMPL, |impl_key: &str| {
                Box::new(macos::PrivacyModeImpl::new(impl_key))
            });
        }
        #[cfg(windows)]
        let mut map: HashMap<&'static str, PrivacyModeCreator> = HashMap::new();
        #[cfg(windows)]
        {
            if win_exclude_from_capture::is_supported() {
                map.insert(win_exclude_from_capture::PRIVACY_MODE_IMPL, |impl_key: &str| {
                    Box::new(win_exclude_from_capture::PrivacyModeImpl::new(impl_key))
                });
            } else {
                map.insert(win_mag::PRIVACY_MODE_IMPL, |impl_key: &str| {
                    Box::new(win_mag::PrivacyModeImpl::new(impl_key))
                });
            }

            map.insert(win_virtual_display::PRIVACY_MODE_IMPL, |impl_key: &str| {
                    Box::new(win_virtual_display::PrivacyModeImpl::new(impl_key))
                });
        }
        Arc::new(Mutex::new(map))
    };
}

#[inline]
pub fn init() -> Option<ResultType<()>> {
    Some(PRIVACY_MODE.lock().unwrap().as_ref()?.init())
}

#[inline]
pub fn clear() -> Option<()> {
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    PRIVACY_CO_OWNERS.lock().unwrap().clear();
    Some(privacy_mode_lock.as_mut()?.clear())
}

pub fn is_privacy_participant(conn_id: i32) -> bool {
    if conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return false;
    }
    let privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(owner_id) = privacy_mode_lock
        .as_ref()
        .map(|m| m.pre_conn_id())
        .filter(|&id| id != INVALID_PRIVACY_MODE_CONN_ID)
    else {
        return false;
    };
    owner_id == conn_id || PRIVACY_CO_OWNERS.lock().unwrap().contains(&conn_id)
}

pub fn active_privacy_participant_conn_ids() -> Vec<i32> {
    let privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(owner_id) = privacy_mode_lock
        .as_ref()
        .map(|m| m.pre_conn_id())
        .filter(|&id| id != INVALID_PRIVACY_MODE_CONN_ID)
    else {
        return Vec::new();
    };
    let mut ids = vec![owner_id];
    for &co_id in PRIVACY_CO_OWNERS.lock().unwrap().iter() {
        if co_id != INVALID_PRIVACY_MODE_CONN_ID && co_id != owner_id {
            ids.push(co_id);
        }
    }
    ids
}

pub fn remove_privacy_co_owner(conn_id: i32) {
    PRIVACY_CO_OWNERS.lock().unwrap().remove(&conn_id);
}

#[cfg(not(target_os = "ios"))]
pub(crate) fn close_remote_connections_by_host_command(
    disconnect_all: bool,
    conn_ids: &[i32],
) -> usize {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    if !disconnect_all && conn_ids.is_empty() {
        return 0;
    }
    let mut signaled = 0usize;
    for connection in AUTHED_CONNS.lock().unwrap().iter() {
        if connection.conn_type != AuthConnType::Remote {
            continue;
        }
        if disconnect_all || conn_ids.contains(&connection.conn_id) {
            if connection.sender.send(crate::ipc::Data::KapiRemoteDisconnect).is_ok() {
                signaled += 1;
            }
        }
    }
    signaled
}

#[inline]
pub fn switch(impl_key: &str) {
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    if let Some(privacy_mode) = privacy_mode_lock.as_ref() {
        if privacy_mode.get_impl_key() == impl_key {
            return;
        }
    }

    if let Some(creator) = PRIVACY_MODE_CREATOR.lock().unwrap().get(impl_key) {
        *privacy_mode_lock = Some(creator(impl_key));
    }
}

fn get_supported_impl(impl_key: &str) -> String {
    let supported_impls = get_supported_privacy_mode_impl();
    if supported_impls.iter().any(|(k, _)| k == &impl_key) {
        return impl_key.to_owned();
    };
    // TODO: Is it a good idea to use fallback here? Because user do not know the fallback.
    // fallback
    let mut cur_impl = get_option("privacy-mode-impl-key".to_owned());
    if !get_supported_privacy_mode_impl()
        .iter()
        .any(|(k, _)| k == &cur_impl)
    {
        // fallback
        cur_impl = DEFAULT_PRIVACY_MODE_IMPL.to_owned();
    }
    cur_impl
}

pub fn turn_on_privacy_transfer_conn_id(old_conn_id: i32, new_conn_id: i32) -> bool {
    if old_conn_id == INVALID_PRIVACY_MODE_CONN_ID || new_conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return false;
    }
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    if let Some(privacy_mode) = privacy_mode_lock.as_mut() {
        return privacy_mode.transfer_conn_id(old_conn_id, new_conn_id);
    }
    false
}

/// Atomically transfers Privacy Mode ownership (and `AUTO_UNLOCKED_CONN_IDS`) from
/// `old_conn_id` to the newest live same-session `AuthConnType::Remote` connection
/// (`conn_id > old_conn_id`) while holding `PRIVACY_MODE -> AUTHED_CONNS` simultaneously
/// (matching `close_other_remote_connections_for_privacy` lock order). Eliminates the
/// 2-mutex TOCTOU where a newer sibling drops `AuthedConnID` right between reading
/// `AUTHED_CONNS` and transferring `PRIVACY_MODE` / `AUTO_UNLOCKED_CONN_IDS`.
#[cfg(not(target_os = "ios"))]
pub(crate) fn transfer_privacy_to_latest_session_remote(
    old_conn_id: i32,
    session_key: &crate::server::SessionKey,
    force_mark_auto_unlocked: bool,
) -> Option<i32> {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    if old_conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return None;
    }
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let mode = privacy_mode_lock.as_mut()?;
    if mode.pre_conn_id() != old_conn_id {
        return None;
    }
    let authed_conns = AUTHED_CONNS.lock().unwrap();
    let newer_id = authed_conns
        .iter()
        .filter(|c| {
            c.conn_type == AuthConnType::Remote
                && c.conn_id > old_conn_id
                && &c.session_key == session_key
        })
        .map(|c| c.conn_id)
        .max()?;
    if mode.transfer_conn_id(old_conn_id, newer_id) {
        crate::kapi_privacy_guard::propagate_session_auto_unlocked(
            old_conn_id,
            newer_id,
            force_mark_auto_unlocked,
        );
        Some(newer_id)
    } else {
        None
    }
}

/// Atomically pulls Privacy Mode ownership (and `AUTO_UNLOCKED_CONN_IDS`) from a strictly
/// older same-session `AuthConnType::Remote` connection (`owner < new_conn_id`) into
/// `new_conn_id` while holding `PRIVACY_MODE -> AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS`
/// (refusing if an even newer same-session remote sibling `> new_conn_id` already exists).
#[cfg(not(target_os = "ios"))]
pub(crate) fn transfer_privacy_from_older_session_remote(
    new_conn_id: i32,
    session_key: &crate::server::SessionKey,
) -> bool {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    if new_conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return false;
    }
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(mode) = privacy_mode_lock.as_mut() else {
        return false;
    };
    let owner_id = mode.pre_conn_id();
    if owner_id == INVALID_PRIVACY_MODE_CONN_ID || owner_id >= new_conn_id {
        return false;
    }
    let authed_conns = AUTHED_CONNS.lock().unwrap();
    if authed_conns.iter().any(|c| {
        c.conn_type == AuthConnType::Remote
            && c.conn_id > new_conn_id
            && &c.session_key == session_key
    }) {
        return false;
    }
    let owner_matches = authed_conns.iter().any(|c| {
        c.conn_type == AuthConnType::Remote
            && c.conn_id == owner_id
            && &c.session_key == session_key
    });
    if !owner_matches {
        return false;
    }
    if mode.transfer_conn_id(owner_id, new_conn_id) {
        crate::kapi_privacy_guard::propagate_session_auto_unlocked(owner_id, new_conn_id, false);
        true
    } else {
        false
    }
}

/// Pure predicate matching whether `candidate` is an active KapiDesk remote takeover
/// successor of `old_conn_id` (`old_actor_user_id`, `old_actor_scope`):
/// - Same verified actor with a strictly newer `conn_id`, OR
/// - Verified device owner (`scope == "owner"`) superseding any non-owner connection
///   (even if TCP accept assigned the owner a smaller `conn_id`).
#[cfg(not(target_os = "ios"))]
pub(crate) fn is_kapi_takeover_successor_conn(
    c: &crate::server::AuthedConn,
    old_conn_id: i32,
    old_actor_user_id: Option<&str>,
    old_actor_scope: Option<&str>,
) -> bool {
    if c.conn_type != crate::server::AuthConnType::Remote
        || c.conn_id == old_conn_id
        || c.kapi_co_connect
    {
        return false;
    }
    if old_actor_user_id.is_some_and(|aid| c.kapi_actor_user_id.as_deref() == Some(aid))
        && c.conn_id > old_conn_id
    {
        return true;
    }
    old_actor_scope != Some(crate::kapi_account_trust::TICKET_SCOPE_OWNER)
        && c.kapi_actor_scope.as_deref() == Some(crate::kapi_account_trust::TICKET_SCOPE_OWNER)
}

/// Atomically transfers Privacy Mode ownership (and `AUTO_UNLOCKED_CONN_IDS`) from `old_conn_id`
/// to `preferred_target_conn_id` (if live remote) or the newest KapiDesk takeover successor,
/// holding `PRIVACY_MODE -> AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS`.
#[cfg(not(target_os = "ios"))]
pub(crate) fn transfer_privacy_to_kapi_takeover_successor(
    old_conn_id: i32,
    old_actor_user_id: Option<&str>,
    old_actor_scope: Option<&str>,
    preferred_target_conn_id: Option<i32>,
    force_mark_auto_unlocked: bool,
) -> Option<i32> {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    if old_conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return None;
    }
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let mode = privacy_mode_lock.as_mut()?;
    if mode.pre_conn_id() != old_conn_id {
        return None;
    }
    let authed_conns = AUTHED_CONNS.lock().unwrap();
    let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
    let target_id = preferred_target_conn_id
        .filter(|&tid| {
            tid != old_conn_id
                && authed_conns
                    .iter()
                    .any(|c| c.conn_id == tid && c.conn_type == AuthConnType::Remote)
        })
        .or_else(|| {
            authed_conns
                .iter()
                .filter(|c| {
                    c.conn_type == AuthConnType::Remote
                        && c.conn_id != old_conn_id
                        && co_owners.contains(&c.conn_id)
                })
                .map(|c| c.conn_id)
                .max()
        })
        .or_else(|| {
            authed_conns
                .iter()
                .filter(|c| {
                    is_kapi_takeover_successor_conn(
                        c,
                        old_conn_id,
                        old_actor_user_id,
                        old_actor_scope,
                    )
                })
                .map(|c| c.conn_id)
                .max()
        })?;
    if mode.transfer_conn_id(old_conn_id, target_id) {
        co_owners.remove(&old_conn_id);
        co_owners.remove(&target_id);
        crate::kapi_privacy_guard::propagate_session_auto_unlocked(
            old_conn_id,
            target_id,
            force_mark_auto_unlocked,
        );
        Some(target_id)
    } else {
        None
    }
}

/// Pull-side atomic handover for a taking-over connection (`new_conn_id`): if Privacy Mode is
/// currently owned by another remote connection that `new_conn_id` supersedes (e.g. the
/// displaced connection finished `turn_on_privacy` after `admit_and_commit`), atomically
/// pulls `PRIVACY_MODE` and `AUTO_UNLOCKED_CONN_IDS` to `new_conn_id` under
/// `PRIVACY_MODE -> AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS`.
#[cfg(not(target_os = "ios"))]
pub(crate) fn transfer_privacy_from_displaced_kapi_takeover_remote(
    new_conn_id: i32,
    new_actor_user_id: Option<&str>,
    new_actor_scope: Option<&str>,
) -> bool {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    if new_conn_id == INVALID_PRIVACY_MODE_CONN_ID {
        return false;
    }
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(mode) = privacy_mode_lock.as_mut() else {
        return false;
    };
    let owner_id = mode.pre_conn_id();
    if owner_id == INVALID_PRIVACY_MODE_CONN_ID || owner_id == new_conn_id {
        return false;
    }
    let authed_conns = AUTHED_CONNS.lock().unwrap();
    let Some(new_conn) = authed_conns
        .iter()
        .find(|c| c.conn_id == new_conn_id && c.conn_type == AuthConnType::Remote)
    else {
        return false;
    };
    // Monotonicity guard: refuse to pull privacy backwards if an even newer takeover
    // successor of `new_conn_id` is already live in `AUTHED_CONNS`.
    if authed_conns.iter().any(|c| {
        is_kapi_takeover_successor_conn(c, new_conn_id, new_actor_user_id, new_actor_scope)
    }) {
        return false;
    }
    let owner_superseded = authed_conns
        .iter()
        .find(|c| c.conn_id == owner_id && c.conn_type == AuthConnType::Remote)
        .map_or(false, |owner| {
            // Confirm `new_conn` matches the caller's verified identity and supersedes `owner`.
            new_conn.kapi_actor_user_id.as_deref() == new_actor_user_id
                && new_conn.kapi_actor_scope.as_deref() == new_actor_scope
                && is_kapi_takeover_successor_conn(
                    new_conn,
                    owner.conn_id,
                    owner.kapi_actor_user_id.as_deref(),
                    owner.kapi_actor_scope.as_deref(),
                )
        });
    if !owner_superseded {
        return false;
    }
    if mode.transfer_conn_id(owner_id, new_conn_id) {
        crate::kapi_privacy_guard::propagate_session_auto_unlocked(owner_id, new_conn_id, false);
        true
    } else {
        false
    }
}

/// Result of atomically evaluating and committing a KapiDesk remote admission under
/// the canonical lock order `PRIVACY_MODE -> AUTHED_CONNS -> PRIVACY_CO_OWNERS -> AUTO_UNLOCKED_CONN_IDS`.
///
/// `candidate_conn` is inserted into `AUTHED_CONNS` only when `decision` is
/// `AllowNormal`, `AllowCoConnect`, or `AllowTakeover`.
#[cfg(not(target_os = "ios"))]
pub(crate) struct KapiRemoteAdmissionResult {
    pub decision: crate::kapi_takeover::TakeoverDecision,
    pub displaced_senders: Vec<(
        i32,
        Option<String>,
        hbb_common::tokio::sync::mpsc::UnboundedSender<crate::ipc::Data>,
    )>,
    pub co_connect_notify_senders: Vec<(
        i32,
        Option<String>,
        hbb_common::tokio::sync::mpsc::UnboundedSender<crate::ipc::Data>,
    )>,
    pub active_remote_count: usize,
    pub privacy_transferred: bool,
    pub privacy_shared: bool,
}

#[cfg(not(target_os = "ios"))]
#[allow(dead_code)]
pub(crate) fn admit_and_commit_kapi_remote_takeover(
    candidate_conn: crate::server::AuthedConn,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_force_takeover: bool,
) -> KapiRemoteAdmissionResult {
    admit_and_commit_kapi_remote_takeover_with_mode(
        candidate_conn,
        incoming_actor_id,
        incoming_scope,
        incoming_force_takeover,
        crate::kapi_takeover::JoinMode::Takeover,
    )
}

#[cfg(not(target_os = "ios"))]
pub(crate) fn admit_and_commit_kapi_remote_takeover_with_mode(
    mut candidate_conn: crate::server::AuthedConn,
    incoming_actor_id: &str,
    incoming_scope: &str,
    incoming_force_takeover: bool,
    join_mode: crate::kapi_takeover::JoinMode,
) -> KapiRemoteAdmissionResult {
    use crate::kapi_takeover::{
        evaluate_remote_takeover_for_peer, ActiveRemoteSnapshot, TakeoverDecision,
    };
    use crate::server::{AuthConnType, AUTHED_CONNS};

    let new_conn_id = candidate_conn.conn_id;
    let incoming_peer_id = candidate_conn.controller_peer_id.clone();
    let incoming_session_key = candidate_conn.session_key.clone();
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let privacy_owner_id = privacy_mode_lock
        .as_ref()
        .map(|m| m.pre_conn_id())
        .filter(|&id| id != INVALID_PRIVACY_MODE_CONN_ID);
    let privacy_active = privacy_owner_id.is_some();

    let mut authed_conns = AUTHED_CONNS.lock().unwrap();
    let live_remotes: Vec<ActiveRemoteSnapshot> = authed_conns
        .iter()
        .filter(|c| c.conn_type == AuthConnType::Remote && c.conn_id != new_conn_id)
        .map(|c| ActiveRemoteSnapshot {
            conn_id: c.conn_id,
            actor_user_id: c.kapi_actor_user_id.clone(),
            actor_username: c.kapi_actor_username.clone(),
            actor_name: c.kapi_actor_name.clone(),
            actor_scope: c.kapi_actor_scope.clone(),
            controller_peer_id: c.controller_peer_id.clone(),
            controller_name: c.controller_name.clone(),
            controller_platform: c.controller_platform.clone(),
            is_same_session: c.session_key == incoming_session_key,
        })
        .collect();

    let decision = evaluate_remote_takeover_for_peer(
        new_conn_id,
        incoming_actor_id,
        incoming_scope,
        &incoming_peer_id,
        incoming_force_takeover,
        join_mode,
        &live_remotes,
        privacy_active,
    );

    match &decision {
        TakeoverDecision::AllowNormal => {
            authed_conns.push(candidate_conn);
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders: Vec::new(),
                co_connect_notify_senders: Vec::new(),
                active_remote_count: 1,
                privacy_transferred: false,
                privacy_shared: false,
            }
        }
        TakeoverDecision::AllowCoConnect {
            share_privacy,
            replaced_same_device_ids,
            notify_peers,
        } => {
            let share_privacy = *share_privacy;
            let notify_peers = *notify_peers;
            let displaced_senders: Vec<_> = if replaced_same_device_ids.is_empty() {
                Vec::new()
            } else {
                authed_conns
                    .iter()
                    .filter(|c| {
                        c.conn_type == AuthConnType::Remote
                            && replaced_same_device_ids.contains(&c.conn_id)
                    })
                    .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                    .collect()
            };
            let co_connect_notify_senders: Vec<_> = if notify_peers {
                authed_conns
                    .iter()
                    .filter(|c| {
                        c.conn_type == AuthConnType::Remote
                            && c.conn_id != new_conn_id
                            && c.session_key != incoming_session_key
                            && !replaced_same_device_ids.contains(&c.conn_id)
                    })
                    .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                    .collect()
            } else {
                Vec::new()
            };
            // Any connection admitted via AllowCoConnect (including a primary controller
            // auto-reconnecting while a co-connected peer is live) must record
            // kapi_co_connect = true so it never falsely supersedes the live co-connected peer.
            candidate_conn.kapi_co_connect = true;
            authed_conns.push(candidate_conn);
            let active_remote_count = authed_conns
                .iter()
                .filter(|c| {
                    c.conn_type == AuthConnType::Remote
                        && !replaced_same_device_ids.contains(&c.conn_id)
                })
                .count();
            let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
            let mut privacy_transferred = false;
            if let Some(owner_id) = privacy_owner_id {
                if replaced_same_device_ids.contains(&owner_id) {
                    if let Some(mode) = privacy_mode_lock.as_mut() {
                        if mode.transfer_conn_id(owner_id, new_conn_id) {
                            privacy_transferred = true;
                        }
                    }
                    crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                        owner_id,
                        new_conn_id,
                        false,
                    );
                } else if share_privacy {
                    co_owners.insert(new_conn_id);
                    // Non-destructive copy: keep `owner_id` marked in AUTO_UNLOCKED_CONN_IDS
                    // so lock-before-lift security and subsequent co-connects remain intact.
                    let _ = crate::kapi_privacy_guard::copy_session_auto_unlocked(
                        owner_id,
                        new_conn_id,
                    );
                }
            }
            for &old_id in replaced_same_device_ids {
                co_owners.remove(&old_id);
                if Some(old_id) != privacy_owner_id {
                    crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                        old_id,
                        new_conn_id,
                        false,
                    );
                }
            }
            if privacy_transferred {
                co_owners.remove(&new_conn_id);
            }
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders,
                co_connect_notify_senders,
                active_remote_count,
                privacy_transferred,
                privacy_shared: share_privacy && !privacy_transferred,
            }
        }
        TakeoverDecision::AllowTakeover {
            displaced_conn_ids, ..
        } => {
            authed_conns.push(candidate_conn);
            let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
            let mut privacy_transferred = false;
            if let Some(owner_id) = privacy_owner_id {
                if displaced_conn_ids.contains(&owner_id) {
                    if let Some(mode) = privacy_mode_lock.as_mut() {
                        if mode.transfer_conn_id(owner_id, new_conn_id) {
                            privacy_transferred = true;
                        }
                    }
                }
            }
            for &old_id in displaced_conn_ids {
                co_owners.remove(&old_id);
                crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                    old_id,
                    new_conn_id,
                    false,
                );
            }
            co_owners.remove(&new_conn_id);
            let displaced_senders = authed_conns
                .iter()
                .filter(|c| {
                    c.conn_type == AuthConnType::Remote && displaced_conn_ids.contains(&c.conn_id)
                })
                .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                .collect();
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders,
                co_connect_notify_senders: Vec::new(),
                active_remote_count: 1,
                privacy_transferred,
                privacy_shared: false,
            }
        }
        TakeoverDecision::SupersededByNewer
        | TakeoverDecision::RequireOwnerConfirm { .. }
        | TakeoverDecision::RejectOccupiedByOther { .. } => KapiRemoteAdmissionResult {
            decision,
            displaced_senders: Vec::new(),
            co_connect_notify_senders: Vec::new(),
            active_remote_count: live_remotes.len(),
            privacy_transferred: false,
            privacy_shared: false,
        },
    }
}

/// Atomically admits an authenticated password/trusted-device/click remote session (without an
/// Ed25519 account ticket) under `PRIVACY_MODE -> AUTHED_CONNS -> PRIVACY_CO_OWNERS -> AUTO_UNLOCKED_CONN_IDS`:
/// - When no other remote session exists: admits normally (`AllowNormal`).
/// - When physically authorized at the host (`from_host_authorize_or_switch`, non-privacy): joins
///   concurrently without kicking existing sessions and notifies live peers via `KapiPeerJoined`.
/// - When a verified `owner` Ed25519 session is active and not host-authorized: fails closed
///   with `RejectOccupiedByOther` so password peers cannot hijack owner sessions or Privacy Guard.
/// - Against other password/legacy sessions: auto-resumes same-session reconnects, supports
///   explicit `CoConnect`/`ViewOnly` or `force_takeover`, and prompts `RequireOwnerConfirm` otherwise.
#[cfg(not(target_os = "ios"))]
pub(crate) fn admit_and_commit_password_remote(
    mut candidate_conn: crate::server::AuthedConn,
    incoming_force_takeover: bool,
    join_mode: crate::kapi_takeover::JoinMode,
    from_host_authorize_or_switch: bool,
) -> KapiRemoteAdmissionResult {
    use crate::kapi_takeover::{
        evaluate_password_remote_join, ActiveRemoteSnapshot, TakeoverDecision,
    };
    use crate::server::{AuthConnType, AUTHED_CONNS};

    let new_conn_id = candidate_conn.conn_id;
    let incoming_session_key = candidate_conn.session_key.clone();
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let privacy_owner_id = privacy_mode_lock
        .as_ref()
        .map(|m| m.pre_conn_id())
        .filter(|&id| id != INVALID_PRIVACY_MODE_CONN_ID);
    let privacy_active = privacy_owner_id.is_some();

    let mut authed_conns = AUTHED_CONNS.lock().unwrap();
    let live_remotes: Vec<ActiveRemoteSnapshot> = authed_conns
        .iter()
        .filter(|c| c.conn_type == AuthConnType::Remote && c.conn_id != new_conn_id)
        .map(|c| ActiveRemoteSnapshot {
            conn_id: c.conn_id,
            actor_user_id: c.kapi_actor_user_id.clone(),
            actor_username: c.kapi_actor_username.clone(),
            actor_name: c.kapi_actor_name.clone(),
            actor_scope: c.kapi_actor_scope.clone(),
            controller_peer_id: c.controller_peer_id.clone(),
            controller_name: c.controller_name.clone(),
            controller_platform: c.controller_platform.clone(),
            is_same_session: c.session_key == incoming_session_key,
        })
        .collect();

    let decision = evaluate_password_remote_join(
        new_conn_id,
        incoming_force_takeover,
        join_mode,
        from_host_authorize_or_switch,
        &live_remotes,
        privacy_active,
    );

    match &decision {
        TakeoverDecision::AllowNormal => {
            authed_conns.push(candidate_conn);
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders: Vec::new(),
                co_connect_notify_senders: Vec::new(),
                active_remote_count: 1,
                privacy_transferred: false,
                privacy_shared: false,
            }
        }
        TakeoverDecision::AllowCoConnect {
            share_privacy,
            replaced_same_device_ids,
            notify_peers,
        } => {
            let share_privacy = *share_privacy;
            let notify_peers = *notify_peers;
            let displaced_senders: Vec<_> = if replaced_same_device_ids.is_empty() {
                Vec::new()
            } else {
                authed_conns
                    .iter()
                    .filter(|c| {
                        c.conn_type == AuthConnType::Remote
                            && replaced_same_device_ids.contains(&c.conn_id)
                    })
                    .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                    .collect()
            };
            let co_connect_notify_senders: Vec<_> = if notify_peers {
                authed_conns
                    .iter()
                    .filter(|c| {
                        c.conn_type == AuthConnType::Remote
                            && c.conn_id != new_conn_id
                            && c.session_key != incoming_session_key
                            && !replaced_same_device_ids.contains(&c.conn_id)
                    })
                    .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                    .collect()
            } else {
                Vec::new()
            };
            // Any connection admitted via AllowCoConnect (including a primary controller
            // auto-reconnecting while a co-connected peer is live) must record
            // kapi_co_connect = true so it never falsely supersedes the live co-connected peer.
            candidate_conn.kapi_co_connect = true;
            authed_conns.push(candidate_conn);
            let active_remote_count = authed_conns
                .iter()
                .filter(|c| {
                    c.conn_type == AuthConnType::Remote
                        && !replaced_same_device_ids.contains(&c.conn_id)
                })
                .count();
            let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
            let mut privacy_transferred = false;
            if let Some(owner_id) = privacy_owner_id {
                if replaced_same_device_ids.contains(&owner_id) {
                    if let Some(mode) = privacy_mode_lock.as_mut() {
                        if mode.transfer_conn_id(owner_id, new_conn_id) {
                            privacy_transferred = true;
                        }
                    }
                    crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                        owner_id,
                        new_conn_id,
                        false,
                    );
                } else if share_privacy {
                    co_owners.insert(new_conn_id);
                    let _ = crate::kapi_privacy_guard::copy_session_auto_unlocked(
                        owner_id,
                        new_conn_id,
                    );
                }
            }
            for &old_id in replaced_same_device_ids {
                co_owners.remove(&old_id);
                if Some(old_id) != privacy_owner_id {
                    crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                        old_id,
                        new_conn_id,
                        false,
                    );
                }
            }
            if privacy_transferred {
                co_owners.remove(&new_conn_id);
            }
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders,
                co_connect_notify_senders,
                active_remote_count,
                privacy_transferred,
                privacy_shared: share_privacy && !privacy_transferred,
            }
        }
        TakeoverDecision::AllowTakeover {
            displaced_conn_ids, ..
        } => {
            authed_conns.push(candidate_conn);
            let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
            let mut privacy_transferred = false;
            if let Some(owner_id) = privacy_owner_id {
                if let Some(mode) = privacy_mode_lock.as_mut() {
                    if mode.transfer_conn_id(owner_id, new_conn_id) {
                        privacy_transferred = true;
                    }
                }
                crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                    owner_id,
                    new_conn_id,
                    false,
                );
            }
            for &old_id in displaced_conn_ids {
                co_owners.remove(&old_id);
                crate::kapi_privacy_guard::propagate_session_auto_unlocked(
                    old_id,
                    new_conn_id,
                    false,
                );
            }
            co_owners.remove(&new_conn_id);
            let displaced_senders = authed_conns
                .iter()
                .filter(|c| {
                    c.conn_type == AuthConnType::Remote && displaced_conn_ids.contains(&c.conn_id)
                })
                .map(|c| (c.conn_id, c.kapi_actor_user_id.clone(), c.sender.clone()))
                .collect();
            KapiRemoteAdmissionResult {
                decision,
                displaced_senders,
                co_connect_notify_senders: Vec::new(),
                active_remote_count: 1,
                privacy_transferred,
                privacy_shared: false,
            }
        }
        TakeoverDecision::SupersededByNewer
        | TakeoverDecision::RequireOwnerConfirm { .. }
        | TakeoverDecision::RejectOccupiedByOther { .. } => KapiRemoteAdmissionResult {
            decision,
            displaced_senders: Vec::new(),
            co_connect_notify_senders: Vec::new(),
            active_remote_count: live_remotes.len(),
            privacy_transferred: false,
            privacy_shared: false,
        },
    }
}

/// If Privacy Mode is currently owned by another connection (`owner != conn_id`), atomically
/// propagates `conn_id`'s `auto_unlocked` mark to that active owner under
/// `PRIVACY_MODE -> AUTO_UNLOCKED_CONN_IDS` and returns `true`.
#[cfg(not(target_os = "ios"))]
pub(crate) fn propagate_auto_unlocked_to_other_privacy_owner(
    conn_id: i32,
    force_mark: bool,
) -> bool {
    let privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(owner_id) = privacy_mode_lock
        .as_ref()
        .map(|m| m.pre_conn_id())
        .filter(|&id| id != INVALID_PRIVACY_MODE_CONN_ID && id != conn_id)
    else {
        return false;
    };
    crate::kapi_privacy_guard::propagate_session_auto_unlocked(conn_id, owner_id, force_mark);
    true
}

pub async fn turn_on_privacy(impl_key: &str, conn_id: i32) -> Option<ResultType<bool>> {
    if is_async_privacy_mode() {
        turn_on_privacy_async(impl_key.to_string(), conn_id).await
    } else {
        turn_on_privacy_sync(impl_key, conn_id)
    }
}

#[inline]
fn is_async_privacy_mode() -> bool {
    PRIVACY_MODE
        .lock()
        .unwrap()
        .as_ref()
        .map_or(false, |m| m.is_async_privacy_mode())
}

#[inline]
async fn turn_on_privacy_async(impl_key: String, conn_id: i32) -> Option<ResultType<bool>> {
    let (tx, rx) = oneshot::channel();
    std::thread::spawn(move || {
        let res = turn_on_privacy_sync(&impl_key, conn_id);
        let _ = tx.send(res);
    });
    // Wait at most 7.5 seconds for the result.
    // Because it may take a long time to turn on the privacy mode with amyuni idd.
    // Some laptops may take time to plug in a virtual display.
    match hbb_common::timeout(7500, rx).await {
        Ok(res) => match res {
            Ok(res) => res,
            Err(e) => Some(Err(anyhow!(e.to_string()))),
        },
        Err(e) => Some(Err(anyhow!(e.to_string()))),
    }
}

fn turn_on_privacy_sync(impl_key: &str, conn_id: i32) -> Option<ResultType<bool>> {
    // Check if privacy mode is already on or occupied by another one
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();

    // Check or switch privacy mode implementation
    let impl_key = get_supported_impl(impl_key);

    let mut cur_impl_key = "".to_string();
    if let Some(privacy_mode) = privacy_mode_lock.as_ref() {
        cur_impl_key = privacy_mode.get_impl_key().to_string();
        let check_on_conn_id = privacy_mode.check_on_conn_id(conn_id);
        match check_on_conn_id.as_ref() {
            Ok(true) => {
                if cur_impl_key == impl_key {
                    // Same peer, same implementation.
                    return Some(Ok(true));
                } else {
                    // Same peer, switch to new implementation.
                }
            }
            Err(_) => return Some(check_on_conn_id),
            _ => {}
        }
    }

    if cur_impl_key != impl_key {
        if let Some(creator) = PRIVACY_MODE_CREATOR
            .lock()
            .unwrap()
            .get(&(&impl_key as &str))
        {
            if let Some(privacy_mode) = privacy_mode_lock.as_mut() {
                privacy_mode.clear();
            }

            *privacy_mode_lock = Some(creator(&impl_key));
        } else {
            return Some(Err(anyhow!("Unsupported privacy mode: {}", impl_key)));
        }
    }

    // turn on privacy mode
    Some(privacy_mode_lock.as_mut()?.turn_on_privacy(conn_id))
}

#[cfg(not(target_os = "ios"))]
pub(crate) fn close_other_remote_connections_for_privacy(owner_id: i32) {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    let privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let primary_id = privacy_mode_lock
        .as_ref()
        .map(|mode| mode.pre_conn_id())
        .unwrap_or(INVALID_PRIVACY_MODE_CONN_ID);
    let authed_conns = AUTHED_CONNS.lock().unwrap();
    let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
    // Ownership can change while the caller validates the capturer.
    if primary_id != owner_id && !co_owners.contains(&owner_id) {
        return;
    }
    let primary_conn = authed_conns
        .iter()
        .find(|c| c.conn_id == primary_id && c.conn_type == AuthConnType::Remote);
    let owner_actor_id = primary_conn
        .and_then(|c| c.kapi_actor_user_id.as_deref())
        .map(|s| s.to_owned());
    let primary_is_co_connect = primary_conn.map_or(false, |c| c.kapi_co_connect);

    for connection in authed_conns.iter() {
        if connection.conn_type != AuthConnType::Remote || connection.conn_id == primary_id {
            continue;
        }
        // Preserve already-admitted privacy co-owners, same-account co-connected peers, and
        // (for password-only hosts with no verified account owner) co-connected password peers
        // including the original primary session when a co-connected peer arms privacy mode.
        if co_owners.contains(&connection.conn_id) {
            continue;
        }
        if (owner_actor_id.is_some() && connection.kapi_actor_user_id == owner_actor_id)
            || (owner_actor_id.is_none()
                && (primary_is_co_connect || connection.kapi_co_connect)
                && connection.kapi_actor_scope.is_none())
        {
            co_owners.insert(connection.conn_id);
            let _ = crate::kapi_privacy_guard::copy_session_auto_unlocked(
                primary_id,
                connection.conn_id,
            );
            continue;
        }
        if let Err(err) = connection.sender.send(crate::ipc::Data::Close) {
            hbb_common::log::debug!(
                "Failed to close connection {} for privacy mode: {}",
                connection.conn_id,
                err
            );
        }
    }
}

/// If another live `AuthConnType::Remote` connection (other than `exclude_conn_id`) remains in
/// `AUTHED_CONNS`, transfers `exclude_conn_id`'s auto-unlocked mark to that live remote under
/// `AUTHED_CONNS -> AUTO_UNLOCKED_CONN_IDS` and returns `true` so a co-connected peer's
/// disconnect never locks the host screen out from under an active controller.
#[cfg(not(target_os = "ios"))]
pub(crate) fn transfer_auto_unlocked_to_any_other_live_remote(
    exclude_conn_id: i32,
    auto_unlocked: bool,
) -> bool {
    use crate::server::{AuthConnType, AUTHED_CONNS};

    let authed_conns = AUTHED_CONNS.lock().unwrap();
    let other_live_id = authed_conns
        .iter()
        .filter(|c| c.conn_type == AuthConnType::Remote && c.conn_id != exclude_conn_id)
        .map(|c| c.conn_id)
        .max();
    if let Some(target_id) = other_live_id {
        crate::kapi_privacy_guard::propagate_session_auto_unlocked(
            exclude_conn_id,
            target_id,
            auto_unlocked,
        );
        return true;
    }
    false
}

/// Atomically turns off privacy mode and returns the list of OTHER participant conn_ids
/// (excluding `conn_id`) that were cleared from `PRIVACY_CO_OWNERS` / primary ownership,
/// eliminating the TOCTOU window where a concurrent co-connect joins between reading
/// participants and turning privacy off.
#[cfg(not(target_os = "ios"))]
pub(crate) fn turn_off_privacy_returning_participants(
    conn_id: i32,
    state: Option<PrivacyModeState>,
) -> (Option<ResultType<()>>, Vec<i32>) {
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let Some(mode) = privacy_mode_lock.as_mut() else {
        return (None, Vec::new());
    };
    let primary_id = mode.pre_conn_id();
    let mut co_owners = PRIVACY_CO_OWNERS.lock().unwrap();
    let effective_conn_id = if primary_id != INVALID_PRIVACY_MODE_CONN_ID
        && primary_id != conn_id
        && co_owners.contains(&conn_id)
    {
        primary_id
    } else {
        conn_id
    };
    let mut other_participants = Vec::new();
    if primary_id != INVALID_PRIVACY_MODE_CONN_ID && primary_id != conn_id {
        other_participants.push(primary_id);
    }
    for &cid in co_owners.iter() {
        if cid != conn_id && !other_participants.contains(&cid) {
            other_participants.push(cid);
        }
    }
    let res = mode.turn_off_privacy(effective_conn_id, state);
    if res.is_ok() {
        co_owners.clear();
        (Some(res), other_participants)
    } else {
        (Some(res), Vec::new())
    }
}

#[inline]
pub fn turn_off_privacy(conn_id: i32, state: Option<PrivacyModeState>) -> Option<ResultType<()>> {
    let mut privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let mode = privacy_mode_lock.as_mut()?;
    let primary_id = mode.pre_conn_id();
    let effective_conn_id = if primary_id != INVALID_PRIVACY_MODE_CONN_ID
        && primary_id != conn_id
        && PRIVACY_CO_OWNERS.lock().unwrap().contains(&conn_id)
    {
        primary_id
    } else {
        conn_id
    };
    let res = mode.turn_off_privacy(effective_conn_id, state);
    if res.is_ok() {
        PRIVACY_CO_OWNERS.lock().unwrap().clear();
    }
    Some(res)
}

#[inline]
pub fn check_on_conn_id(conn_id: i32) -> Option<ResultType<bool>> {
    let privacy_mode_lock = PRIVACY_MODE.lock().unwrap();
    let mode = privacy_mode_lock.as_ref()?;
    if mode.pre_conn_id() != INVALID_PRIVACY_MODE_CONN_ID
        && PRIVACY_CO_OWNERS.lock().unwrap().contains(&conn_id)
    {
        return Some(Ok(true));
    }
    Some(mode.check_on_conn_id(conn_id))
}

#[cfg(windows)]
#[tokio::main(flavor = "current_thread")]
async fn set_privacy_mode_state(
    conn_id: i32,
    state: PrivacyModeState,
    impl_key: String,
    ms_timeout: u64,
) -> ResultType<()> {
    let mut c = connect(ms_timeout, "_cm").await?;
    c.send(&Data::PrivacyModeState((conn_id, state, impl_key)))
        .await
}

pub fn get_supported_privacy_mode_impl() -> Vec<(&'static str, &'static str)> {
    #[cfg(target_os = "windows")]
    {
        let mut vec_impls = Vec::new();

        if win_exclude_from_capture::is_supported() {
            vec_impls.push((
                PRIVACY_MODE_IMPL_WIN_EXCLUDE_FROM_CAPTURE,
                "privacy_mode_impl_mag_tip",
            ));
        } else {
            if display_service::is_privacy_mode_mag_supported() {
                vec_impls.push((PRIVACY_MODE_IMPL_WIN_MAG, "privacy_mode_impl_mag_tip"));
            }
        }

        if is_installed() && crate::platform::windows::is_self_service_running() {
            vec_impls.push((
                PRIVACY_MODE_IMPL_WIN_VIRTUAL_DISPLAY,
                "privacy_mode_impl_virtual_display_tip",
            ));
        }

        vec_impls
    }
    #[cfg(target_os = "macos")]
    {
        // No translation is intended for privacy_mode_impl_macos_tip as it is a 
        // placeholder for macOS specific privacy mode implementation which currently
        // doesn't provide multiple modes like Windows does.
        vec![(macos::PRIVACY_MODE_IMPL, "privacy_mode_impl_macos_tip")]
    }
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    {
        Vec::new()
    }
}

#[inline]
pub fn get_cur_impl_key() -> Option<String> {
    PRIVACY_MODE
        .lock()
        .unwrap()
        .as_ref()
        .map(|pm| pm.get_impl_key().to_owned())
}

#[inline]
pub fn is_current_privacy_mode_impl(impl_key: &str) -> bool {
    PRIVACY_MODE
        .lock()
        .unwrap()
        .as_ref()
        .map(|pm| pm.get_impl_key() == impl_key)
        .unwrap_or(false)
}

#[inline]
#[cfg(not(windows))]
pub fn check_privacy_mode_err(
    _privacy_mode_id: i32,
    _display_idx: usize,
    _timeout_millis: u64,
) -> String {
    "".to_owned()
}

#[inline]
#[cfg(windows)]
pub fn check_privacy_mode_err(
    privacy_mode_id: i32,
    display_idx: usize,
    timeout_millis: u64,
) -> String {
    // win magnifier implementation requires a test of creating a capturer.
    if is_current_privacy_mode_impl(PRIVACY_MODE_IMPL_WIN_MAG) {
        crate::video_service::test_create_capturer(privacy_mode_id, display_idx, timeout_millis)
    } else {
        "".to_owned()
    }
}

#[inline]
pub fn is_privacy_mode_supported() -> bool {
    !DEFAULT_PRIVACY_MODE_IMPL.is_empty()
}

#[inline]
pub fn get_privacy_mode_conn_id() -> Option<i32> {
    PRIVACY_MODE
        .lock()
        .unwrap()
        .as_ref()
        .map(|pm| pm.pre_conn_id())
}

#[inline]
pub fn is_in_privacy_mode() -> bool {
    PRIVACY_MODE
        .lock()
        .unwrap()
        .as_ref()
        .map(|pm| pm.pre_conn_id() != INVALID_PRIVACY_MODE_CONN_ID)
        .unwrap_or(false)
}

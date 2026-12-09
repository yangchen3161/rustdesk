use hbb_common::{
    anyhow::{anyhow, bail},
    config::Config,
    log, ResultType,
};
use std::collections::HashMap;
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// Host-side Privacy Guard toggle ("Y" / "").
/// When enabled, incoming desktop remote sessions auto-enable local screen blackout
/// (Privacy Mode) and auto-lock the host screen on disconnect.
pub const OPTION_KAPI_PRIVACY_GUARD: &str = "kapi-privacy-guard";

/// Opt-in macOS lock-screen auto-unlock toggle ("Y" / "").
/// Requires OPTION_KAPI_PRIVACY_GUARD == "Y", a verified macOS Login Keychain password,
/// active Privacy Mode blackout, and an authenticated owner Ed25519 connect ticket.
pub const OPTION_KAPI_AUTO_UNLOCK_ENABLED: &str = "kapi-auto-unlock-enabled";

/// Write-only command key intercepted by FFI/UI option handlers to verify and store
/// (non-empty) or delete (empty) the user's macOS login password in local Login Keychain.
/// MUST NEVER be persisted to Config::options / RustDesk2.toml or readable back.
pub const OPTION_KAPI_AUTO_UNLOCK_PASSWORD: &str = "kapi-auto-unlock-password";

/// Read-only status key returning "Y" if a verified auto-unlock password exists in
/// macOS Login Keychain, or "" otherwise. Never returns secret material.
pub const OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET: &str = "kapi-auto-unlock-password-set";

/// Minimum interval between Keychain auto-unlock injection attempts so an outdated
/// stored password can never trigger macOS login lockout.
pub const AUTO_UNLOCK_COOLDOWN: Duration = Duration::from_secs(15);

static LAST_AUTO_UNLOCK_ATTEMPT: Mutex<Option<Instant>> = Mutex::new(None);

#[cfg(target_os = "macos")]
extern "C" {
    fn MacWakeDisplay() -> bool;
    fn MacLockScreenImmediate() -> bool;
    fn MacIsScreenLocked() -> bool;
    fn MacGetPrivacyModeEpoch() -> u64;
    fn MacVerifyAndStoreAutoUnlockPassword(password_utf8: *const std::os::raw::c_char) -> i32;
    fn MacClearAutoUnlockPassword() -> bool;
    fn MacHasAutoUnlockPassword() -> bool;
    fn MacPerformAutoUnlockFromKeychain(expected_epoch: u64) -> bool;
}

pub fn is_privacy_guard_config_option(key: &str) -> bool {
    key == OPTION_KAPI_PRIVACY_GUARD || key == OPTION_KAPI_AUTO_UNLOCK_ENABLED
}

pub fn is_auto_unlock_secret_option(key: &str) -> bool {
    key == OPTION_KAPI_AUTO_UNLOCK_PASSWORD
}

pub fn is_privacy_guard_status_option(key: &str) -> bool {
    key == OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET
}

/// Returns true if a key is strictly forbidden from ever being written into
/// Config::options / RustDesk2.toml (write-only secret or read-only status key).
pub fn is_non_persisted_privacy_option(key: &str) -> bool {
    is_auto_unlock_secret_option(key) || is_privacy_guard_status_option(key)
}

/// Removes non-persisted secret/status keys from any options map before IPC,
/// disk persistence, or serialization.
pub fn scrub_auto_unlock_secret_options(map: &mut HashMap<String, String>) {
    map.remove(OPTION_KAPI_AUTO_UNLOCK_PASSWORD);
    map.remove(OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET);
}

pub fn validate_privacy_guard_toggle_value(key: &str, value: &str) -> ResultType<()> {
    if value != "" && value != "Y" {
        bail!("Invalid value for {}: expected '' or 'Y'", key);
    }
    Ok(())
}

pub fn is_privacy_guard_enabled() -> bool {
    Config::get_option(OPTION_KAPI_PRIVACY_GUARD) == "Y"
}

pub fn is_auto_unlock_enabled() -> bool {
    is_privacy_guard_enabled() && Config::get_option(OPTION_KAPI_AUTO_UNLOCK_ENABLED) == "Y"
}

/// Decides whether `Connection::on_close` must lock the host screen.
/// Under Privacy Guard, ANY disconnect of an authorized guarded session locks the
/// host (including transport/video send errors with `lock == false`), EXCEPT when
/// a newer reconnected remote connection of the same session has taken over.
pub fn should_lock_on_close(
    authorized: bool,
    reconnected: bool,
    lock_arg: bool,
    lock_after_session_end: bool,
    keyboard_enabled: bool,
    privacy_guard_active: bool,
) -> bool {
    if !authorized || reconnected {
        return false;
    }
    privacy_guard_active || (lock_arg && lock_after_session_end && keyboard_enabled)
}

/// Pure policy gate deciding whether an incoming desktop session may trigger
/// Keychain-backed macOS lock-screen auto-unlock.
///
/// Every single security invariant must hold simultaneously:
/// 1. Privacy Guard is enabled on host
/// 2. Auto-unlock is explicitly opted-in on host
/// 3. Session authenticated via same-account `owner` Ed25519 connect ticket
///    (NEVER shared user, password-only, or click-approve)
/// 4. Physical screen blackout (Privacy Mode) is ALREADY active for this session
/// 5. Host screen is currently locked (and NOT at FileVault/prelogin boot screen)
/// 6. A verified password exists in the local macOS Login Keychain
pub fn should_attempt_auto_unlock(
    privacy_guard_enabled: bool,
    auto_unlock_enabled: bool,
    ticket_scope: Option<&str>,
    privacy_mode_active: bool,
    is_locked: bool,
    is_prelogin: bool,
    has_keychain_password: bool,
) -> bool {
    privacy_guard_enabled
        && auto_unlock_enabled
        && ticket_scope == Some("owner")
        && privacy_mode_active
        && is_locked
        && !is_prelogin
        && has_keychain_password
}

pub fn try_claim_auto_unlock_slot(
    last_attempt: &mut Option<Instant>,
    now: Instant,
    cooldown: Duration,
) -> bool {
    if let Some(prev) = *last_attempt {
        if now.saturating_duration_since(prev) < cooldown {
            return false;
        }
    }
    *last_attempt = Some(now);
    true
}

pub fn wake_display() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { MacWakeDisplay() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn lock_screen_native() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { MacLockScreenImmediate() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn is_screen_locked_fast() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { MacIsScreenLocked() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn current_privacy_mode_epoch() -> u64 {
    #[cfg(target_os = "macos")]
    {
        unsafe { MacGetPrivacyModeEpoch() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        0
    }
}

pub fn has_auto_unlock_password() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { MacHasAutoUnlockPassword() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn verify_and_store_auto_unlock_password(password: &str) -> ResultType<()> {
    if password.is_empty() {
        bail!("macOS login password cannot be empty");
    }
    if password.as_bytes().contains(&0) {
        bail!("Invalid characters in password");
    }
    #[cfg(target_os = "macos")]
    {
        let mut bytes = password.as_bytes().to_vec();
        bytes.push(0);
        let rc = unsafe {
            MacVerifyAndStoreAutoUnlockPassword(bytes.as_ptr() as *const std::os::raw::c_char)
        };
        // Volatile zeroize local C-string buffer immediately.
        for b in bytes.iter_mut() {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
        match rc {
            0 => Ok(()),
            2 => Err(anyhow!("Invalid macOS login password")),
            3 => Err(anyhow!("Failed to store password in macOS Keychain")),
            _ => Err(anyhow!("Failed to verify macOS login password")),
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = password;
        Err(anyhow!(
            "Auto-unlock Keychain storage is only supported on macOS"
        ))
    }
}

pub fn clear_auto_unlock_password() -> ResultType<()> {
    #[cfg(target_os = "macos")]
    {
        if unsafe { MacClearAutoUnlockPassword() } {
            Ok(())
        } else {
            Err(anyhow!("Failed to clear password from macOS Keychain"))
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok(())
    }
}

pub fn perform_auto_unlock_from_keychain(expected_epoch: u64) -> bool {
    #[cfg(target_os = "macos")]
    {
        if expected_epoch == 0 {
            return false;
        }
        {
            let mut guard = LAST_AUTO_UNLOCK_ATTEMPT.lock().unwrap();
            if !try_claim_auto_unlock_slot(&mut guard, Instant::now(), AUTO_UNLOCK_COOLDOWN) {
                log::warn!("Skipping auto-unlock: cooldown active");
                return false;
            }
        }
        let ok = unsafe { MacPerformAutoUnlockFromKeychain(expected_epoch) };
        if ok {
            log::info!("Triggered macOS Keychain auto-unlock under Privacy Guard");
        } else {
            log::warn!("macOS Keychain auto-unlock did not complete");
        }
        ok
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (expected_epoch, &LAST_AUTO_UNLOCK_ATTEMPT);
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_unlock_policy_enforces_all_seven_security_gates() {
        assert!(should_attempt_auto_unlock(
            true,
            true,
            Some("owner"),
            true,
            true,
            false,
            true,
        ));
        // Shared ticket, password-only, missing blackout, prelogin, unlocked, or missing opt-in/password MUST NOT unlock.
        assert!(!should_attempt_auto_unlock(
            true,
            true,
            Some("shared"),
            true,
            true,
            false,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            true, true, None, true, true, false, true,
        ));
        assert!(!should_attempt_auto_unlock(
            true,
            true,
            Some("owner"),
            false,
            true,
            false,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            true,
            true,
            Some("owner"),
            true,
            true,
            true,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            true,
            true,
            Some("owner"),
            true,
            false,
            false,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            false,
            true,
            Some("owner"),
            true,
            true,
            false,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            true,
            false,
            Some("owner"),
            true,
            true,
            false,
            true,
        ));
        assert!(!should_attempt_auto_unlock(
            true,
            true,
            Some("owner"),
            true,
            true,
            false,
            false,
        ));
    }

    #[test]
    fn lock_on_close_locks_even_on_stream_send_error_unless_reconnected() {
        // Guarded session closing with lock=false (e.g. broken pipe / 12s video timeout) MUST still lock.
        assert!(should_lock_on_close(true, false, false, false, false, true));
        // Guarded session replaced by a silent reconnect MUST NOT lock.
        assert!(!should_lock_on_close(true, true, true, true, true, true));
        // Unauthorized session MUST NEVER lock.
        assert!(!should_lock_on_close(false, false, true, true, true, true));
        // Non-guarded session preserves upstream lock_after_session_end semantics.
        assert!(should_lock_on_close(true, false, true, true, true, false));
        assert!(!should_lock_on_close(true, false, false, true, true, false));
    }

    #[test]
    fn scrub_removes_secret_and_status_options_only() {
        let mut map = HashMap::from([
            (OPTION_KAPI_PRIVACY_GUARD.to_owned(), "Y".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_ENABLED.to_owned(), "Y".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_PASSWORD.to_owned(), "secret".to_owned()),
            (OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET.to_owned(), "Y".to_owned()),
            ("other".to_owned(), "v".to_owned()),
        ]);
        scrub_auto_unlock_secret_options(&mut map);
        assert!(!map.contains_key(OPTION_KAPI_AUTO_UNLOCK_PASSWORD));
        assert!(!map.contains_key(OPTION_KAPI_AUTO_UNLOCK_PASSWORD_SET));
        assert_eq!(map.get(OPTION_KAPI_PRIVACY_GUARD).map(String::as_str), Some("Y"));
        assert_eq!(map.get("other").map(String::as_str), Some("v"));
    }

    #[test]
    fn auto_unlock_cooldown_prevents_lockout_loop() {
        let mut last = None;
        let t0 = Instant::now();
        assert!(try_claim_auto_unlock_slot(
            &mut last,
            t0,
            AUTO_UNLOCK_COOLDOWN
        ));
        assert!(!try_claim_auto_unlock_slot(
            &mut last,
            t0 + Duration::from_secs(5),
            AUTO_UNLOCK_COOLDOWN
        ));
        assert!(!try_claim_auto_unlock_slot(
            &mut last,
            t0 + Duration::from_secs(14),
            AUTO_UNLOCK_COOLDOWN
        ));
        assert!(try_claim_auto_unlock_slot(
            &mut last,
            t0 + Duration::from_secs(15),
            AUTO_UNLOCK_COOLDOWN
        ));
    }

    #[test]
    fn toggle_value_validation_rejects_arbitrary_strings() {
        assert!(validate_privacy_guard_toggle_value(OPTION_KAPI_PRIVACY_GUARD, "Y").is_ok());
        assert!(validate_privacy_guard_toggle_value(OPTION_KAPI_PRIVACY_GUARD, "").is_ok());
        assert!(validate_privacy_guard_toggle_value(OPTION_KAPI_PRIVACY_GUARD, "true").is_err());
        assert!(validate_privacy_guard_toggle_value(OPTION_KAPI_PRIVACY_GUARD, "N").is_err());
    }
}
